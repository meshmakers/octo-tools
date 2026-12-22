#Requires -Modules Pester
<#
    Pester tests for the host ports of the kind node: the fixed API port of kind-cluster.yaml, and the diagnosis of
    ports Docker did not publish or Windows excludes. No docker, kind, kubectl or netsh runs: the samples below are their
    output, and Invoke-OctoStatusProbe is mocked.

    Run:  Invoke-Pester ./tests/OctoKubernetesHostPorts.Tests.ps1
#>

BeforeAll {
    Import-Module (Join-Path $PSScriptRoot '../modules/OctoJsonOutput.psm1') -Force
    Import-Module (Join-Path $PSScriptRoot '../modules/OctoKubernetesHostPorts.psm1') -Force
    Import-Module (Join-Path $PSScriptRoot '../modules/OctoKubernetesS3Store.psm1') -Force
    Import-Module (Join-Path $PSScriptRoot '../modules/Get-OctoKubernetesStatus.psm1') -Force
    $script:KindConfig = Join-Path $PSScriptRoot '../kubernetes/kind-cluster.yaml'

    # netsh int ipv4 show excludedportrange protocol=tcp, on a German and an English Windows.
    $script:NetshGerman = @'

Portausschlussbereiche für das Protokoll "tcp"

Startport      Endport
----------    --------
      5357        5357
     50000       50059     *
     63958       64057
     64058       64157

* - Verwaltete Portausschlüsse.

'@
    $script:NetshEnglish = @'

Protocol tcp Port Exclusion Ranges

Start Port    End Port
----------    --------
      5357        5357
     50000       50059     *
     63958       64057
     64058       64157

* - Administered port exclusions.

'@

    function script:New-Inspect([int]$ApiPort = 64082, [string]$State = 'running') {
        $bindings = [ordered]@{ '6443/tcp' = @(@{ HostIp = '127.0.0.1'; HostPort = "$ApiPort" }) }
        foreach ($p in @(@(30017, 27017), @(30672, 5672), @(30543, 5432))) {
            $bindings["$($p[0])/tcp"] = @(@{ HostIp = '127.0.0.1'; HostPort = "$($p[1])" })
        }
        [ordered]@{ state = $State; bindings = $bindings } | ConvertTo-Json -Depth 5 -Compress
    }
    function script:New-DockerPort([int]$ApiPort = 64082) {
        "6443/tcp -> 127.0.0.1:$ApiPort`n30017/tcp -> 127.0.0.1:27017`n30672/tcp -> 0.0.0.0:5672`n30672/tcp -> [::]:5672`n30543/tcp -> 127.0.0.1:5432`n"
    }
}

Describe 'kind-cluster.yaml' {
    It 'fixes the API port below every default dynamic port range and away from the other ports' {
        $port = Get-OctoKindFixedApiPort -ConfigPath $script:KindConfig
        $port | Should -BeGreaterThan 1024
        $port | Should -BeLessThan 32768 -Because 'Linux hands out ports from 32768, Windows and macOS from 49152'
        $hostPorts = @([regex]::Matches((Get-Content -Raw $script:KindConfig), 'hostPort:\s*(\d+)') | ForEach-Object { [int]$_.Groups[1].Value })
        $hostPorts.Count | Should -BeGreaterThan 5
        $hostPorts | Should -Not -Contain $port
    }

    It 'fixes an API port no lane stack can reach (configured port + n * 100)' {
        $port = Get-OctoKindFixedApiPort -ConfigPath $script:KindConfig
        $yaml = Get-Content -Raw (Join-Path $PSScriptRoot '../devstack/src/DevStack/Configuration/devstack.default.yaml')
        $configured = @([regex]::Matches($yaml, '(?m)^\s*ports:\s*\[([\d,\s]+)\]') | ForEach-Object { $_.Groups[1].Value -split ',' } | ForEach-Object { [int]$_ })
        $configured.Count | Should -BeGreaterThan 10
        @($configured | Where-Object { $_ % 100 -eq $port % 100 }) | Should -BeNullOrEmpty
    }

    It 'keeps the API server on loopback when -ExposeLan opens the other ports' {
        $lan = ConvertTo-OctoKindLanConfig -Text (Get-Content -Raw $script:KindConfig)
        $lan | Should -Match 'listenAddress: "0\.0\.0\.0"'
        $lan | Should -Not -Match 'listenAddress: "127\.0\.0\.1"'
        $lan | Should -Match '(?m)^\s*apiServerAddress: "127\.0\.0\.1"'
    }
}

Describe 'ConvertFrom-OctoExcludedPortRange' {
    It 'reads the ranges of a <language> netsh' -ForEach @(@{ language = 'German' }, @{ language = 'English' }) {
        $text = if ($language -eq 'German') { $script:NetshGerman } else { $script:NetshEnglish }
        $ranges = @(ConvertFrom-OctoExcludedPortRange -Text ($text -replace "`r?`n", "`r`n"))
        $ranges.Count | Should -Be 4
        $ranges[3].Start | Should -Be 64058
        $ranges[3].End | Should -Be 64157
        @($ranges | Where-Object Managed).Start | Should -Be 50000
    }

    It 'returns nothing for empty output' {
        @(ConvertFrom-OctoExcludedPortRange -Text '').Count | Should -Be 0
    }
}

Describe 'Get-OctoKindHostPortReport' {
    It 'names every missing port, the excluded range and the migration for an old random API port' {
        $report = Get-OctoKindHostPortReport -InspectJson (New-Inspect) -DockerPortText '' -NetshText $script:NetshGerman -FixedApiPort 26443
        $report.missing.hostPort | Should -Be @(5432, 5672, 27017, 64082)
        $report.excluded.hostPort | Should -Be 64082
        $report.apiBlocked | Should -BeTrue
        $report.reason | Should -Match 'none of the 4 host ports of kind-control-plane'
        $report.reason | Should -Match '27017 \(mongodb\).*64082 \(kind API server\)'
        $report.reason | Should -Match '64058-64157, which contains 64082'
        $report.nextStep | Should -Match 'fixed API port 26443.*README'
        $report.nextStep | Should -Match 'net stop winnat'
    }

    It 'names only the ports that are missing when Docker published the others' {
        $published = (New-DockerPort 26443) -replace '(?m)^30017.*\n', ''
        $report = Get-OctoKindHostPortReport -InspectJson (New-Inspect 26443) -DockerPortText $published -NetshText $script:NetshEnglish -FixedApiPort 26443
        $report.missing.hostPort | Should -Be 27017
        $report.apiBlocked | Should -BeFalse
        $report.reason | Should -Match 'only 3 of the 4'
        $report.reason | Should -Not -Match 'excludes'
        $report.nextStep | Should -Match 'Restart Docker'
        $report.nextStep | Should -Not -Match 'winnat|fixed API port'
    }

    It 'offers winnat, not the migration, when another port than an old API port is excluded' {
        $netsh = "      5400        5499      `n"
        $report = Get-OctoKindHostPortReport -InspectJson (New-Inspect) -DockerPortText '' -NetshText $netsh -FixedApiPort 26443
        $report.excluded.hostPort | Should -Be 5432
        $report.nextStep | Should -Match 'net stop winnat'
        $report.nextStep | Should -Not -Match 'fixed API port'
    }

    It 'does not blame a range an administrator reserved' {
        $report = Get-OctoKindHostPortReport -InspectJson (New-Inspect 50010) -DockerPortText '' -NetshText $script:NetshEnglish -FixedApiPort 26443
        $report.excluded | Should -BeNullOrEmpty
        $report.reason | Should -Not -Match 'excludes'
    }

    It 'only notes the migration while a cluster with a random API port works' {
        $report = Get-OctoKindHostPortReport -InspectJson (New-Inspect 60123) -DockerPortText (New-DockerPort 60123) -NetshText $script:NetshEnglish -FixedApiPort 26443
        $report.reason | Should -BeNullOrEmpty
        $report.nextStep | Should -BeNullOrEmpty
        $report.note | Should -Match '60123.*Nothing is broken now.*fixed API port 26443'
    }

    It 'warns about a published port in an excluded range' {
        $report = Get-OctoKindHostPortReport -InspectJson (New-Inspect) -DockerPortText (New-DockerPort) -NetshText $script:NetshEnglish -FixedApiPort 26443
        $report.reason | Should -BeNullOrEmpty
        $report.excluded.hostPort | Should -Be 64082
        $report.note | Should -Match 'published now, but Docker may fail.*Move-OctoKubernetesApiPort'
        # Every other port has no fixed port to move to: the note names how to free the range.
        (Get-OctoKindHostPortReport -InspectJson (New-Inspect) -DockerPortText (New-DockerPort) -NetshText $script:NetshEnglish -FixedApiPort 64082).note | Should -Match 'net stop winnat'
        (Get-OctoKindHostPortReport -InspectJson (New-Inspect) -DockerPortText (New-DockerPort) -NetshText "$script:NetshEnglish`n     27000       27099" -FixedApiPort 26443).note | Should -Match '27017.*net stop winnat.*Move-OctoKubernetesApiPort'
    }

    It 'has nothing to say about a cluster on the fixed port' {
        $report = Get-OctoKindHostPortReport -InspectJson (New-Inspect 26443) -DockerPortText (New-DockerPort 26443) -NetshText $script:NetshEnglish -FixedApiPort 26443
        $report.missing | Should -BeNullOrEmpty
        $report.reason | Should -BeNullOrEmpty
        $report.note | Should -BeNullOrEmpty
    }

    It 'says a stopped node is not running and how to start it' {
        $report = Get-OctoKindHostPortReport -InspectJson (New-Inspect 26443 'exited') -DockerPortText '' -NetshText '' -FixedApiPort 26443
        $report.reason | Should -Match 'not running \(state: exited\)'
        $report.nextStep | Should -Match 'docker start kind-control-plane'
        $report.apiBlocked | Should -BeTrue
    }

    It 'returns nothing when docker inspect gave no document' -ForEach @(@{ text = '' }, @{ text = '28.0.1' }, @{ text = '{"state":"running","bindings":null}' }) {
        Get-OctoKindHostPortReport -InspectJson $text -DockerPortText '' -NetshText '' -FixedApiPort 26443 | Should -BeNullOrEmpty
    }
}

Describe 'Get-OctoKindHostPortStatus' {
    BeforeEach {
        $script:InspectText = New-Inspect
        $script:NetshText = $script:NetshGerman
        Mock Invoke-OctoStatusProbe -ModuleName Get-OctoKubernetesStatus -ParameterFilter { $FilePath -eq 'docker' -and $Arguments[0] -eq 'inspect' } { [pscustomobject]@{ ExitCode = 0; Output = $script:InspectText; TimedOut = $false } }
        Mock Invoke-OctoStatusProbe -ModuleName Get-OctoKubernetesStatus -ParameterFilter { $FilePath -eq 'docker' -and $Arguments[0] -eq 'port' } { [pscustomobject]@{ ExitCode = 0; Output = ''; TimedOut = $false } }
        Mock Invoke-OctoStatusProbe -ModuleName Get-OctoKubernetesStatus -ParameterFilter { $FilePath -eq 'netsh' } { [pscustomobject]@{ ExitCode = 0; Output = $script:NetshText; TimedOut = $false } }
    }

    It 'asks netsh on Windows, read-only' {
        (Get-OctoKindHostPortStatus -Windows $true).excluded.hostPort | Should -Be 64082
        Should -Invoke Invoke-OctoStatusProbe -ModuleName Get-OctoKubernetesStatus -ParameterFilter { $FilePath -eq 'netsh' -and $Arguments -contains 'show' } -Times 1 -Exactly
    }

    It 'names the missing ports without netsh on macOS and Linux' {
        $status = Get-OctoKindHostPortStatus -Windows $false
        $status.missing.Count | Should -Be 4
        $status.reason | Should -Not -Match 'Windows'
        $status.nextStep | Should -Not -Match 'winnat'
        Should -Invoke Invoke-OctoStatusProbe -ModuleName Get-OctoKubernetesStatus -ParameterFilter { $FilePath -eq 'netsh' } -Times 0 -Exactly
    }

    It 'does not call ports missing when docker port gives no answer' {
        Mock Invoke-OctoStatusProbe -ModuleName Get-OctoKubernetesStatus -ParameterFilter { $FilePath -eq 'docker' -and $Arguments[0] -eq 'port' } { [pscustomobject]@{ ExitCode = -1; Output = ''; TimedOut = $true } }
        Get-OctoKindHostPortStatus -Windows $true | Should -BeNullOrEmpty
    }
}

Describe 'Get-OctoKubernetesStatus -Json with host ports that are not published' {
    BeforeEach {
        $script:ApiPublished = $false
        $script:ApiAnswers = $true
        Mock Invoke-OctoStatusProbe -ModuleName Get-OctoKubernetesStatus {
            $output = switch ("$FilePath $($Arguments[0])") {
                'docker info' { "28.0.1`n" }
                'kind get' { "kind`n" }
                'docker inspect' { New-Inspect }
                'docker port' { if ($script:ApiPublished) { "6443/tcp -> 127.0.0.1:64082`n" } else { '' } }
                'netsh int' { $script:NetshGerman }
                default { '' }
            }
            $exit = if (($Arguments -contains '/readyz') -and -not $script:ApiAnswers) { 1 } else { 0 }
            [pscustomobject]@{ ExitCode = $exit; Output = $output; TimedOut = $false }
        }
        Mock Test-OctoKubernetesS3Store -ModuleName Get-OctoKubernetesStatus { '{"data":null}' }
        Mock Test-HostPortOpen -ModuleName Get-OctoKubernetesStatus { $false }
    }

    It 'answers with step hostPorts, not apiServer, when the API port is missing and the API server does not answer' {
        $script:ApiAnswers = $false
        $result = (Get-OctoKubernetesStatus -SkipS3Probe -Json | ConvertFrom-Json).data
        $result.step | Should -Be 'hostPorts'
        $result.apiServerReachable | Should -BeFalse
        $result.reason | Should -Match '27017 \(mongodb\)'
        $result.hostPorts.missing.Count | Should -Be 4
        Should -Invoke Invoke-OctoStatusProbe -ModuleName Get-OctoKubernetesStatus -ParameterFilter { $FilePath -eq 'kubectl' } -Times 1 -Exactly
    }

    It 'only notes unpublished ports that all answer through something else' {
        Mock Test-HostPortOpen -ModuleName Get-OctoKubernetesStatus { $true }
        $result = (Get-OctoKubernetesStatus -SkipS3Probe -Json | ConvertFrom-Json).data
        $result.apiServerReachable | Should -BeTrue
        $result.PSObject.Properties.Name | Should -Not -Contain 'reason'
        $result.hostPorts.missing.Count | Should -Be 4
        $result.hostPorts.note | Should -Match 'something else .* forwards them'
        # Only Windows has excluded port ranges, so only there the move to the fixed port is the fix.
        if ($IsWindows) { $result.hostPorts.note | Should -Match 'fixed API port' }
        else { $result.hostPorts.note | Should -Match 'Restart Docker Desktop' }
    }

    It 'keeps the reason when the API server answers but an infrastructure port does not' {
        Mock Test-HostPortOpen -ModuleName Get-OctoKubernetesStatus { $port -ne 5672 }
        $result = (Get-OctoKubernetesStatus -SkipS3Probe -Json | ConvertFrom-Json).data
        $result.apiServerReachable | Should -BeTrue
        $result.step | Should -Be 'hostPorts'
        $result.PSObject.Properties.Name | Should -Contain 'pods'
    }

    It 'still reads the pods, with the reason, when only other ports are missing' {
        $script:ApiPublished = $true
        $result = (Get-OctoKubernetesStatus -SkipS3Probe -Json | ConvertFrom-Json).data
        $result.apiServerReachable | Should -BeTrue
        $result.step | Should -Be 'hostPorts'
        $result.reason | Should -Match 'only 1 of the 4'
        $result.PSObject.Properties.Name | Should -Contain 'pods'
    }
}
