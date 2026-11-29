#Requires -Modules Pester
<#
    Pester tests for the job host handling of Start-Octo (AB#9925): every service job reports its host process, the
    poll treats a job whose host ended as ended, the stop never calls a stop on such a job and limits every other
    stop in time, and on Windows the processes a dead host started are ended.

    Real Start-Job jobs in the shape of Start-Service run a stand-in service: a child pwsh that listens on a loopback
    port the OS picked as free. A job whose host was killed is never left in this Pester process (PowerShell waits
    about 60 s at its exit for such a job): every killed-host scenario runs in a child pwsh, which writes its
    observations to a file and an end marker after the module functions returned; the tests assert on those and
    then end the child and the stand-ins by their recorded process ids.

    Run:  Invoke-Pester ./tests/StartOctoJobHost.Tests.ps1
#>

BeforeAll {
    $script:ModulePath = Join-Path $PSScriptRoot '../modules/Start-Octo.psm1'
    Import-Module $script:ModulePath -Force
    $script:Pwsh = (Get-Process -Id $PID).Path

    # Stand-in service: listens on a loopback port and writes its process id and the port to its output.
    $script:ListenerPath = Join-Path $TestDrive 'listener.ps1'
    Set-Content -Path $script:ListenerPath -Value @'
$listener = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Loopback, 0)
$listener.Start()
"listening $PID $($listener.LocalEndpoint.Port)"
while ($true) { Start-Sleep -Seconds 1 }
'@

    # Starts a stand-in service job through Start-OctoServiceJob with the script block of Start-Service; dot-sourced
    # in the module scope of this process and of the scenario child.
    $script:StandInPath = Join-Path $TestDrive 'standin.ps1'
    Set-Content -Path $script:StandInPath -Value @'
function Start-StandInJob([string]$Name, [string]$Pwsh, [string]$ListenerPath, [string]$WorkDir) {
    $log = Join-Path $WorkDir "$Name.log"
    $arguments = @($WorkDir, $log, 'Development', '-NoProfile', '-File', $ListenerPath)
    $job = Start-OctoServiceJob -ScriptBlock { Set-Location $args[0]; $env:ASPNETCORE_ENVIRONMENT = $args[2]; $localArgs = $args | Select-Object -Skip 3; & "$input" $localArgs 2>&1 >> $args[1] } -InputObject $Pwsh -ArgumentList $arguments -Name $Name
    $watch = [System.Diagnostics.Stopwatch]::StartNew()
    while ($watch.Elapsed.TotalSeconds -lt 60) {
        $jobHost = Get-OctoJobHost -Job $job
        $line = if (Test-Path $log) { @(Get-Content $log) -match '^listening ' | Select-Object -First 1 }
        if ($jobHost -and $line) {
            $parts = "$line".Split(' ')
            return [pscustomobject]@{ Name = $Name; Job = $job; HostId = $jobHost.ProcessId; StandInId = [int]$parts[1]; Port = [int]$parts[2]; Log = $log }
        }
        Start-Sleep -Milliseconds 100
    }
    throw "Stand-in job $Name did not report its host and port within 60 s (state $($job.State))"
}
'@

    function script:Test-PortListening([int]$Port) {
        $client = [System.Net.Sockets.TcpClient]::new()
        try { return ($client.ConnectAsync('127.0.0.1', $Port).Wait(1000) -and $client.Connected) }
        catch { return $false }
        finally { $client.Dispose() }
    }

    # Waits up to -Seconds for a process to end and its port to close; $true when both happened.
    function script:Wait-ProcessAndPortGone([int]$ProcessId, [int]$Port, [int]$Seconds = 15) {
        $watch = [System.Diagnostics.Stopwatch]::StartNew()
        while ($watch.Elapsed.TotalSeconds -lt $Seconds) {
            if (-not (Get-Process -Id $ProcessId -ErrorAction SilentlyContinue) -and -not (Test-PortListening $Port)) { return $true }
            Start-Sleep -Milliseconds 200
        }
        return $false
    }

    # Ends only processes this file started: id and start time as recorded when they were started. The scenario child
    # records start times read in its own process; on Linux two processes can read a start time differently (each
    # caches the boot time), so a match within 2 s counts.
    function script:Stop-RecordedProcess([string]$OwnedPath) {
        if (-not (Test-Path $OwnedPath)) { return }
        foreach ($line in Get-Content $OwnedPath) {
            $id, $ticks = $line.Split(' ')
            $process = Get-Process -Id ([int]$id) -ErrorAction SilentlyContinue
            if ($process -and [math]::Abs($process.StartTime.ToUniversalTime().Ticks - [long]$ticks) -le 2 * [TimeSpan]::TicksPerSecond) {
                Stop-Process -Id $process.Id -Force -ErrorAction SilentlyContinue
            }
        }
    }

    # Job types whose StopJob() blocks until released (at most 20 s) or throws, and whose state a test sets.
    if (-not ('OctoTestStateJob' -as [type])) {
        Add-Type -TypeDefinition @'
using System;
using System.Management.Automation;
using System.Threading;
public class OctoTestBlockingStopJob : Job
{
    public readonly ManualResetEventSlim Release = new ManualResetEventSlim(false);
    public OctoTestBlockingStopJob(string name) : base("Start-Sleep 300", name) { SetJobState(JobState.Running); }
    public override void StopJob() { Release.Wait(TimeSpan.FromSeconds(20)); SetJobState(JobState.Stopped); }
    public override bool HasMoreData { get { return false; } }
    public override string Location { get { return "test"; } }
    public override string StatusMessage { get { return ""; } }
}
public class OctoTestThrowingStopJob : Job
{
    public OctoTestThrowingStopJob(string name) : base("Start-Sleep 300", name) { SetJobState(JobState.Running); }
    public override void StopJob() { throw new InvalidOperationException("stop failed on purpose"); }
    public override bool HasMoreData { get { return false; } }
    public override string Location { get { return "test"; } }
    public override string StatusMessage { get { return ""; } }
}
public class OctoTestStateJob : Job
{
    public OctoTestStateJob(string name) : base("Start-Sleep 300", name) { SetJobState(JobState.Running); }
    public void SetState(JobState state) { SetJobState(state); }
    public override void StopJob() { }
    public override bool HasMoreData { get { return false; } }
    public override string Location { get { return "test"; } }
    public override string StatusMessage { get { return ""; } }
}
'@
    }

    function script:Add-RecordedProcess([string]$OwnedPath, [int]$ProcessId) {
        $process = Get-Process -Id $ProcessId -ErrorAction SilentlyContinue
        if ($process) { Add-Content -Path $OwnedPath -Value "$ProcessId $($process.StartTime.ToUniversalTime().Ticks)" }
    }
}

Describe 'Start-Octo starts every service job through Start-OctoServiceJob' {
    It 'has no plain Start-Job left in Start-Octo and uses the helper at the three start sites' {
        $definition = (Get-Command Start-Octo).ScriptBlock.Ast
        $commands = @($definition.FindAll({ param($a) $a -is [System.Management.Automation.Language.CommandAst] }, $true) | ForEach-Object { $_.GetCommandName() })
        $commands | Should -Not -Contain 'Start-Job'
        @($commands | Where-Object { $_ -eq 'Start-OctoServiceJob' }).Count | Should -Be 3
    }

    It 'judges a service job in both start waits by the same check as the poll' {
        $definition = (Get-Command Start-Octo).ScriptBlock.Ast
        $waits = @($definition.FindAll({ param($a) $a -is [System.Management.Automation.Language.CommandAst] -and $a.GetCommandName() -eq 'Wait-OctoServicePort' }, $true))
        $waits.Count | Should -Be 2
        foreach ($wait in $waits) { $wait.Extent.Text | Should -Match '-IsRunning \(Get-OctoServiceJobRunningCheck -Job \$\w+\)' }
    }

    It 'refuses a script block with a using statement' {
        { InModuleScope Start-Octo { Start-OctoServiceJob -Name 'Using' -ScriptBlock ([scriptblock]::Create("using namespace System.Text`n'x'")) } } |
            Should -Throw '*without using statements*'
    }

    It 'keeps the text of a script block created from text that starts with { and ends with }' {
        $job = InModuleScope Start-Octo { Start-OctoServiceJob -Name 'FromText' -ScriptBlock ([scriptblock]::Create('{ "outer" } | Out-Null; & { "inner" }')) }
        try {
            Wait-Job -Job $job -Timeout 30 | Out-Null
            $job.State | Should -Be 'Completed'
            Receive-Job -Job $job | Should -Be 'inner'
        }
        finally { Remove-Job -Job $job -Force }
    }
}

Describe 'The three job shapes of Start-Octo through Start-OctoServiceJob' {
    BeforeAll {
        $script:ShapeDir = Join-Path $TestDrive 'shapes'
        New-Item -ItemType Directory -Path $script:ShapeDir | Out-Null
        $script:ShapeOwned = Join-Path $script:ShapeDir 'owned.txt'
        # Native program of the Start-Service shape: writes its process id and arguments, then runs on.
        $echoArgs = Join-Path $script:ShapeDir 'echo-args.ps1'
        Set-Content -Path $echoArgs -Value @'
"pid $PID"
"args $($args -join ',')"
while ($true) { Start-Sleep -Seconds 1 }
'@
        # Custom start script (octo-start.ps1) of the custom start script shape.
        $startScript = Join-Path $script:ShapeDir 'octo-start.ps1'
        Set-Content -Path $startScript -Value @'
param([string]$configuration)
"configuration $configuration"
while ($true) { Start-Sleep -Seconds 1 }
'@
        $script:ShapeLogs = @{
            Service    = Join-Path $script:ShapeDir 'service.log'
            Simulation = Join-Path $script:ShapeDir 'simulation.log'
            Custom     = Join-Path $script:ShapeDir 'custom.log'
        }
        $script:ShapeJobs = InModuleScope Start-Octo -Parameters @{ pwsh = $script:Pwsh; dir = $script:ShapeDir; echoArgs = $echoArgs; startScript = $startScript; logs = $script:ShapeLogs } {
            param($pwsh, $dir, $echoArgs, $startScript, $logs)
            @{
                # Start-Service: $args and $input, as at its Start-Job site.
                Service    = Start-OctoServiceJob -ScriptBlock { Set-Location $args[0]; $env:ASPNETCORE_ENVIRONMENT = $args[2]; $localArgs = $args | Select-Object -Skip 3; & "$input" $localArgs 2>&1 >> $args[1] } -InputObject $pwsh -ArgumentList @($dir, $logs.Service, 'Development', '-NoProfile', '-File', $echoArgs, 'first', 'second') -Name 'ShapeService'
                # SimulationAdapter: a param block with four arguments; a non-native line in place of dotnet.
                Simulation = Start-OctoServiceJob -ScriptBlock {
                    param($workDir, $logPath, $tenantId, $adapterId)
                    # A comment of the body stays in the job.
                    Set-Location $workDir
                    $env:ASPNETCORE_ENVIRONMENT = "Development"
                    "tenant $tenantId adapter $adapterId dir $((Get-Location).Path)" 2>&1 >> $logPath
                    while ($true) { Start-Sleep -Seconds 1 }
                } -ArgumentList $dir, $logs.Simulation, 'meshtest', '65d5c447b420da3fb12381bc' -Name 'ShapeSimulation'
                # Custom start script: a param block with three arguments, verbatim from its Start-Job site.
                Custom     = Start-OctoServiceJob -ScriptBlock {
                    param($scriptPath, $config, $logPath)
                    & $scriptPath -configuration $config 2>&1 >> $logPath
                } -ArgumentList $startScript, 'DebugL', $logs.Custom -Name 'ShapeCustom'
            }
        }
        $watch = [System.Diagnostics.Stopwatch]::StartNew()
        $script:ShapeHosts = @{}
        while ($watch.Elapsed.TotalSeconds -lt 60) {
            foreach ($key in @($script:ShapeJobs.Keys)) {
                if (-not $script:ShapeHosts[$key]) {
                    $script:ShapeHosts[$key] = InModuleScope Start-Octo -Parameters @{ job = $script:ShapeJobs[$key] } { param($job) Get-OctoJobHost -Job $job }
                }
            }
            $logsReady = @($script:ShapeLogs.Values | Where-Object { (Test-Path $_) -and (Get-Content $_ -Raw) -match '\S' }).Count -eq 3
            $serviceReady = (Test-Path $script:ShapeLogs.Service) -and (@(Get-Content $script:ShapeLogs.Service) -match '^args ').Count -gt 0
            if (@($script:ShapeHosts.Values | Where-Object { $_ }).Count -eq 3 -and $logsReady -and $serviceReady) { break }
            Start-Sleep -Milliseconds 100
        }
        foreach ($jobHost in $script:ShapeHosts.Values) { if ($jobHost) { Add-RecordedProcess $script:ShapeOwned $jobHost.ProcessId } }
        $servicePid = @(Get-Content $script:ShapeLogs.Service -ErrorAction SilentlyContinue) -match '^pid ' | Select-Object -First 1
        if ($servicePid) { Add-RecordedProcess $script:ShapeOwned ([int]("$servicePid".Split(' ')[1])) }
    }
    AfterAll {
        foreach ($job in $script:ShapeJobs.Values) {
            if ($job.State -eq 'Running') { $job.StopJob() }
            Remove-Job -Job $job -Force -ErrorAction SilentlyContinue
        }
        Stop-RecordedProcess $script:ShapeOwned
    }

    It 'runs the Start-Service shape ($args, $input) with its arguments, its host report and no error' {
        @(Get-Content $script:ShapeLogs.Service) | Should -Contain 'args first,second'
        $script:ShapeHosts.Service.ProcessId | Should -Not -BeNullOrEmpty
        $script:ShapeHosts.Service.ProcessId | Should -Not -Be $PID
        "$($script:ShapeJobs.Service.ChildJobs[0].Error)" | Should -BeNullOrEmpty
        $script:ShapeJobs.Service.ChildJobs[0].Error.Count | Should -Be 0
        $script:ShapeJobs.Service.State | Should -Be 'Running'
    }

    It 'runs the SimulationAdapter shape (param block, four arguments) with its arguments, its host report and no error' {
        @(Get-Content $script:ShapeLogs.Simulation) | Should -Contain "tenant meshtest adapter 65d5c447b420da3fb12381bc dir $((Get-Item $script:ShapeDir).FullName)"
        $script:ShapeHosts.Simulation.ProcessId | Should -Not -BeNullOrEmpty
        $script:ShapeHosts.Simulation.ProcessId | Should -Not -Be $PID
        "$($script:ShapeJobs.Simulation.ChildJobs[0].Error)" | Should -BeNullOrEmpty
        $script:ShapeJobs.Simulation.ChildJobs[0].Error.Count | Should -Be 0
        $script:ShapeJobs.Simulation.State | Should -Be 'Running'
    }

    It 'runs the custom start script shape (param block, three arguments) with its arguments, its host report and no error' {
        @(Get-Content $script:ShapeLogs.Custom) | Should -Contain 'configuration DebugL'
        $script:ShapeHosts.Custom.ProcessId | Should -Not -BeNullOrEmpty
        $script:ShapeHosts.Custom.ProcessId | Should -Not -Be $PID
        "$($script:ShapeJobs.Custom.ChildJobs[0].Error)" | Should -BeNullOrEmpty
        $script:ShapeJobs.Custom.ChildJobs[0].Error.Count | Should -Be 0
        $script:ShapeJobs.Custom.State | Should -Be 'Running'
    }
}

Describe 'Host identity of a service job' {
    It 'judges a process that only reuses the host''s id (another start time) as not the host' {
        $me = Get-Process -Id $PID
        $result = InModuleScope Start-Octo -Parameters @{ id = $PID; start = $me.StartTime.ToUniversalTime() } {
            param($id, $start)
            [pscustomobject]@{
                Same     = Test-OctoJobHostAlive -JobHost ([pscustomobject]@{ ProcessId = $id; StartTimeUtc = $start })
                Reused   = Test-OctoJobHostAlive -JobHost ([pscustomobject]@{ ProcessId = $id; StartTimeUtc = $start.AddMinutes(-5) })
                NotThere = Test-OctoJobHostAlive -JobHost ([pscustomobject]@{ ProcessId = [int]::MaxValue - 1; StartTimeUtc = $start })
            }
        }
        $result.Same | Should -BeTrue
        $result.Reused | Should -BeFalse
        $result.NotThere | Should -BeFalse
    }

    It 'takes a reported process for the host only when it runs as a child of this process' {
        $result = InModuleScope Start-Octo -Parameters @{ id = $PID } {
            param($id)
            # This process is no child of itself (a reused id); the other id has no process (the host died first).
            $notChild = Resolve-OctoJobHostIdentity -ProcessId $id
            $notThere = Resolve-OctoJobHostIdentity -ProcessId ([int]::MaxValue - 1)
            [pscustomobject]@{
                NotChildStart = $notChild.StartTimeUtc; NotChildAlive = Test-OctoJobHostAlive -JobHost $notChild
                NotThereStart = $notThere.StartTimeUtc; NotThereAlive = Test-OctoJobHostAlive -JobHost $notThere
            }
        }
        $result.NotChildStart | Should -BeNullOrEmpty
        $result.NotChildAlive | Should -BeFalse
        $result.NotThereStart | Should -BeNullOrEmpty
        $result.NotThereAlive | Should -BeFalse
    }

    It 'judges a job by its state while the parent of the reported process cannot be read, and resolves the host once it can' {
        $job = InModuleScope Start-Octo { Start-OctoServiceJob -Name 'ParentUnknown' -ScriptBlock { Start-Sleep -Seconds 300 } }
        try {
            $watch = [System.Diagnostics.Stopwatch]::StartNew()
            $record = $null
            while (-not $record -and $watch.Elapsed.TotalSeconds -lt 60) {
                $record = @($job.ChildJobs[0].Information) | Where-Object { $_.Tags -contains 'OctoJobHost' } | Select-Object -First 1
                if (-not $record) { Start-Sleep -Milliseconds 100 }
            }
            $hostId = [int]("$($record.MessageData)" -replace '^Job host process ', '')
            $start = (Get-Process -Id $hostId).StartTime
            # The reported process runs, but its parent reads $null; then reading the process fails. Outside strict mode
            # a property getter that throws reads as $null, so the failure that does throw is used: the parent is this
            # process but the start time cannot be read. The mocks read their mode from AppContext data, a switch of
            # this process the mock text can see without a global variable.
            [System.AppContext]::SetData('OctoTestParentMode', 'null')
            Mock -ModuleName Start-Octo Get-Process ([scriptblock]::Create("[pscustomobject]@{ Id = $hostId; StartTime = [datetime]::new($($start.Ticks)); Parent = `$null }")) -ParameterFilter ([scriptblock]::Create("[System.AppContext]::GetData('OctoTestParentMode') -eq 'null' -and `$Id -contains $hostId"))
            Mock -ModuleName Start-Octo Get-Process ([scriptblock]::Create("[pscustomobject]@{ Id = $hostId; Parent = [pscustomobject]@{ Id = $PID }; StartTime = `$null }")) -ParameterFilter ([scriptblock]::Create("[System.AppContext]::GetData('OctoTestParentMode') -eq 'throw' -and `$Id -contains $hostId"))
            Mock -ModuleName Start-Octo Invoke-OctoJobStop { $true }
            $unknown = InModuleScope Start-Octo -Parameters @{ job = $job } {
                param($job)
                $nullParent = [pscustomobject]@{ JobHost = Get-OctoJobHost -Job $job; Running = Test-OctoServiceJobRunning -Job $job }
                [System.AppContext]::SetData('OctoTestParentMode', 'throw')
                $throwingParent = [pscustomobject]@{ JobHost = Get-OctoJobHost -Job $job; Running = Test-OctoServiceJobRunning -Job $job }
                $stop = Stop-OctoServiceJob -Jobs @($job) -StopTimeoutSeconds 10 -WaitTimeoutSeconds 1 *>&1 | ForEach-Object { "$_" }
                [pscustomobject]@{ NullParent = $nullParent; ThrowingParent = $throwingParent; Stop = @($stop) }
            }
            $unknown.NullParent.JobHost | Should -BeNullOrEmpty
            $unknown.NullParent.Running | Should -BeTrue
            $unknown.ThrowingParent.JobHost | Should -BeNullOrEmpty
            $unknown.ThrowingParent.Running | Should -BeTrue
            $unknown.Stop | Should -Contain 'Stopping job ParentUnknown'
            Should -Invoke -ModuleName Start-Octo Invoke-OctoJobStop -Times 1 -Exactly
            # Readable again: the next check resolves the host.
            [System.AppContext]::SetData('OctoTestParentMode', 'readable')
            $resolved = InModuleScope Start-Octo -Parameters @{ job = $job } { param($job) Get-OctoJobHost -Job $job }
            $resolved.ProcessId | Should -Be $hostId
            $resolved.StartTimeUtc | Should -Not -BeNullOrEmpty
        }
        finally {
            [System.AppContext]::SetData('OctoTestParentMode', $null)
            $job.StopJob()
            Remove-Job -Job $job -Force
        }
    }

    It 'keeps the host of a healthy job alive over several checks, in the poll and in the start waits' {
        $job = InModuleScope Start-Octo { Start-OctoServiceJob -Name 'StaysAlive' -ScriptBlock { Start-Sleep -Seconds 300 } }
        try {
            $checks = InModuleScope Start-Octo -Parameters @{ job = $job } {
                param($job)
                $watch = [System.Diagnostics.Stopwatch]::StartNew()
                while (-not (Get-OctoJobHost -Job $job) -and $watch.Elapsed.TotalSeconds -lt 60) { Start-Sleep -Milliseconds 100 }
                $identity = Get-OctoJobHost -Job $job
                $runs = foreach ($i in 1..5) { Test-OctoServiceJobRunning -Job $job; Start-Sleep -Milliseconds 200 }
                [pscustomobject]@{ Identity = $identity; Runs = @($runs); Check = Get-OctoServiceJobRunningCheck -Job $job }
            }
            $checks.Identity.StartTimeUtc | Should -Not -BeNullOrEmpty
            (Get-Process -Id $checks.Identity.ProcessId).Parent.Id | Should -Be $PID
            $checks.Runs | Should -Be @($true, $true, $true, $true, $true)
            # The check Start-Octo hands to Wait-OctoServicePort, called from outside the module.
            & $checks.Check | Should -BeTrue
            Mock -ModuleName Start-Octo Test-OctoJobHostGone { $true }
            & $checks.Check | Should -BeFalse
        }
        finally {
            $job.StopJob()
            Remove-Job -Job $job -Force
        }
    }

    It 'treats a Running job whose reported host id was reused by another process as ended' {
        $job = InModuleScope Start-Octo { Start-OctoServiceJob -Name 'ReusedHost' -ScriptBlock { Start-Sleep -Seconds 300 } }
        try {
            # The report names this test process with a start time five minutes before its real one.
            $reusedTicks = (Get-Process -Id $PID).StartTime.ToUniversalTime().AddMinutes(-5).Ticks
            Mock -ModuleName Start-Octo Get-OctoJobHost ([scriptblock]::Create("[pscustomobject]@{ ProcessId = $PID; StartTimeUtc = [datetime]::new($reusedTicks, [System.DateTimeKind]::Utc) }"))
            $ended = InModuleScope Start-Octo -Parameters @{ job = $job } { param($job) Get-OctoEndedServiceJob -Jobs @($job) }
            $ended.Name | Should -Be 'ReusedHost'
            $job.State | Should -Be 'Running'
        }
        finally {
            $job.StopJob()
            Remove-Job -Job $job -Force
        }
    }

    It 'judges a job whose host did not report by its state, as before' {
        $job = Start-Job -ScriptBlock { Start-Sleep -Seconds 300 } -Name 'NoReport'
        try {
            Start-Sleep -Seconds 1
            $result = InModuleScope Start-Octo -Parameters @{ job = $job } {
                param($job)
                [pscustomobject]@{ JobHost = Get-OctoJobHost -Job $job; Ended = Get-OctoEndedServiceJob -Jobs @($job) }
            }
            $result.JobHost | Should -BeNullOrEmpty
            $result.Ended | Should -BeNullOrEmpty
        }
        finally {
            $job.StopJob()
            Remove-Job -Job $job -Force
        }
    }
}

Describe 'A run in which no host process ends' {
    BeforeAll {
        $script:HealthyOwned = Join-Path $TestDrive 'healthy-owned.txt'
        $script:Healthy = InModuleScope Start-Octo -Parameters @{ helper = $script:StandInPath; pwsh = $script:Pwsh; listener = $script:ListenerPath; dir = $TestDrive } {
            param($helper, $pwsh, $listener, $dir)
            . $helper
            @(Start-StandInJob -Name 'HealthyA' -Pwsh $pwsh -ListenerPath $listener -WorkDir $dir
                Start-StandInJob -Name 'HealthyB' -Pwsh $pwsh -ListenerPath $listener -WorkDir $dir)
        }
        foreach ($standIn in $script:Healthy) {
            Add-RecordedProcess $script:HealthyOwned $standIn.HostId
            Add-RecordedProcess $script:HealthyOwned $standIn.StandInId
        }
    }
    AfterAll {
        # Stop first: ending a host before its job would leave a job with a dead host that blocks Remove-Job.
        foreach ($standIn in $script:Healthy) {
            if ($standIn.Job.State -eq 'Running') { $standIn.Job.StopJob() }
            Remove-Job -Job $standIn.Job -Force -ErrorAction SilentlyContinue
        }
        Stop-RecordedProcess $script:HealthyOwned
    }

    It 'reports the host process of each job: a running pwsh other than this one, and the service still runs' {
        foreach ($standIn in $script:Healthy) {
            $standIn.HostId | Should -Not -Be $PID
            (Get-Process -Id $standIn.HostId).ProcessName | Should -BeLike 'pwsh*'
            Test-PortListening $standIn.Port | Should -BeTrue
            $standIn.Job.ChildJobs[0].Error.Count | Should -Be 0
        }
    }

    It 'reports nothing while all jobs run, then stops every job with its service' {
        $jobs = @($script:Healthy | ForEach-Object Job)
        $ended = InModuleScope Start-Octo -Parameters @{ jobs = $jobs } { param($jobs) Get-OctoEndedServiceJob -Jobs $jobs }
        $ended | Should -BeNullOrEmpty
        $status = InModuleScope Start-Octo -Parameters @{ jobs = $jobs } { param($jobs) Write-OctoServiceJobStatus -Jobs $jobs 6>&1 | ForEach-Object { "$_" } }
        $status | Should -Be @('Status job HealthyA: Running', 'Status job HealthyB: Running')

        $stopOutput = InModuleScope Start-Octo -Parameters @{ jobs = $jobs } { param($jobs) Stop-OctoServiceJob -Jobs $jobs -StopTimeoutSeconds 30 -WaitTimeoutSeconds 30 *>&1 | ForEach-Object { "$_" } }
        $stopOutput | Should -Be @('Stopping job HealthyA', 'Stopping job HealthyB')
        foreach ($standIn in $script:Healthy) {
            $standIn.Job.State | Should -Be 'Stopped'
            Wait-ProcessAndPortGone -ProcessId $standIn.StandInId -Port $standIn.Port | Should -BeTrue
        }
    }
}

Describe 'A stop that does not return within the limit' {
    BeforeAll {
        $script:Seam = InModuleScope Start-Octo {
            $stuck = Start-OctoServiceJob -Name 'SeamStuck' -ScriptBlock { Start-Sleep -Seconds 300 }
            $healthy = Start-OctoServiceJob -Name 'SeamHealthy' -ScriptBlock { Start-Sleep -Seconds 300 }
            $watch = [System.Diagnostics.Stopwatch]::StartNew()
            while ($watch.Elapsed.TotalSeconds -lt 60 -and -not ((Get-OctoJobHost -Job $stuck) -and (Get-OctoJobHost -Job $healthy))) { Start-Sleep -Milliseconds 100 }
            [pscustomobject]@{ Stuck = $stuck; Healthy = $healthy; StuckHost = Get-OctoJobHost -Job $stuck }
        }
    }
    AfterAll {
        foreach ($job in $script:Seam.Stuck, $script:Seam.Healthy) {
            if ($job.State -eq 'Running') { $job.StopJob() }
            Remove-Job -Job $job -Force -ErrorAction SilentlyContinue
        }
    }

    It 'reports the job by name, tries to end its host, says so when the host still runs, and goes on with the next job' {
        $script:Seam.StuckHost | Should -Not -BeNullOrEmpty
        $hostId = $script:Seam.StuckHost.ProcessId
        # The seam stands in for a StopJob() that blocks; ending the host is observed, not done, so this process
        # holds no job with a dead host, and the host still running afterwards is the case of a host that cannot be
        # ended. The real end of a stuck job's host runs in the scenario child below.
        Mock -ModuleName Start-Octo Invoke-OctoJobStop { $false } -ParameterFilter { $Job.Name -eq 'SeamStuck' }
        Mock -ModuleName Start-Octo Stop-Process { }
        Mock -ModuleName Start-Octo Wait-Process { }
        Mock -ModuleName Start-Octo Stop-OctoOrphanedServiceProcess { }
        Mock -ModuleName Start-Octo Stop-OctoListedProcess { }

        $watch = [System.Diagnostics.Stopwatch]::StartNew()
        $output = InModuleScope Start-Octo -Parameters @{ jobs = @($script:Seam.Stuck, $script:Seam.Healthy) } {
            param($jobs) Stop-OctoServiceJob -Jobs $jobs -StopTimeoutSeconds 1 -WaitTimeoutSeconds 30 *>&1 | ForEach-Object { "$_" }
        }
        $watch.Stop()

        $output | Should -Contain "Job SeamStuck did not stop within 1 s; ending its host process (id $hostId)."
        $output | Should -Contain "The host process of job SeamStuck (id $hostId) could not be ended; its services may still be running."
        $output | Should -Contain 'Stopping job SeamHealthy'
        Should -Invoke -ModuleName Start-Octo Stop-Process -Times 1 -Exactly -ParameterFilter ([scriptblock]::Create("`$Id -eq $hostId -and `$Force"))
        $script:Seam.Healthy.State | Should -Be 'Stopped'
        # A host that still runs gets no clean-up (it would read as "another process runs under the id").
        Should -Invoke -ModuleName Start-Octo Stop-OctoOrphanedServiceProcess -Times 0 -Exactly
        Should -Invoke -ModuleName Start-Octo Stop-OctoListedProcess -Times 0 -Exactly
        @($output | Where-Object { $_ -like '*ended without its job*' }) | Should -BeNullOrEmpty
        # Generous: the healthy stop takes well under a second; unfixed, a blocking stop never returns.
        $watch.Elapsed.TotalSeconds | Should -BeLessThan 30
    }
}

Describe 'Stop calls that fail and jobs that failed by themselves' {
    It 'reports a stop call that throws, by job name and message' {
        $job = [OctoTestThrowingStopJob]::new('ThrowingStop')
        $output = InModuleScope Start-Octo -Parameters @{ job = $job } {
            param($job) Stop-OctoServiceJob -Jobs @($job) -StopTimeoutSeconds 10 -WaitTimeoutSeconds 1 *>&1 | ForEach-Object { "$_" }
        }
        @($output | Where-Object { $_ -like 'Stopping job ThrowingStop failed: *stop failed on purpose*' }).Count | Should -Be 1
    }

    It 'counts a Failed job as one that lost its host only with a remoting transport error while its host is gone' {
        # Only the job's own code sets a reason; the reasons are given through the seam Get-OctoJobFailureReason.
        $transport = [OctoTestStateJob]::new('Transport')
        $transport.SetState('Failed')
        $scriptError = [OctoTestStateJob]::new('ScriptError')
        $scriptError.SetState('Failed')
        $completed = [OctoTestStateJob]::new('Completed')
        $completed.SetState('Completed')
        Mock -ModuleName Start-Octo Get-OctoJobFailureReason { [System.Management.Automation.Remoting.PSRemotingTransportException]::new('The background process ended.') } -ParameterFilter { $Job.Name -in 'Transport', 'Completed' }
        Mock -ModuleName Start-Octo Get-OctoJobFailureReason { [System.Management.Automation.RuntimeException]::new('script failed') } -ParameterFilter { $Job.Name -eq 'ScriptError' }
        Mock -ModuleName Start-Octo Test-OctoJobHostGone { $true }
        $result = InModuleScope Start-Octo -Parameters @{ jobs = @($transport, $scriptError, $completed) } {
            param($jobs) $jobs | ForEach-Object { Test-OctoJobFailedByHostLoss -Job $_ }
        }
        $result | Should -Be @($true, $false, $false)
        Mock -ModuleName Start-Octo Test-OctoJobHostGone { $false }
        InModuleScope Start-Octo -Parameters @{ job = $transport } { param($job) Test-OctoJobFailedByHostLoss -Job $job } | Should -BeFalse
    }

    It 'stops a job whose script failed and gives it no clean-up' {
        $job = InModuleScope Start-Octo { Start-OctoServiceJob -Name 'ScriptFailed' -ScriptBlock { throw 'script failed on purpose' } }
        try {
            Wait-Job -Job $job -Timeout 60 | Out-Null
            $job.State | Should -Be 'Failed'
            Mock -ModuleName Start-Octo Stop-OctoOrphanedServiceProcess { }
            $output = InModuleScope Start-Octo -Parameters @{ job = $job } {
                param($job) Stop-OctoServiceJob -Jobs @($job) -StopTimeoutSeconds 10 -WaitTimeoutSeconds 10 *>&1 | ForEach-Object { "$_" }
            }
            $output | Should -Be @('Stopping job ScriptFailed')
            Should -Invoke -ModuleName Start-Octo Stop-OctoOrphanedServiceProcess -Times 0 -Exactly
        }
        finally { Remove-Job -Job $job -Force }
    }
}

Describe 'The Windows clean-up below a host that ended' -Skip:(-not $IsWindows) {
    BeforeAll {
        # Host started 30 min ago (UTC); CIM reports CreationDate in local time, as Win32_Process does.
        $script:HostStartUtc = [datetime]::SpecifyKind([datetime]::UtcNow.AddMinutes(-30), [System.DateTimeKind]::Utc)
        $script:HostId = 900001
        function script:New-CimRow([int]$Id, [int]$ParentId, [string]$Name, [double]$MinutesAfterHost) {
            [pscustomobject]@{ ProcessId = $Id; ParentProcessId = $ParentId; Name = $Name; CreationDate = $script:HostStartUtc.AddMinutes($MinutesAfterHost).ToLocalTime() }
        }
        $script:CimRows = @(
            New-CimRow 900002 $script:HostId 'older.exe' -30      # older than the host: got the id of a dead parent
            New-CimRow 900003 $script:HostId 'child.exe' 1
            New-CimRow 900004 900003 'grandchild.exe' 2
            New-CimRow 900005 900099 'unrelated.exe' 3
        )
    }

    It 'ends a newer child and its grandchild, skips a child older than the host, and compares local CreationDate in UTC' {
        $rows = $script:CimRows
        Mock -ModuleName Start-Octo Get-CimInstance { $rows }.GetNewClosure()
        Mock -ModuleName Start-Octo Get-Process { }
        Mock -ModuleName Start-Octo Stop-Process { }
        Mock -ModuleName Start-Octo Wait-Process { }
        $output = InModuleScope Start-Octo -Parameters @{ jobHost = [pscustomobject]@{ ProcessId = $script:HostId; StartTimeUtc = $script:HostStartUtc } } {
            param($jobHost) Stop-OctoOrphanedServiceProcess -JobName 'Gone' -JobHost $jobHost *>&1 | ForEach-Object { "$_" }
        }
        $output | Should -Be @('Ended child.exe (id 900003), started by the host of job Gone', 'Ended grandchild.exe (id 900004), started by the host of job Gone')
        Should -Invoke -ModuleName Start-Octo Stop-Process -Times 2 -Exactly
        Should -Invoke -ModuleName Start-Octo Stop-Process -Times 0 -Exactly -ParameterFilter { $Id -contains 900002 -or $Id -contains 900005 }
    }

    It 'ends nothing and warns when another process runs under the host''s id' {
        Mock -ModuleName Start-Octo Get-CimInstance { }
        Mock -ModuleName Start-Octo Get-Process { [pscustomobject]@{ Id = 900001 } } -ParameterFilter { $Id -contains 900001 }
        Mock -ModuleName Start-Octo Stop-Process { }
        $output = InModuleScope Start-Octo -Parameters @{ jobHost = [pscustomobject]@{ ProcessId = $script:HostId; StartTimeUtc = $script:HostStartUtc } } {
            param($jobHost) Stop-OctoOrphanedServiceProcess -JobName 'Gone' -JobHost $jobHost *>&1 | ForEach-Object { "$_" }
        }
        $output | Should -Be @('Another process runs under the id 900001 of the host of job Gone by now; not looking for processes the host started.')
        Should -Invoke -ModuleName Start-Octo Get-CimInstance -Times 0 -Exactly
        Should -Invoke -ModuleName Start-Octo Stop-Process -Times 0 -Exactly
    }

    It 'warns when the process list cannot be read, and says so when nothing is left below the host' {
        Mock -ModuleName Start-Octo Get-Process { }
        Mock -ModuleName Start-Octo Stop-Process { }
        Mock -ModuleName Start-Octo Get-CimInstance { throw 'WMI is broken' }
        $jobHost = [pscustomobject]@{ ProcessId = $script:HostId; StartTimeUtc = $script:HostStartUtc }
        $failed = InModuleScope Start-Octo -Parameters @{ jobHost = $jobHost } { param($jobHost) Stop-OctoOrphanedServiceProcess -JobName 'Gone' -JobHost $jobHost *>&1 | ForEach-Object { "$_" } }
        $failed | Should -Be @('The process list could not be read; the processes the host of job Gone started were not looked for and may still be running.')
        $unrelated = @($script:CimRows | Where-Object Name -eq 'unrelated.exe')
        Mock -ModuleName Start-Octo Get-CimInstance { $unrelated }.GetNewClosure()
        $none = InModuleScope Start-Octo -Parameters @{ jobHost = $jobHost } { param($jobHost) Stop-OctoOrphanedServiceProcess -JobName 'Gone' -JobHost $jobHost *>&1 | ForEach-Object { "$_" } }
        $none | Should -Be @('No process started by the host of job Gone is left')
        Should -Invoke -ModuleName Start-Octo Stop-Process -Times 0 -Exactly
    }

    It 'warns instead of reporting a process as ended when it still runs afterwards' {
        $rows = @($script:CimRows | Where-Object Name -eq 'child.exe')
        Mock -ModuleName Start-Octo Get-CimInstance { $rows }.GetNewClosure()
        Mock -ModuleName Start-Octo Get-Process { }
        Mock -ModuleName Start-Octo Get-Process { [pscustomobject]@{ Id = 900003 } } -ParameterFilter { $Id -contains 900003 }
        Mock -ModuleName Start-Octo Stop-Process { }
        Mock -ModuleName Start-Octo Wait-Process { }
        $output = InModuleScope Start-Octo -Parameters @{ jobHost = [pscustomobject]@{ ProcessId = $script:HostId; StartTimeUtc = $script:HostStartUtc } } {
            param($jobHost) Stop-OctoOrphanedServiceProcess -JobName 'Gone' -JobHost $jobHost *>&1 | ForEach-Object { "$_" }
        }
        $output | Should -Be @('Could not end child.exe (id 900003), started by the host of job Gone.')
    }

    It 'warns and looks for nothing when the host was not seen running' {
        Mock -ModuleName Start-Octo Get-Process { }
        Mock -ModuleName Start-Octo Get-CimInstance { }
        $output = InModuleScope Start-Octo -Parameters @{ jobHost = [pscustomobject]@{ ProcessId = $script:HostId; StartTimeUtc = $null } } {
            param($jobHost) Stop-OctoOrphanedServiceProcess -JobName 'Gone' -JobHost $jobHost *>&1 | ForEach-Object { "$_" }
        }
        $output | Should -Be @('The host of job Gone (id 900001) ended before Start-Octo saw it running; the processes it started were not looked for and may still be running.')
        Should -Invoke -ModuleName Start-Octo Get-CimInstance -Times 0 -Exactly
    }
}

Describe 'The time limit of a stop call' {
    BeforeAll {
        # A job whose StopJob() blocks until it is released (at most 20 s): the shape of a stop that does not
        # return, without a dead host in this process.
        $script:Blocking = [OctoTestBlockingStopJob]::new('BlockingStop')
        $script:LimitHealthy = InModuleScope Start-Octo { Start-OctoServiceJob -Name 'LimitHealthy' -ScriptBlock { Start-Sleep -Seconds 300 } }
    }
    AfterAll {
        $script:Blocking.Release.Set()
        if ($script:LimitHealthy.State -eq 'Running') { $script:LimitHealthy.StopJob() }
        Remove-Job -Job $script:LimitHealthy -Force -ErrorAction SilentlyContinue
    }

    It 'leaves the caller free after the limit when StopJob() does not return' {
        $watch = [System.Diagnostics.Stopwatch]::StartNew()
        $returned = InModuleScope Start-Octo -Parameters @{ job = $script:Blocking } { param($job) Invoke-OctoJobStop -Job $job -TimeoutSeconds 1 }
        $watch.Stop()
        $returned | Should -BeFalse
        # Generous: the limit is 1 s; without one the call returns only when the job releases it after 20 s.
        $watch.Elapsed.TotalSeconds | Should -BeLessThan 10
    }

    It 'reports a job without a host report whose stop does not return, and stops the next job' {
        $watch = [System.Diagnostics.Stopwatch]::StartNew()
        $output = InModuleScope Start-Octo -Parameters @{ jobs = @($script:Blocking, $script:LimitHealthy) } {
            param($jobs) Stop-OctoServiceJob -Jobs $jobs -StopTimeoutSeconds 1 -WaitTimeoutSeconds 30 *>&1 | ForEach-Object { "$_" }
        }
        $watch.Stop()
        $output | Should -Contain 'Job BlockingStop did not stop within 1 s and did not report its host process; its services may still be running.'
        $output | Should -Contain 'Stopping job LimitHealthy'
        $script:LimitHealthy.State | Should -Be 'Stopped'
        $watch.Elapsed.TotalSeconds | Should -BeLessThan 15
    }
}

Describe 'A job whose host process was killed' {
    BeforeAll {
        $script:ScenarioDir = Join-Path $TestDrive 'killed'
        New-Item -ItemType Directory -Path $script:ScenarioDir | Out-Null
        $script:Owned = Join-Path $script:ScenarioDir 'owned.txt'
        $script:ObservationPath = Join-Path $script:ScenarioDir 'observation.json'
        $scenarioPath = Join-Path $script:ScenarioDir 'scenario.ps1'
        Set-Content -Path $scenarioPath -Value @'
param([string]$ModulePath, [string]$StandInPath, [string]$ListenerPath, [string]$WorkDir, [string]$OwnedPath, [string]$ObservationPath)
$ErrorActionPreference = 'Stop'
$module = Import-Module $ModulePath -Force -PassThru
$pwsh = (Get-Process -Id $PID).Path
$observation = & $module {
    param($StandInPath, $Pwsh, $ListenerPath, $WorkDir, $OwnedPath)
    . $StandInPath
    function Add-Owned([int]$Id) { $p = Get-Process -Id $Id -ErrorAction SilentlyContinue; if ($p) { Add-Content -Path $OwnedPath -Value "$Id $($p.StartTime.ToUniversalTime().Ticks)" } }
    $standIns = @()
    foreach ($name in 'FirstService', 'KilledService', 'LastService') {
        $standIn = Start-StandInJob -Name $name -Pwsh $Pwsh -ListenerPath $ListenerPath -WorkDir $WorkDir
        Add-Owned $standIn.HostId
        Add-Owned $standIn.StandInId
        $standIns += $standIn
    }
    $jobs = @($standIns | ForEach-Object Job)
    $beforeKill = Get-OctoEndedServiceJob -Jobs $jobs
    $killed = $standIns[1]
    Stop-Process -Id $killed.HostId -Force
    $watch = [System.Diagnostics.Stopwatch]::StartNew()
    $ended = $null
    while (-not $ended -and $watch.Elapsed.TotalSeconds -lt 50) {
        $ended = Get-OctoEndedServiceJob -Jobs $jobs
        if (-not $ended) { Start-Sleep -Milliseconds 250 }
    }
    $secondsToReport = $watch.Elapsed.TotalSeconds
    $stateAtReport = "$($killed.Job.State)"
    $watch.Restart()
    $report = @(Write-OctoEndedServiceJob -Job $ended *>&1 | ForEach-Object { "$_" })
    $reportSeconds = $watch.Elapsed.TotalSeconds
    $status = @(Write-OctoServiceJobStatus -Jobs $jobs 6>&1 | ForEach-Object { "$_" })
    $watch.Restart()
    $stop = @(Stop-OctoServiceJob -Jobs $jobs -StopTimeoutSeconds 15 -WaitTimeoutSeconds 15 *>&1 | ForEach-Object { "$_" })
    $stopSeconds = $watch.Elapsed.TotalSeconds

    # Phase 2: a stop that does not return (the seam answers "not in time" for StuckService), with the real end of
    # its host and of the processes below it.
    $stuckIns = @()
    foreach ($name in 'StuckService', 'NextService') {
        $standIn = Start-StandInJob -Name $name -Pwsh $Pwsh -ListenerPath $ListenerPath -WorkDir $WorkDir
        Add-Owned $standIn.HostId
        Add-Owned $standIn.StandInId
        $stuckIns += $standIn
    }
    $script:OctoTestRealStop = ${function:Invoke-OctoJobStop}
    function script:Invoke-OctoJobStop {
        param($Job, $TimeoutSeconds)
        if ($Job.Name -eq 'StuckService') { return $false }
        & $script:OctoTestRealStop -Job $Job -TimeoutSeconds $TimeoutSeconds
    }
    $stuckStop = @(Stop-OctoServiceJob -Jobs @($stuckIns | ForEach-Object Job) -StopTimeoutSeconds 2 -WaitTimeoutSeconds 15 *>&1 | ForEach-Object { "$_" })
    [pscustomobject]@{
        StuckStop       = $stuckStop
        StuckIns        = @($stuckIns | ForEach-Object { [pscustomobject]@{ Name = $_.Name; HostId = $_.HostId; StandInId = $_.StandInId; Port = $_.Port; State = "$($_.Job.State)" } })
        BeforeKill      = if ($beforeKill) { $beforeKill.Name } else { $null }
        Ended           = if ($ended) { $ended.Name } else { $null }
        SecondsToReport = $secondsToReport
        StateAtReport   = $stateAtReport
        Report          = $report
        ReportSeconds   = $reportSeconds
        Status          = $status
        Stop            = $stop
        StopSeconds     = $stopSeconds
        States          = @($standIns | ForEach-Object { [pscustomobject]@{ Name = $_.Name; State = "$($_.Job.State)" } })
        StandIns        = @($standIns | ForEach-Object { [pscustomobject]@{ Name = $_.Name; HostId = $_.HostId; StandInId = $_.StandInId; Port = $_.Port } })
    }
} $StandInPath $pwsh $ListenerPath $WorkDir $OwnedPath
$observation | ConvertTo-Json -Depth 5 | Set-Content -Path $ObservationPath
'END-MARKER'
# PowerShell itself needs about 60 s to exit while it holds a job whose host died; the test ends this process.
while ($true) { Start-Sleep -Seconds 1 }
'@
        $stdout = Join-Path $script:ScenarioDir 'stdout.txt'
        $stderr = Join-Path $script:ScenarioDir 'stderr.txt'
        $argumentList = @('-NoProfile', '-NonInteractive', '-File', "`"$scenarioPath`"", '-ModulePath', "`"$script:ModulePath`"", '-StandInPath', "`"$script:StandInPath`"",
            '-ListenerPath', "`"$script:ListenerPath`"", '-WorkDir', "`"$script:ScenarioDir`"", '-OwnedPath', "`"$script:Owned`"", '-ObservationPath', "`"$script:ObservationPath`"")
        $script:Child = Start-Process -FilePath $script:Pwsh -ArgumentList $argumentList -PassThru -NoNewWindow -RedirectStandardOutput $stdout -RedirectStandardError $stderr
        Add-RecordedProcess $script:Owned $script:Child.Id

        $watch = [System.Diagnostics.Stopwatch]::StartNew()
        $script:EndMarker = $false
        while ($watch.Elapsed.TotalSeconds -lt 120 -and -not $script:Child.HasExited) {
            if ((Test-Path $stdout) -and (@(Get-Content $stdout) -contains 'END-MARKER')) { $script:EndMarker = $true; break }
            Start-Sleep -Milliseconds 250
        }
        $script:ChildErrors = if (Test-Path $stderr) { Get-Content $stderr -Raw } else { '' }
        $script:Observation = if (Test-Path $script:ObservationPath) { Get-Content $script:ObservationPath -Raw | ConvertFrom-Json } else { $null }
    }
    AfterAll {
        # The child first (it would start nothing new), then every host and stand-in it recorded.
        if ($script:Child -and -not $script:Child.HasExited) { Stop-Process -Id $script:Child.Id -Force -ErrorAction SilentlyContinue }
        Stop-RecordedProcess $script:Owned
    }

    It 'runs the scenario to its end marker: the poll and the stop returned' {
        $script:ChildErrors | Should -BeNullOrEmpty
        $script:EndMarker | Should -BeTrue
        $script:Observation | Should -Not -BeNullOrEmpty
    }

    It 'reports the job by name with a line that says its host process ended, without waiting for the job state' {
        $killed = $script:Observation.StandIns | Where-Object Name -eq 'KilledService'
        $script:Observation.BeforeKill | Should -BeNullOrEmpty
        $script:Observation.Ended | Should -Be 'KilledService'
        # Unfixed the job reads Running for about 60 s (Windows: without limit while the stand-in lives).
        $script:Observation.StateAtReport | Should -Be 'Running'
        $script:Observation.SecondsToReport | Should -BeLessThan 30
        $script:Observation.Report | Should -Contain "Service KilledService: its host process (id $($killed.HostId)) ended; the job itself still reads Running"
        $script:Observation.Report | Should -Contain '--- Last output from KilledService: ---'
        $script:Observation.ReportSeconds | Should -BeLessThan 10
        $script:Observation.Status | Should -Contain 'Status job KilledService: host process ended (the job still reads Running)'
    }

    It 'stops the healthy jobs without a stop call on the killed one and returns' {
        $killed = $script:Observation.StandIns | Where-Object Name -eq 'KilledService'
        $script:Observation.Stop | Should -Contain 'Stopping job FirstService'
        $script:Observation.Stop | Should -Contain 'Stopping job LastService'
        $script:Observation.Stop | Should -Contain "Not stopping job KilledService: its host process (id $($killed.HostId)) ended"
        $script:Observation.Stop | Should -Not -Contain 'Stopping job KilledService'
        ($script:Observation.States | Where-Object Name -eq 'FirstService').State | Should -Be 'Stopped'
        ($script:Observation.States | Where-Object Name -eq 'LastService').State | Should -Be 'Stopped'
        $script:Observation.StopSeconds | Should -BeLessThan 30
        foreach ($standIn in $script:Observation.StandIns | Where-Object Name -ne 'KilledService') {
            Wait-ProcessAndPortGone -ProcessId $standIn.StandInId -Port $standIn.Port | Should -BeTrue
        }
    }

    It 'ends the process the killed host had started, so its port is free (Windows)' -Skip:(-not $IsWindows) {
        $killed = $script:Observation.StandIns | Where-Object Name -eq 'KilledService'
        $script:Observation.Stop | Where-Object { $_ -like "Ended pwsh* (id $($killed.StandInId)), started by the host of job KilledService" } | Should -Not -BeNullOrEmpty
        Wait-ProcessAndPortGone -ProcessId $killed.StandInId -Port $killed.Port | Should -BeTrue
    }

    It 'warns that the services of the job may still be running (Linux and macOS)' -Skip:$IsWindows {
        $script:Observation.Stop | Should -Contain 'The host process of job KilledService ended without its job; services it started may still be running (they cannot be found from the ended host on this OS).'
    }

    It 'ends the host of a stop that did not return and the service below it, then stops the next job (every OS)' {
        $stuck = $script:Observation.StuckIns | Where-Object Name -eq 'StuckService'
        $next = $script:Observation.StuckIns | Where-Object Name -eq 'NextService'
        $script:Observation.StuckStop | Should -Contain "Job StuckService did not stop within 2 s; ending its host process (id $($stuck.HostId))."
        $script:Observation.StuckStop | Where-Object { $_ -like "Ended pwsh* (id $($stuck.StandInId)), started by the host of job StuckService" } | Should -Not -BeNullOrEmpty
        @($script:Observation.StuckStop | Where-Object { $_ -like '*may still be running*' -or $_ -like 'Could not end*' }) | Should -BeNullOrEmpty
        $script:Observation.StuckStop | Should -Contain 'Stopping job NextService'
        $next.State | Should -Be 'Stopped'
        Get-Process -Id $stuck.HostId -ErrorAction SilentlyContinue | Should -BeNullOrEmpty
        Wait-ProcessAndPortGone -ProcessId $stuck.StandInId -Port $stuck.Port | Should -BeTrue
        Wait-ProcessAndPortGone -ProcessId $next.StandInId -Port $next.Port | Should -BeTrue
    }
}
