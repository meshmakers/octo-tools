function Test-HostPortOpen([string]$hostName, [int]$port) {
    $client = New-Object System.Net.Sockets.TcpClient
    try {
        $iar = $client.BeginConnect($hostName, $port, $null, $null)
        # Docker Desktop (Windows/macOS) warms its published-port proxy lazily, so the
        # first connect to a kind-mapped host port can take >1s — an 800ms wait gives a
        # false "closed". Use a generous timeout and confirm the socket actually
        # connected: a refused port also signals the wait handle, so WaitOne alone is
        # not enough (EndConnect throws on failure, leaving Connected = $false).
        $connected = $false
        if ($iar.AsyncWaitHandle.WaitOne(2500)) {
            try { $client.EndConnect($iar); $connected = $client.Connected } catch { $connected = $false }
        }
        return $connected
    }
    catch { return $false }
    finally { $client.Dispose() }
}

function Invoke-OctoStatusProbe {
    <#
    .SYNOPSIS
        Runs one native command (docker, kind, kubectl) and gives up after a timeout, so a status read never hangs on a Docker
        engine or an API server that does not answer. Returns ExitCode, Output and TimedOut.
    #>
    param(
        [Parameter(Mandatory)] [string]$FilePath,
        [string[]]$Arguments = @(),
        [int]$TimeoutSeconds = 5
    )
    $psi = [System.Diagnostics.ProcessStartInfo]::new($FilePath)
    foreach ($a in $Arguments) { $psi.ArgumentList.Add($a) }
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    try {
        $process = [System.Diagnostics.Process]::Start($psi)
    }
    catch {
        return [pscustomobject]@{ ExitCode = -1; Output = ''; TimedOut = $false }
    }
    try {
        $stdout = $process.StandardOutput.ReadToEndAsync()
        $null = $process.StandardError.ReadToEndAsync()
        if (-not $process.WaitForExit($TimeoutSeconds * 1000)) {
            try { $process.Kill($true) } catch { $null = $_ }
            return [pscustomobject]@{ ExitCode = -1; Output = ''; TimedOut = $true }
        }
        $process.WaitForExit()
        return [pscustomobject]@{ ExitCode = $process.ExitCode; Output = $stdout.GetAwaiter().GetResult(); TimedOut = $false }
    }
    finally { $process.Dispose() }
}

function Get-OctoKubernetesStatusProblem {
    <#
    .SYNOPSIS
        Why the status cannot be read (pure): step, reason and next step; null when the probe answered.
    #>
    param($DockerProbe, $KindProbe, $ApiProbe, [string]$ClusterName = 'kind', [int]$TimeoutSeconds = 5)
    if ($null -ne $DockerProbe -and ($DockerProbe.ExitCode -ne 0 -or -not "$($DockerProbe.Output)".Trim())) {
        $why = if ($DockerProbe.TimedOut) { "did not answer within $TimeoutSeconds s" } else { 'is not running or not reachable' }
        return [ordered]@{
            step     = 'docker'
            reason   = "Docker engine not reachable: docker info $why."
            nextStep = 'Start Docker Desktop (or the Docker engine), wait until it runs, then read the status again.'
        }
    }
    if ($null -ne $KindProbe -and $KindProbe.ExitCode -ne 0) {
        # A kind that does not answer or is missing must not read as "no cluster": that would send the caller to an install.
        $why = if ($KindProbe.TimedOut) { "did not answer within $TimeoutSeconds s" } else { "failed with exit code $($KindProbe.ExitCode) (is kind installed and on PATH?)" }
        return [ordered]@{
            step     = 'kind'
            reason   = "kind get clusters $why (Docker runs)."
            nextStep = 'Check that kind is installed and on PATH (kind version); restart Docker Desktop when kind hangs, then read the status again.'
        }
    }
    if ($null -ne $ApiProbe -and $ApiProbe.ExitCode -ne 0) {
        $why = if ($ApiProbe.TimedOut) { "did not answer within $TimeoutSeconds s" } else { 'did not answer /readyz' }
        return [ordered]@{
            step     = 'apiServer'
            reason   = "The API server of the kind cluster '$ClusterName' $why (Docker runs)."
            nextStep = "Check the kind node container (docker ps --filter name=$ClusterName-control-plane); restart Docker Desktop when it hangs, then read the status again."
        }
    }
    return $null
}

function Get-OctoKindHostPortStatus {
    <#
    .SYNOPSIS
        Reads the host ports of a kind cluster's node container (docker inspect, docker port; netsh on Windows) and reports what
        is missing or excluded and what to do. Read-only. $null when the container cannot be read.
    #>
    param(
        [string]$ClusterName = 'kind',
        [ValidateRange(1, 120)] [int]$TimeoutSeconds = 5,
        [bool]$Windows = $IsWindows
    )
    $node = "$ClusterName-control-plane"
    $inspect = Invoke-OctoStatusProbe -FilePath 'docker' -TimeoutSeconds $TimeoutSeconds -Arguments @(
        'inspect', '--type', 'container', '--format', '{"state":{{json .State.Status}},"bindings":{{json .HostConfig.PortBindings}}}', $node)
    if ($inspect.ExitCode -ne 0) { return $null }
    $published = Invoke-OctoStatusProbe -FilePath 'docker' -Arguments @('port', $node) -TimeoutSeconds $TimeoutSeconds
    # No answer is not "no port published": without the published ports there is nothing to compare.
    if ($published.ExitCode -ne 0) { return $null }
    $netsh = ''
    if ($Windows) {
        $netsh = (Invoke-OctoStatusProbe -FilePath 'netsh' -Arguments @('int', 'ipv4', 'show', 'excludedportrange', 'protocol=tcp') -TimeoutSeconds $TimeoutSeconds).Output
    }
    return Get-OctoKindHostPortReport -InspectJson $inspect.Output -DockerPortText $published.Output -NetshText $netsh `
        -FixedApiPort (Get-OctoKindFixedApiPort) -ClusterName $ClusterName
}

function Test-OctoKindHostPortsForwarded {
    <#
    .SYNOPSIS
        Whether every infrastructure port Docker did not publish answers all the same, because something else forwards it (a port
        bridge container). The infrastructure is usable then: the finding moves from reason to note.
    #>
    param([Parameter(Mandatory)] $HostPorts)
    if ($HostPorts.nodeState -ne 'running') { return $false }
    # The API port is not probed here: the kubeconfig may point to another port, and /readyz is asked separately.
    foreach ($port in @($HostPorts.missing | Where-Object { $_.hostPort -ne $HostPorts.apiPort })) {
        if (-not (Test-HostPortOpen 'localhost' $port.hostPort)) { return $false }
    }
    $HostPorts.note = "$($HostPorts.reason) The ports answer because something else (another container or process) forwards them. $($HostPorts.nextStep)"
    $HostPorts.reason = $null
    $HostPorts.nextStep = $null
    return $true
}

function Get-OctoKubernetesStatus {
    param(
        [Parameter()] [string]$ClusterName = "kind",
        # The S3 store check writes one small probe object (a COPY TO of a system table) and deletes it
        # again; -SkipS3Probe keeps the whole status read-only.
        [switch]$SkipS3Probe,
        [switch]$Json,
        # Seconds each docker/kind/kubectl call of the -Json read may take: an engine or API server that does not answer
        # makes the read fail fast with step, reason and nextStep instead of hanging.
        [ValidateRange(1, 120)] [int]$RequestTimeoutSeconds = 5
    )
    $ctx = "kind-$ClusterName"
    $kubeTimeout = "--request-timeout=$($RequestTimeoutSeconds)s"

    if ($Json) {
        $docker = Invoke-OctoStatusProbe -FilePath 'docker' -Arguments @('info', '--format', '{{.ServerVersion}}') -TimeoutSeconds $RequestTimeoutSeconds
        $problem = Get-OctoKubernetesStatusProblem -DockerProbe $docker -ClusterName $ClusterName -TimeoutSeconds $RequestTimeoutSeconds
        if ($problem) {
            Write-OctoJson -Command 'Get-OctoKubernetesStatus' -Data ([ordered]@{ dockerReachable = $false } + $problem)
            return
        }
        $clusters = Invoke-OctoStatusProbe -FilePath 'kind' -Arguments @('get', 'clusters') -TimeoutSeconds $RequestTimeoutSeconds
        $problem = Get-OctoKubernetesStatusProblem -KindProbe $clusters -ClusterName $ClusterName -TimeoutSeconds $RequestTimeoutSeconds
        if ($problem) {
            Write-OctoJson -Command 'Get-OctoKubernetesStatus' -Data ([ordered]@{ dockerReachable = $true } + $problem)
            return
        }
        if (-not ((("$($clusters.Output)" -split "`n") | ForEach-Object { $_.Trim() }) -contains $ClusterName)) {
            Write-OctoJson -Command 'Get-OctoKubernetesStatus' -Data ([ordered]@{ dockerReachable = $true; clusterExists = $false })
            return
        }
        # A host port Docker did not publish is the cause of an API server that does not answer, so it is the reason then
        # (AB#10608). The API server is asked all the same: another container may forward the ports.
        $hostPorts = Get-OctoKindHostPortStatus -ClusterName $ClusterName -TimeoutSeconds $RequestTimeoutSeconds
        $hostPortProblem = [ordered]@{}
        if ($hostPorts -and $hostPorts.reason) {
            $hostPortProblem = [ordered]@{ step = 'hostPorts'; reason = $hostPorts.reason; nextStep = $hostPorts.nextStep }
        }
        $api = Invoke-OctoStatusProbe -FilePath 'kubectl' -Arguments @('--context', $ctx, $kubeTimeout, 'get', '--raw', '/readyz') -TimeoutSeconds ($RequestTimeoutSeconds + 1)
        $problem = Get-OctoKubernetesStatusProblem -ApiProbe $api -ClusterName $ClusterName -TimeoutSeconds $RequestTimeoutSeconds
        if ($problem) {
            if ($hostPorts -and $hostPorts.reason -and $hostPorts.apiBlocked) { $problem = $hostPortProblem }
            Write-OctoJson -Command 'Get-OctoKubernetesStatus' -Data ([ordered]@{ dockerReachable = $true; clusterExists = $true; apiServerReachable = $false; hostPorts = $hostPorts } + $problem)
            return
        }
        if ($hostPortProblem.Count -gt 0 -and (Test-OctoKindHostPortsForwarded -HostPorts $hostPorts)) { $hostPortProblem = [ordered]@{} }
    }
    elseif (-not ((& kind get clusters 2>$null) -split "`n" | Where-Object { $_ -eq $ClusterName })) {
        Write-Host "kind cluster '$ClusterName' does not exist." -ForegroundColor Yellow
        return
    }

    if ($Json) {
        $podsByNs = [ordered]@{}
        foreach ($ns in @("octo-infra", "octo-operator-system", "octo")) {
            $pods = Invoke-OctoStatusProbe -FilePath 'kubectl' -Arguments @('--context', $ctx, $kubeTimeout, '-n', $ns, 'get', 'pods', '-o', 'json') -TimeoutSeconds ($RequestTimeoutSeconds + 2)
            if ($pods.ExitCode -eq 0 -and $pods.Output) {
                $parsed = $pods.Output | ConvertFrom-Json
                $podsByNs[$ns] = @($parsed.items)
            }
            else {
                $podsByNs[$ns] = @()
            }
        }

        $helmReleases = @()
        $helm = Invoke-OctoStatusProbe -FilePath 'helm' -Arguments @('--kube-context', $ctx, 'list', '-A', '-o', 'json') -TimeoutSeconds ($RequestTimeoutSeconds * 2)
        if ($helm.ExitCode -eq 0 -and $helm.Output) {
            $helmReleases = @($helm.Output | ConvertFrom-Json)
        }

        $ports = @()
        foreach ($p in @(@{n="mongodb";port=27017}, @{n="rabbitmq-amqp";port=5672}, @{n="rabbitmq-mgmt";port=15672}, @{n="cratedb-psql";port=5432}, @{n="cratedb-http";port=4301}, @{n="s3-store";port=8333})) {
            $ports += @{ name = $p.n; port = $p.port; open = [bool](Test-HostPortOpen "localhost" $p.port) }
        }

        $s3 = $null
        $seaweed = Invoke-OctoStatusProbe -FilePath 'kubectl' -Arguments @('--context', $ctx, $kubeTimeout, '-n', 'octo-infra', 'get', 'statefulset', 'seaweedfs') -TimeoutSeconds ($RequestTimeoutSeconds + 2)
        if ($seaweed.ExitCode -eq 0) {
            $s3 = (Test-OctoKubernetesS3Store -ClusterName $ClusterName -SkipCopyProbe:$SkipS3Probe -Json | ConvertFrom-Json).data
        }

        $data = [ordered]@{
            dockerReachable    = $true
            apiServerReachable = $true
            clusterExists = $true
            pods          = $podsByNs
            helmReleases  = $helmReleases
            ports         = $ports
            hostPorts     = $hostPorts
            s3Store       = $s3
        } + $hostPortProblem
        Write-OctoJson -Command 'Get-OctoKubernetesStatus' -Data $data
        return
    }

    $hostPorts = Get-OctoKindHostPortStatus -ClusterName $ClusterName -TimeoutSeconds $RequestTimeoutSeconds
    if ($hostPorts -and $hostPorts.reason -and -not (Test-OctoKindHostPortsForwarded -HostPorts $hostPorts)) {
        Write-Host "== Host ports of $($hostPorts.node) ==" -ForegroundColor Cyan
        Write-Host "  $($hostPorts.reason)" -ForegroundColor Red
        Write-Host "  $($hostPorts.nextStep)" -ForegroundColor Yellow
        # An API server that does not answer would let every kubectl and helm call below time out.
        if ($hostPorts.apiBlocked) {
            $api = Invoke-OctoStatusProbe -FilePath 'kubectl' -Arguments @('--context', $ctx, $kubeTimeout, 'get', '--raw', '/readyz') -TimeoutSeconds ($RequestTimeoutSeconds + 1)
            if ($api.ExitCode -ne 0) { return }
        }
    }
    elseif ($hostPorts -and $hostPorts.note) {
        Write-Host "Note: $($hostPorts.note)" -ForegroundColor Yellow
    }

    Write-Host "== Pods ==" -ForegroundColor Cyan
    foreach ($ns in @("octo-infra", "octo-operator-system", "octo")) {
        Write-Host "-- $ns --" -ForegroundColor DarkCyan
        & kubectl --context $ctx -n $ns get pods
    }

    Write-Host "== Helm releases ==" -ForegroundColor Cyan
    & helm --kube-context $ctx list -A

    Write-Host "== Host port reachability ==" -ForegroundColor Cyan
    foreach ($p in @(@{n="mongodb";port=27017}, @{n="rabbitmq-amqp";port=5672}, @{n="rabbitmq-mgmt";port=15672}, @{n="cratedb-psql";port=5432}, @{n="cratedb-http";port=4301}, @{n="s3-store";port=8333})) {
        $state = if (Test-HostPortOpen "localhost" $p.port) { "OPEN" } else { "closed" }
        Write-Host ("  {0,-16} localhost:{1,-6} {2}" -f $p.n, $p.port, $state)
    }

    & kubectl --context $ctx -n octo-infra get statefulset seaweedfs 2>$null | Out-Null
    if ($LASTEXITCODE -eq 0) {
        Test-OctoKubernetesS3Store -ClusterName $ClusterName -SkipCopyProbe:$SkipS3Probe | Out-Null
    }
    else {
        Write-Host "== S3 store ==" -ForegroundColor Cyan
        Write-Host "  not installed (Install-OctoKubernetesS3Store); the archive dump uses the row path" -ForegroundColor DarkGray
    }
}

Export-ModuleMember -Function @('Get-OctoKubernetesStatus', 'Invoke-OctoStatusProbe', 'Get-OctoKubernetesStatusProblem', 'Get-OctoKindHostPortStatus')
