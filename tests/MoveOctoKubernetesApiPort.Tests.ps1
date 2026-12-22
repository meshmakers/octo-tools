#Requires -Modules Pester
<#
    Pester tests for Move-OctoKubernetesApiPort: refusals, dry run, order of the steps, aborts at every step and the way back.
    No docker, kubectl or lsof runs: Invoke-OctoMoveNative, the only seam to them, is a small fake with containers, volumes,
    replicas and one kubeconfig entry in memory.

    Run:  Invoke-Pester ./tests/MoveOctoKubernetesApiPort.Tests.ps1
#>

BeforeAll {
    Import-Module (Join-Path $PSScriptRoot '../modules/OctoJsonOutput.psm1') -Force
    Import-Module (Join-Path $PSScriptRoot '../modules/OctoKubernetesHostPorts.psm1') -Force
    Import-Module (Join-Path $PSScriptRoot '../modules/Get-OctoKubernetesStatus.psm1') -Force
    Import-Module (Join-Path $PSScriptRoot '../modules/Move-OctoKubernetesApiPort.psm1') -Force
    $script:M = 'Move-OctoKubernetesApiPort'

    # A kind node as 'docker inspect' shows it (kind v0.31, Docker Desktop).
    function global:New-FakeNode([string]$Volume = 'oldvolume', [int]$ApiPort = 64082, [string]$State = 'running') {
        @{
            state = $State; volume = $Volume; imageId = 'sha256:base'; hostname = 'kind-control-plane'; tty = $true
            labels = @{ 'io.x-k8s.kind.cluster' = 'kind'; 'io.x-k8s.kind.role' = 'control-plane' }
            hostConfig = [ordered]@{
                Binds = @('/lib/modules:/lib/modules:ro'); NetworkMode = 'kind'; Privileged = $true; Init = $false; CgroupnsMode = 'private'; UsernsMode = ''
                RestartPolicy = @{ Name = 'on-failure'; MaximumRetryCount = 1 }; Memory = 0; MemorySwap = 0; NanoCpus = 0
                SecurityOpt = @('seccomp=unconfined', 'apparmor=unconfined', 'label=disable'); Devices = @(); Sysctls = $null; Tmpfs = [ordered]@{ '/run' = ''; '/tmp' = '' }
                PortBindings = [ordered]@{
                    '30017/tcp' = @(@{ HostIp = '127.0.0.1'; HostPort = '27017' })
                    '30672/tcp' = @(@{ HostIp = '0.0.0.0'; HostPort = '5672' })
                    '6443/tcp'  = @(@{ HostIp = '127.0.0.1'; HostPort = "$ApiPort" })
                }
            }
        }
    }

    function global:Reset-FakeDocker {
        $global:Fake = @{
            containers = [ordered]@{ 'kind-control-plane' = New-FakeNode }
            volumes    = [System.Collections.Generic.List[string]]@('oldvolume')
            images     = [System.Collections.Generic.List[string]]@('sha256:base')
            replicas   = @{ oldvolume = [ordered]@{ cratedb = 1; mongodb = 1 } }
            kubeServer = 'https://127.0.0.1:64082'
            kubeFile   = $null
            holders    = @{}
            reserved   = @()
            freeBytes  = 900GB
            copyHash   = 'a' * 64
            calls      = [System.Collections.Generic.List[string]]::new()
            failOn     = $null
        }
    }

    function global:Invoke-FakeNative([string]$FilePath, [string[]]$Arguments) {
        $line = "$FilePath $($Arguments -join ' ')"
        $f = $global:Fake
        $f.calls.Add($line)
        $answer = { param($out = '', $code = 0, $err = '') [pscustomobject]@{ ExitCode = $code; Output = $out; Error = $err; TimedOut = $false } }
        if ($f.failOn -and $line -match $f.failOn) { return & $answer '' 1 'simulated failure' }
        if ($FilePath -eq 'kubectl') {
            $f.kubeFile = if ($Arguments -contains '--kubeconfig') { $Arguments[[array]::IndexOf($Arguments, '--kubeconfig') + 1] } else { $null }
            if ($line -match 'config view') { return & $answer $f.kubeServer }
            if ($line -match '--server=(\S+)') { $f.kubeServer = $Matches[1] }
            return & $answer
        }
        switch -Regex ($line) {
            '^docker inspect --type container' {
                $name = $Arguments[-1]
                if (-not $f.containers.Contains($name)) { return & $answer '' 1 "Error: No such container: $name" }
                $c = $f.containers[$name]
                $mounts = @(@{ Type = 'volume'; Name = $c.volume; Destination = '/var' }, @{ Type = 'bind'; Destination = '/lib/modules' })
                return & $answer ([ordered]@{ id = $name; state = $c.state; imageId = $c.imageId; hostname = $c.hostname; tty = $c.tty; labels = $c.labels; hostConfig = $c.hostConfig; mounts = $mounts } | ConvertTo-Json -Depth 8 -Compress)
            }
            '^docker inspect --size' { return & $answer '1000' }
            '^docker ps --all' { return & $answer ((@($f.containers.Keys | Where-Object { $f.containers[$_].labels['io.x-k8s.kind.cluster'] })) -join "`n") }
            '^docker ps --filter publish=(\d+)' { return & $answer "$($f.holders[$Matches[1]])" }
            '(?s)^docker run .*df -B1' { return & $answer "$($f.freeBytes)`n$(10GB)" }
            '(?s)^docker run .*sha256sum' { return & $answer "12 3456 $(if ($line -match 'oldvolume:/v:ro') { 'a' * 64 } else { $f.copyHash })" }
            '^docker run .*tar ' {
                $to = [regex]::Match($line, '(\S+):/to').Groups[1].Value
                $copy = [ordered]@{}; foreach ($k in $f.replicas.oldvolume.Keys) { $copy[$k] = $f.replicas.oldvolume[$k] }
                $f.replicas[$to] = $copy
                return & $answer
            }
            '^docker volume create' { $f.volumes.Add($Arguments[-1]); return & $answer }
            '^docker volume inspect' { return & $answer '' $(if ($f.volumes -contains $Arguments[-1]) { 0 } else { 1 }) }
            '^docker volume ls' { return & $answer (($f.volumes | Where-Object { $_ -ne 'oldvolume' }) -join "`n") }
            '^docker volume rm' { $null = $f.volumes.Remove($Arguments[-1]); return & $answer }
            '^docker image inspect' { return & $answer $Arguments[-1] $(if ($f.images -contains $Arguments[-1]) { 0 } else { 1 }) 'No such image' }
            '^docker commit' { $f.images.Add($Arguments[-1]); return & $answer }
            '^docker rename' { $f.containers[$Arguments[2]] = $f.containers[$Arguments[1]]; $f.containers.Remove($Arguments[1]); return & $answer }
            '^docker rm' { $f.containers.Remove($Arguments[-1]); return & $answer }
            '^docker stop' { $f.containers[$Arguments[-1]].state = 'exited'; return & $answer }
            '^docker start' {
                if ($f.containers[$Arguments[-1]].state -eq 'running') { return & $answer }
                # Docker refuses to start a container on a port Windows reserves.
                foreach ($b in $f.containers[$Arguments[-1]].hostConfig.PortBindings.Values) { if ([int]$b[0].HostPort -in $f.reserved) { return & $answer '' 1 'ports are not available' } }
                $f.containers[$Arguments[-1]].state = 'running'; return & $answer }
            '^docker create' {
                $name = $Arguments[[array]::IndexOf($Arguments, '--name') + 1]
                $volume = [regex]::Match($line, '(\S+):/var(\s|$)').Groups[1].Value
                $api = [regex]::Match($line, ':(\d+):6443/tcp').Groups[1].Value
                $c = New-FakeNode -Volume $volume -ApiPort ([int]"0$api") -State 'created'
                # 'docker commit' keeps the labels of the container in the image.
                $c.imageId = $Arguments[-1]
                $c.labels = if ($Arguments[-1] -like 'localhost/*') { @{ 'io.x-k8s.kind.cluster' = 'kind' } } else { @{} }
                for ($i = 0; $i -lt $Arguments.Count; $i++) { if ($Arguments[$i] -eq '--label') { $k, $v = $Arguments[$i + 1] -split '=', 2; $c.labels[$k] = $v } }
                $f.containers[$name] = $c
                return & $answer
            }
            '^docker exec (\S+) kubectl' {
                $c = $f.containers[$Matches[1]]
                $replicas = $f.replicas[$c.volume]
                if ($c.state -ne 'running') { return & $answer '' 1 'container is not running' }
                if ($line -match 'scale statefulset/(\S+) --replicas=(\d+)') { $replicas[$Matches[1]] = [int]$Matches[2] }
                if ($line -match 'get statefulsets') { return & $answer (@{ items = @($replicas.Keys | ForEach-Object { @{ metadata = @{ name = $_ }; spec = @{ replicas = $replicas[$_] } } }) } | ConvertTo-Json -Depth 6) }
                if ($line -match 'get pods') { return & $answer (@{ items = @($replicas.Keys | Where-Object { $replicas[$_] -gt 0 } | ForEach-Object { @{ metadata = @{ name = "$_-0"; ownerReferences = @(@{ kind = 'StatefulSet' }) } } }) } | ConvertTo-Json -Depth 6) }
                return & $answer
            }
        }
        throw "The fake docker does not know: $line"
    }

    # The state a developer sees: what runs under the node's name, its replicas and the kubeconfig entry.
    function global:Get-FakeCluster {
        $n = $global:Fake.containers['kind-control-plane']
        "$($n.state) $($n.volume) $($n.hostConfig.PortBindings['6443/tcp'][0].HostPort) $(($global:Fake.replicas[$n.volume].Values) -join ',') $($global:Fake.kubeServer)"
    }
    # Runs the cmdlet and returns its host output, warnings and errors as one text.
    function global:Invoke-Move([hashtable]$Parameters = @{}) {
        $text = (Move-OctoKubernetesApiPort @Parameters 2>&1 3>&1 6>&1 | ForEach-Object { "$_" }) -join "`n"
        # In every test: no printed delete command names the volume the node uses, and an unfinished run prints none at all.
        $live = "$($global:Fake.containers['kind-control-plane'].volume)"
        foreach ($match in [regex]::Matches($text, 'docker volume rm (\S+)')) { $match.Groups[1].Value | Should -Not -Be $live }
        if ($text -match 'did not finish. (Bring the old cluster back with|Repeat)') {
            $text | Should -Not -Match 'docker volume rm'
            # Unfinished: the volume named as live is the one that runs, and both are named to be kept.
            $expected = if ($global:Fake.containers['kind-control-plane'].state -eq 'running') { "now: $live" } else { 'none, the cluster does not run now' }
            $text | Should -Match "LIVE volume.*$([regex]::Escape($expected))"
            $text | Should -Match 'Keep both volumes[\s\S]*oldvolume: the original[\s\S]*kind-control-plane-var-\d+: the copy'
        }
        return $text
    }
    # Everything that changes something: docker verbs, scaling, kubeconfig writes.
    function global:Get-FakeChange { @($global:Fake.calls | Where-Object { $_ -match '^docker (create|commit|rename|rm|stop|start|volume create|volume rm)|tar |scale|set-cluster' }) }
    $script:OldCluster = 'running oldvolume 64082 1,1 https://127.0.0.1:64082'
}

AfterAll {
    Remove-Item function:global:New-FakeNode, function:global:Reset-FakeDocker, function:global:Invoke-FakeNative, function:global:Get-FakeCluster, function:global:Invoke-Move, function:global:Get-FakeChange -ErrorAction SilentlyContinue
    Remove-Variable -Name Fake -Scope Global -ErrorAction SilentlyContinue
}

Describe 'Move-OctoKubernetesApiPort' {
    BeforeEach {
        Reset-FakeDocker
        Mock -ModuleName $script:M Get-Command { @{ Name = "$Name" } } -ParameterFilter { $Name -in @('docker', 'kubectl') }
        Mock -ModuleName $script:M Invoke-OctoMoveNative { Invoke-FakeNative $FilePath $Arguments }
        Mock -ModuleName $script:M Start-Sleep {}
        Mock -ModuleName $script:M Get-OctoMoveDaemonStack { @() }
        Mock -ModuleName $script:M Get-OctoMoveListener { @() }
        Mock -ModuleName $script:M Get-OctoMoveClient { @() }
        Mock -ModuleName $script:M Test-OctoMovePortBindable { $Port -notin $global:Fake.reserved }
        Mock -ModuleName $script:M Get-OctoMoveHostDrive { [pscustomobject]@{ Name = 'D:\'; Free = 500GB } }
        Mock -ModuleName $script:M Get-OctoKindFixedApiPort { 26443 }
        Mock -ModuleName $script:M Get-OctoKindHostPortStatus { [pscustomobject]@{ reason = $null; nextStep = $null } }
    }

    Context 'without -Execute' {
        It 'changes nothing and lists what a real run stops, copies, creates and changes' {
            $text = Invoke-Move
            Get-FakeChange | Should -BeNullOrEmpty
            Get-FakeCluster | Should -Be $script:OldCluster
            foreach ($part in @('scale to 0 and wait: cratedb (now 1), mongodb (now 1)', 'stop kind-control-plane', 'commit it to the image localhost/octo-kind-node:kind-',
                    'copy the volume oldvolume (10.0 GB) to the new volume kind-control-plane-var-', 'rename kind-control-plane to kind-control-plane-original',
                    'host ports 27017, 5672, 26443', 'from https://127.0.0.1:64082 to https://127.0.0.1:26443', 'stays as the backup',
                    'Nothing was changed. Do it with: Move-OctoKubernetesApiPort -ClusterName kind -Execute')) {
                $text | Should -Match ([regex]::Escape($part))
            }
        }

        It 'mounts the volume read-only when it measures it' {
            $null = Invoke-Move
            @($global:Fake.calls | Where-Object { $_ -match '^docker run' }) | Should -HaveCount 1
            @($global:Fake.calls | Where-Object { $_ -match '^docker run' })[0] | Should -Match 'oldvolume:/from:ro'
        }

        It 'says on macOS and Linux that it is untested there' -Skip:$IsWindows {
            Invoke-Move | Should -Match 'untested on macOS and Linux'
        }
    }

    Context 'refusals (with -Execute)' {
        AfterEach {
            Get-FakeChange | Should -BeNullOrEmpty
            Get-FakeCluster | Should -Be $script:OldCluster
        }

        It 'refuses while a devstack stack runs and names it' {
            Mock -ModuleName $script:M Get-OctoMoveDaemonStack { @('my-lane') }
            Invoke-Move @{ Execute = $true } | Should -Match "Refused, nothing was changed:[\s\S]*octo-devstack stack 'my-lane' runs"
        }

        It 'refuses while the services of Start-Octo run and names the process' {
            Mock -ModuleName $script:M Get-OctoMoveListener { @('Identity (pid 7)') } -ParameterFilter { $Port -eq 5003 }
            Invoke-Move @{ Execute = $true } | Should -Match 'Refused[\s\S]*Identity \(pid 7\)'
        }

        It 'refuses while a process is connected to the infrastructure and names it' {
            Mock -ModuleName $script:M Get-OctoMoveClient { @('dotnet (pid 42) on 27017') }
            Invoke-Move @{ Execute = $true } | Should -Match 'Refused[\s\S]*dotnet \(pid 42\) on 27017 is connected'
        }

        It 'refuses when a container holds a needed port and names it' {
            $global:Fake.holders['26443'] = 'some-container'
            Invoke-Move @{ Execute = $true } | Should -Match 'Refused[\s\S]*host port 26443 is held by container some-container'
        }

        It 'refuses when a process holds a needed port and names it' {
            Mock -ModuleName $script:M Get-OctoMoveListener { @('node (pid 9)') } -ParameterFilter { $Port -eq 5672 }
            Invoke-Move @{ Execute = $true } | Should -Match 'Refused[\s\S]*host port 5672 is held by process node \(pid 9\)'
        }

        It 'refuses when a needed port cannot be bound though nobody holds it' {
            $global:Fake.reserved = @(26443)
            Invoke-Move @{ Execute = $true } | Should -Match 'Refused[\s\S]*host port 26443 is held by no process that can be named .*excluded port range'
        }

        It 'refuses without enough space in the Docker engine' {
            $global:Fake.freeBytes = 11GB
            Invoke-Move @{ Execute = $true } | Should -Match 'Refused[\s\S]*Docker engine has 11.0 GB free, the copy needs 16.0 GB'
        }

        It 'refuses without enough space on the drive behind Docker Desktop' {
            Mock -ModuleName $script:M Get-OctoMoveHostDrive { [pscustomobject]@{ Name = 'C:\'; Free = 3GB } }
            Invoke-Move @{ Execute = $true } | Should -Match 'Refused[\s\S]*drive C:\\, .* has 3.0 GB free'
        }

        It 'refuses when the databases of a running node cannot be read' {
            $global:Fake.failOn = 'get statefulsets'
            Invoke-Move @{ Execute = $true } | Should -Match 'Reading the databases in kind-control-plane failed: simulated failure'
        }

        It 'refuses when the image kind created the node from is gone, and names the remedy' {
            $global:Fake.images.Clear()
            Invoke-Move @{ Execute = $true } | Should -Match 'image kind created kind-control-plane from is gone.*Pull the same kindest/node image again'
        }

        It 'refuses a cluster with a second node' {
            $global:Fake.containers['kind-worker'] = New-FakeNode
            Invoke-Move @{ Execute = $true } | Should -Match 'Only a cluster with the one node kind-control-plane can be moved'
        }

        It 'refuses before it stops anything when the name <_> is taken' -ForEach @('kind-control-plane-original', 'kind-control-plane-port-move-copy') {
            $global:Fake.containers[$_] = New-FakeNode
            $global:Fake.containers[$_].labels = @{}
            Invoke-Move @{ Execute = $true } | Should -Match "Refused[\s\S]*a container $_ exists already"
        }

        It 'refuses a container of that name that is not its own keeper' {
            $global:Fake.containers['kind-control-plane-before-port-move'] = New-FakeNode
            Invoke-Move @{ Execute = $true } | Should -Match 'was not created by this cmdlet'
        }
    }

    Context 'the move' {
        It 'does the steps in the order that keeps a way back' {
            $text = Invoke-Move @{ Execute = $true }
            $text | Should -Match "The cluster 'kind' runs on API port 26443"
            $steps = @(Get-FakeChange | ForEach-Object {
                    switch -Regex ($_) {
                        'create .*--name kind-control-plane-before-port-move' { 'keeper'; break }
                        'scale \S+ --replicas=0' { 'down'; break }
                        'scale \S+ --replicas=1' { 'up'; break }
                        'create .*--name kind-control-plane ' { 'create'; break }
                        'tar ' { 'copy'; break }
                        'set-cluster' { 'kubeconfig'; break }
                        '^docker (volume create|\w+)' { $Matches[1] }
                    }
                })
            $steps -join ' ' | Should -Be 'keeper down down stop commit volume create copy rename create start up up kubeconfig rm'
        }

        It 'compares the copy before it gives up the old node' {
            $null = Invoke-Move @{ Execute = $true }
            $calls = $global:Fake.calls
            $calls.FindLastIndex([Predicate[string]] { $args[0] -match 'sha256sum' }) | Should -BeLessThan $calls.FindIndex([Predicate[string]] { $args[0] -match '^docker rename' })
            $calls.FindIndex([Predicate[string]] { $args[0] -match 'tar ' }) | Should -BeLessThan $calls.FindIndex([Predicate[string]] { $args[0] -match 'sha256sum' })
        }

        It 'runs the cluster on the copy, with the databases and the kubeconfig entry restored' {
            $null = Invoke-Move @{ Execute = $true }
            Get-FakeCluster | Should -Match '^running kind-control-plane-var-\d+ 26443 1,1 https://127\.0\.0\.1:26443$'
        }

        It 'never deletes the old volume and names the commands for it' {
            $text = Invoke-Move @{ Execute = $true }
            $global:Fake.volumes | Should -Contain 'oldvolume'
            $global:Fake.calls -match 'volume rm|rm .*(-v|--volumes)\b' | Should -BeNullOrEmpty
            $text | Should -Match 'docker rm kind-control-plane-before-port-move; docker volume rm oldvolume'
        }

        It 'keeps the old volume in a container without the kind label, and never starts it' {
            $null = Invoke-Move @{ Execute = $true }
            $keeper = $global:Fake.containers['kind-control-plane-before-port-move']
            $keeper.volume | Should -Be 'oldvolume'
            $keeper.state | Should -Be 'created'
            $keeper.labels.Keys | Should -Not -Contain 'io.x-k8s.kind.cluster'
            ($global:Fake.calls -match '--name kind-control-plane-before-port-move')[0] | Should -Match 'sha256:base$' -Because 'the committed image carries the kind label'
        }

        It 'keeps the kind label away from the keeper also after a way back and a second move' {
            $null = Invoke-Move @{ Execute = $true }
            $null = Invoke-Move @{ Undo = $true; Execute = $true }
            Invoke-Move @{ Execute = $true } | Should -Match 'runs on API port 26443'
            $global:Fake.containers['kind-control-plane-before-port-move'].labels.Keys | Should -Not -Contain 'io.x-k8s.kind.cluster'
        }

        It 'warns of the prune commands that delete the way back' {
            Invoke-Move @{ Execute = $true } | Should -Match "'docker system prune' and 'docker container prune' delete the container kind-control-plane-before-port-move"
        }

        It 'names a port other than the fixed one in the command to repeat' {
            Invoke-Move @{ ApiPort = 26500 } | Should -Match 'Move-OctoKubernetesApiPort -ClusterName kind -ApiPort 26500 -Execute'
        }

        It 'never pushes the image with the cluster keys and says that it holds them' {
            $text = Invoke-Move @{ Execute = $true }
            $global:Fake.calls -match 'push' | Should -BeNullOrEmpty
            $text | Should -Match "image localhost/octo-kind-node:kind-\d+ contains the cluster's keys"
        }

        It 'writes to the given kubeconfig only' {
            $file = Join-Path $TestDrive "it's.config"
            Set-Content $file ''
            $text = Invoke-Move @{ Execute = $true; KubeconfigPath = $file }
            $global:Fake.kubeFile | Should -Be $file
            $global:Fake.calls -match '^kubectl' -notmatch '--kubeconfig' | Should -BeNullOrEmpty
            $text | Should -Match ([regex]::Escape("-KubeconfigPath '$($file.Replace("'", "''"))' -Undo -Execute"))
        }

        It 'creates no kubeconfig entry where there was none' {
            $global:Fake.kubeServer = ''
            Invoke-Move @{ Execute = $true } | Should -Match "runs on API port 26443"
            $global:Fake.calls -match 'set-cluster' | Should -BeNullOrEmpty
        }

        It 'moves a stopped cluster without asking its API server first' {
            $global:Fake.containers['kind-control-plane'].state = 'exited'
            Invoke-Move @{ Execute = $true } | Should -Match "runs on API port 26443"
            $global:Fake.calls -match 'scale' | Should -BeNullOrEmpty
        }

        It 'does nothing for a cluster on the fixed port' {
            $global:Fake.containers['kind-control-plane'] = New-FakeNode -ApiPort 26443
            Invoke-Move @{ Execute = $true } | Should -Match 'already uses port 26443; nothing to do'
            Get-FakeChange | Should -BeNullOrEmpty
        }

        It 'says after a finished move how to go back and does nothing more' {
            $null = Invoke-Move @{ Execute = $true }
            $global:Fake.calls.Clear()
            Invoke-Move @{ Execute = $true } | Should -Match 'was moved already[\s\S]*-Undo -Execute'
            Get-FakeChange | Should -BeNullOrEmpty
        }
    }

    Context 'an abort' {
        BeforeDiscovery {
            $aborts = @(
                @{ At = 'the keeper'; Pattern = 'create .*before-port-move'; NoKeeper = $true }
                @{ At = 'scaling down'; Pattern = 'scale statefulset/mongodb --replicas=0' }
                @{ At = 'stopping the node'; Pattern = '^docker stop' }
                @{ At = 'the commit'; Pattern = '^docker commit' }
                @{ At = 'the volume'; Pattern = '^docker volume create' }
                @{ At = 'the copy'; Pattern = 'tar ' }
                @{ At = 'reading the copy'; Pattern = 'sha256sum' }
                @{ At = 'the rename'; Pattern = '^docker rename kind-control-plane kind-control-plane-original' }
                @{ At = 'creating the new node'; Pattern = 'create .*--name kind-control-plane .*:26443:' }
                @{ At = 'scaling up'; Pattern = 'scale statefulset/mongodb --replicas=1' }
                @{ At = 'the kubeconfig'; Pattern = 'set-cluster .*26443' }
                @{ At = 'removing the old container'; Pattern = '^docker rm kind-control-plane-original' }
            )
        }

        It 'at <At> names the command that brings the old cluster back, and it does' -ForEach $aborts {
            $global:Fake.failOn = $Pattern
            $text = Invoke-Move @{ Execute = $true }
            $text | Should -Match 'simulated failure'
            $text | Should -Match 'The move did not finish. Bring the old cluster back with: Move-OctoKubernetesApiPort -ClusterName kind -Undo -Execute'
            $global:Fake.volumes | Should -Contain 'oldvolume'
            $global:Fake.failOn = $null
            if ($NoKeeper) { Get-FakeCluster | Should -Be $script:OldCluster -Because 'nothing had changed yet'; return }
            Invoke-Move @{ Execute = $true } | Should -Match "did not finish. Bring the old cluster back first"
            Invoke-Move @{ Undo = $true; Execute = $true } | Should -Match "The old cluster 'kind' runs again on API port 64082"
            Get-FakeCluster | Should -Be $script:OldCluster
            $global:Fake.containers.Keys | Should -Be @('kind-control-plane')
            $global:Fake.volumes | Should -Contain 'oldvolume'
        }

        It 'at <At> brings the old cluster back on the fixed port when Windows reserves the old one' -ForEach ($aborts | Where-Object { -not $_.NoKeeper }) {
            # As on a machine that needs the move: the node runs, but Docker would not start it again.
            $global:Fake.reserved = @(64082)
            $global:Fake.failOn = $Pattern
            $null = Invoke-Move @{ Execute = $true }
            $running = $global:Fake.containers['kind-control-plane'].state -eq 'running' -and $global:Fake.containers['kind-control-plane'].volume -eq 'oldvolume'
            $global:Fake.failOn = $null
            Invoke-Move @{ Undo = $true; Execute = $true } | Should -Match "The old cluster 'kind' runs again"
            Get-FakeCluster | Should -Be $(if ($running) { $script:OldCluster } else { 'running oldvolume 26443 1,1 https://127.0.0.1:26443' })
            $global:Fake.containers.Keys | Should -Be @('kind-control-plane')
            $global:Fake.volumes | Should -Contain 'oldvolume'
        }

        It 'in the copy leaves no copying container behind after the way back' {
            $global:Fake.failOn = 'tar '
            $null = Invoke-Move @{ Execute = $true }
            $global:Fake.failOn = $null
            # A killed cmdlet: the container it started copies on.
            $global:Fake.containers['kind-control-plane-port-move-copy'] = New-FakeNode
            $null = Invoke-Move @{ Undo = $true; Execute = $true }
            $global:Fake.containers.Keys | Should -Be @('kind-control-plane')
        }

        It 'because the copy differs keeps the old node' {
            $global:Fake.copyHash = 'b' * 64
            Invoke-Move @{ Execute = $true } | Should -Match 'The copy differs from the original'
            $global:Fake.calls -match '^docker rename' | Should -BeNullOrEmpty
        }

        It 'because Docker did not publish the ports keeps the old container' {
            Mock -ModuleName $script:M Get-OctoKindHostPortStatus { [pscustomobject]@{ reason = 'Docker published none of the 3 host ports'; nextStep = 'Restart' } }
            Invoke-Move @{ Execute = $true } | Should -Match 'Docker published none'
            $global:Fake.containers.Keys | Should -Contain 'kind-control-plane-original'
        }
    }

    Context 'the way back' {
        It 'after a finished move recreates the old node on the original volume and keeps the copy' {
            $null = Invoke-Move @{ Execute = $true }
            $text = Invoke-Move @{ Undo = $true; Execute = $true }
            Get-FakeCluster | Should -Be $script:OldCluster
            $text | Should -Match 'Delete the copy .*docker volume rm kind-control-plane-var-\d+'
            $global:Fake.volumes | Should -HaveCount 2
            $global:Fake.containers.Keys | Should -Be @('kind-control-plane')
            $global:Fake.containers['kind-control-plane'].labels['io.x-k8s.kind.cluster'] | Should -Be 'kind'
        }

        It 'stops the databases of the moved node before it removes it' {
            $null = Invoke-Move @{ Execute = $true }
            $global:Fake.calls.Clear()
            $null = Invoke-Move @{ Undo = $true; Execute = $true }
            (Get-FakeChange)[0..2] -join '|' | Should -Match 'replicas=0\|.*replicas=0\|docker stop'
        }

        It 'changes nothing without -Execute' {
            $null = Invoke-Move @{ Execute = $true }
            $global:Fake.calls.Clear()
            Invoke-Move @{ Undo = $true } | Should -Match 'stop and remove the new kind-control-plane[\s\S]*Nothing was changed'
            Get-FakeChange | Should -BeNullOrEmpty
        }

        It 'refuses while something is connected to the moved cluster' {
            $null = Invoke-Move @{ Execute = $true }
            $global:Fake.calls.Clear()
            Mock -ModuleName $script:M Get-OctoMoveClient { @('dotnet (pid 42) on 27017') }
            Invoke-Move @{ Undo = $true; Execute = $true } | Should -Match 'Refused[\s\S]*dotnet \(pid 42\)'
            Get-FakeChange | Should -BeNullOrEmpty
        }

        It 'refuses before it removes the moved node when the image of the old one is gone' {
            $null = Invoke-Move @{ Execute = $true }
            $global:Fake.images.Clear()
            $global:Fake.calls.Clear()
            Invoke-Move @{ Undo = $true; Execute = $true } | Should -Match 'Looking for the image .* failed'
            Get-FakeChange | Should -BeNullOrEmpty
        }

        It 'uses the fixed port on the original volume when Windows reserves the old API port' {
            $null = Invoke-Move @{ Execute = $true }
            $global:Fake.reserved = @(64082)
            Invoke-Move @{ Undo = $true; Execute = $true } | Should -Match 'Host port 64082 of the old cluster cannot be used now'
            Get-FakeCluster | Should -Be 'running oldvolume 26443 1,1 https://127.0.0.1:26443'
        }

        It 'can be repeated at every step of the way back on another port' -ForEach @('^docker rename', '^docker commit', 'create .*--name kind-control-plane ', '^docker start', 'replicas=1', 'set-cluster', '^docker rm kind-control-plane-original', '^docker rm kind-control-plane-before') {
            $global:Fake.failOn = '^docker commit'
            $null = Invoke-Move @{ Execute = $true }
            $global:Fake.reserved = @(64082)
            $global:Fake.failOn = $_
            Invoke-Move @{ Undo = $true; Execute = $true } | Should -Match 'The way back did not finish'
            $global:Fake.failOn = $null
            Invoke-Move @{ Undo = $true; Execute = $true } | Should -Match 'runs again on API port 26443'
            Get-FakeCluster | Should -Be 'running oldvolume 26443 1,1 https://127.0.0.1:26443'
            $global:Fake.containers.Keys | Should -Be @('kind-control-plane')
        }

        It 'refuses when another reserved port keeps the old cluster from starting' {
            $null = Invoke-Move @{ Execute = $true }
            $global:Fake.containers['kind-control-plane'].state = 'exited'
            $global:Fake.reserved = @(27017)
            $global:Fake.calls.Clear()
            Invoke-Move @{ Undo = $true; Execute = $true } | Should -Match 'Refused[\s\S]*host port 27017 is held by no process'
            Get-FakeChange | Should -BeNullOrEmpty
        }

        It 'can be repeated when it is aborted itself' {
            $null = Invoke-Move @{ Execute = $true }
            $global:Fake.failOn = 'create .*--name kind-control-plane '
            Invoke-Move @{ Undo = $true; Execute = $true } | Should -Match 'The way back did not finish. Repeat it with'
            $global:Fake.failOn = $null
            $null = Invoke-Move @{ Undo = $true; Execute = $true }
            Get-FakeCluster | Should -Be $script:OldCluster
        }

        It 'leaves a cluster alone that uses neither volume of the move' {
            $null = Invoke-Move @{ Execute = $true }
            $global:Fake.containers['kind-control-plane'] = New-FakeNode -Volume 'another'
            $global:Fake.calls.Clear()
            Invoke-Move @{ Undo = $true; Execute = $true } | Should -Match 'uses neither volume of the move'
            Get-FakeChange | Should -BeNullOrEmpty
        }

        It 'says so when there was no move' {
            Invoke-Move @{ Undo = $true; Execute = $true } | Should -Match 'There is nothing to bring back'
        }
    }

    Context 'the volumes named at the end' {
        It 'after a move: the copy is live, the original the backup' {
            $text = Invoke-Move @{ Execute = $true }
            $text | Should -Match 'LIVE volume, .*: kind-control-plane-var-\d+\n\s+BACKUP volume, .*: oldvolume'
            $text | Should -Match 'docker volume rm oldvolume'
            Invoke-Move @{ Execute = $true } | Should -Match 'LIVE volume, .*: kind-control-plane-var-\d+\n\s+BACKUP volume, .*: oldvolume'
        }

        It 'after an abort: what runs is live, both are to be kept, and nothing is offered for deletion' {
            $global:Fake.failOn = 'set-cluster'
            Invoke-Move @{ Execute = $true } | Should -Match 'LIVE volume, the cluster runs on it now: kind-control-plane-var-\d+'
            Reset-FakeDocker
            $global:Fake.failOn = 'tar '
            Invoke-Move @{ Execute = $true } | Should -Match 'LIVE volume: none, the cluster does not run now'
        }

        It 'after an abort in which docker no longer answers' {
            InModuleScope $script:M {
                Mock Get-OctoMoveContainer { throw 'no docker' }
                $text = (Write-OctoMoveUnfinished -Names @{ Node = 'n' } -State @{ oldVolume = 'o'; newVolume = 'c' } -UndoCommand 'the command' 6>&1 | ForEach-Object { "$_" }) -join "`n"
                $text | Should -Match 'the command'
                $text | Should -Match 'o: the original'
            }
        }

        It 'after a way back (old API port reserved: <_>): the original is live and no backup, the copy is left behind' -ForEach @($false, $true) {
            $null = Invoke-Move @{ Execute = $true }
            if ($_) { $global:Fake.reserved = @(64082) }
            $text = Invoke-Move @{ Undo = $true; Execute = $true }
            $text | Should -Match 'LIVE volume, .*: oldvolume\n.*original volume.*no backup any more\.\n\s+LEFT BEHIND, not in use: the copy kind-control-plane-var-\d+'
            $text | Should -Match 'docker volume rm kind-control-plane-var-\d+'
            $text | Should -Not -Match 'docker volume rm oldvolume'
        }

        It 'after an unfinished way back: the original holds the data' {
            $null = Invoke-Move @{ Execute = $true }
            $global:Fake.failOn = '^docker start'
            Invoke-Move @{ Undo = $true; Execute = $true } | Should -Match 'The way back did not finish[\s\S]*kind-control-plane-var-\d+: the copy; what was written since a finished move is only here'
        }

        It 'when there is nothing to do: the live one and a copy an earlier way back left behind' {
            $null = Invoke-Move @{ Execute = $true }
            $global:Fake.reserved = @(64082)
            $null = Invoke-Move @{ Undo = $true; Execute = $true }
            Invoke-Move | Should -Match 'nothing to do\.\n\s+LIVE volume, .*: oldvolume\n\s+LEFT BEHIND, .*docker volume rm kind-control-plane-var-\d+'
        }

        It 'offers the image for deletion only when the node does not run from it' {
            $global:Fake.failOn = '^docker rename'
            $null = Invoke-Move @{ Execute = $true }
            $global:Fake.failOn = $null
            Invoke-Move @{ Undo = $true; Execute = $true } | Should -Match 'docker image rm localhost/octo-kind-node'
            $null = Invoke-Move @{ Execute = $true }
            $global:Fake.failOn = '^docker rm kind-control-plane-before'
            $null = Invoke-Move @{ Undo = $true; Execute = $true }
            $global:Fake.failOn = $null
            Invoke-Move @{ Undo = $true; Execute = $true } | Should -Not -Match 'docker image rm'
        }
    }

    Context 'Remove-OctoKubernetesMovedVolume (Uninstall-OctoKubernetes)' {
        It 'removes the copy, never the original volume, and names the backup' {
            $null = Invoke-Move @{ Execute = $true }
            $global:Fake.containers.Remove('kind-control-plane')
            $text = (Remove-OctoKubernetesMovedVolume -ClusterName kind 3>&1 | ForEach-Object { "$_" }) -join "`n"
            $global:Fake.volumes | Should -Be @('oldvolume')
            $text | Should -Match 'docker rm kind-control-plane-before-port-move; docker volume rm oldvolume'
        }

        It 'removes the volume of a cluster that came back from a move' {
            $null = Invoke-Move @{ Execute = $true }
            $null = Invoke-Move @{ Undo = $true; Execute = $true }
            $global:Fake.containers.Remove('kind-control-plane')
            Remove-OctoKubernetesMovedVolume -ClusterName kind -NodeVolume oldvolume 3>&1 | Should -BeNullOrEmpty
            $global:Fake.volumes | Should -BeNullOrEmpty
        }

        It 'says nothing for a cluster that was never moved' {
            Remove-OctoKubernetesMovedVolume -ClusterName kind 3>&1 | Should -BeNullOrEmpty
        }
    }
}

Describe 'the node the move creates' {
    It 'gets the settings of the old one, the new image, volume and API port' {
        InModuleScope $script:M {
            $node = New-FakeNode
            $node.hostConfig.Memory = 8GB
            $node.hostConfig.MemorySwap = -1
            $node.hostConfig.Sysctls = @{ 'net.ipv6.conf.all.disable_ipv6' = '0' }
            $node.hostConfig.PortBindings['30080/tcp'] = @(@{ HostIp = '::1'; HostPort = '80' })
            $arguments = Get-OctoMoveCreateArguments -Container ($node | ConvertTo-Json -Depth 8 | ConvertFrom-Json) -Name 'n' -Image 'i:1' -Volume 'v' -ApiPort 26443
            $text = $arguments -join ' '
            foreach ($part in @('create --name n --hostname kind-control-plane --network kind --tty --privileged --init=false --cgroupns=private --restart=on-failure:1',
                    '--memory=8589934592 --memory-swap=-1', '--security-opt seccomp=unconfined', '--sysctl net.ipv6.conf.all.disable_ipv6=0', '--tmpfs /run --tmpfs /tmp',
                    '--label io.x-k8s.kind.cluster=kind', '--volume /lib/modules:/lib/modules:ro --volume v:/var', '--publish 127.0.0.1:26443:6443/tcp',
                    '--publish 127.0.0.1:27017:30017/tcp', '--publish 0.0.0.0:5672:30672/tcp', '--publish [::1]:80:30080/tcp')) {
                $text | Should -Match ([regex]::Escape($part))
            }
            $arguments[-1] | Should -Be 'i:1'
        }
    }

    It 'replaces the named volume of an earlier move' {
        InModuleScope $script:M {
            $node = New-FakeNode
            $node.hostConfig.Binds = @('first:/var', '/lib/modules:/lib/modules:ro')
            $text = (Get-OctoMoveCreateArguments -Container ($node | ConvertTo-Json -Depth 8 | ConvertFrom-Json) -Name 'n' -Image 'i' -Volume 'second' -ApiPort 1) -join ' '
            $text | Should -Not -Match 'first:/var'
            $text | Should -Match 'second:/var'
        }
    }

    It 'names a setting that got lost, and takes null, empty and 0 as the same' {
        InModuleScope $script:M {
            $old = @{ hostConfig = @{ Devices = $null; ShmSize = 1; PidsLimit = 5; PortBindings = 1 } } | ConvertTo-Json -Depth 5 | ConvertFrom-Json
            $new = @{ hostConfig = @{ Devices = @(); ShmSize = 1; PidsLimit = 0; PortBindings = 2 } } | ConvertTo-Json -Depth 5 | ConvertFrom-Json
            Get-OctoMoveLostSetting -Old $old -New $new | Should -Be 'PidsLimit'
        }
    }
}

Describe 'who uses a port' {
    It 'reads listeners and connections of lsof' {
        InModuleScope $script:M {
            $rows = @(ConvertFrom-OctoMoveLsof -Text "p12`ncmongosh`nf3`nn127.0.0.1:50000->127.0.0.1:27017`nn[::1]:50001->[::1]:27017`np13`ncnode`n")
            $rows | Should -HaveCount 3
            "$($rows[0].Name) $($rows[0].Id) $($rows[0].Connection)" | Should -Be 'mongosh 12 127.0.0.1:50000->127.0.0.1:27017'
            "$($rows[2].Name) $($rows[2].Id) $($rows[2].Connection)" | Should -Be 'node 13 '
        }
    }

    It 'finds a real listener and a real client by process' -Skip:(-not $IsWindows) {
        InModuleScope $script:M {
            $listener = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Loopback, 0)
            $listener.Start()
            $port = $listener.LocalEndpoint.Port
            $client = [System.Net.Sockets.TcpClient]::new('127.0.0.1', $port)
            try {
                Get-OctoMoveListener -Port $port | Should -Match "\(pid $PID\)"
                Get-OctoMoveClient -Ports @($port) | Should -Match "\(pid $PID\) on $port"
                Test-OctoMovePortBindable -Port $port | Should -BeFalse
            }
            finally { $client.Dispose(); $listener.Stop() }
            Test-OctoMovePortBindable -Port $port | Should -BeTrue
        }
    }

    It 'does not take the infrastructure stacks as users of a cluster on other ports' {
        InModuleScope $script:M {
            Mock Get-OctoMoveDaemonStack { @('default') }
            Mock Get-OctoMoveListener { @('x (pid 1)') }
            Mock Get-OctoMoveClient { @() }
            $node = New-FakeNode
            $node.hostConfig.PortBindings['30017/tcp'][0].HostPort = '26017'
            Get-OctoMoveRunningStack -Container ($node | ConvertTo-Json -Depth 8 | ConvertFrom-Json) | Should -BeNullOrEmpty
        }
    }
}
