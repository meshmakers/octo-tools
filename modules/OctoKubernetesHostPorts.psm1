# Host ports of the local kind cluster: which ports the node container should publish, which ones Docker really
# published, and on Windows which of them lie in an excluded TCP port range (WinNAT/Hyper-V reserve blocks in the dynamic
# range at boot). Docker publishes NO port of a container when it cannot bind one of them, so a single blocked port - the
# kind API port, which kind used to pick at random - takes MongoDB, RabbitMQ, CrateDB and the ingress down with it.
# Pure functions; Get-OctoKindHostPortStatus (Get-OctoKubernetesStatus.psm1) reads docker and netsh for them.

# Container port (node port) -> what listens behind it; kubernetes/kind-cluster.yaml.
$Script:OctoKindPortNames = @{
    '6443'  = 'kind API server'
    '30017' = 'mongodb'
    '30672' = 'rabbitmq-amqp'
    '31672' = 'rabbitmq-mgmt'
    '30543' = 'cratedb-psql'
    '30420' = 'cratedb-http'
    '30333' = 's3-store'
    '30080' = 'ingress-http'
    '30443' = 'ingress-https'
}

function Get-OctoKindFixedApiPort {
    <#
    .SYNOPSIS
        The fixed host port of the kind API server (networking.apiServerPort of kubernetes/kind-cluster.yaml); $null when the file has none.
    #>
    param([string]$ConfigPath = (Join-Path $PSScriptRoot '../kubernetes/kind-cluster.yaml'))
    if (-not (Test-Path $ConfigPath)) { return $null }
    $match = Select-String -Path $ConfigPath -Pattern '^\s*apiServerPort:\s*(\d+)' | Select-Object -First 1
    if ($match) { return [int]$match.Matches[0].Groups[1].Value }
    return $null
}

function ConvertTo-OctoKindLanConfig {
    <#
    .SYNOPSIS
        kind-cluster.yaml for Install-OctoKubernetes -ExposeLan (pure): the infra and ingress ports on 0.0.0.0. The API server
        (apiServerAddress) stays on loopback.
    #>
    param([Parameter(Mandatory)] [string]$Text)
    return $Text -replace 'listenAddress:\s*"127\.0\.0\.1"', 'listenAddress: "0.0.0.0"'
}

function ConvertFrom-OctoExcludedPortRange {
    <#
    .SYNOPSIS
        The ranges in the output of 'netsh int ipv4 show excludedportrange protocol=tcp' (pure). Reads only the number
        columns, because netsh translates its texts. Managed = marked with '*': reserved by an administrator, which keeps
        the port free for a program that asks for it, so it does not block Docker.
    #>
    param([AllowEmptyString()] [AllowNull()] [string]$Text)
    foreach ($line in ("$Text" -split "`r?`n")) {
        if ($line -match '^\s*(\d{1,5})\s+(\d{1,5})\s*(\*)?\s*$') {
            [pscustomobject]@{ Start = [int]$Matches[1]; End = [int]$Matches[2]; Managed = [bool]$Matches[3] }
        }
    }
}

function ConvertFrom-OctoDockerPort {
    <#
    .SYNOPSIS
        The published ports in the output of 'docker port <container>' (pure): one 'containerPort/protocol=hostPort' key per line.
    #>
    param([AllowEmptyString()] [AllowNull()] [string]$Text)
    foreach ($line in ("$Text" -split "`r?`n")) {
        if ($line -match '^\s*(\d+)/(\w+)\s+->\s+\S*:(\d+)\s*$') { "$($Matches[1])/$($Matches[2])=$($Matches[3])" }
    }
}

function Get-OctoKindHostPortReport {
    <#
    .SYNOPSIS
        Compares configured and published host ports (pure). InspectJson: {"state":..,"bindings":HostConfig.PortBindings};
        $null when it cannot be read.
    #>
    param(
        [AllowEmptyString()] [AllowNull()] [string]$InspectJson,
        [AllowEmptyString()] [AllowNull()] [string]$DockerPortText,
        [AllowEmptyString()] [AllowNull()] [string]$NetshText,
        [AllowNull()] $FixedApiPort,
        [string]$ClusterName = 'kind'
    )
    try { $inspect = "$InspectJson" | ConvertFrom-Json -ErrorAction Stop } catch { return $null }
    if ($null -eq $inspect -or $inspect -isnot [pscustomobject] -or -not $inspect.PSObject.Properties['bindings'] -or $null -eq $inspect.bindings) { return $null }

    $node = "$ClusterName-control-plane"
    $published = @(ConvertFrom-OctoDockerPort -Text $DockerPortText)
    $ranges = @(ConvertFrom-OctoExcludedPortRange -Text $NetshText)
    $ports = @(foreach ($binding in $inspect.bindings.PSObject.Properties) {
            $containerPort = ($binding.Name -split '/')[0]
            foreach ($target in @($binding.Value)) {
                $hostPort = 0
                if (-not [int]::TryParse("$($target.HostPort)", [ref]$hostPort) -or $hostPort -eq 0) { continue }
                $range = $ranges | Where-Object { -not $_.Managed -and $hostPort -ge $_.Start -and $hostPort -le $_.End } | Select-Object -First 1
                [pscustomobject][ordered]@{
                    name          = $Script:OctoKindPortNames[$containerPort] ?? "node port $containerPort"
                    hostPort      = $hostPort
                    published     = $published -contains "$($binding.Name)=$hostPort"
                    excludedRange = if ($range) { "$($range.Start)-$($range.End)" } else { $null }
                    api           = $containerPort -eq '6443'
                }
            }
        }) | Sort-Object hostPort
    $ports = @($ports)
    if ($ports.Count -eq 0) { return $null }

    $describe = { param($list) (@($list) | ForEach-Object { "$($_.hostPort) ($($_.name))" }) -join ', ' }
    $running = $inspect.state -eq 'running'
    $missing = @($ports | Where-Object { -not $_.published })
    $excluded = @($ports | Where-Object { $_.excludedRange })
    $api = $ports | Where-Object api | Select-Object -First 1
    $oldApiPort = $null -ne $FixedApiPort -and $null -ne $api -and $api.hostPort -ne $FixedApiPort

    $excludedText = if ($excluded.Count -gt 0) {
        "Windows excludes " + (($excluded | ForEach-Object { "$($_.excludedRange), which contains $($_.hostPort) ($($_.name))" }) -join '; ') + '.'
    }
    $migration = "move the cluster to the fixed API port $FixedApiPort with Move-OctoKubernetesApiPort, which keeps the local data (kubernetes/README.md, 'Moving an existing cluster to the fixed API port')"
    $winnat = "in an elevated shell 'net stop winnat' and 'net start winnat', then restart Docker Desktop (WSL can lose its network until Windows is restarted, and the range can come back after a reboot)"

    $reason = $null
    $nextStep = $null
    if (-not $running) {
        $reason = (@("The kind node container $node is not running (state: $($inspect.state)).", $excludedText) | Where-Object { $_ }) -join ' '
        $nextStep = "Start it (docker start $node), then read the status again."
    }
    elseif ($missing.Count -gt 0) {
        $count = if ($missing.Count -eq $ports.Count) { "none of the $($ports.Count)" } else { "only $($ports.Count - $missing.Count) of the $($ports.Count)" }
        $reason = (@("Docker published $count host ports of $node; missing: $(& $describe $missing).", $excludedText) | Where-Object { $_ }) -join ' '
        $nextStep = "Restart Docker Desktop (or the Docker engine). When the ports stay missing, another process holds one of them: stop it and restart $node."
    }
    if ($reason -and $excluded.Count -gt 0) {
        # A single port Windows does not give away is enough: Docker then publishes none of the container's ports.
        $nextStep = if ($oldApiPort -and $excluded.api -contains $true) { "Lasting fix: $migration. Until then: $winnat." } else { "Free the range: $winnat." }
    }

    $note = $null
    if (-not $reason) {
        if ($excluded.Count -gt 0) { $note = "$excludedText The ports are published now, but Docker may fail to bind them after its next restart.$(if (-not $oldApiPort -or $excluded.api -notcontains $true) { " To free the range: $winnat." })" }
        if ($oldApiPort) {
            $note = (@($note, "The API server uses the random host port $($api.hostPort) of an older kind-cluster.yaml, which the operating system can block after a reboot. Nothing is broken now; to avoid it, $migration.") | Where-Object { $_ }) -join ' '
        }
    }

    return [pscustomobject][ordered]@{
        node         = $node
        nodeState    = $inspect.state
        apiPort      = if ($api) { $api.hostPort } else { $null }
        fixedApiPort = $FixedApiPort
        apiBlocked   = -not $running -or ($null -ne $api -and -not $api.published)
        missing      = @($missing | Select-Object name, hostPort, excludedRange)
        excluded     = @($excluded | Select-Object name, hostPort, excludedRange)
        reason       = $reason
        nextStep     = $nextStep
        note         = $note
    }
}

Export-ModuleMember -Function @('Get-OctoKindFixedApiPort', 'ConvertTo-OctoKindLanConfig', 'ConvertFrom-OctoExcludedPortRange', 'ConvertFrom-OctoDockerPort', 'Get-OctoKindHostPortReport')
