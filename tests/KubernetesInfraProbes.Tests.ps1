#Requires -Modules Pester
<#
    Pins the shape of the readiness probes of the local kind infrastructure (kubernetes/infra/*.yaml).
    Exec probes that start a runtime every period (rabbitmq-diagnostics, mongosh) kept an idle cluster busy at about
    three quarters of a core; the probes are TCP probes now. The tests read the manifests only, no cluster is touched.

    Run:  Invoke-Pester ./tests/KubernetesInfraProbes.Tests.ps1
#>

BeforeAll {
    $script:infraDir = Join-Path $PSScriptRoot '../kubernetes/infra'

    # The readinessProbe block of a manifest: the probe line and every following line indented deeper than it.
    function script:Get-ReadinessProbeBlock([string]$File) {
        # Line endings as committed (LF): a checkout with core.autocrlf=true has CRLF.
        $lines = ((Get-Content (Join-Path $script:infraDir $File) -Raw) -replace "`r`n", "`n") -split "`n"
        $start = -1
        for ($i = 0; $i -lt $lines.Count; $i++) {
            if ($lines[$i] -match '^(\s*)readinessProbe:\s*$') { $start = $i; $indent = $Matches[1].Length; break }
        }
        if ($start -lt 0) { return $null }
        $block = @()
        for ($i = $start + 1; $i -lt $lines.Count; $i++) {
            $line = $lines[$i]
            if ($line -match '^\s*$') { continue }
            if ($line -match '^\s*#') { continue }
            if (($line -replace '^(\s*).*$', '$1').Length -le $indent) { break }
            $block += $line.Trim()
        }
        return ($block -join "`n")
    }

    function script:Get-ProbeValue([string]$Block, [string]$Name) {
        if ($Block -match "(?m)^${Name}:\s*(\d+)\s*$") { return [int]$Matches[1] }
        return $null
    }
}

Describe 'Readiness probes of the kind infrastructure' {
    It '<File> probes TCP port <Port> without starting a process in the pod' -ForEach @(
        @{ File = 'rabbitmq.yaml'; Port = 5672 }
        @{ File = 'mongodb.yaml'; Port = 27017 }
    ) {
        $block = Get-ReadinessProbeBlock $File
        $block | Should -Not -BeNullOrEmpty
        $block | Should -Match "(?m)^tcpSocket:\s*\{\s*port:\s*$Port\s*\}\s*$"
        $block | Should -Not -Match '(?m)^exec:'
    }

    It '<File> keeps at least 5 s of timeout headroom (a 1 s timeout cut off healthy pods under load)' -ForEach @(
        @{ File = 'rabbitmq.yaml' }
        @{ File = 'mongodb.yaml' }
    ) {
        Get-ProbeValue (Get-ReadinessProbeBlock $File) 'timeoutSeconds' | Should -BeGreaterOrEqual 5
    }

    It '<File> takes a stopped service out of the endpoints within about 10 s' -ForEach @(
        @{ File = 'rabbitmq.yaml' }
        @{ File = 'mongodb.yaml' }
    ) {
        $block = Get-ReadinessProbeBlock $File
        $period = Get-ProbeValue $block 'periodSeconds'
        $threshold = Get-ProbeValue $block 'failureThreshold'
        $period | Should -Not -BeNullOrEmpty
        $threshold | Should -Not -BeNullOrEmpty
        # A refused connect fails at once, so detection takes failureThreshold periods.
        ($period * $threshold) | Should -BeLessOrEqual 10
        # One lost probe alone never takes a healthy pod out.
        $threshold | Should -BeGreaterOrEqual 2
    }

    It 'no infrastructure manifest runs an exec probe' {
        foreach ($f in Get-ChildItem $script:infraDir -Filter '*.yaml') {
            $text = (Get-Content $f.FullName -Raw) -replace "`r`n", "`n"
            $text | Should -Not -Match '(?m)^\s*(readinessProbe|livenessProbe|startupProbe):\s*\n(\s*#.*\n)*\s*exec:' -Because $f.Name
        }
    }
}
