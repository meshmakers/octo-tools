# Moves an existing kind cluster to the fixed API port of kubernetes/kind-cluster.yaml and keeps its data. kind cannot change
# the host ports of a node, so the node container is replaced: a new one from the committed old one, on a checked COPY of its
# /var volume (etcd, images, all persistent volumes). The original volume is never written to again and stays as the backup,
# referenced by a container that never runs (the "keeper", so that no volume prune deletes it) whose label holds everything
# the way back needs. Every docker, kubectl and lsof call goes through Invoke-OctoMoveNative, the seam of the tests.

$Script:OctoMoveInfraNamespace = 'octo-infra'
$Script:OctoMoveStateLabel = 'octo-tools.port-move'
$Script:OctoMoveClusterLabel = 'octo-tools.port-move.cluster'
# On the nodes of a move: the image kind created the first one from. The committed image carries the kind cluster label.
$Script:OctoMoveBaseLabel = 'octo-tools.port-move.base-image'
# Node ports the services on the host connect to; the ingress (80/443) is not one of them.
$Script:OctoMoveClientPorts = @('30017/tcp', '30672/tcp', '30543/tcp', '30420/tcp', '30333/tcp')

function Invoke-OctoMoveNative {
    # One native command with its output; never throws for an exit code and never waits for input.
    param([Parameter(Mandatory)] [string]$FilePath, [string[]]$Arguments = @(), [int]$TimeoutSeconds = 60)
    $psi = [System.Diagnostics.ProcessStartInfo]::new($FilePath)
    foreach ($a in $Arguments) { $psi.ArgumentList.Add($a) }
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.RedirectStandardInput = $true
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    try { $process = [System.Diagnostics.Process]::Start($psi) }
    catch { return [pscustomobject]@{ ExitCode = -1; Output = ''; Error = $_.Exception.Message; TimedOut = $false } }
    try {
        $process.StandardInput.Close()
        $stdout = $process.StandardOutput.ReadToEndAsync()
        $stderr = $process.StandardError.ReadToEndAsync()
        if (-not $process.WaitForExit($TimeoutSeconds * 1000)) {
            try { $process.Kill($true) } catch { $null = $_ }
            return [pscustomobject]@{ ExitCode = -1; Output = ''; Error = "no answer within $TimeoutSeconds s"; TimedOut = $true }
        }
        $process.WaitForExit()
        return [pscustomobject]@{ ExitCode = $process.ExitCode; Output = $stdout.GetAwaiter().GetResult(); Error = $stderr.GetAwaiter().GetResult(); TimedOut = $false }
    }
    finally { $process.Dispose() }
}

function Invoke-OctoMoveDocker {
    # docker <arguments>; throws with docker's own message when it fails. $What names the step in the message.
    param([Parameter(Mandatory)] [string]$What, [Parameter(Mandatory)] [string[]]$Arguments, [int]$TimeoutSeconds = 60)
    $result = Invoke-OctoMoveNative -FilePath 'docker' -Arguments $Arguments -TimeoutSeconds $TimeoutSeconds
    if ($result.ExitCode -ne 0) { throw "$What failed: $("$($result.Error)".Trim())" }
    return "$($result.Output)".Trim()
}

function Invoke-OctoMoveNodeKubectl {
    # kubectl inside the node container: it works while no host port is published and never reads the user's kubeconfig.
    param([Parameter(Mandatory)] [string]$Node, [Parameter(Mandatory)] [string[]]$Arguments, [int]$TimeoutSeconds = 30)
    return Invoke-OctoMoveNative -FilePath 'docker' -TimeoutSeconds $TimeoutSeconds -Arguments (
        @('exec', $Node, 'kubectl', '--kubeconfig=/etc/kubernetes/admin.conf') + $Arguments)
}

function Get-OctoMoveContainer {
    # The parts of a container the move needs; $null when it does not exist. Never reads its environment.
    param([Parameter(Mandatory)] [string]$Name)
    $format = '{"id":{{json .Id}},"state":{{json .State.Status}},"imageId":{{json .Image}},"hostname":{{json .Config.Hostname}},"tty":{{json .Config.Tty}},"labels":{{json .Config.Labels}},"hostConfig":{{json .HostConfig}},"mounts":{{json .Mounts}}}'
    $result = Invoke-OctoMoveNative -FilePath 'docker' -Arguments @('inspect', '--type', 'container', '--format', $format, $Name)
    if ($result.ExitCode -ne 0) {
        if ("$($result.Error)" -match 'No such') { return $null }
        throw "Reading the container $Name failed: $("$($result.Error)".Trim())"
    }
    $container = $result.Output | ConvertFrom-Json
    $var = @($container.mounts | Where-Object { $_.Destination -eq '/var' -and $_.Type -eq 'volume' })
    $container | Add-Member -NotePropertyName name -NotePropertyValue $Name
    $container | Add-Member -NotePropertyName volume -NotePropertyValue $(if ($var.Count -eq 1) { $var[0].Name } else { $null })
    return $container
}

function Get-OctoMoveNames {
    param([Parameter(Mandatory)] [string]$ClusterName)
    $node = "$ClusterName-control-plane"
    return [pscustomobject]@{ Node = $node; Original = "$node-original"; Keeper = "$node-before-port-move"; Copy = "$node-port-move-copy" }
}

function Get-OctoMovePortBinding {
    <#
    .SYNOPSIS
        The host ports of a node as rows (pure): container port, host address, host port; the API server on ApiPort when given.
    #>
    param([Parameter(Mandatory)] $Container, [int]$ApiPort = 0)
    foreach ($binding in $Container.hostConfig.PortBindings.PSObject.Properties) {
        foreach ($target in @($binding.Value)) {
            $port = [int]"0$($target.HostPort)"
            if ($binding.Name -eq '6443/tcp' -and $ApiPort -gt 0) { $port = $ApiPort }
            [pscustomobject]@{ ContainerPort = $binding.Name; HostIp = "$($target.HostIp)"; HostPort = $port }
        }
    }
}

function Get-OctoMoveCreateArguments {
    <#
    .SYNOPSIS
        The 'docker create' arguments of a node like Container, from another image, /var volume and API port (pure).
    #>
    param(
        [Parameter(Mandatory)] $Container,
        [Parameter(Mandatory)] [string]$Name,
        [Parameter(Mandatory)] [string]$Image,
        [Parameter(Mandatory)] [string]$Volume,
        [Parameter(Mandatory)] [int]$ApiPort,
        [string]$BaseImage
    )
    $hostConfig = $Container.hostConfig
    $list = [System.Collections.Generic.List[string]]::new()
    foreach ($a in @('create', '--name', $Name, '--hostname', $Container.hostname, '--network', $hostConfig.NetworkMode)) { $list.Add($a) }
    if ($Container.tty) { $list.Add('--tty') }
    if ($hostConfig.Privileged) { $list.Add('--privileged') }
    if ($null -ne $hostConfig.Init) { $list.Add("--init=$("$($hostConfig.Init)".ToLowerInvariant())") }
    if ($hostConfig.CgroupnsMode) { $list.Add("--cgroupns=$($hostConfig.CgroupnsMode)") }
    if ($hostConfig.UsernsMode) { $list.Add("--userns=$($hostConfig.UsernsMode)") }
    if ($hostConfig.RestartPolicy.Name) {
        $retries = if ($hostConfig.RestartPolicy.MaximumRetryCount -gt 0) { ":$($hostConfig.RestartPolicy.MaximumRetryCount)" } else { '' }
        $list.Add("--restart=$($hostConfig.RestartPolicy.Name)$retries")
    }
    if ($hostConfig.Memory -gt 0) {
        $list.Add("--memory=$($hostConfig.Memory)")
        if ($hostConfig.MemorySwap -ne 0) { $list.Add("--memory-swap=$($hostConfig.MemorySwap)") }
    }
    if ($hostConfig.NanoCpus -gt 0) { $list.Add("--cpus=$(([decimal]$hostConfig.NanoCpus / 1000000000).ToString([cultureinfo]::InvariantCulture))") }
    foreach ($option in @($hostConfig.SecurityOpt | Where-Object { $_ })) { $list.Add('--security-opt'); $list.Add($option) }
    foreach ($device in @($hostConfig.Devices | Where-Object { $_ })) { $list.Add('--device'); $list.Add("$($device.PathOnHost):$($device.PathInContainer):$($device.CgroupPermissions)") }
    if ($hostConfig.Sysctls) { foreach ($p in $hostConfig.Sysctls.PSObject.Properties) { $list.Add('--sysctl'); $list.Add("$($p.Name)=$($p.Value)") } }
    if ($hostConfig.Tmpfs) { foreach ($p in $hostConfig.Tmpfs.PSObject.Properties) { $list.Add('--tmpfs'); $list.Add($(if ($p.Value) { "$($p.Name):$($p.Value)" } else { $p.Name })) } }
    foreach ($p in $Container.labels.PSObject.Properties | Where-Object Name -Like 'io.x-k8s.kind.*') { $list.Add('--label'); $list.Add("$($p.Name)=$($p.Value)") }
    if ($BaseImage) { $list.Add('--label'); $list.Add("$Script:OctoMoveBaseLabel=$BaseImage") }
    # Binds holds /var only when the node came from this cmdlet (a named volume); kind itself uses an anonymous one.
    foreach ($bind in @($hostConfig.Binds | Where-Object { $_ -and $_ -notmatch ':/var(:|$)' })) { $list.Add('--volume'); $list.Add($bind) }
    $list.Add('--volume'); $list.Add("${Volume}:/var")
    foreach ($port in Get-OctoMovePortBinding -Container $Container -ApiPort $ApiPort) {
        $address = if (-not $port.HostIp) { '' } elseif ($port.HostIp.Contains(':')) { "[$($port.HostIp)]:" } else { "$($port.HostIp):" }
        $list.Add('--publish'); $list.Add("$address$($port.HostPort):$($port.ContainerPort)")
    }
    $list.Add($Image)
    return $list.ToArray()
}

function Get-OctoMoveLostSetting {
    <#
    .SYNOPSIS
        Names of host settings the new node does not share with the old one (pure), apart from the ports and the volume.
    #>
    param([Parameter(Mandatory)] $Old, [Parameter(Mandatory)] $New)
    $text = {
        param($value)
        $json = ConvertTo-Json -InputObject $value -Depth 8 -Compress
        if ($json -in @('null', '[]', '{}', '""', '0', 'false')) { '' } else { $json }
    }
    foreach ($name in @($Old.hostConfig.PSObject.Properties.Name)) {
        if ($name -in @('PortBindings', 'Binds', 'Mounts', 'ContainerIDFile')) { continue }
        if ((& $text $Old.hostConfig.$name) -cne (& $text $New.hostConfig.$name)) { $name }
    }
}

function ConvertFrom-OctoMoveLsof {
    <#
    .SYNOPSIS
        'lsof -Fpcn' as rows Id, Name, Connection (pure): one row per connection, or one per process without connections.
    #>
    param([AllowEmptyString()] [AllowNull()] [string]$Text)
    $id = $null
    $name = ''
    $shown = $true
    foreach ($line in ("$Text" -split "`r?`n")) {
        if ($line -match '^p(\d+)$') {
            if (-not $shown) { [pscustomobject]@{ Id = $id; Name = $name; Connection = '' } }
            $id = [int]$Matches[1]
            $name = ''
            $shown = $false
        }
        elseif ($line -match '^c(.*)$') { $name = $Matches[1] }
        elseif ($line -match '^n(.*)$') {
            $shown = $true
            [pscustomobject]@{ Id = $id; Name = $name; Connection = $Matches[1] }
        }
    }
    if (-not $shown) { [pscustomobject]@{ Id = $id; Name = $name; Connection = '' } }
}

function Get-OctoMoveProcessName([int]$Id) { return "$((Get-Process -Id $Id -ErrorAction SilentlyContinue).ProcessName ?? 'process') (pid $Id)" }

function Get-OctoMoveListener {
    # The processes that listen on a TCP port of this machine: 'name (pid n)'.
    param([Parameter(Mandatory)] [int]$Port)
    if ($IsWindows) {
        $ids = @(Get-NetTCPConnection -LocalPort $Port -State Listen -ErrorAction SilentlyContinue | ForEach-Object OwningProcess | Select-Object -Unique)
        return @($ids | ForEach-Object { Get-OctoMoveProcessName $_ })
    }
    $result = Invoke-OctoMoveNative -FilePath 'lsof' -Arguments @('-nP', "-iTCP:$Port", '-sTCP:LISTEN', '-Fpc')
    return @(ConvertFrom-OctoMoveLsof -Text $result.Output | ForEach-Object { "$($_.Name) (pid $($_.Id))" } | Select-Object -Unique)
}

function Get-OctoMoveClient {
    # The processes of this machine that are connected to one of the ports over loopback: 'name (pid n) on <port>'.
    param([Parameter(Mandatory)] [int[]]$Ports)
    if ($IsWindows) {
        $connections = @(Get-NetTCPConnection -State Established -ErrorAction SilentlyContinue |
                Where-Object { $_.RemotePort -in $Ports -and ($_.RemoteAddress -in @('127.0.0.1', '::1') -or $_.RemoteAddress -eq $_.LocalAddress) })
        return @($connections | ForEach-Object { "$(Get-OctoMoveProcessName $_.OwningProcess) on $($_.RemotePort)" } | Select-Object -Unique)
    }
    $result = Invoke-OctoMoveNative -FilePath 'lsof' -Arguments @('-nP', "-iTCP:$($Ports -join ',')", '-sTCP:ESTABLISHED', '-Fpcn')
    return @(ConvertFrom-OctoMoveLsof -Text $result.Output | ForEach-Object {
            if ($_.Connection -match '->(?:127\.0\.0\.1|\[::1\]):(\d+)$' -and [int]$Matches[1] -in $Ports) { "$($_.Name) (pid $($_.Id)) on $($Matches[1])" }
        } | Select-Object -Unique)
}

function Test-OctoMovePortBindable {
    # Whether a listener can take the port. This also finds a port Windows reserves, which no process holds.
    param([Parameter(Mandatory)] [int]$Port)
    $listener = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Loopback, $Port)
    try { $listener.Start(); return $true }
    catch [System.Net.Sockets.SocketException] {
        # A user must not bind ports below 1024 on Linux; Docker can.
        return -not $IsWindows -and $_.Exception.SocketErrorCode -eq [System.Net.Sockets.SocketError]::AccessDenied
    }
    finally { $listener.Stop() }
}

function Get-OctoMovePortHolder {
    # Who holds a host port, a container or a process, by name; $null when it is free or held by OwnName, the cluster's node.
    param([Parameter(Mandatory)] [int]$Port, [string]$OwnName)
    $names = @((Invoke-OctoMoveDocker -What 'docker ps' -Arguments @('ps', '--filter', "publish=$Port", '--format', '{{.Names}}')) -split "`r?`n" | Where-Object { $_ })
    $foreign = @($names | Where-Object { $_ -ne $OwnName })
    if ($foreign.Count -gt 0) { return "container $($foreign -join ', ')" }
    if ($names.Count -gt 0) { return $null }
    $processes = @(Get-OctoMoveListener -Port $Port)
    if ($processes.Count -gt 0) { return "process $($processes -join ', ')" }
    if (-not (Test-OctoMovePortBindable -Port $Port)) { return 'no process that can be named (on Windows usually an excluded port range: netsh int ipv4 show excludedportrange protocol=tcp)' }
    return $null
}

function Get-OctoMoveDaemonStack {
    # The names of the stacks the octo-devstack daemon runs; empty when no daemon answers.
    try { $overview = Invoke-RestMethod -Uri 'http://127.0.0.1:5090/api/overview' -TimeoutSec 5 -ErrorAction Stop } catch { return @() }
    return @($overview.stack.slots | Where-Object { $_.running } | ForEach-Object { $_.name })
}

function Get-OctoMoveRunningStack {
    # What works with this cluster right now: devstack stacks, Start-Octo and every process connected to its infrastructure.
    param([Parameter(Mandatory)] $Container)
    $ports = @(Get-OctoMovePortBinding -Container $Container | Where-Object { $_.ContainerPort -in $Script:OctoMoveClientPorts })
    # Stacks connect to localhost:27017, so only the cluster behind that port can be theirs.
    if ($ports | Where-Object { $_.ContainerPort -eq '30017/tcp' -and $_.HostPort -eq 27017 }) {
        foreach ($name in Get-OctoMoveDaemonStack) { "octo-devstack stack '$name' runs; stop it (stack_stop)" }
        foreach ($name in Get-OctoMoveListener -Port 5003) { "the identity service listens on 5003: $name; stop the services (Stop-Octo)" }
    }
    if ($ports.Count -gt 0) {
        foreach ($name in Get-OctoMoveClient -Ports @($ports.HostPort)) { "$name is connected to the infrastructure of the cluster; stop it" }
    }
}

function Get-OctoMoveHostDrive {
    # Free bytes of the drive with the virtual disk of Docker Desktop, which grows with the copy; $null when unknown.
    if (-not $IsWindows) { return $null }
    $folder = Join-Path $env:LOCALAPPDATA 'Docker'
    try {
        $settings = Get-Content (Join-Path $env:APPDATA 'Docker/settings-store.json') -Raw -ErrorAction Stop | ConvertFrom-Json
        if ($settings.CustomWslDistroDir) { $folder = $settings.CustomWslDistroDir }
    }
    catch { $null = $_ }
    try {
        $drive = [System.IO.DriveInfo]::new([System.IO.Path]::GetPathRoot($folder))
        return [pscustomobject]@{ Name = $drive.Name; Free = $drive.AvailableFreeSpace }
    }
    catch { return $null }
}

function Get-OctoMoveSpace {
    # Bytes the move needs (volume + layer of the node) and bytes free in the Docker engine and on the drive behind it.
    param([Parameter(Mandatory)] $Container)
    # The databases may still run and delete files while du reads, so its exit code is not used; the numbers are checked.
    $script = 'df -B1 --output=avail /from | tail -n 1; du -sx -B1 /from 2>/dev/null | cut -f1'
    $lines = @((Invoke-OctoMoveDocker -What 'Measuring the volume' -TimeoutSeconds 1800 -Arguments @(
                'run', '--rm', '--network', 'none', '--entrypoint', 'sh', '--volume', "$($Container.volume):/from:ro", $Container.imageId, '-c', $script)) -split "`r?`n" | ForEach-Object { $_.Trim() })
    if ($lines.Count -ne 2 -or $lines[0] -notmatch '^\d+$' -or $lines[1] -notmatch '^\d+$') { throw 'Measuring the volume gave no numbers.' }
    $layer = Invoke-OctoMoveDocker -What 'Measuring the node container' -TimeoutSeconds 300 -Arguments @('inspect', '--size', '--type', 'container', '--format', '{{.SizeRw}}', $Container.name)
    $drive = Get-OctoMoveHostDrive
    $volume = [long]$lines[1]
    return [pscustomobject]@{
        Volume    = $volume
        Needed    = [long](($volume + [long]"0$layer") * 1.1) + 5GB
        Free      = [long]$lines[0]
        Drive     = $drive.Name
        DriveFree = $drive.Free
    }
}

function Format-OctoMoveSize([long]$Bytes) { return ([decimal]$Bytes / 1GB).ToString('0.0', [cultureinfo]::InvariantCulture) + ' GB' }

function Get-OctoMoveReplica {
    # The StatefulSets of the infrastructure namespace and their replicas (ordered); throws when the API server does not answer.
    param([Parameter(Mandatory)] [string]$Node)
    $result = Invoke-OctoMoveNodeKubectl -Node $Node -Arguments @('--request-timeout=10s', '-n', $Script:OctoMoveInfraNamespace, 'get', 'statefulsets', '-o', 'json')
    if ($result.ExitCode -ne 0) { throw "Reading the databases in $Node failed: $("$($result.Error)".Trim())" }
    $replicas = [ordered]@{}
    foreach ($item in @(($result.Output | ConvertFrom-Json).items)) { $replicas[$item.metadata.name] = [int]$item.spec.replicas }
    return $replicas
}

function Set-OctoMoveReplica {
    param([Parameter(Mandatory)] [string]$Node, [Parameter(Mandatory)] [string]$Name, [Parameter(Mandatory)] [int]$Replicas)
    $result = Invoke-OctoMoveNodeKubectl -Node $Node -Arguments @('--request-timeout=20s', '-n', $Script:OctoMoveInfraNamespace, 'scale', "statefulset/$Name", "--replicas=$Replicas")
    if ($result.ExitCode -ne 0) { throw "Scaling $Name to $Replicas failed: $("$($result.Error)".Trim())" }
}

function Stop-OctoMoveDatabase {
    # Scales the StatefulSets to 0 and waits until their pods are gone, so that the databases close their files themselves.
    param([Parameter(Mandatory)] [string]$Node, [Parameter(Mandatory)] [System.Collections.IDictionary]$Replicas, [int]$TimeoutSeconds = 300)
    if ($Replicas.Count -eq 0) { return }
    foreach ($name in $Replicas.Keys) { Set-OctoMoveReplica -Node $Node -Name $name -Replicas 0 }
    $deadline = [datetime]::UtcNow.AddSeconds($TimeoutSeconds)
    $left = @('unknown')
    while ($true) {
        $result = Invoke-OctoMoveNodeKubectl -Node $Node -Arguments @('--request-timeout=10s', '-n', $Script:OctoMoveInfraNamespace, 'get', 'pods', '-o', 'json')
        if ($result.ExitCode -eq 0) {
            $left = @(($result.Output | ConvertFrom-Json).items | Where-Object { @($_.metadata.ownerReferences.kind) -contains 'StatefulSet' } | ForEach-Object { $_.metadata.name })
            if ($left.Count -eq 0) { return }
        }
        if ([datetime]::UtcNow -ge $deadline) { throw "The databases did not stop within $TimeoutSeconds s: $($left -join ', ')" }
        Start-Sleep -Seconds 2
    }
}

function Start-OctoMoveDatabase {
    param([Parameter(Mandatory)] [string]$Node, [Parameter(Mandatory)] [System.Collections.IDictionary]$Replicas, [int]$TimeoutSeconds = 600)
    foreach ($name in $Replicas.Keys) { Set-OctoMoveReplica -Node $Node -Name $name -Replicas $Replicas[$name] }
    foreach ($name in $Replicas.Keys) {
        $result = Invoke-OctoMoveNodeKubectl -Node $Node -TimeoutSeconds ($TimeoutSeconds + 10) -Arguments @('-n', $Script:OctoMoveInfraNamespace, 'rollout', 'status', "statefulset/$name", "--timeout=$($TimeoutSeconds)s")
        if ($result.ExitCode -ne 0) { throw "$name did not become ready: $("$($result.Error)".Trim())" }
    }
}

function Stop-OctoMoveNode {
    param([Parameter(Mandatory)] [string]$Name)
    $null = Invoke-OctoMoveDocker -What "Stopping $Name" -TimeoutSeconds 300 -Arguments @('stop', '--time', '240', $Name)
    $state = (Get-OctoMoveContainer -Name $Name).state
    if ($state -notin @('exited', 'created')) { throw "$Name is still in state '$state' after docker stop." }
}

function Wait-OctoMoveNode {
    # Waits until the API server answers and the node is ready.
    param([Parameter(Mandatory)] [string]$Node, [int]$TimeoutSeconds = 300)
    $deadline = [datetime]::UtcNow.AddSeconds($TimeoutSeconds)
    while ($true) {
        $ready = Invoke-OctoMoveNodeKubectl -Node $Node -Arguments @('--request-timeout=5s', 'get', '--raw', '/readyz')
        if ($ready.ExitCode -eq 0) {
            $ready = Invoke-OctoMoveNodeKubectl -Node $Node -Arguments @('--request-timeout=10s', 'wait', '--for=condition=Ready', 'node', '--all', '--timeout=5s')
            if ($ready.ExitCode -eq 0) { return }
        }
        if ([datetime]::UtcNow -ge $deadline) { throw "The cluster in $Node was not ready within $TimeoutSeconds s: $("$($ready.Error)".Trim())" }
        Start-Sleep -Seconds 2
    }
}

function Copy-OctoMoveVolume {
    # Copies a volume with owners, modes, links, sparse files and extended attributes (containerd's image layers need them).
    # The container has a name because it copies on when this process is killed; the way back ends it.
    param([Parameter(Mandatory)] [string]$From, [Parameter(Mandatory)] [string]$To, [Parameter(Mandatory)] [string]$Image, [Parameter(Mandatory)] [string]$Name)
    $script = 'set -f -o pipefail; o="--xattrs --xattrs-include=* --acls --numeric-owner"; tar -C /from $o --sparse -cf - . | tar -C /to $o -xpf -'
    $null = Invoke-OctoMoveDocker -What 'Copying the volume' -TimeoutSeconds 14400 -Arguments @(
        'run', '--rm', '--name', $Name, '--privileged', '--network', 'none', '--entrypoint', 'bash', '--volume', "${From}:/from:ro", '--volume', "${To}:/to", $Image, '-c', $script)
}

function Get-OctoMoveVolumeSummary {
    # Files, bytes and hash of a volume. The hash covers path, type, mode, owner, size, time and link target of every entry
    # except sockets, which tar does not copy and whose owners create them again.
    param([Parameter(Mandatory)] [string]$Volume, [Parameter(Mandatory)] [string]$Image)
    $script = @'
set -eo pipefail; export LC_ALL=C; cd /v
f=$(find . -type f -printf '%s\n' | awk '{n++; s+=$1} END {printf "%d %.0f", n, s}')
h=$(find . \( -type d -printf 'd %m %U:%G %T@ %P\n' \) -o \( ! -type s -printf '%y %m %U:%G %n %s %T@ %P -> %l\n' \) | sort | sha256sum | cut -d' ' -f1)
echo "$f $h"
'@ -replace "`r", ''
    $text = Invoke-OctoMoveDocker -What "Reading the volume $Volume" -TimeoutSeconds 3600 -Arguments @(
        'run', '--rm', '--network', 'none', '--entrypoint', 'bash', '--volume', "${Volume}:/v:ro", $Image, '-c', $script)
    if ($text -notmatch '^(\d+) (\d+) ([0-9a-f]{64})$') { throw "Reading the volume $Volume gave no summary." }
    return [pscustomobject]@{ Files = [long]$Matches[1]; Bytes = [long]$Matches[2]; Hash = $Matches[3] }
}

function Get-OctoMoveKubeconfigArguments([string]$KubeconfigPath) { if ($KubeconfigPath) { return @('--kubeconfig', $KubeconfigPath) } return @() }

function Get-OctoMoveKubeServer {
    # The server address of the cluster's kubeconfig entry; empty when there is none. Reads nothing else of the file.
    param([Parameter(Mandatory)] [string]$ClusterName, [string]$KubeconfigPath)
    $result = Invoke-OctoMoveNative -FilePath 'kubectl' -Arguments (@('config', 'view') + (Get-OctoMoveKubeconfigArguments $KubeconfigPath) + @('-o', "jsonpath={.clusters[?(@.name==`"kind-$ClusterName`")].cluster.server}"))
    if ($result.ExitCode -ne 0) { throw "Reading the kubeconfig failed: $("$($result.Error)".Trim())" }
    return "$($result.Output)".Trim()
}

function Set-OctoMoveKubeServer {
    # Only the address of this one entry changes, not the current context. 'kind export kubeconfig' refuses while two node
    # containers of the cluster exist.
    param([Parameter(Mandatory)] [string]$ClusterName, [string]$KubeconfigPath, [Parameter(Mandatory)] [string]$Server)
    $result = Invoke-OctoMoveNative -FilePath 'kubectl' -Arguments (@('config') + (Get-OctoMoveKubeconfigArguments $KubeconfigPath) + @('set-cluster', "kind-$ClusterName", "--server=$Server"))
    if ($result.ExitCode -ne 0) { throw "Setting the kubeconfig entry kind-$ClusterName failed: $("$($result.Error)".Trim())" }
}

function Test-OctoMoveResult {
    # The checks Get-OctoKubernetesStatus starts with: the published host ports, then the API server through the kubeconfig entry.
    param([Parameter(Mandatory)] [string]$ClusterName, [string]$KubeconfigPath, [bool]$HasKubeEntry)
    $deadline = [datetime]::UtcNow.AddSeconds(60)
    while ($null -eq ($hostPorts = Get-OctoKindHostPortStatus -ClusterName $ClusterName)) {
        if ([datetime]::UtcNow -ge $deadline) { throw 'The host ports of the node could not be read.' }
        Start-Sleep -Seconds 2
    }
    if ($hostPorts.reason) { throw "$($hostPorts.reason) $($hostPorts.nextStep)" }
    if (-not $HasKubeEntry) { return }
    while ($true) {
        $ready = Invoke-OctoMoveNative -FilePath 'kubectl' -Arguments ((Get-OctoMoveKubeconfigArguments $KubeconfigPath) + @('--context', "kind-$ClusterName", '--request-timeout=5s', 'get', '--raw', '/readyz'))
        if ($ready.ExitCode -eq 0) { return }
        if ([datetime]::UtcNow -ge $deadline) { throw "The API server does not answer through the kubeconfig entry kind-${ClusterName}: $("$($ready.Error)".Trim())" }
        Start-Sleep -Seconds 2
    }
}

function Get-OctoMoveCommand {
    <#
    .SYNOPSIS
        The command line of this cmdlet for the same cluster and kubeconfig (pure), as the output names it.
    #>
    param([Parameter(Mandatory)] [string]$ClusterName, [string]$KubeconfigPath, [int]$ApiPort, [switch]$Undo)
    $command = "Move-OctoKubernetesApiPort -ClusterName $ClusterName"
    if ($KubeconfigPath) { $command += " -KubeconfigPath '$($KubeconfigPath.Replace("'", "''"))'" }
    if ($ApiPort -gt 0) { $command += " -ApiPort $ApiPort" }
    if ($Undo) { $command += ' -Undo' }
    return "$command -Execute"
}

function Get-OctoMoveState {
    # What the keeper container of an earlier move recorded; $null when there is none.
    param([Parameter(Mandatory)] [string]$Keeper)
    $container = Get-OctoMoveContainer -Name $Keeper
    if ($null -eq $container) { return $null }
    $label = $container.labels.PSObject.Properties[$Script:OctoMoveStateLabel]
    if (-not $label) { throw "The container $Keeper exists but was not created by this cmdlet. Rename it and start again." }
    return $label.Value | ConvertFrom-Json -AsHashtable
}

function Write-OctoMovePlan([string[]]$Plan) {
    for ($i = 0; $i -lt $Plan.Count; $i++) { Write-Host ('  {0,2}. {1}' -f ($i + 1), $Plan[$i]) }
}

function Assert-OctoMoveAllowed([string[]]$Refusals) {
    if ($Refusals.Count -gt 0) { throw "Refused, nothing was changed:$(($Refusals | ForEach-Object { "$([Environment]::NewLine)  - $_" }) -join '')" }
}

function Write-OctoMoveVolume {
    # Every end of the cmdlet says which volume the cluster uses. The delete command is printed only for a volume that the node,
    # read again here, does not use.
    param($Names, $State, [ValidateSet('moved', 'back')] [string]$End, [string]$UndoCommand)
    $live = (Get-OctoMoveContainer -Name $Names.Node).volume
    Write-Host "  LIVE volume, the cluster runs on it, do not delete it: $live" -ForegroundColor Cyan
    if ($End -eq 'moved') {
        Write-Host "  BACKUP volume, the cluster as it was before the move: $($State.oldVolume)" -ForegroundColor Cyan
        Write-Host "  Way back (what was written since the move stays behind in the live volume): $UndoCommand"
        Write-Host "  'docker system prune' and 'docker container prune' delete the container $($Names.Keeper), and with it the way back."
        if ($live -and $live -ne $State.oldVolume) { Write-Host "  Delete the backup when you no longer need it: docker rm $($Names.Keeper); docker volume rm $($State.oldVolume)" }
        Write-Host "  The image $($State.image) contains the cluster's keys. The node needs it; never push it."
        return
    }
    Write-Host '  This is the original volume. The cluster writes to it again, so it is no backup any more.'
    if ((Invoke-OctoMoveNative -FilePath 'docker' -Arguments @('volume', 'inspect', '--format', '{{.Name}}', $State.newVolume)).ExitCode -eq 0) {
        Write-Host "  LEFT BEHIND, not in use: the copy $($State.newVolume), with what a finished move wrote to it" -ForegroundColor Cyan
        if ($live -and $live -ne $State.newVolume) { Write-Host "  Delete the copy when you no longer need it: docker volume rm $($State.newVolume)" }
    }
}

function Write-OctoMoveUnfinished {
    # Reads again what runs. No delete command here: until the old cluster is back both volumes may hold data nobody else has.
    param($Names, $State, [switch]$Undo, [string]$UndoCommand)
    Write-Host "$(if ($Undo) { 'The way back did not finish. Repeat it with:' } else { 'The move did not finish. Bring the old cluster back with:' }) $UndoCommand" -ForegroundColor Red
    # Docker itself may be what failed.
    $node = try { Get-OctoMoveContainer -Name $Names.Node } catch { $null }
    if ($node.state -eq 'running') { Write-Host "  LIVE volume, the cluster runs on it now: $($node.volume)" -ForegroundColor Red }
    else { Write-Host '  LIVE volume: none, the cluster does not run now.' -ForegroundColor Red }
    Write-Host '  Keep both volumes until the old cluster runs again:' -ForegroundColor Red
    Write-Host "    $($State.oldVolume): the original, the cluster as it was before the move" -ForegroundColor Red
    Write-Host "    $($State.newVolume): the copy$(if ($Undo) { '; what was written since a finished move is only here' })" -ForegroundColor Red
    Write-Host "  Until then run no 'docker system prune', 'docker container prune' or 'docker image prune -a': they delete what the way back needs." -ForegroundColor Red
}

function Write-OctoMoveLeftover {
    # The volumes of earlier moves that no longer belong to the cluster, with their delete command; nothing when there are none.
    param([string]$ClusterName, [string]$Live)
    $list = Invoke-OctoMoveNative -FilePath 'docker' -Arguments @('volume', 'ls', '--filter', "label=$Script:OctoMoveClusterLabel=$ClusterName", '--format', '{{.Name}}')
    Write-Host "  LIVE volume, the cluster runs on it, do not delete it: $Live" -ForegroundColor Cyan
    foreach ($volume in @("$($list.Output)" -split "`r?`n" | Where-Object { $_ -and $_ -ne $Live })) {
        Write-Host "  LEFT BEHIND, not in use: the copy $volume. Delete it when you no longer need it: docker volume rm $volume" -ForegroundColor Cyan
    }
}

function Move-OctoKubernetesApiPort {
    <#
    .SYNOPSIS
        Moves an existing local kind cluster to the fixed API port and keeps its data. Without -Execute it only shows the plan.
    .DESCRIPTION
        kind cannot change the host ports of an existing node, so the node container is replaced by one from its committed
        image, on a checked copy of its /var volume. Nothing is installed again and no data is exported. The original volume
        stays untouched as the backup.

        Without -Execute nothing changes: the cmdlet checks everything a real run would check and lists what that run would
        stop, copy, create and change. It refuses while a stack or another program uses the cluster, while a needed host port
        is held by something else (it names the container or process and never ends it) and without enough disk space.

        After a success and after every abort, also a killed one, -Undo -Execute brings the old cluster back. It works from
        what docker holds, not from a file; 'docker system prune' or 'docker container prune' would delete it. When Windows
        reserves the old API port, the old cluster comes back on the fixed port. What was written after a finished move stays in the copied volume and is not in
        the old cluster.

        The committed image contains the keys of the cluster: it is local only and must never be pushed.
        Proven on Windows with Docker Desktop; on macOS and Linux the cmdlet warns that it is untested there.
    .PARAMETER ClusterName
        Name of the kind cluster. Defaults to "kind".
    .PARAMETER Execute
        Do it. Without this switch only the checks run and the plan is shown.
    .PARAMETER Undo
        The way back to the cluster as it was before the move.
    .PARAMETER KubeconfigPath
        The kubeconfig that holds the entry kind-<ClusterName>. Default: the one kubectl uses.
    .PARAMETER ApiPort
        The new host port of the API server. Default: apiServerPort of kubernetes/kind-cluster.yaml.
    .EXAMPLE
        Move-OctoKubernetesApiPort

        Checks the cluster "kind" and shows the plan.
    .EXAMPLE
        Move-OctoKubernetesApiPort -Execute
    .EXAMPLE
        Move-OctoKubernetesApiPort -Undo -Execute
    #>
    param(
        [ValidatePattern('^[a-z0-9][a-z0-9.-]*$')] [string]$ClusterName = 'kind',
        [switch]$Execute,
        [switch]$Undo,
        [string]$KubeconfigPath,
        [ValidateRange(0, 65535)] [int]$ApiPort = 0
    )
    foreach ($tool in @('docker', 'kubectl')) {
        if (-not (Get-Command $tool -ErrorAction SilentlyContinue)) { Write-Error "$tool is not on PATH."; return }
    }
    if ($ApiPort -eq 0) { $ApiPort = [int](Get-OctoKindFixedApiPort) }
    if ($ApiPort -eq 0) { Write-Error 'kubernetes/kind-cluster.yaml names no apiServerPort; pass -ApiPort.'; return }
    if (-not $IsWindows) { Write-Warning 'This move is proven on Windows with Docker Desktop only and untested on macOS and Linux.' }
    if ($KubeconfigPath) {
        if (-not (Test-Path -LiteralPath $KubeconfigPath -PathType Leaf)) { Write-Error "Kubeconfig $KubeconfigPath does not exist."; return }
        $KubeconfigPath = (Resolve-Path -LiteralPath $KubeconfigPath).ProviderPath
    }
    try {
        if ($Undo) { Undo-OctoMove -ClusterName $ClusterName -KubeconfigPath $KubeconfigPath -Execute:$Execute }
        else { Start-OctoMove -ClusterName $ClusterName -KubeconfigPath $KubeconfigPath -ApiPort $ApiPort -Execute:$Execute }
    }
    catch { Write-Error $_.Exception.Message }
}

function Start-OctoMove {
    param([string]$ClusterName, [string]$KubeconfigPath, [int]$ApiPort, [switch]$Execute)
    $names = Get-OctoMoveNames -ClusterName $ClusterName
    $undoCommand = Get-OctoMoveCommand -ClusterName $ClusterName -KubeconfigPath $KubeconfigPath -Undo

    # === Checks: nothing is changed up to the end of this block. ===
    $old = Get-OctoMoveContainer -Name $names.Node
    $state = Get-OctoMoveState -Keeper $names.Keeper
    if ($state) {
        # The original container is removed last, so its absence tells a finished move from an aborted one.
        if ($old -and $old.volume -eq $state.newVolume -and -not (Get-OctoMoveContainer -Name $names.Original)) {
            Write-Host "The cluster '$ClusterName' was moved already (API port $($state.newApiPort))." -ForegroundColor Green
            Write-OctoMoveVolume -Names $names -State $state -End moved -UndoCommand $undoCommand
            return
        }
        throw "An earlier move of '$ClusterName' did not finish. Bring the old cluster back first: $undoCommand"
    }
    if ($null -eq $old) { throw "There is no kind cluster '$ClusterName' (container $($names.Node)). A new one gets the fixed port by itself: Install-OctoKubernetes." }
    $nodes = @((Invoke-OctoMoveDocker -What 'docker ps' -Arguments @('ps', '--all', '--filter', "label=io.x-k8s.kind.cluster=$ClusterName", '--format', '{{.Names}}')) -split "`r?`n" | Where-Object { $_ })
    if ($nodes.Count -ne 1 -or $nodes[0] -ne $names.Node) { throw "Only a cluster with the one node $($names.Node) can be moved; found: $($nodes -join ', ')." }
    if (-not $old.volume) { throw "$($names.Node) has no docker volume at /var; this cmdlet cannot move it." }
    $oldApi = @(Get-OctoMovePortBinding -Container $old | Where-Object ContainerPort -EQ '6443/tcp')
    if ($oldApi.Count -ne 1) { throw "$($names.Node) has no single host port for the API server." }
    if ($oldApi[0].HostPort -eq $ApiPort) {
        Write-Host "The API server of '$ClusterName' already uses port $ApiPort; nothing to do." -ForegroundColor Green
        Write-OctoMoveLeftover -ClusterName $ClusterName -Live $old.volume
        return
    }

    $baseImage = "$($old.labels.PSObject.Properties[$Script:OctoMoveBaseLabel].Value)"
    if (-not $baseImage) { $baseImage = $old.imageId }
    if ((Invoke-OctoMoveNative -FilePath 'docker' -Arguments @('image', 'inspect', '--format', '{{.Id}}', $baseImage)).ExitCode -ne 0) {
        throw "The image kind created $($names.Node) from is gone ($baseImage), for example after 'docker image prune -a'. Pull the same kindest/node image again; the backup needs it."
    }

    $refusals = @(Get-OctoMoveRunningStack -Container $old)
    foreach ($name in @($names.Original, $names.Copy)) {
        if (Get-OctoMoveContainer -Name $name) { $refusals += "a container $name exists already; rename or remove it" }
    }
    $ports = @(Get-OctoMovePortBinding -Container $old -ApiPort $ApiPort)
    foreach ($port in $ports) {
        $holder = Get-OctoMovePortHolder -Port $port.HostPort -OwnName $names.Node
        if ($holder) { $refusals += "host port $($port.HostPort) is held by $holder; free it" }
    }
    $running = $old.state -eq 'running'
    $replicas = [ordered]@{}
    if ($running) { $replicas = Get-OctoMoveReplica -Node $names.Node }
    $space = Get-OctoMoveSpace -Container $old
    if ($space.Free -lt $space.Needed) { $refusals += "the Docker engine has $(Format-OctoMoveSize $space.Free) free, the copy needs $(Format-OctoMoveSize $space.Needed)" }
    if ($null -ne $space.DriveFree -and $space.DriveFree -lt $space.Needed) { $refusals += "drive $($space.Drive), which holds the disk of Docker Desktop, has $(Format-OctoMoveSize $space.DriveFree) free, the copy needs $(Format-OctoMoveSize $space.Needed)" }
    $kubeServer = Get-OctoMoveKubeServer -ClusterName $ClusterName -KubeconfigPath $KubeconfigPath

    $stamp = [datetime]::UtcNow.ToString('yyyyMMddHHmmss')
    # No registry stands behind a 'localhost/' name: the image holds the cluster's keys.
    $image = "localhost/octo-kind-node:$ClusterName-$stamp"
    $newVolume = "$($names.Node)-var-$stamp"
    $newServer = "https://127.0.0.1:$ApiPort"

    Write-Host "Move of the kind cluster '$ClusterName' to API port $ApiPort (now $($oldApi[0].HostPort)):" -ForegroundColor Cyan
    Write-OctoMovePlan -Plan @(
        "create the container $($names.Keeper) (never started): it keeps the volume $($old.volume) and what the way back needs"
        if ($replicas.Count -gt 0) { "scale to 0 and wait: $(($replicas.Keys | ForEach-Object { "$_ (now $($replicas[$_]))" }) -join ', ')" }
        "stop $($names.Node)$(if (-not $running) { ' (it is not running, so its databases are stopped already)' }): every pod of the cluster stops, RabbitMQ queues are not kept"
        "commit it to the image $image (contains the cluster's keys: local only, never push it)"
        "copy the volume $($old.volume) ($(Format-OctoMoveSize $space.Volume)) to the new volume $newVolume and compare both"
        "rename $($names.Node) to $($names.Original)"
        "create and start a new $($names.Node) on the copy, host ports $(($ports | ForEach-Object HostPort) -join ', ')"
        if ($replicas.Count -gt 0) { "scale back: $(($replicas.Keys | ForEach-Object { "$_ to $($replicas[$_])" }) -join ', ')" }
        if ($kubeServer) { "change the server of the kubeconfig entry kind-$ClusterName from $kubeServer to $newServer (the current context stays)" }
        else { "leave the kubeconfig alone: it has no entry kind-$ClusterName" }
        'check the host ports and the API server'
        "remove the container $($names.Original); its volume $($old.volume) stays as the backup"
    )
    Write-Host "  Disk space: needs $(Format-OctoMoveSize $space.Needed) including reserve; free: $(Format-OctoMoveSize $space.Free) in the Docker engine$(if ($null -ne $space.DriveFree) { ", $(Format-OctoMoveSize $space.DriveFree) on $($space.Drive)" })."
    Assert-OctoMoveAllowed -Refusals $refusals
    if (-not $Execute) {
        Write-Host "Nothing was changed. Do it with: $(Get-OctoMoveCommand -ClusterName $ClusterName -KubeconfigPath $KubeconfigPath -ApiPort $(if ($ApiPort -ne [int](Get-OctoKindFixedApiPort)) { $ApiPort }))" -ForegroundColor Yellow
        return
    }

    # === The move. Everything the way back needs is in the keeper's label before the first change. ===
    $state = [ordered]@{
        cluster         = $ClusterName
        oldVolume       = $old.volume
        newVolume       = $newVolume
        image           = $image
        oldApiPort      = $oldApi[0].HostPort
        newApiPort      = $ApiPort
        replicas        = $replicas
        kubeServer      = $kubeServer
        createArguments = @(Get-OctoMoveCreateArguments -Container $old -Name $names.Node -Image $image -Volume $old.volume -ApiPort $oldApi[0].HostPort -BaseImage $baseImage)
    }
    Write-Host "If this run stops for any reason, bring the old cluster back with: $undoCommand" -ForegroundColor Yellow
    $finished = $false
    try {
        Write-Host "Creating $($names.Keeper)" -ForegroundColor Green
        $null = Invoke-OctoMoveDocker -What "Creating $($names.Keeper)" -Arguments @(
            'create', '--name', $names.Keeper, '--network', 'none', '--volume', "$($old.volume):/var",
            '--label', "$Script:OctoMoveStateLabel=$($state | ConvertTo-Json -Depth 5 -Compress)", $baseImage)
        if ($replicas.Count -gt 0) {
            Write-Host 'Stopping the databases' -ForegroundColor Green
            Stop-OctoMoveDatabase -Node $names.Node -Replicas $replicas
        }
        Write-Host "Stopping $($names.Node) (this can take some minutes)" -ForegroundColor Green
        Stop-OctoMoveNode -Name $names.Node
        Write-Host "Committing it to $image" -ForegroundColor Green
        $null = Invoke-OctoMoveDocker -What "Committing $($names.Node)" -TimeoutSeconds 1800 -Arguments @('commit', $names.Node, $image)
        Write-Host "Copying the volume ($(Format-OctoMoveSize $space.Volume))" -ForegroundColor Green
        $null = Invoke-OctoMoveDocker -What "Creating the volume $newVolume" -Arguments @('volume', 'create', '--label', "$Script:OctoMoveClusterLabel=$ClusterName", $newVolume)
        Copy-OctoMoveVolume -From $old.volume -To $newVolume -Image $old.imageId -Name $names.Copy
        $source = Get-OctoMoveVolumeSummary -Volume $old.volume -Image $old.imageId
        $copy = Get-OctoMoveVolumeSummary -Volume $newVolume -Image $old.imageId
        if ($source.Files -ne $copy.Files -or $source.Bytes -ne $copy.Bytes -or $source.Hash -ne $copy.Hash) {
            throw "The copy differs from the original: $($source.Files) files and $($source.Bytes) bytes against $($copy.Files) files and $($copy.Bytes) bytes (names, owners, modes, times and link targets are compared too)."
        }
        Write-Host "The copy is complete: $($copy.Files) files, $($copy.Bytes) bytes" -ForegroundColor Green
        Write-Host "Replacing $($names.Node)" -ForegroundColor Green
        $null = Invoke-OctoMoveDocker -What "Renaming $($names.Node)" -Arguments @('rename', $names.Node, $names.Original)
        $null = Invoke-OctoMoveDocker -What "Creating the new $($names.Node)" -TimeoutSeconds 300 -Arguments (Get-OctoMoveCreateArguments -Container $old -Name $names.Node -Image $image -Volume $newVolume -ApiPort $ApiPort -BaseImage $baseImage)
        $lost = @(Get-OctoMoveLostSetting -Old $old -New (Get-OctoMoveContainer -Name $names.Node))
        if ($lost.Count -gt 0) { Write-Warning "These docker settings of the old node differ in the new one: $($lost -join ', ')." }
        $null = Invoke-OctoMoveDocker -What "Starting the new $($names.Node)" -TimeoutSeconds 300 -Arguments @('start', $names.Node)
        Wait-OctoMoveNode -Node $names.Node
        if ($replicas.Count -gt 0) {
            Write-Host 'Starting the databases' -ForegroundColor Green
            Start-OctoMoveDatabase -Node $names.Node -Replicas $replicas
        }
        if ($kubeServer) { Set-OctoMoveKubeServer -ClusterName $ClusterName -KubeconfigPath $KubeconfigPath -Server $newServer }
        Test-OctoMoveResult -ClusterName $ClusterName -KubeconfigPath $KubeconfigPath -HasKubeEntry ([bool]$kubeServer)
        # Without -v: the volume stays, the keeper references it.
        $null = Invoke-OctoMoveDocker -What "Removing $($names.Original)" -Arguments @('rm', $names.Original)
        $finished = $true
    }
    finally {
        # Also after Ctrl+C, where no catch block runs.
        if (-not $finished) { Write-OctoMoveUnfinished -Names $names -State $state -UndoCommand $undoCommand }
    }
    Write-Host "The cluster '$ClusterName' runs on API port $ApiPort. Full check: Get-OctoKubernetesStatus" -ForegroundColor Green
    Write-OctoMoveVolume -Names $names -State $state -End moved -UndoCommand $undoCommand
}

function Undo-OctoMove {
    param([string]$ClusterName, [string]$KubeconfigPath, [switch]$Execute)
    $names = Get-OctoMoveNames -ClusterName $ClusterName
    $command = Get-OctoMoveCommand -ClusterName $ClusterName -KubeconfigPath $KubeconfigPath -Undo
    $state = Get-OctoMoveState -Keeper $names.Keeper
    if ($null -eq $state) { throw "There is nothing to bring back: the container $($names.Keeper) of a move does not exist." }
    $node = Get-OctoMoveContainer -Name $names.Node
    $original = Get-OctoMoveContainer -Name $names.Original
    if ($original -and $original.volume -ne $state.oldVolume) { throw "$($names.Original) does not use the volume $($state.oldVolume); it is left alone." }
    if ($node -and $node.volume -notin @($state.oldVolume, $state.newVolume)) { throw "$($names.Node) uses neither volume of the move; it is left alone. Was the cluster installed again?" }
    # The node of an unfinished move or way back is replaced; the old container is the renamed one, or still the node itself.
    $replace = $node -and ($original -or $node.volume -eq $state.newVolume)
    $old = if ($original) { $original } elseif ($node -and -not $replace) { $node } else { $null }
    $runs = $old -and $old.state -eq 'running'
    $apiPort = if ($old) { (Get-OctoMovePortBinding -Container $old | Where-Object ContainerPort -EQ '6443/tcp').HostPort } else { $state.oldApiPort }
    $refusals = @()
    if ($node -and $node.state -eq 'running') { $refusals += @(Get-OctoMoveRunningStack -Container $node) }
    # Docker does not start a container when one of its ports is reserved, and a reserved API port may be why the cluster was
    # to be moved. The old node then comes back on the fixed port, still on the original volume.
    $newPort = -not $runs -and $apiPort -ne $state.newApiPort -and (Get-OctoMovePortHolder -Port $apiPort -OwnName $names.Node) -like 'no process*'
    if ($newPort) {
        Write-Warning "Host port $apiPort of the old cluster cannot be used now (Windows reserves it): the old cluster comes back on API port $($state.newApiPort)."
        $apiPort = $state.newApiPort
    }
    if (-not $runs) {
        foreach ($port in Get-OctoMovePortBinding -Container ($old ?? $node ?? (Get-OctoMoveContainer -Name $names.Keeper)) -ApiPort $apiPort) {
            $holder = Get-OctoMovePortHolder -Port $port.HostPort -OwnName $names.Node
            if ($holder) { $refusals += "host port $($port.HostPort) is held by $holder; free it" }
        }
    }
    $recreate = $newPort -or -not $old
    if (-not $old) { $null = Invoke-OctoMoveDocker -What "Looking for the image $($state.image) of the old node" -Arguments @('image', 'inspect', '--format', '{{.Id}}', $state.image) }
    $kubeServer = if (-not $state.kubeServer -or $apiPort -eq $state.oldApiPort) { $state.kubeServer } else { "https://127.0.0.1:$apiPort" }

    Write-Host "Way back of the kind cluster '$ClusterName' to API port ${apiPort}:" -ForegroundColor Cyan
    Write-OctoMovePlan -Plan @(
        if ($replace) { "stop and remove the new $($names.Node); the volume $($state.newVolume) stays, with everything written since the move" }
        if ($original -and -not $recreate) { "rename $($names.Original) back to $($names.Node)" }
        if ($recreate -and $old) { "commit the old node to the image $($state.image)" }
        if ($recreate) { "create $($names.Node) from the image $($state.image) on the original volume $($state.oldVolume)" }
        "start $($names.Node)"
        if ($state.replicas.Count -gt 0) { "scale back: $(($state.replicas.Keys | ForEach-Object { "$_ to $($state.replicas[$_])" }) -join ', ')" }
        if ($kubeServer) { "set the server of the kubeconfig entry kind-$ClusterName to $kubeServer" }
        "remove the container $($names.Keeper)$(if ($recreate -and $old) { " and the old container" })"
    )
    Assert-OctoMoveAllowed -Refusals $refusals
    if (-not $Execute) { Write-Host "Nothing was changed. Do it with: $command" -ForegroundColor Yellow; return }

    $finished = $false
    try {
        if (Get-OctoMoveContainer -Name $names.Copy) { $null = Invoke-OctoMoveNative -FilePath 'docker' -Arguments @('rm', '--force', $names.Copy) }
        if ($replace) {
            if ($node.state -eq 'running') {
                # The copy keeps what was written since the move, so its databases close their files too; a half-started node may not answer.
                try { Stop-OctoMoveDatabase -Node $names.Node -Replicas (Get-OctoMoveReplica -Node $names.Node) }
                catch { Write-Warning "The databases of the new node were not stopped first: $($_.Exception.Message)" }
            }
            if ($node.state -notin @('exited', 'created')) { Stop-OctoMoveNode -Name $names.Node }
            $null = Invoke-OctoMoveDocker -What "Removing the new $($names.Node)" -Arguments @('rm', $names.Node)
        }
        if ($original -and -not $recreate) { $null = Invoke-OctoMoveDocker -What "Renaming $($names.Original)" -Arguments @('rename', $names.Original, $names.Node) }
        if ($recreate) {
            if ($old) {
                if (-not $original) { $null = Invoke-OctoMoveDocker -What "Renaming $($names.Node)" -Arguments @('rename', $names.Node, $names.Original) }
                $null = Invoke-OctoMoveDocker -What "Committing $($names.Original)" -TimeoutSeconds 1800 -Arguments @('commit', $names.Original, $state.image)
            }
            $arguments = @($state.createArguments | ForEach-Object { $_ -replace ":$($state.oldApiPort):6443/tcp$", ":${apiPort}:6443/tcp" })
            $null = Invoke-OctoMoveDocker -What "Creating $($names.Node)" -TimeoutSeconds 300 -Arguments $arguments
        }
        $null = Invoke-OctoMoveDocker -What "Starting $($names.Node)" -TimeoutSeconds 300 -Arguments @('start', $names.Node)
        Wait-OctoMoveNode -Node $names.Node
        Start-OctoMoveDatabase -Node $names.Node -Replicas $state.replicas
        if ($kubeServer) { Set-OctoMoveKubeServer -ClusterName $ClusterName -KubeconfigPath $KubeconfigPath -Server $kubeServer }
        if ($recreate -and $old) { $null = Invoke-OctoMoveDocker -What "Removing $($names.Original)" -Arguments @('rm', $names.Original) }
        # Last: until here a repeated -Undo finds everything it needs. The node references the volume now.
        $null = Invoke-OctoMoveDocker -What "Removing $($names.Keeper)" -Arguments @('rm', $names.Keeper)
        $finished = $true
    }
    finally {
        if (-not $finished) { Write-OctoMoveUnfinished -Names $names -State $state -Undo -UndoCommand $command }
    }
    $hostPorts = Get-OctoKindHostPortStatus -ClusterName $ClusterName
    if ($hostPorts.reason) { Write-Warning "$($hostPorts.reason) $($hostPorts.nextStep)" }
    Write-Host "The old cluster '$ClusterName' runs again on API port $apiPort, with the data from before the move." -ForegroundColor Green
    Write-OctoMoveVolume -Names $names -State $state -End back
    # A node that came back on another port, or after a finished move, runs from this image.
    $image = Invoke-OctoMoveNative -FilePath 'docker' -Arguments @('image', 'inspect', '--format', '{{.Id}}', $state.image)
    if ($image.ExitCode -eq 0 -and "$($image.Output)".Trim() -ne (Get-OctoMoveContainer -Name $names.Node).imageId) {
        Write-Host "  Also left behind, the image with the cluster's keys: docker image rm $($state.image)"
    }
}

function Remove-OctoKubernetesMovedVolume {
    <#
    .SYNOPSIS
        For Uninstall-OctoKubernetes, after the cluster is gone: removes the volumes that 'kind delete cluster' leaves behind
        because a move gave them to the node by name, and names the backup of the move, which only the developer deletes.
    #>
    param([Parameter(Mandatory)] [string]$ClusterName, [string]$NodeVolume)
    $list = Invoke-OctoMoveNative -FilePath 'docker' -Arguments @('volume', 'ls', '--filter', "label=$Script:OctoMoveClusterLabel=$ClusterName", '--format', '{{.Name}}')
    $volumes = @("$($list.Output)" -split "`r?`n" | Where-Object { $_ })
    # After a way back the node lies on its original volume by name. While a backup exists, that is not the node's volume.
    if ($NodeVolume -and $NodeVolume -notin $volumes -and (Invoke-OctoMoveNative -FilePath 'docker' -Arguments @('volume', 'inspect', '--format', '{{.Name}}', $NodeVolume)).ExitCode -eq 0) { $volumes += $NodeVolume }
    foreach ($volume in $volumes) {
        $result = Invoke-OctoMoveNative -FilePath 'docker' -Arguments @('volume', 'rm', $volume)
        if ($result.ExitCode -ne 0) { Write-Warning "The volume $volume of the deleted cluster could not be removed: $("$($result.Error)".Trim())" }
    }
    $names = Get-OctoMoveNames -ClusterName $ClusterName
    $state = try { Get-OctoMoveState -Keeper $names.Keeper } catch { $null }
    if ($state) {
        Write-Warning "The backup from before the move to the fixed API port still holds the old data and the cluster's keys. Delete it with: docker rm $($names.Keeper); docker volume rm $($state.oldVolume); docker image rm $($state.image)"
    }
}

Export-ModuleMember -Function @('Move-OctoKubernetesApiPort', 'Remove-OctoKubernetesMovedVolume')
