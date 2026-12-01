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
    # in the module scope of this process and of the scenario child. The job goes into -Started right after its start
    # and its host and stand-in into -OwnedPath as soon as each is known, so the teardown finds them also when this
    # start or a later one does not become ready.
    $script:StandInPath = Join-Path $TestDrive 'standin.ps1'
    Set-Content -Path $script:StandInPath -Value @'
function Add-StandInOwned([string]$OwnedPath, [int]$Id) {
    $p = Get-Process -Id $Id -ErrorAction SilentlyContinue
    # A process without a readable start time (in practice one that ended since Get-Process found it) needs no record.
    $started = if ($p) { $p.StartTime }
    if ($started) { Add-Content -Path $OwnedPath -Value "$Id $($started.ToUniversalTime().Ticks)" }
}
# Records a job host by the identity Start-Octo validated (its id with the start time Start-Octo read), without a
# second look at the process by id: by then the id could belong to another process, whose start time would be
# recorded and later matched by the teardown. An identity without a start time has no process to record.
function Add-StandInOwnedIdentity([string]$OwnedPath, [psobject]$Identity) {
    if ($Identity.StartTimeUtc) { Add-Content -Path $OwnedPath -Value "$($Identity.ProcessId) $($Identity.StartTimeUtc.Ticks)" }
}
function Start-StandInJob([string]$Name, [string]$Pwsh, [string]$ListenerPath, [string]$WorkDir, [System.Collections.IList]$Started, [string]$OwnedPath) {
    $log = Join-Path $WorkDir "$Name.log"
    $arguments = @($WorkDir, $log, 'Development', '-NoProfile', '-File', $ListenerPath)
    $job = Start-OctoServiceJob -ScriptBlock { Set-Location $args[0]; $env:ASPNETCORE_ENVIRONMENT = $args[2]; $localArgs = $args | Select-Object -Skip 3; & "$input" $localArgs 2>&1 >> $args[1] } -InputObject $Pwsh -ArgumentList $arguments -Name $Name
    $null = $Started.Add($job)
    $hostRecorded = $false
    $standInRecorded = $false
    $watch = [System.Diagnostics.Stopwatch]::StartNew()
    # A condition with a generous bound: a pwsh start takes far longer on a machine under heavy load.
    while ($watch.Elapsed.TotalSeconds -lt 300) {
        $jobHost = Get-OctoJobHost -Job $job
        if ($jobHost -and -not $hostRecorded) { Add-StandInOwnedIdentity $OwnedPath $jobHost; $hostRecorded = $true }
        $line = if (Test-Path $log) { @(Get-Content $log) -match '^listening ' | Select-Object -First 1 }
        if ($line -and -not $standInRecorded) { Add-StandInOwned $OwnedPath ([int]"$line".Split(' ')[1]); $standInRecorded = $true }
        if ($jobHost -and $line) {
            $parts = "$line".Split(' ')
            return [pscustomobject]@{ Name = $Name; Job = $job; HostId = $jobHost.ProcessId; StandInId = [int]$parts[1]; Port = [int]$parts[2]; Log = $log }
        }
        Start-Sleep -Milliseconds 100
    }
    throw "Stand-in job $Name did not report its host and port within 300 s (state $($job.State))"
}
'@

    # Stops and removes jobs this file started in this process and releases the host identity the module remembered
    # for each (with its handle on Windows). Stop first: ending a host before its job would leave a job with a dead
    # host that blocks Remove-Job. The stop has a limit of its own, independent of the module under test: a StopJob()
    # that does not return (a host that died, a stop that blocks) would otherwise hold up the teardown before the
    # caller ends the recorded processes. Only a job in a final state needs no stop: every other state (Running,
    # Stopping, ...) gets the limited stop, because Remove-Job -Force blocks on a job that is still stopping. A stop
    # call that returned is no proof either: StopJob() of a real job returns at once while an earlier stop call of that
    # job is still in flight, so only a final state after the call counts as stopped; the job gets up to 5 s after
    # the call to reach it. A job that was not stopped is not removed; it stays in this process, which then needs
    # about 60 s longer to exit (see the header).
    function script:Remove-TestJob([object[]]$Jobs) {
        foreach ($job in $Jobs) {
            if ($null -eq $job) { continue }
            $stopped = $job.State -in 'Completed', 'Failed', 'Stopped'
            if (-not $stopped) {
                # The delegate is built with .NET: PowerShell's own conversion fails for a job in an untyped variable.
                try {
                    $task = [System.Threading.Tasks.Task]::Factory.StartNew([Delegate]::CreateDelegate([Action], $job, 'StopJob'), [System.Threading.Tasks.TaskCreationOptions]::LongRunning)
                    $stopped = $task.Wait([TimeSpan]::FromSeconds(15))
                    if ($stopped) {
                        $null = Wait-Job -Job $job -Timeout 5
                        $stopped = $job.State -in 'Completed', 'Failed', 'Stopped'
                    }
                }
                catch { $stopped = $false }
            }
            InModuleScope Start-Octo -Parameters @{ job = $job } { param($job) Remove-OctoJobHostIdentity -Job $job }
            if ($stopped) { Remove-Job -Job $job -Force -ErrorAction SilentlyContinue }
            else { Write-Warning "Test job $( $job.Name ) was not stopped (its stop call did not return within 15 s, failed, or left the job in state $( $job.State )); it is left in this process, and its processes are ended only where the caller recorded them." }
        }
    }

    function script:Test-PortListening([int]$Port) {
        $client = [System.Net.Sockets.TcpClient]::new()
        try { return ($client.ConnectAsync('127.0.0.1', $Port).Wait(1000) -and $client.Connected) }
        catch { return $false }
        finally { $client.Dispose() }
    }

    # Waits up to -Seconds for a process to end and its port to close; $true when both happened. The bound is generous on
    # purpose: the wait ends as soon as both happened, and only a process that is never ended uses it up.
    function script:Wait-ProcessAndPortGone([int]$ProcessId, [int]$Port, [int]$Seconds = 120) {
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
            # A process without a readable start time (in practice one that ended since Get-Process found it) is not
            # ended.
            $started = if ($process) { $process.StartTime }
            if ($started -and [math]::Abs($started.ToUniversalTime().Ticks - [long]$ticks) -le 2 * [TimeSpan]::TicksPerSecond) {
                Stop-Process -Id $process.Id -Force -ErrorAction SilentlyContinue
            }
        }
    }

    # Job types whose StopJob() blocks until released (by a test, or a time a test sets after its start, at most
    # 300 s) or throws, whose job reaches Stopped only some time after StopJob() returned, and whose state a test
    # sets; a disposable that records its Dispose().
    if (-not ('OctoTestDisposable' -as [type])) {
        Add-Type -TypeDefinition @'
using System;
using System.Management.Automation;
using System.Threading;
public class OctoTestBlockingStopJob : Job
{
    public readonly ManualResetEventSlim Release = new ManualResetEventSlim(false);
    private Timer _releaseTimer;
    private int _releaseAfterMilliseconds = -1;
    public OctoTestBlockingStopJob(string name) : base("Start-Sleep 300", name) { SetJobState(JobState.Running); }
    // The time counts from the start of StopJob(): a stall before the stop call cannot move the release into its limit.
    public void ReleaseAfter(int milliseconds) { _releaseAfterMilliseconds = milliseconds; }
    public override void StopJob()
    {
        if (_releaseAfterMilliseconds >= 0) { _releaseTimer = new Timer(_ => Release.Set(), null, _releaseAfterMilliseconds, Timeout.Infinite); }
        Release.Wait(TimeSpan.FromSeconds(300));
        SetJobState(JobState.Stopped);
    }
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
public class OctoTestLateStopJob : Job
{
    private Timer _timer;
    private readonly int _delayMilliseconds;
    public OctoTestLateStopJob(string name) : this(name, 20000) { }
    public OctoTestLateStopJob(string name, int delayMilliseconds) : base("Start-Sleep 300", name) { _delayMilliseconds = delayMilliseconds; SetJobState(JobState.Running); }
    public override void StopJob() { _timer = new Timer(_ => SetJobState(JobState.Stopped), null, _delayMilliseconds, Timeout.Infinite); }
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
public class OctoTestDisposable : IDisposable
{
    public bool Disposed;
    public void Dispose() { Disposed = true; }
}
'@
    }

    # Mocks the processes that run: each row (CreationDate or StartTimeUtc) runs with that start time until
    # Stop-Process ended it; -Reused gives an id another start time (it changed hands), -Survives keeps a process
    # running after Stop-Process. The state lives in this file's script scope, which the mock bodies see.
    function script:Use-RunningProcessMock([object[]]$Rows, [int[]]$Reused = @(), [int[]]$Survives = @()) {
        $script:MockEnded = [System.Collections.Generic.HashSet[int]]::new()
        $script:MockStart = @{}
        foreach ($row in $Rows) {
            $time = if ($null -ne $row.PSObject.Properties['CreationDate']) { $row.CreationDate } else { $row.StartTimeUtc }
            $script:MockStart[[int]$row.ProcessId] = $time.ToUniversalTime()
        }
        $script:MockReused = $Reused
        $script:MockSurvives = $Survives
        Mock -ModuleName Start-Octo Get-Process { }
        Mock -ModuleName Start-Octo Stop-Process { foreach ($i in $Id) { if ($script:MockSurvives -notcontains $i) { $null = $script:MockEnded.Add($i) } } }
        Mock -ModuleName Start-Octo Wait-Process { }
        Mock -ModuleName Start-Octo Get-OctoProcessStartTimeUtc {
            if ($script:MockEnded.Contains($ProcessId) -or -not $script:MockStart.ContainsKey($ProcessId)) { return $null }
            if ($script:MockReused -contains $ProcessId) { return $script:MockStart[$ProcessId].AddMinutes(10) }
            $script:MockStart[$ProcessId]
        }
    }

    function script:Add-RecordedProcess([string]$OwnedPath, [int]$ProcessId) {
        $process = Get-Process -Id $ProcessId -ErrorAction SilentlyContinue
        # A process without a readable start time (in practice one that ended since Get-Process found it) needs no
        # record.
        $started = if ($process) { $process.StartTime }
        if ($started) { Add-Content -Path $OwnedPath -Value "$ProcessId $($started.ToUniversalTime().Ticks)" }
    }

    # Records a job host by the identity Start-Octo validated, without a second look at the process by id (as
    # Add-StandInOwnedIdentity of the stand-in script does).
    function script:Add-RecordedIdentity([string]$OwnedPath, [psobject]$Identity) {
        if ($Identity.StartTimeUtc) { Add-Content -Path $OwnedPath -Value "$($Identity.ProcessId) $($Identity.StartTimeUtc.Ticks)" }
    }
}

Describe 'Start-Octo starts every service job through Start-OctoServiceJob' {
    It 'has no plain Start-Job left in Start-Octo and uses the helper at the three start sites' {
        $definition = (Get-Command Start-Octo).ScriptBlock.Ast
        $commands = @($definition.FindAll({ param($a) $a -is [System.Management.Automation.Language.CommandAst] }, $true) | ForEach-Object { $_.GetCommandName() })
        $commands | Should -Not -Contain 'Start-Job'
        @($commands | Where-Object { $_ -eq 'Start-OctoServiceJob' }).Count | Should -Be 3
    }

    It 'polls in both wait loops through Get-OctoEndedServiceJob and stops only through Stop-OctoServiceJob' {
        $definition = (Get-Command Start-Octo).ScriptBlock.Ast
        $commands = @($definition.FindAll({ param($a) $a -is [System.Management.Automation.Language.CommandAst] }, $true) | ForEach-Object { $_.GetCommandName() })
        @($commands | Where-Object { $_ -eq 'Get-OctoEndedServiceJob' }).Count | Should -Be 2
        @($commands | Where-Object { $_ -eq 'Stop-OctoServiceJob' }).Count | Should -Be 1
        $commands | Should -Not -Contain 'Stop-Job'
        $commands | Should -Not -Contain 'Remove-Job'
        $stopCalls = @($definition.FindAll({ param($a) $a -is [System.Management.Automation.Language.InvokeMemberExpressionAst] -and $a.Member.Extent.Text -eq 'StopJob' }, $true))
        $stopCalls.Count | Should -Be 0
    }

    It 'reports an ended job and ends the wait in each of the two wait loops' {
        $definition = (Get-Command Start-Octo).ScriptBlock.Ast
        $loops = @($definition.FindAll({ param($a) $a -is [System.Management.Automation.Language.DoWhileStatementAst] -and $a.Condition.Extent.Text -eq '$wait' }, $true))
        $loops.Count | Should -Be 2
        foreach ($loop in $loops) {
            $branches = @($loop.Body.FindAll({ param($a) $a -is [System.Management.Automation.Language.IfStatementAst] -and $a.Clauses[0].Item1.Extent.Text -eq '$endedJob' }, $true))
            $branches.Count | Should -Be 1
            $body = $branches[0].Clauses[0].Item2
            @($body.FindAll({ param($a) $a -is [System.Management.Automation.Language.CommandAst] -and $a.Extent.Text -eq 'Write-OctoEndedServiceJob -Job $endedJob' }, $true)).Count | Should -Be 1
            @($body.FindAll({ param($a) $a -is [System.Management.Automation.Language.AssignmentStatementAst] -and $a.Extent.Text -eq '$wait = $false' }, $true)).Count | Should -Be 1
        }
    }

    It 'prints the closing status after the stop without taking host identities again' {
        $definition = (Get-Command Start-Octo).ScriptBlock.Ast
        $stop = @($definition.FindAll({ param($a) $a -is [System.Management.Automation.Language.CommandAst] -and $a.GetCommandName() -eq 'Stop-OctoServiceJob' }, $true))
        $stop.Count | Should -Be 1
        $after = @($definition.FindAll({ param($a) $a -is [System.Management.Automation.Language.CommandAst] -and $a.Extent.StartOffset -gt $stop[0].Extent.EndOffset }, $true) | ForEach-Object { $_.Extent.Text })
        $after | Should -Contain 'Write-OctoServiceJobStatus -Jobs $jobs -NoStore'
        $after | Should -Not -Contain 'Get-ServiceStatus'
    }

    It 'judges each service job in the start waits by the same check as the poll, with the job of that port' {
        $definition = (Get-Command Start-Octo).ScriptBlock.Ast
        $waits = @($definition.FindAll({ param($a) $a -is [System.Management.Automation.Language.CommandAst] -and $a.GetCommandName() -eq 'Wait-OctoServicePort' }, $true))
        $waits.Count | Should -Be 2
        @($waits | Where-Object { $_.Extent.Text -match '-Port 5002 ' -and $_.Extent.Text -match '-IsRunning \(Get-OctoServiceJobRunningCheck -Job \$identityJob -AllJobs \$jobs\)' }).Count | Should -Be 1
        @($waits | Where-Object { $_.Extent.Text -match '-Port 5000 ' -and $_.Extent.Text -match '-IsRunning \(Get-OctoServiceJobRunningCheck -Job \$assetRepoJob -AllJobs \$jobs\)' }).Count | Should -Be 1
    }

    It 'refuses a script block with a using statement' {
        { InModuleScope Start-Octo { Start-OctoServiceJob -Name 'Using' -ScriptBlock ([scriptblock]::Create("using namespace System.Text`n'x'")) } } |
            Should -Throw '*without using statements*'
    }

    It 'refuses a script block with a begin, process, dynamicparam or named end block' {
        $message = 'Start-OctoServiceJob takes a script block without begin, process, dynamicparam or named end blocks.'
        { InModuleScope Start-Octo { Start-OctoServiceJob -Name 'Begin' -ScriptBlock { begin { 'x' } } } } | Should -Throw $message
        { InModuleScope Start-Octo { Start-OctoServiceJob -Name 'Process' -ScriptBlock { process { 'x' } } } } | Should -Throw $message
        { InModuleScope Start-Octo { Start-OctoServiceJob -Name 'DynamicParam' -ScriptBlock { dynamicparam { } } } } | Should -Throw $message
        { InModuleScope Start-Octo { Start-OctoServiceJob -Name 'NamedEnd' -ScriptBlock { end { 'x' } } } } | Should -Throw $message
        # None of them was started.
        @(Get-Job -Name 'Begin', 'Process', 'DynamicParam', 'NamedEnd' -ErrorAction SilentlyContinue).Count | Should -Be 0
    }

    It 'refuses the script block of a function' {
        # The script block of a function holds the definition of the function: as a job it would only define it.
        function ServiceBody { Start-Sleep -Seconds 300 }
        $body = ${function:ServiceBody}
        { InModuleScope Start-Octo -Parameters @{ body = $body } { param($body) Start-OctoServiceJob -Name 'FunctionBody' -ScriptBlock $body } } |
            Should -Throw 'Start-OctoServiceJob takes a script block, not the body of a function.'
        @(Get-Job -Name 'FunctionBody' -ErrorAction SilentlyContinue).Count | Should -Be 0
    }

    It 'keeps the text of a script block created from text that starts with { and ends with }' {
        $job = InModuleScope Start-Octo { Start-OctoServiceJob -Name 'FromText' -ScriptBlock ([scriptblock]::Create('{ "outer" } | Out-Null; & { "inner" }')) }
        try {
            Wait-Job -Job $job -Timeout 30 | Out-Null
            $job.State | Should -Be 'Completed'
            Receive-Job -Job $job | Should -Be 'inner'
        }
        finally { Remove-TestJob $job }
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
        # Each job goes into the table right after its start, so the teardown has it also when a later start fails.
        $script:ShapeJobs = @{}
        InModuleScope Start-Octo -Parameters @{ pwsh = $script:Pwsh; dir = $script:ShapeDir; echoArgs = $echoArgs; startScript = $startScript; logs = $script:ShapeLogs; jobs = $script:ShapeJobs } {
            param($pwsh, $dir, $echoArgs, $startScript, $logs, $jobs)
            # Start-Service: $args and $input, as at its Start-Job site.
            $jobs.Service = Start-OctoServiceJob -ScriptBlock { Set-Location $args[0]; $env:ASPNETCORE_ENVIRONMENT = $args[2]; $localArgs = $args | Select-Object -Skip 3; & "$input" $localArgs 2>&1 >> $args[1] } -InputObject $pwsh -ArgumentList @($dir, $logs.Service, 'Development', '-NoProfile', '-File', $echoArgs, 'first', 'second') -Name 'ShapeService'
            # SimulationAdapter: a param block with four arguments; a non-native line in place of dotnet.
            $jobs.Simulation = Start-OctoServiceJob -ScriptBlock {
                param($workDir, $logPath, $tenantId, $adapterId)
                # A comment of the body stays in the job.
                Set-Location $workDir
                $env:ASPNETCORE_ENVIRONMENT = "Development"
                "tenant $tenantId adapter $adapterId dir $((Get-Location).Path)" 2>&1 >> $logPath
                while ($true) { Start-Sleep -Seconds 1 }
            } -ArgumentList $dir, $logs.Simulation, 'meshtest', '65d5c447b420da3fb12381bc' -Name 'ShapeSimulation'
            # Custom start script: a param block with three arguments, verbatim from its Start-Job site.
            $jobs.Custom = Start-OctoServiceJob -ScriptBlock {
                param($scriptPath, $config, $logPath)
                & $scriptPath -configuration $config 2>&1 >> $logPath
            } -ArgumentList $startScript, 'DebugL', $logs.Custom -Name 'ShapeCustom'
        }
        $watch = [System.Diagnostics.Stopwatch]::StartNew()
        $script:ShapeHosts = @{}
        $servicePidRecorded = $false
        while ($watch.Elapsed.TotalSeconds -lt 60) {
            foreach ($key in @($script:ShapeJobs.Keys)) {
                if (-not $script:ShapeHosts[$key]) {
                    $script:ShapeHosts[$key] = InModuleScope Start-Octo -Parameters @{ job = $script:ShapeJobs[$key] } { param($job) Get-OctoJobHost -Job $job }
                    # Recorded as soon as known, for the teardown.
                    if ($script:ShapeHosts[$key]) { Add-RecordedIdentity $script:ShapeOwned $script:ShapeHosts[$key] }
                }
            }
            if (-not $servicePidRecorded) {
                $servicePid = @(Get-Content $script:ShapeLogs.Service -ErrorAction SilentlyContinue) -match '^pid ' | Select-Object -First 1
                if ($servicePid) { Add-RecordedProcess $script:ShapeOwned ([int]("$servicePid".Split(' ')[1])); $servicePidRecorded = $true }
            }
            $logsReady = @($script:ShapeLogs.Values | Where-Object { (Test-Path $_) -and (Get-Content $_ -Raw) -match '\S' }).Count -eq 3
            $serviceReady = (Test-Path $script:ShapeLogs.Service) -and (@(Get-Content $script:ShapeLogs.Service) -match '^args ').Count -gt 0
            if (@($script:ShapeHosts.Values | Where-Object { $_ }).Count -eq 3 -and $logsReady -and $serviceReady) { break }
            Start-Sleep -Milliseconds 100
        }
    }
    AfterAll {
        Remove-TestJob @($script:ShapeJobs.Values)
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

    It 'takes a reported process for the host only when it runs as a child of this process, and judges no other' {
        # A process whose readable parent is another process, mocked so that the test does not depend on the real
        # parent of the test process: not judged (no identity), so the job is judged by its state. Only the id without
        # a process (the host died first) gives a host that counts as gone.
        Mock -ModuleName Start-Octo Get-Process ([scriptblock]::Create("[pscustomobject]@{ Id = 900100; Parent = [pscustomobject]@{ Id = $(if ($PID -eq 4242) { 4243 } else { 4242 }) }; StartTime = [datetime]::Now }")) -ParameterFilter { $Id -contains 900100 }
        $result = InModuleScope Start-Octo {
            $notThere = Resolve-OctoJobHostIdentity -ProcessId ([int]::MaxValue - 1)
            [pscustomobject]@{
                NotChild      = Resolve-OctoJobHostIdentity -ProcessId 900100
                NotThere      = $notThere
                NotThereAlive = Test-OctoJobHostAlive -JobHost $notThere
            }
        }
        $result.NotChild | Should -BeNullOrEmpty
        $result.NotThere | Should -Not -BeNullOrEmpty
        $result.NotThere.StartTimeUtc | Should -BeNullOrEmpty
        $result.NotThereAlive | Should -BeFalse
    }

    It 'does not take a host whose process runs but whose start time cannot be read for gone' {
        # This test process runs; only its start time reads as unreadable.
        Mock -ModuleName Start-Octo Get-OctoProcessStartTimeUtc { }
        $result = InModuleScope Start-Octo -Parameters @{ id = $PID } {
            param($id)
            $running = [pscustomobject]@{ ProcessId = $id; StartTimeUtc = [datetime]::UtcNow }
            $absent = [pscustomobject]@{ ProcessId = [int]::MaxValue - 1; StartTimeUtc = [datetime]::UtcNow }
            [pscustomobject]@{
                RunningState  = Get-OctoJobHostState -JobHost $running
                RunningAlive  = Test-OctoJobHostAlive -JobHost $running
                AbsentState   = Get-OctoJobHostState -JobHost $absent
                AbsentAlive   = Test-OctoJobHostAlive -JobHost $absent
            }
        }
        $result.RunningState | Should -Be 'Unreadable'
        $result.RunningAlive | Should -BeTrue
        $result.AbsentState | Should -Be 'Gone'
        $result.AbsentAlive | Should -BeFalse
    }

    It 'looks at the host of every job of the run on each tick of a start wait, also of a job added after the check was created' {
        $awaited = [OctoTestStateJob]::new('Awaited')
        $added = [OctoTestStateJob]::new('AddedLater')
        $list = [System.Collections.ArrayList]::new()
        $null = $list.Add($awaited)
        Mock -ModuleName Start-Octo Get-OctoJobHost { }
        $check = InModuleScope Start-Octo -Parameters @{ job = $awaited; list = $list } { param($job, $list) Get-OctoServiceJobRunningCheck -Job $job -AllJobs $list }
        $null = $list.Add($added)
        & $check | Should -BeTrue
        Should -Invoke -ModuleName Start-Octo Get-OctoJobHost -Times 1 -Exactly -ParameterFilter { $Job.Name -eq 'AddedLater' }
        # The awaited job is still the one whose state ends the wait.
        $awaited.SetState('Completed')
        & $check | Should -BeFalse
    }

    It 'leaves no identity behind with the closing status read (-NoStore), while the status after the starts keeps one' {
        $job = InModuleScope Start-Octo { Start-OctoServiceJob -Name 'ClosingStatus' -ScriptBlock { Start-Sleep -Seconds 300 } }
        try {
            $result = InModuleScope Start-Octo -Parameters @{ job = $job } {
                param($job)
                $watch = [System.Diagnostics.Stopwatch]::StartNew()
                while (-not (Get-OctoJobHost -Job $job -NoStore) -and $watch.Elapsed.TotalSeconds -lt 60) { Start-Sleep -Milliseconds 100 }
                $afterNoStoreReads = $script:OctoJobHosts.ContainsKey($job.InstanceId)
                $closing = @(Write-OctoServiceJobStatus -Jobs @($job) -NoStore 6>&1 | ForEach-Object { "$_" })
                $afterClosing = $script:OctoJobHosts.ContainsKey($job.InstanceId)
                $null = Write-OctoServiceJobStatus -Jobs @($job) 6>&1
                [pscustomobject]@{ AfterNoStoreReads = $afterNoStoreReads; Closing = $closing; AfterClosing = $afterClosing; AfterStatus = $script:OctoJobHosts.ContainsKey($job.InstanceId) }
            }
            $result.AfterNoStoreReads | Should -BeFalse
            $result.Closing | Should -Be @('Status job ClosingStatus: Running')
            $result.AfterClosing | Should -BeFalse
            $result.AfterStatus | Should -BeTrue
        }
        finally { Remove-TestJob $job }
    }

    It 'disposes the process object a remembered identity keeps when it is released' {
        $job = [OctoTestStateJob]::new('Release')
        $held = [OctoTestDisposable]::new()
        $result = InModuleScope Start-Octo -Parameters @{ job = $job; held = $held } {
            param($job, $held)
            $script:OctoJobHosts[$job.InstanceId] = [pscustomobject]@{ ProcessId = 900500; StartTimeUtc = [datetime]::UtcNow; Process = $held }
            Remove-OctoJobHostIdentity -Job $job
            $script:OctoJobHosts.ContainsKey($job.InstanceId)
        }
        $result | Should -BeFalse
        $held.Disposed | Should -BeTrue
    }

    It 'counts a job that is no longer Running as ended and reports its state' {
        $job = [OctoTestStateJob]::new('Finished')
        $job.SetState('Completed')
        $result = InModuleScope Start-Octo -Parameters @{ job = $job } {
            param($job)
            [pscustomobject]@{
                Running = Test-OctoServiceJobRunning -Job $job
                Ended   = (Get-OctoEndedServiceJob -Jobs @($job)).Name
                Report  = @(Write-OctoEndedServiceJob -Job $job *>&1 | ForEach-Object { "$_" })
                Status  = @(Write-OctoServiceJobStatus -Jobs @($job) 6>&1 | ForEach-Object { "$_" })
            }
        }
        $result.Running | Should -BeFalse
        $result.Ended | Should -Be 'Finished'
        $result.Report | Should -Contain 'Service Finished is in status Completed'
        $result.Status | Should -Be @('Status job Finished: Completed')
    }

    It 'keeps the identity of the first sighting, so a later process under the id with another start time is not the host' {
        $job = InModuleScope Start-Octo { Start-OctoServiceJob -Name 'FirstSighting' -ScriptBlock { Start-Sleep -Seconds 300 } }
        try {
            $first = InModuleScope Start-Octo -Parameters @{ job = $job } {
                param($job)
                $watch = [System.Diagnostics.Stopwatch]::StartNew()
                while (-not (Get-OctoJobHost -Job $job) -and $watch.Elapsed.TotalSeconds -lt 60) { Start-Sleep -Milliseconds 100 }
                Get-OctoJobHost -Job $job
            }
            $first.StartTimeUtc | Should -Not -BeNullOrEmpty
            # Another child of this process under the same id, started later: a new sighting would take it for the host.
            Mock -ModuleName Start-Octo Get-Process ([scriptblock]::Create("[pscustomobject]@{ Id = $($first.ProcessId); Parent = [pscustomobject]@{ Id = $PID }; StartTime = [datetime]::Now.AddHours(1) }")) -ParameterFilter ([scriptblock]::Create("`$Id -contains $($first.ProcessId)"))
            $second = InModuleScope Start-Octo -Parameters @{ job = $job } { param($job) [pscustomobject]@{ JobHost = Get-OctoJobHost -Job $job; Running = Test-OctoServiceJobRunning -Job $job } }
            $second.JobHost.StartTimeUtc | Should -Be $first.StartTimeUtc
            $second.Running | Should -BeFalse
        }
        finally { Remove-TestJob $job }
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
            Mock -ModuleName Start-Octo Invoke-OctoJobStop { 'Stopped' }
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
            Remove-TestJob $job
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
                [pscustomobject]@{ Identity = $identity; Runs = @($runs); Check = Get-OctoServiceJobRunningCheck -Job $job -AllJobs ([System.Collections.ArrayList]@($job)) }
            }
            $checks.Identity.StartTimeUtc | Should -Not -BeNullOrEmpty
            (Get-Process -Id $checks.Identity.ProcessId).Parent.Id | Should -Be $PID
            $checks.Runs | Should -Be @($true, $true, $true, $true, $true)
            # The check Start-Octo hands to Wait-OctoServicePort, called from outside the module.
            & $checks.Check | Should -BeTrue
            Mock -ModuleName Start-Octo Test-OctoJobHostGone { $true }
            & $checks.Check | Should -BeFalse
        }
        finally { Remove-TestJob $job }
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
        finally { Remove-TestJob $job }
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
        finally { Remove-TestJob $job }
    }
}

Describe 'A run in which no host process ends' {
    BeforeAll {
        $script:HealthyOwned = Join-Path $TestDrive 'healthy-owned.txt'
        # Filled by Start-StandInJob right after each start, so the teardown has every job also when one does not
        # become ready.
        $script:HealthyJobs = [System.Collections.ArrayList]::new()
        $script:Healthy = InModuleScope Start-Octo -Parameters @{ helper = $script:StandInPath; pwsh = $script:Pwsh; listener = $script:ListenerPath; dir = $TestDrive; started = $script:HealthyJobs; owned = $script:HealthyOwned } {
            param($helper, $pwsh, $listener, $dir, $started, $owned)
            . $helper
            @(Start-StandInJob -Name 'HealthyA' -Pwsh $pwsh -ListenerPath $listener -WorkDir $dir -Started $started -OwnedPath $owned
                Start-StandInJob -Name 'HealthyB' -Pwsh $pwsh -ListenerPath $listener -WorkDir $dir -Started $started -OwnedPath $owned)
        }
    }
    AfterAll {
        Remove-TestJob @($script:HealthyJobs)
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

        # The identity keeps the host's process object (Windows: an open handle that keeps the id) until the stop.
        $held = InModuleScope Start-Octo -Parameters @{ jobs = $jobs } { param($jobs) @($jobs | ForEach-Object { $script:OctoJobHosts[$_.InstanceId].Process }) }
        foreach ($process in $held) {
            if ($IsWindows) { $process | Should -BeOfType [System.Diagnostics.Process] } else { $process | Should -BeNullOrEmpty }
        }

        $stopOutput = InModuleScope Start-Octo -Parameters @{ jobs = $jobs } { param($jobs) Stop-OctoServiceJob -Jobs $jobs -StopTimeoutSeconds 30 -WaitTimeoutSeconds 30 *>&1 | ForEach-Object { "$_" } }
        # The last item is the return value: every job was stopped.
        $stopOutput | Should -Be @('Stopping job HealthyA', 'Stopping job HealthyB', 'True')
        $remembered = InModuleScope Start-Octo -Parameters @{ jobs = $jobs } { param($jobs) @($jobs | Where-Object { $script:OctoJobHosts.ContainsKey($_.InstanceId) }).Count }
        $remembered | Should -Be 0
        foreach ($standIn in $script:Healthy) {
            $standIn.Job.State | Should -Be 'Stopped'
            Wait-ProcessAndPortGone -ProcessId $standIn.StandInId -Port $standIn.Port | Should -BeTrue
        }
    }
}

Describe 'A stop that does not return within the limit' {
    BeforeAll {
        # Each job goes into the list right after its start and each host into the record as soon as it is known, so
        # the teardown has them also when a later start fails.
        $script:SeamJobs = [System.Collections.ArrayList]::new()
        $script:SeamOwned = Join-Path $TestDrive 'seam-owned.txt'
        $script:Seam = InModuleScope Start-Octo -Parameters @{ started = $script:SeamJobs; owned = $script:SeamOwned } {
            param($started, $owned)
            $stuck = Start-OctoServiceJob -Name 'SeamStuck' -ScriptBlock { Start-Sleep -Seconds 300 }
            $null = $started.Add($stuck)
            $healthy = Start-OctoServiceJob -Name 'SeamHealthy' -ScriptBlock { Start-Sleep -Seconds 300 }
            $null = $started.Add($healthy)
            $recorded = [System.Collections.Generic.HashSet[guid]]::new()
            $watch = [System.Diagnostics.Stopwatch]::StartNew()
            while ($watch.Elapsed.TotalSeconds -lt 60 -and $recorded.Count -lt 2) {
                foreach ($job in $stuck, $healthy) {
                    $jobHost = Get-OctoJobHost -Job $job
                    if ($jobHost -and $recorded.Add($job.InstanceId)) {
                        # Recorded by the identity Start-Octo validated, without a second look at the process by id;
                        # an identity without a start time has no process to record.
                        if ($jobHost.StartTimeUtc) { Add-Content -Path $owned -Value "$($jobHost.ProcessId) $($jobHost.StartTimeUtc.Ticks)" }
                    }
                }
                if ($recorded.Count -lt 2) { Start-Sleep -Milliseconds 100 }
            }
            [pscustomobject]@{ Stuck = $stuck; Healthy = $healthy; StuckHost = Get-OctoJobHost -Job $stuck }
        }
    }
    AfterAll {
        Remove-TestJob @($script:SeamJobs)
        Stop-RecordedProcess $script:SeamOwned
    }

    It 'reports the job by name, tries to end its host, says so when the host still runs, and goes on with the next job' {
        $script:Seam.StuckHost | Should -Not -BeNullOrEmpty
        $hostId = $script:Seam.StuckHost.ProcessId
        # The seam stands in for a StopJob() that blocks; ending the host is observed, not done, so this process
        # holds no job with a dead host, and the host still running afterwards is the case of a host that cannot be
        # ended. The real end of a stuck job's host runs in the scenario child below.
        Mock -ModuleName Start-Octo Invoke-OctoJobStop { 'TimedOut' } -ParameterFilter { $Job.Name -eq 'SeamStuck' }
        Mock -ModuleName Start-Octo Stop-Process { }
        Mock -ModuleName Start-Octo Wait-Process { }
        Mock -ModuleName Start-Octo Stop-OctoOrphanedServiceProcess { $true }
        Mock -ModuleName Start-Octo Stop-OctoListedProcess { $true }
        # The real wait, recorded: which jobs the stop waits for is asserted, not how long it took.
        Mock -ModuleName Start-Octo Wait-Job { Microsoft.PowerShell.Core\Wait-Job @PesterBoundParameters }

        $output = InModuleScope Start-Octo -Parameters @{ jobs = @($script:Seam.Stuck, $script:Seam.Healthy) } {
            param($jobs) Stop-OctoServiceJob -Jobs $jobs -StopTimeoutSeconds 1 -WaitTimeoutSeconds 30 *>&1 | ForEach-Object { "$_" }
        }

        $output | Should -Contain "Job SeamStuck did not stop within 1 s; ending its host process (id $hostId)."
        $output | Should -Contain "The host process of job SeamStuck (id $hostId) could not be ended; its services may still be running."
        $output | Should -Contain 'Stopping job SeamHealthy'
        Should -Invoke -ModuleName Start-Octo Stop-Process -Times 1 -Exactly -ParameterFilter ([scriptblock]::Create("`$Id -eq $hostId -and `$Force"))
        Should -Invoke -ModuleName Start-Octo Stop-Process -Times 1 -Exactly
        # After the end it waits for the host to be gone before it reads the host again.
        Should -Invoke -ModuleName Start-Octo Wait-Process -Times 1 -Exactly -ParameterFilter ([scriptblock]::Create("`$Id -eq $hostId"))
        Should -Invoke -ModuleName Start-Octo Wait-Process -Times 1 -Exactly
        $script:Seam.Healthy.State | Should -Be 'Stopped'
        # A host that still runs gets no clean-up (it would read as "another process runs under the id").
        Should -Invoke -ModuleName Start-Octo Stop-OctoOrphanedServiceProcess -Times 0 -Exactly
        Should -Invoke -ModuleName Start-Octo Stop-OctoListedProcess -Times 0 -Exactly
        @($output | Where-Object { $_ -like '*ended without its job*' }) | Should -BeNullOrEmpty
        $output[-1] | Should -Be 'False'
        # Only the healthy job is waited for; a wait for the stuck one would last the whole wait limit.
        Should -Invoke -ModuleName Start-Octo Wait-Job -Times 1 -Exactly
        Should -Invoke -ModuleName Start-Octo Wait-Job -Times 0 -Exactly -ParameterFilter { @($Job.Name) -contains 'SeamStuck' }
    }

    It 'says that the host had already ended, ends nothing and cleans up, when the host of a stop that hit the limit is gone' {
        $hostId = $script:Seam.StuckHost.ProcessId
        # The host counts as alive at the check before the stop call and as gone at the check after it.
        $calls = [System.Collections.Generic.List[int]]::new()
        Mock -ModuleName Start-Octo Get-OctoJobHostState { $calls.Add(1); if ($calls.Count -le 1) { 'Alive' } else { 'Gone' } }.GetNewClosure()
        Mock -ModuleName Start-Octo Invoke-OctoJobStop { 'TimedOut' }
        Mock -ModuleName Start-Octo Stop-Process { }
        Mock -ModuleName Start-Octo Stop-OctoOrphanedServiceProcess { $true }
        Mock -ModuleName Start-Octo Stop-OctoListedProcess { $true }
        $output = InModuleScope Start-Octo -Parameters @{ jobs = @($script:Seam.Stuck) } {
            param($jobs) Stop-OctoServiceJob -Jobs $jobs -StopTimeoutSeconds 1 -WaitTimeoutSeconds 1 *>&1 | ForEach-Object { "$_" }
        }
        $output | Should -Contain "Job SeamStuck did not stop within 1 s; its host process (id $hostId) had already ended."
        @($output | Where-Object { $_ -like '*ending its host process*' }) | Should -BeNullOrEmpty
        Should -Invoke -ModuleName Start-Octo Stop-Process -Times 0 -Exactly
        if ($IsWindows) {
            Should -Invoke -ModuleName Start-Octo Stop-OctoOrphanedServiceProcess -Times 1 -Exactly -ParameterFilter ([scriptblock]::Create("`$JobName -eq 'SeamStuck' -and `$JobHost.ProcessId -eq $hostId"))
            $output[-1] | Should -Be 'True'
        }
        else {
            $output | Should -Contain 'The host process of job SeamStuck ended without its job; services it started may still be running (they cannot be found from the ended host on this OS).'
            # Nothing was listed for a host that had already ended.
            @($output | Where-Object { $_ -like 'The processes listed below the host*' }) | Should -BeNullOrEmpty
            $output[-1] | Should -Be 'False'
        }
    }

    It 'reads the host again after a stop that hit the limit, so a host known only by then is ended and cleaned up' {
        $job = [OctoTestStateJob]::new('LateKnown')
        # Unknown at the check before the stop call, known after it.
        $calls = [System.Collections.Generic.List[int]]::new()
        Mock -ModuleName Start-Octo Get-OctoJobHost { $calls.Add(1); if ($calls.Count -ge 2) { [pscustomobject]@{ ProcessId = 900400; StartTimeUtc = [datetime]::UtcNow; Process = $null } } }.GetNewClosure()
        $script:LateKnownEnded = $false
        Mock -ModuleName Start-Octo Get-OctoJobHostState { if ($script:LateKnownEnded) { 'Gone' } else { 'Alive' } }
        Mock -ModuleName Start-Octo Invoke-OctoJobStop { 'TimedOut' }
        # The host is gone only once the wait after its end returned: a read of the host before that wait would
        # still find it running.
        Mock -ModuleName Start-Octo Stop-Process { }
        Mock -ModuleName Start-Octo Wait-Process { $script:LateKnownEnded = $true }
        Mock -ModuleName Start-Octo Get-OctoProcessTree {
            $listing = [pscustomobject]@{ Processes = [System.Collections.Generic.List[object]]::new() }
            $listing.Processes.Add([pscustomobject]@{ ProcessId = 900401; ParentProcessId = 900400; Name = 'listed'; StartTimeUtc = [datetime]::UtcNow })
            $listing
        }
        Mock -ModuleName Start-Octo Stop-OctoOrphanedServiceProcess { $true }
        Mock -ModuleName Start-Octo Stop-OctoListedProcess { $true }
        $output = InModuleScope Start-Octo -Parameters @{ job = $job } { param($job) Stop-OctoServiceJob -Jobs @($job) -StopTimeoutSeconds 1 -WaitTimeoutSeconds 1 *>&1 | ForEach-Object { "$_" } }
        $output | Should -Contain 'Job LateKnown did not stop within 1 s; ending its host process (id 900400).'
        Should -Invoke -ModuleName Start-Octo Stop-Process -Times 1 -Exactly -ParameterFilter { $Id -eq 900400 }
        # After the end it waits for the host to be gone before it reads the host again.
        Should -Invoke -ModuleName Start-Octo Wait-Process -Times 1 -Exactly -ParameterFilter { $Id -eq 900400 }
        @($output | Where-Object { $_ -like '*could not be ended*' }) | Should -BeNullOrEmpty
        Should -Invoke -ModuleName Start-Octo Wait-Process -Times 1 -Exactly
        $snapshotLine = 'The processes listed below the host of job LateKnown while it ran were ended; a process that was not in the listing is not known to Start-Octo and may still be running.'
        if ($IsWindows) {
            Should -Invoke -ModuleName Start-Octo Stop-OctoOrphanedServiceProcess -Times 1 -Exactly -ParameterFilter { $JobName -eq 'LateKnown' -and $JobHost.ProcessId -eq 900400 }
            $output | Should -Not -Contain $snapshotLine
        }
        else {
            # The listing reaches the clean-up.
            Should -Invoke -ModuleName Start-Octo Stop-OctoListedProcess -Times 1 -Exactly -ParameterFilter { $JobName -eq 'LateKnown' -and @($Processes).Count -eq 1 -and $Processes[0].ProcessId -eq 900401 }
            # The listing is a snapshot: said after its processes ended, and the job is not known to be dealt with.
            $output | Should -Contain $snapshotLine
        }
        $output[-1] | Should -Be $(if ($IsWindows) { 'True' } else { 'False' })
    }

    It 'does not say that the listed processes were ended when one of them could not be ended (Linux and macOS)' -Skip:$IsWindows {
        $job = [OctoTestStateJob]::new('ListedNotEnded')
        Mock -ModuleName Start-Octo Get-OctoJobHost { [pscustomobject]@{ ProcessId = 900420; StartTimeUtc = [datetime]::UtcNow; Process = $null } }
        $script:ListedNotEndedHostEnded = $false
        Mock -ModuleName Start-Octo Get-OctoJobHostState { if ($script:ListedNotEndedHostEnded) { 'Gone' } else { 'Alive' } }
        Mock -ModuleName Start-Octo Invoke-OctoJobStop { 'TimedOut' }
        Mock -ModuleName Start-Octo Stop-Process { $script:ListedNotEndedHostEnded = $true }
        Mock -ModuleName Start-Octo Wait-Process { }
        Mock -ModuleName Start-Octo Get-OctoProcessTree {
            $listing = [pscustomobject]@{ Processes = [System.Collections.Generic.List[object]]::new() }
            $listing.Processes.Add([pscustomobject]@{ ProcessId = 900421; ParentProcessId = 900420; Name = 'listed'; StartTimeUtc = [datetime]::UtcNow })
            $listing
        }
        # The clean-up could not end the listed process.
        Mock -ModuleName Start-Octo Stop-OctoListedProcess { $false }
        $output = InModuleScope Start-Octo -Parameters @{ job = $job } { param($job) Stop-OctoServiceJob -Jobs @($job) -StopTimeoutSeconds 1 -WaitTimeoutSeconds 1 *>&1 | ForEach-Object { "$_" } }
        Should -Invoke -ModuleName Start-Octo Stop-OctoListedProcess -Times 1 -Exactly -ParameterFilter { $JobName -eq 'ListedNotEnded' -and @($Processes).Count -eq 1 -and $Processes[0].ProcessId -eq 900421 }
        @($output | Where-Object { $_ -like 'The processes listed below the host*' }) | Should -BeNullOrEmpty
        $output[-1] | Should -Be 'False'
    }

    It 'says that nothing was listed when the listing below a host it ended is empty (Linux and macOS)' -Skip:$IsWindows {
        $job = [OctoTestStateJob]::new('EmptyListing')
        Mock -ModuleName Start-Octo Get-OctoJobHost { [pscustomobject]@{ ProcessId = 900450; StartTimeUtc = [datetime]::UtcNow; Process = $null } }
        $script:EmptyListingHostEnded = $false
        Mock -ModuleName Start-Octo Get-OctoJobHostState { if ($script:EmptyListingHostEnded) { 'Gone' } else { 'Alive' } }
        Mock -ModuleName Start-Octo Invoke-OctoJobStop { 'TimedOut' }
        Mock -ModuleName Start-Octo Stop-Process { $script:EmptyListingHostEnded = $true }
        Mock -ModuleName Start-Octo Wait-Process { }
        # The host ran, and nothing was listed below it.
        Mock -ModuleName Start-Octo Get-OctoProcessTree { [pscustomobject]@{ Processes = [System.Collections.Generic.List[object]]::new() } }
        Mock -ModuleName Start-Octo Stop-OctoListedProcess { $true }
        $output = InModuleScope Start-Octo -Parameters @{ job = $job } { param($job) Stop-OctoServiceJob -Jobs @($job) -StopTimeoutSeconds 1 -WaitTimeoutSeconds 1 *>&1 | ForEach-Object { "$_" } }
        Should -Invoke -ModuleName Start-Octo Get-OctoProcessTree -Times 1 -Exactly
        Should -Invoke -ModuleName Start-Octo Stop-Process -Times 1 -Exactly -ParameterFilter { $Id -eq 900450 }
        $output | Should -Contain 'No process was listed below the host of job EmptyListing while it ran; a process that was not in the listing is not known to Start-Octo and may still be running.'
        # Neither the line of a host that ended without a listing, nor a line that says nothing is left or that
        # listed processes were ended.
        @($output | Where-Object { $_ -like '*ended without its job*' }) | Should -BeNullOrEmpty
        @($output | Where-Object { $_ -like '*is left*' }) | Should -BeNullOrEmpty
        @($output | Where-Object { $_ -like 'The processes listed below the host*' }) | Should -BeNullOrEmpty
        Should -Invoke -ModuleName Start-Octo Stop-OctoListedProcess -Times 0 -Exactly
        $output[-1] | Should -Be 'False'
    }

    It 'does not end a host that ended while the processes below it were listed, and still ends what was listed (Linux and macOS)' -Skip:$IsWindows {
        $job = [OctoTestStateJob]::new('EndedInListing')
        Mock -ModuleName Start-Octo Get-OctoJobHost { [pscustomobject]@{ ProcessId = 900430; StartTimeUtc = [datetime]::UtcNow; Process = $null } }
        # The host runs until the listing was taken and is gone right after it.
        $script:EndedInListingListed = $false
        Mock -ModuleName Start-Octo Get-OctoJobHostState { if ($script:EndedInListingListed) { 'Gone' } else { 'Alive' } }
        Mock -ModuleName Start-Octo Invoke-OctoJobStop { 'TimedOut' }
        Mock -ModuleName Start-Octo Stop-Process { }
        Mock -ModuleName Start-Octo Wait-Process { }
        Mock -ModuleName Start-Octo Get-OctoProcessTree {
            $script:EndedInListingListed = $true
            $listing = [pscustomobject]@{ Processes = [System.Collections.Generic.List[object]]::new() }
            $listing.Processes.Add([pscustomobject]@{ ProcessId = 900431; ParentProcessId = 900430; Name = 'listed'; StartTimeUtc = [datetime]::UtcNow })
            $listing
        }
        Mock -ModuleName Start-Octo Stop-OctoListedProcess { $true }
        $output = InModuleScope Start-Octo -Parameters @{ job = $job } { param($job) Stop-OctoServiceJob -Jobs @($job) -StopTimeoutSeconds 1 -WaitTimeoutSeconds 1 *>&1 | ForEach-Object { "$_" } }
        Should -Invoke -ModuleName Start-Octo Get-OctoProcessTree -Times 1 -Exactly
        Should -Invoke -ModuleName Start-Octo Stop-Process -Times 0 -Exactly
        $output | Should -Contain 'Job EndedInListing did not stop within 1 s; its host process (id 900430) had already ended.'
        @($output | Where-Object { $_ -like '*ending its host process*' }) | Should -BeNullOrEmpty
        Should -Invoke -ModuleName Start-Octo Stop-OctoListedProcess -Times 1 -Exactly -ParameterFilter { $JobName -eq 'EndedInListing' -and @($Processes).Count -eq 1 -and $Processes[0].ProcessId -eq 900431 }
        Should -Invoke -ModuleName Start-Octo Stop-OctoListedProcess -Times 1 -Exactly
        $output[-1] | Should -Be 'False'
    }

    It 'does not end a host whose start time cannot be read after the listing (Linux and macOS)' -Skip:$IsWindows {
        $job = [OctoTestStateJob]::new('UnreadableAfterListing')
        Mock -ModuleName Start-Octo Get-OctoJobHost { [pscustomobject]@{ ProcessId = 900440; StartTimeUtc = [datetime]::UtcNow; Process = $null } }
        $script:UnreadableAfterListingListed = $false
        Mock -ModuleName Start-Octo Get-OctoJobHostState { if ($script:UnreadableAfterListingListed) { 'Unreadable' } else { 'Alive' } }
        Mock -ModuleName Start-Octo Invoke-OctoJobStop { 'TimedOut' }
        Mock -ModuleName Start-Octo Stop-Process { }
        Mock -ModuleName Start-Octo Wait-Process { }
        Mock -ModuleName Start-Octo Get-OctoProcessTree {
            $script:UnreadableAfterListingListed = $true
            $listing = [pscustomobject]@{ Processes = [System.Collections.Generic.List[object]]::new() }
            $listing.Processes.Add([pscustomobject]@{ ProcessId = 900441; ParentProcessId = 900440; Name = 'listed'; StartTimeUtc = [datetime]::UtcNow })
            $listing
        }
        Mock -ModuleName Start-Octo Stop-OctoListedProcess { $true }
        $output = InModuleScope Start-Octo -Parameters @{ job = $job } { param($job) Stop-OctoServiceJob -Jobs @($job) -StopTimeoutSeconds 1 -WaitTimeoutSeconds 1 *>&1 | ForEach-Object { "$_" } }
        Should -Invoke -ModuleName Start-Octo Get-OctoProcessTree -Times 1 -Exactly
        $output | Should -Contain 'Job UnreadableAfterListing did not stop within 1 s; a process runs under the id 900440 of its host, but its start time cannot be read, so it is not ended; its services may still be running.'
        Should -Invoke -ModuleName Start-Octo Stop-Process -Times 0 -Exactly
        Should -Invoke -ModuleName Start-Octo Stop-OctoListedProcess -Times 0 -Exactly
        $output[-1] | Should -Be 'False'
    }

    It 'does not end a host whose process runs but whose start time cannot be read when its stop hits the limit' {
        $job = [OctoTestStateJob]::new('UnreadableHost')
        Mock -ModuleName Start-Octo Get-OctoJobHost { [pscustomobject]@{ ProcessId = 900410; StartTimeUtc = [datetime]::UtcNow; Process = $null } }
        Mock -ModuleName Start-Octo Get-OctoJobHostState { 'Unreadable' }
        Mock -ModuleName Start-Octo Invoke-OctoJobStop { 'TimedOut' }
        Mock -ModuleName Start-Octo Stop-Process { }
        Mock -ModuleName Start-Octo Stop-OctoOrphanedServiceProcess { $true }
        Mock -ModuleName Start-Octo Stop-OctoListedProcess { $true }
        $output = InModuleScope Start-Octo -Parameters @{ job = $job } { param($job) Stop-OctoServiceJob -Jobs @($job) -StopTimeoutSeconds 1 -WaitTimeoutSeconds 1 *>&1 | ForEach-Object { "$_" } }
        # Not taken for gone: the job gets its stop call.
        $output | Should -Contain 'Stopping job UnreadableHost'
        $output | Should -Contain 'Job UnreadableHost did not stop within 1 s; a process runs under the id 900410 of its host, but its start time cannot be read, so it is not ended; its services may still be running.'
        Should -Invoke -ModuleName Start-Octo Stop-Process -Times 0 -Exactly
        Should -Invoke -ModuleName Start-Octo Stop-OctoOrphanedServiceProcess -Times 0 -Exactly
        Should -Invoke -ModuleName Start-Octo Stop-OctoListedProcess -Times 0 -Exactly
        $output[-1] | Should -Be 'False'
    }
}

Describe 'Start-Octo closes with a line that matches the stop outcome' {
    It 'prints "Jobs stopped" only when the stop says every job was dealt with, and a warning otherwise' {
        $definition = (Get-Command Start-Octo).ScriptBlock.Ast
        $ifs = @($definition.FindAll({ param($a) $a -is [System.Management.Automation.Language.IfStatementAst] -and $a.Clauses[0].Item1.Extent.Text -match 'Stop-OctoServiceJob -Jobs \$jobs' }, $true))
        $ifs.Count | Should -Be 1
        $ifs[0].Clauses[0].Item2.Extent.Text | Should -Match 'Write-Host "Jobs stopped"'
        $ifs[0].ElseClause.Extent.Text | Should -Match 'Write-Warning "Not every job was stopped'
        @($definition.FindAll({ param($a) $a -is [System.Management.Automation.Language.StringConstantExpressionAst] -and $a.Value -eq 'Jobs stopped' }, $true)).Count | Should -Be 1
    }
}

Describe 'Stop calls that fail and jobs that failed by themselves' {
    It 'reports a stop call that throws by job name and message, keeps the job out of the wait and counts it as not stopped' {
        $job = [OctoTestThrowingStopJob]::new('ThrowingStop')
        $next = InModuleScope Start-Octo { Start-OctoServiceJob -Name 'AfterThrowing' -ScriptBlock { Start-Sleep -Seconds 300 } }
        # The real wait, recorded: which jobs the stop waits for is asserted, not how long it took.
        Mock -ModuleName Start-Octo Wait-Job { Microsoft.PowerShell.Core\Wait-Job @PesterBoundParameters }
        try {
            $output = InModuleScope Start-Octo -Parameters @{ jobs = @($job, $next) } {
                param($jobs) Stop-OctoServiceJob -Jobs $jobs -StopTimeoutSeconds 10 -WaitTimeoutSeconds 20 *>&1 | ForEach-Object { "$_" }
            }
            @($output | Where-Object { $_ -like 'Stopping job ThrowingStop failed: *stop failed on purpose*' }).Count | Should -Be 1
            $output | Should -Contain 'The stop of job ThrowingStop failed; its services may still be running.'
            # The stop goes on with the next job.
            $output | Should -Contain 'Stopping job AfterThrowing'
            $next.State | Should -Be 'Stopped'
            $output[-1] | Should -Be 'False'
            # The failed job still reads Running: it is kept out of the wait, which would take the whole 20 s for it.
            Should -Invoke -ModuleName Start-Octo Wait-Job -Times 1 -Exactly
            Should -Invoke -ModuleName Start-Octo Wait-Job -Times 0 -Exactly -ParameterFilter { @($Job.Name) -contains 'ThrowingStop' }
        }
        finally { Remove-TestJob $next }
    }

    It 'counts a Failed job as one that may have lost its host unless the reason is an error of its script' {
        # Only the job's own code sets a reason; the reasons are given through the seam Get-OctoJobFailureReason.
        # NoReason: the seam returns an empty list; RealNoReason: the real seam reads a Failed job that has no reason.
        $jobs = foreach ($name in 'Transport', 'ScriptError', 'NoReason', 'OtherReason', 'Completed', 'RealNoReason') {
            $fake = [OctoTestStateJob]::new($name)
            $fake.SetState($(if ($name -eq 'Completed') { 'Completed' } else { 'Failed' }))
            $fake
        }
        Mock -ModuleName Start-Octo Get-OctoJobFailureReason { [System.Management.Automation.Remoting.PSRemotingTransportException]::new('The background process ended.') } -ParameterFilter { $Job.Name -in 'Transport', 'Completed' }
        Mock -ModuleName Start-Octo Get-OctoJobFailureReason { [System.Management.Automation.RemoteException]::new('script failed') } -ParameterFilter { $Job.Name -eq 'ScriptError' }
        Mock -ModuleName Start-Octo Get-OctoJobFailureReason { } -ParameterFilter { $Job.Name -eq 'NoReason' }
        Mock -ModuleName Start-Octo Get-OctoJobFailureReason { [System.InvalidOperationException]::new('not seen yet') } -ParameterFilter { $Job.Name -eq 'OtherReason' }
        $result = InModuleScope Start-Octo -Parameters @{ jobs = $jobs } {
            param($jobs) $jobs | ForEach-Object { Test-OctoJobFailedWithoutScriptError -Job $_ }
        }
        $result | Should -Be @($true, $false, $true, $true, $false, $true)
    }

    It 'reads the host again for the clean-up of a Failed job, and warns while its host is still unknown' {
        $job = [OctoTestStateJob]::new('LateHost')
        $job.SetState('Failed')
        # Unknown at the check before the stop call (not known to be a child yet), known right after it.
        $calls = [System.Collections.Generic.List[int]]::new()
        Mock -ModuleName Start-Octo Get-OctoJobHost { $calls.Add(1); if ($calls.Count -ge 2) { [pscustomobject]@{ ProcessId = 900200; StartTimeUtc = [datetime]::UtcNow; Process = $null } } }.GetNewClosure()
        Mock -ModuleName Start-Octo Invoke-OctoJobStop { 'Stopped' }
        Mock -ModuleName Start-Octo Test-OctoJobFailedWithoutScriptError { $true }
        Mock -ModuleName Start-Octo Get-OctoJobHostState { 'Gone' }
        # The clean-up reports a process it could not end: the stop then says that not every job was stopped.
        Mock -ModuleName Start-Octo Stop-OctoOrphanedServiceProcess { $false }
        $output = InModuleScope Start-Octo -Parameters @{ job = $job } { param($job) Stop-OctoServiceJob -Jobs @($job) -StopTimeoutSeconds 1 -WaitTimeoutSeconds 1 *>&1 | ForEach-Object { "$_" } }
        if ($IsWindows) {
            Should -Invoke -ModuleName Start-Octo Stop-OctoOrphanedServiceProcess -Times 1 -Exactly -ParameterFilter { $JobHost.ProcessId -eq 900200 }
        }
        else {
            $output | Should -Contain 'The host process of job LateHost ended without its job; services it started may still be running (they cannot be found from the ended host on this OS).'
        }
        $output[-1] | Should -Be 'False'
        # Still unknown after the call: no clean-up entry, but a warning, and the job counts as not stopped.
        Mock -ModuleName Start-Octo Get-OctoJobHost { }
        $unknown = InModuleScope Start-Octo -Parameters @{ job = $job } { param($job) Stop-OctoServiceJob -Jobs @($job) -StopTimeoutSeconds 1 -WaitTimeoutSeconds 1 *>&1 | ForEach-Object { "$_" } }
        $unknown | Should -Be @('Stopping job LateHost', 'Job LateHost failed without an error of its script, and its host process is not known; its services may still be running.', 'False')
    }

    It 'warns and counts a Failed job as not dealt with when its host process still runs, and ends nothing' {
        $job = [OctoTestStateJob]::new('AliveLostHost')
        $job.SetState('Failed')
        Mock -ModuleName Start-Octo Get-OctoJobHost { [pscustomobject]@{ ProcessId = 900220; StartTimeUtc = [datetime]::UtcNow; Process = $null } }
        Mock -ModuleName Start-Octo Invoke-OctoJobStop { 'Stopped' }
        Mock -ModuleName Start-Octo Test-OctoJobFailedWithoutScriptError { $true }
        Mock -ModuleName Start-Octo Get-OctoJobHostState { 'Alive' }
        Mock -ModuleName Start-Octo Stop-Process { }
        Mock -ModuleName Start-Octo Stop-OctoOrphanedServiceProcess { $true }
        Mock -ModuleName Start-Octo Stop-OctoListedProcess { $true }
        $output = InModuleScope Start-Octo -Parameters @{ job = $job } { param($job) Stop-OctoServiceJob -Jobs @($job) -StopTimeoutSeconds 1 -WaitTimeoutSeconds 1 *>&1 | ForEach-Object { "$_" } }
        $output | Should -Be @('Stopping job AliveLostHost', 'Job AliveLostHost failed without an error of its script while its host process (id 900220) still runs; its services may still be running.', 'False')
        # Reported only: the host is not ended and nothing below it is looked for.
        Should -Invoke -ModuleName Start-Octo Stop-Process -Times 0 -Exactly
        Should -Invoke -ModuleName Start-Octo Stop-OctoOrphanedServiceProcess -Times 0 -Exactly
        Should -Invoke -ModuleName Start-Octo Stop-OctoListedProcess -Times 0 -Exactly
    }

    It 'warns and counts a Failed job as not dealt with when a process runs under its host''s id but its start time cannot be read' {
        $job = [OctoTestStateJob]::new('UnreadableLostHost')
        $job.SetState('Failed')
        Mock -ModuleName Start-Octo Get-OctoJobHost { [pscustomobject]@{ ProcessId = 900210; StartTimeUtc = [datetime]::UtcNow; Process = $null } }
        Mock -ModuleName Start-Octo Invoke-OctoJobStop { 'Stopped' }
        Mock -ModuleName Start-Octo Test-OctoJobFailedWithoutScriptError { $true }
        Mock -ModuleName Start-Octo Get-OctoJobHostState { 'Unreadable' }
        Mock -ModuleName Start-Octo Stop-OctoOrphanedServiceProcess { $true }
        Mock -ModuleName Start-Octo Stop-OctoListedProcess { $true }
        $output = InModuleScope Start-Octo -Parameters @{ job = $job } { param($job) Stop-OctoServiceJob -Jobs @($job) -StopTimeoutSeconds 1 -WaitTimeoutSeconds 1 *>&1 | ForEach-Object { "$_" } }
        $output | Should -Be @('Stopping job UnreadableLostHost', 'Job UnreadableLostHost failed without an error of its script; a process runs under the id 900210 of its host, but its start time cannot be read, so the host could not be checked; its services may still be running.', 'False')
        # Not taken for gone: no clean-up below an id that may belong to the host or to another process.
        Should -Invoke -ModuleName Start-Octo Stop-OctoOrphanedServiceProcess -Times 0 -Exactly
        Should -Invoke -ModuleName Start-Octo Stop-OctoListedProcess -Times 0 -Exactly
    }

    It 'reports a Failed job without losing the stop when ErrorActionPreference is Stop in the global scope' {
        # In a child pwsh: the global preference must not leak into this Pester process.
        $probe = Join-Path $TestDrive 'eap-stop.ps1'
        Set-Content -Path $probe -Value @'
param([string]$ModulePath)
$global:ErrorActionPreference = 'Stop'
$module = Import-Module $ModulePath -Force -PassThru
& $module {
    $job = Start-OctoServiceJob -Name 'ThrowsInScript' -ScriptBlock { 'output before the error'; throw 'script failed on purpose' }
    Wait-Job -Job $job -Timeout 60 | Out-Null
    try {
        $lines = @(Write-OctoEndedServiceJob -Job $job 6>$null 3>$null 2>$null)
        'RETURNED'
        $lines
    }
    catch { "THREW $($_.Exception.GetType().Name): $($_.Exception.Message)" }
    finally { Remove-Job -Job $job -Force }
}
'@
        $output = @(& $script:Pwsh -NoProfile -NonInteractive -File $probe -ModulePath $script:ModulePath 2>&1 | ForEach-Object { "$_" })
        @($output | Where-Object { $_ -like 'THREW*' }) | Should -BeNullOrEmpty
        $output | Should -Contain 'RETURNED'
        $output | Should -Contain 'output before the error'
    }

    It 'stops a job whose script failed and gives it no clean-up' {
        $job = InModuleScope Start-Octo { Start-OctoServiceJob -Name 'ScriptFailed' -ScriptBlock { throw 'script failed on purpose' } }
        try {
            Wait-Job -Job $job -Timeout 60 | Out-Null
            $job.State | Should -Be 'Failed'
            Mock -ModuleName Start-Octo Stop-OctoOrphanedServiceProcess { $true }
            $output = InModuleScope Start-Octo -Parameters @{ job = $job } {
                param($job) Stop-OctoServiceJob -Jobs @($job) -StopTimeoutSeconds 10 -WaitTimeoutSeconds 10 *>&1 | ForEach-Object { "$_" }
            }
            $output | Should -Be @('Stopping job ScriptFailed', 'True')
            Should -Invoke -ModuleName Start-Octo Stop-OctoOrphanedServiceProcess -Times 0 -Exactly
        }
        finally { Remove-TestJob $job }
    }
}

Describe 'The Linux and macOS listing below a host that is ended at the stop limit (runs on every OS)' {
    It 'lists a newer child and its grandchild, and no process older than the host or than its own parent' {
        $hostStart = [datetime]::UtcNow.AddMinutes(-30)
        # Id, parent id, name, minutes after the host; 'early' starts after the host but before its own parent.
        $rows = @(
            , @(910002, 910001, 'older', -30)
            , @(910003, 910001, 'child', 1)
            , @(910004, 910003, 'grandchild', 2)
            , @(910006, 910003, 'early', 0.5)
            , @(910005, 910099, 'unrelated', 3)
        )
        # Each row is read with the parent that runs under its parent id: the host, or the row with that id.
        $startOf = @{ 910001 = $hostStart }
        foreach ($row in $rows) { $startOf[$row[0]] = $hostStart.AddMinutes($row[3]) }
        $all = foreach ($row in $rows) {
            $parentStart = if ($startOf.ContainsKey($row[1])) { $startOf[$row[1]] } else { $hostStart.AddMinutes(-60) }
            [pscustomobject]@{ Id = $row[0]; ProcessName = $row[2]; StartTime = $hostStart.AddMinutes($row[3]).ToLocalTime(); Parent = [pscustomobject]@{ Id = $row[1]; StartTime = $parentStart.ToLocalTime() } }
        }
        Mock -ModuleName Start-Octo Get-Process { $all }.GetNewClosure()
        $tree = InModuleScope Start-Octo -Parameters @{ start = $hostStart } { param($start) Get-OctoProcessTree -ProcessId 910001 -StartTimeUtc $start }
        @($tree.Processes | ForEach-Object ProcessId) | Should -Be @(910003, 910004)
    }

    It 'leaves out a process without a readable parent or start time, also below the host' {
        $hostStart = [datetime]::UtcNow.AddMinutes(-30)
        $hostParent = [pscustomobject]@{ Id = 910001; StartTime = $hostStart.ToLocalTime() }
        $newer = $hostStart.AddMinutes(1).ToLocalTime()
        # A getter that throws reads as empty in PowerShell, for a property of a real process as for these rows.
        $parentThrows = [pscustomobject]@{ Id = 910031; ProcessName = 'parentThrows'; StartTime = $newer }
        $parentThrows | Add-Member -MemberType ScriptProperty -Name Parent -Value { throw 'the parent cannot be read' }
        $startThrows = [pscustomobject]@{ Id = 910020; ProcessName = 'startThrows'; Parent = $hostParent }
        $startThrows | Add-Member -MemberType ScriptProperty -Name StartTime -Value { throw 'the start time cannot be read' }
        $parentWithoutStart = [pscustomobject]@{ Id = 910001 }
        $parentWithoutStart | Add-Member -MemberType ScriptProperty -Name StartTime -Value { throw 'the start time of the parent cannot be read' }
        $all = @(
            # A child of the host with a parent and a start time: listed.
            [pscustomobject]@{ Id = 910003; ProcessName = 'child'; StartTime = $newer; Parent = $hostParent }
            # The Parent property gives nothing (as it does when the process's own start time cannot be read).
            [pscustomobject]@{ Id = 910030; ProcessName = 'noParent'; StartTime = $newer; Parent = $null }
            $parentThrows
            # Below the host, but its start time cannot be read.
            $startThrows
            # Below the host's id, but the start time of the parent it was read with cannot be read.
            [pscustomobject]@{ Id = 910021; ProcessName = 'parentStartThrows'; StartTime = $newer; Parent = $parentWithoutStart }
        )
        Mock -ModuleName Start-Octo Get-Process { $all }.GetNewClosure()
        # Every stream: the tree is the only thing the listing gives, no error and no warning.
        $output = @(InModuleScope Start-Octo -Parameters @{ start = $hostStart } { param($start) Get-OctoProcessTree -ProcessId 910001 -StartTimeUtc $start *>&1 })
        $output.Count | Should -Be 1
        $tree = $output[0]
        @($tree.Processes | ForEach-Object ProcessId) | Should -Be @(910003)
        @($tree.PSObject.Properties | ForEach-Object Name) | Should -Be @('Processes')
        # A listed row holds the ids, the start times and the name, nothing else of the process (no command line).
        @($tree.Processes[0].PSObject.Properties | ForEach-Object Name) | Should -Be @('ProcessId', 'ParentProcessId', 'ParentStartTimeUtc', 'Name', 'StartTimeUtc')
    }

    It 'ends and reports a listed process with an empty name like any other' {
        $listed = @([pscustomobject]@{ ProcessId = 910003; Name = ''; StartTimeUtc = [datetime]::UtcNow.AddMinutes(-20) })
        Use-RunningProcessMock -Rows $listed
        $output = InModuleScope Start-Octo -Parameters @{ listed = $listed } { param($listed) Stop-OctoListedProcess -JobName 'Stuck' -Processes $listed *>&1 | ForEach-Object { "$_" } }
        $output | Should -Be @('Ended  (id 910003), started by the host of job Stuck', 'True')
        Should -Invoke -ModuleName Start-Octo Stop-Process -Times 1 -Exactly -ParameterFilter { $Id -contains 910003 }
    }

    It 'does not end a listed process whose id now belongs to a process with another start time' {
        $listed = @(
            [pscustomobject]@{ ProcessId = 910003; Name = 'child'; StartTimeUtc = [datetime]::UtcNow.AddMinutes(-20) }
            [pscustomobject]@{ ProcessId = 910004; Name = 'grandchild'; StartTimeUtc = [datetime]::UtcNow.AddMinutes(-19) }
        )
        Use-RunningProcessMock -Rows $listed -Reused 910004
        $output = InModuleScope Start-Octo -Parameters @{ listed = $listed } { param($listed) Stop-OctoListedProcess -JobName 'Stuck' -Processes $listed *>&1 | ForEach-Object { "$_" } }
        $output | Should -Be @('Ended child (id 910003), started by the host of job Stuck', 'grandchild (id 910004), started by the host of job Stuck, had already ended', 'True')
        Should -Invoke -ModuleName Start-Octo Stop-Process -Times 0 -Exactly -ParameterFilter { $Id -contains 910004 }
        Should -Invoke -ModuleName Start-Octo Stop-Process -Times 1 -Exactly
    }

    It 'warns, ends nothing and returns $false when a listed process runs but its start time cannot be read' {
        $listed = @([pscustomobject]@{ ProcessId = 910003; Name = 'child'; StartTimeUtc = [datetime]::UtcNow.AddMinutes(-20) })
        Mock -ModuleName Start-Octo Get-Process { }
        Mock -ModuleName Start-Octo Get-Process { [pscustomobject]@{ Id = 910003 } } -ParameterFilter { $Id -contains 910003 }   # it runs
        Mock -ModuleName Start-Octo Get-OctoProcessStartTimeUtc { }                                                             # unreadable
        Mock -ModuleName Start-Octo Stop-Process { }
        Mock -ModuleName Start-Octo Wait-Process { }
        $output = InModuleScope Start-Octo -Parameters @{ listed = $listed } { param($listed) Stop-OctoListedProcess -JobName 'Stuck' -Processes $listed *>&1 | ForEach-Object { "$_" } }
        $output | Should -Be @('A process runs under the id 910003 of child, started by the host of job Stuck, but its start time cannot be read; it was not ended and may still be running.', 'False')
        Should -Invoke -ModuleName Start-Octo Stop-Process -Times 0 -Exactly
    }

    It 'does not list a process whose own parent below the host has already ended' {
        $hostStart = [datetime]::UtcNow.AddMinutes(-30)
        # Host 910001 -> intermediate 910010 (ended, so not in the list) -> 910011, whose parent id is the missing intermediate.
        $all = @(
            [pscustomobject]@{ Id = 910003; ProcessName = 'child'; StartTime = $hostStart.AddMinutes(1).ToLocalTime(); Parent = [pscustomobject]@{ Id = 910001; StartTime = $hostStart.ToLocalTime() } }
            [pscustomobject]@{ Id = 910011; ProcessName = 'orphan'; StartTime = $hostStart.AddMinutes(3).ToLocalTime(); Parent = [pscustomobject]@{ Id = 910010; StartTime = $hostStart.AddMinutes(2).ToLocalTime() } }
        )
        Mock -ModuleName Start-Octo Get-Process { $all }.GetNewClosure()
        $tree = InModuleScope Start-Octo -Parameters @{ start = $hostStart } { param($start) Get-OctoProcessTree -ProcessId 910001 -StartTimeUtc $start }
        @($tree.Processes | ForEach-Object ProcessId) | Should -Be @(910003)
    }

    It 'does not list a process whose parent id belongs to a process with another start time' {
        $hostStart = [datetime]::UtcNow.AddMinutes(-30)
        # The processes are not read at one moment: by the time a row is read, the id of the host or of a listed
        # child may belong to another process, and that process's children carry the same parent id.
        $all = @(
            [pscustomobject]@{ Id = 910003; ProcessName = 'child'; StartTime = $hostStart.AddMinutes(1).ToLocalTime(); Parent = [pscustomobject]@{ Id = 910001; StartTime = $hostStart.ToLocalTime() } }
            # Read with a parent under the host's id that started after the host.
            [pscustomobject]@{ Id = 910007; ProcessName = 'belowOtherHost'; StartTime = $hostStart.AddMinutes(3).ToLocalTime(); Parent = [pscustomobject]@{ Id = 910001; StartTime = $hostStart.AddMinutes(2).ToLocalTime() } }
            # Read with a parent under the host's id whose start time is 5 ms off the host's.
            [pscustomobject]@{ Id = 910009; ProcessName = 'belowNearHost'; StartTime = $hostStart.AddMinutes(4).ToLocalTime(); Parent = [pscustomobject]@{ Id = 910001; StartTime = $hostStart.AddMilliseconds(5).ToLocalTime() } }
            # Read with a parent under the listed child's id that started after the child.
            [pscustomobject]@{ Id = 910008; ProcessName = 'belowOtherChild'; StartTime = $hostStart.AddMinutes(6).ToLocalTime(); Parent = [pscustomobject]@{ Id = 910003; StartTime = $hostStart.AddMinutes(5).ToLocalTime() } }
        )
        Mock -ModuleName Start-Octo Get-Process { $all }.GetNewClosure()
        $tree = InModuleScope Start-Octo -Parameters @{ start = $hostStart } { param($start) Get-OctoProcessTree -ProcessId 910001 -StartTimeUtc $start }
        @($tree.Processes | ForEach-Object ProcessId) | Should -Be @(910003)
    }
}

Describe 'The Windows clean-up below a host that ended' {
    BeforeAll {
        # The walk reads the process list through Get-OctoWindowsProcessRow, which these tests mock, so they run on
        # every OS; the call of Get-CimInstance behind it has its own Describe below, on Windows only.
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
            New-CimRow 900006 900003 'early.exe' 0.5              # after the host, but before its parent: not its child
            New-CimRow 900005 900099 'unrelated.exe' 3
        )
    }

    It 'ends a newer child and its grandchild, and skips a child older than the host or than its own parent' {
        $rows = $script:CimRows
        Mock -ModuleName Start-Octo Get-OctoWindowsProcessRow { $rows }.GetNewClosure()
        Use-RunningProcessMock -Rows $rows
        $output = InModuleScope Start-Octo -Parameters @{ jobHost = [pscustomobject]@{ ProcessId = $script:HostId; StartTimeUtc = $script:HostStartUtc } } {
            param($jobHost) Stop-OctoOrphanedServiceProcess -JobName 'Gone' -JobHost $jobHost *>&1 | ForEach-Object { "$_" }
        }
        $output | Should -Be @('Ended child.exe (id 900003), started by the host of job Gone', 'Ended grandchild.exe (id 900004), started by the host of job Gone', 'True')
        Should -Invoke -ModuleName Start-Octo Stop-Process -Times 1 -Exactly -ParameterFilter { $Id -contains 900003 }
        Should -Invoke -ModuleName Start-Octo Stop-Process -Times 1 -Exactly -ParameterFilter { $Id -contains 900004 }
        Should -Invoke -ModuleName Start-Octo Stop-Process -Times 2 -Exactly
    }

    # The local CreationDate only differs from UTC where the local time zone is not UTC.
    It 'compares the local CreationDate of Win32_Process in UTC' -Skip:([TimeZoneInfo]::Local.GetUtcOffset([datetime]::Now) -eq [TimeSpan]::Zero) {
        # A row half the UTC offset away from the host: east of UTC created before the host (must be skipped), west
        # of UTC after it (must be ended). Compared without the conversion, each lands on the other side.
        $offset = [TimeZoneInfo]::Local.GetUtcOffset([datetime]::Now)
        $rows = @(New-CimRow 900007 $script:HostId 'zone.exe' (- $offset.TotalMinutes / 2))
        Mock -ModuleName Start-Octo Get-OctoWindowsProcessRow { $rows }.GetNewClosure()
        Use-RunningProcessMock -Rows $rows
        $output = InModuleScope Start-Octo -Parameters @{ jobHost = [pscustomobject]@{ ProcessId = $script:HostId; StartTimeUtc = $script:HostStartUtc } } {
            param($jobHost) Stop-OctoOrphanedServiceProcess -JobName 'Gone' -JobHost $jobHost *>&1 | ForEach-Object { "$_" }
        }
        if ($offset -gt [TimeSpan]::Zero) {
            $output | Should -Be @('No process linked to the host of job Gone through running parents is left', 'True')
        }
        else {
            $output | Should -Be @('Ended zone.exe (id 900007), started by the host of job Gone', 'True')
        }
    }

    It 'does not end a listed process whose id now belongs to a process with another start time' {
        $rows = @($script:CimRows | Where-Object Name -in 'child.exe', 'grandchild.exe')
        Mock -ModuleName Start-Octo Get-OctoWindowsProcessRow { $rows }.GetNewClosure()
        Use-RunningProcessMock -Rows $rows -Reused 900004
        $output = InModuleScope Start-Octo -Parameters @{ jobHost = [pscustomobject]@{ ProcessId = $script:HostId; StartTimeUtc = $script:HostStartUtc } } {
            param($jobHost) Stop-OctoOrphanedServiceProcess -JobName 'Gone' -JobHost $jobHost *>&1 | ForEach-Object { "$_" }
        }
        $output | Should -Be @('Ended child.exe (id 900003), started by the host of job Gone', 'grandchild.exe (id 900004), started by the host of job Gone, had already ended', 'True')
        Should -Invoke -ModuleName Start-Octo Stop-Process -Times 0 -Exactly -ParameterFilter { $Id -contains 900004 }
    }

    It 'reports "could not end" only for the same process, not for a new process that took the id' {
        $rows = @($script:CimRows | Where-Object Name -eq 'child.exe')
        Mock -ModuleName Start-Octo Get-OctoWindowsProcessRow { $rows }.GetNewClosure()
        # Ended, then the id goes to a new process at once: the check after the stop sees another start time.
        $calls = [System.Collections.Generic.List[int]]::new()
        $creationUtc = $rows[0].CreationDate.ToUniversalTime()
        Mock -ModuleName Start-Octo Get-Process { }
        Mock -ModuleName Start-Octo Get-Process { [pscustomobject]@{ Id = 900003 } } -ParameterFilter { $Id -contains 900003 }   # the new process
        Mock -ModuleName Start-Octo Stop-Process { }
        Mock -ModuleName Start-Octo Wait-Process { }
        Mock -ModuleName Start-Octo Get-OctoProcessStartTimeUtc { $calls.Add(1); if ($calls.Count -eq 1) { $creationUtc } else { $creationUtc.AddSeconds(30) } }.GetNewClosure()
        $output = InModuleScope Start-Octo -Parameters @{ jobHost = [pscustomobject]@{ ProcessId = $script:HostId; StartTimeUtc = $script:HostStartUtc } } {
            param($jobHost) Stop-OctoOrphanedServiceProcess -JobName 'Gone' -JobHost $jobHost *>&1 | ForEach-Object { "$_" }
        }
        $output | Should -Be @('Ended child.exe (id 900003), started by the host of job Gone', 'True')
    }

    It 'ends nothing and warns when another process runs under the host''s id' {
        Mock -ModuleName Start-Octo Get-OctoWindowsProcessRow { }
        Mock -ModuleName Start-Octo Get-Process { [pscustomobject]@{ Id = 900001 } } -ParameterFilter { $Id -contains 900001 }
        Mock -ModuleName Start-Octo Stop-Process { }
        $output = InModuleScope Start-Octo -Parameters @{ jobHost = [pscustomobject]@{ ProcessId = $script:HostId; StartTimeUtc = $script:HostStartUtc } } {
            param($jobHost) Stop-OctoOrphanedServiceProcess -JobName 'Gone' -JobHost $jobHost *>&1 | ForEach-Object { "$_" }
        }
        $output | Should -Be @('Another process runs under the id 900001 of the host of job Gone by now; not looking for processes the host started.', 'False')
        Should -Invoke -ModuleName Start-Octo Get-OctoWindowsProcessRow -Times 0 -Exactly
        Should -Invoke -ModuleName Start-Octo Stop-Process -Times 0 -Exactly
    }

    It 'warns when the process list cannot be read, and says so when nothing is left below the host' {
        Mock -ModuleName Start-Octo Get-Process { }
        Mock -ModuleName Start-Octo Stop-Process { }
        # A list that cannot be read: Get-OctoWindowsProcessRow gives nothing.
        Mock -ModuleName Start-Octo Get-OctoWindowsProcessRow { }
        $jobHost = [pscustomobject]@{ ProcessId = $script:HostId; StartTimeUtc = $script:HostStartUtc }
        $failed = InModuleScope Start-Octo -Parameters @{ jobHost = $jobHost } { param($jobHost) Stop-OctoOrphanedServiceProcess -JobName 'Gone' -JobHost $jobHost *>&1 | ForEach-Object { "$_" } }
        $failed | Should -Be @('The process list could not be read; the processes the host of job Gone started were not looked for and may still be running.', 'False')
        $unrelated = @($script:CimRows | Where-Object Name -eq 'unrelated.exe')
        Mock -ModuleName Start-Octo Get-OctoWindowsProcessRow { $unrelated }.GetNewClosure()
        $none = InModuleScope Start-Octo -Parameters @{ jobHost = $jobHost } { param($jobHost) Stop-OctoOrphanedServiceProcess -JobName 'Gone' -JobHost $jobHost *>&1 | ForEach-Object { "$_" } }
        $none | Should -Be @('No process linked to the host of job Gone through running parents is left', 'True')
        Should -Invoke -ModuleName Start-Octo Stop-Process -Times 0 -Exactly
    }

    It 'warns instead of reporting a process as ended when it still runs afterwards' {
        $rows = @($script:CimRows | Where-Object Name -eq 'child.exe')
        Mock -ModuleName Start-Octo Get-OctoWindowsProcessRow { $rows }.GetNewClosure()
        Use-RunningProcessMock -Rows $rows -Survives 900003
        $output = InModuleScope Start-Octo -Parameters @{ jobHost = [pscustomobject]@{ ProcessId = $script:HostId; StartTimeUtc = $script:HostStartUtc } } {
            param($jobHost) Stop-OctoOrphanedServiceProcess -JobName 'Gone' -JobHost $jobHost *>&1 | ForEach-Object { "$_" }
        }
        $output | Should -Be @('Could not end child.exe (id 900003), started by the host of job Gone.', 'False')
    }

    It 'warns, ends nothing and counts the job as not dealt with when a listed process runs but its start time cannot be read' {
        $rows = @($script:CimRows | Where-Object Name -eq 'child.exe')
        Mock -ModuleName Start-Octo Get-OctoWindowsProcessRow { $rows }.GetNewClosure()
        Mock -ModuleName Start-Octo Get-Process { }
        Mock -ModuleName Start-Octo Get-Process { [pscustomobject]@{ Id = 900003 } } -ParameterFilter { $Id -contains 900003 }   # it runs
        Mock -ModuleName Start-Octo Get-OctoProcessStartTimeUtc { }                                                             # unreadable
        Mock -ModuleName Start-Octo Stop-Process { }
        Mock -ModuleName Start-Octo Wait-Process { }
        $output = InModuleScope Start-Octo -Parameters @{ jobHost = [pscustomobject]@{ ProcessId = $script:HostId; StartTimeUtc = $script:HostStartUtc } } {
            param($jobHost) Stop-OctoOrphanedServiceProcess -JobName 'Gone' -JobHost $jobHost *>&1 | ForEach-Object { "$_" }
        }
        $output | Should -Be @('A process runs under the id 900003 of child.exe, started by the host of job Gone, but its start time cannot be read; it was not ended and may still be running.', 'False')
        Should -Invoke -ModuleName Start-Octo Stop-Process -Times 0 -Exactly
    }

    It 'warns instead of reporting a process as ended when its start time cannot be read after the end' {
        $rows = @($script:CimRows | Where-Object Name -eq 'child.exe')
        Mock -ModuleName Start-Octo Get-OctoWindowsProcessRow { $rows }.GetNewClosure()
        # Readable before the end, unreadable in the check after it, while a process still runs under the id.
        $calls = [System.Collections.Generic.List[int]]::new()
        $creationUtc = $rows[0].CreationDate.ToUniversalTime()
        Mock -ModuleName Start-Octo Get-Process { }
        Mock -ModuleName Start-Octo Get-Process { [pscustomobject]@{ Id = 900003 } } -ParameterFilter { $Id -contains 900003 }
        Mock -ModuleName Start-Octo Get-OctoProcessStartTimeUtc { $calls.Add(1); if ($calls.Count -eq 1) { $creationUtc } }.GetNewClosure()
        Mock -ModuleName Start-Octo Stop-Process { }
        Mock -ModuleName Start-Octo Wait-Process { }
        $output = InModuleScope Start-Octo -Parameters @{ jobHost = [pscustomobject]@{ ProcessId = $script:HostId; StartTimeUtc = $script:HostStartUtc } } {
            param($jobHost) Stop-OctoOrphanedServiceProcess -JobName 'Gone' -JobHost $jobHost *>&1 | ForEach-Object { "$_" }
        }
        $output | Should -Be @('A process still runs under the id 900003 of child.exe, started by the host of job Gone, but its start time cannot be read; it may not have ended.', 'False')
        Should -Invoke -ModuleName Start-Octo Stop-Process -Times 1 -Exactly -ParameterFilter { $Id -contains 900003 }
    }

    It 'does not reach a process whose own parent below the host has already ended' {
        # Host -> intermediate 900010 (ended, so not in the list) -> 900011, whose parent id is the missing intermediate.
        $rows = @(
            New-CimRow 900003 $script:HostId 'child.exe' 1
            New-CimRow 900011 900010 'orphan.exe' 3
        )
        Mock -ModuleName Start-Octo Get-OctoWindowsProcessRow { $rows }.GetNewClosure()
        Use-RunningProcessMock -Rows $rows
        $output = InModuleScope Start-Octo -Parameters @{ jobHost = [pscustomobject]@{ ProcessId = $script:HostId; StartTimeUtc = $script:HostStartUtc } } {
            param($jobHost) Stop-OctoOrphanedServiceProcess -JobName 'Gone' -JobHost $jobHost *>&1 | ForEach-Object { "$_" }
        }
        $output | Should -Be @('Ended child.exe (id 900003), started by the host of job Gone', 'True')
        @($output | Where-Object { $_ -like '*900011*' }) | Should -BeNullOrEmpty
        Should -Invoke -ModuleName Start-Octo Stop-Process -Times 0 -Exactly -ParameterFilter { $Id -contains 900011 }
    }

    It 'warns by job name about a row below the host whose CreationDate cannot be read, ends it not and returns $false' {
        $readable = @(New-CimRow 900003 $script:HostId 'child.exe' 1)
        $rows = $readable + @(
            # Below the host and below the found child, CreationDate unreadable.
            [pscustomobject]@{ ProcessId = 900020; ParentProcessId = $script:HostId; Name = 'hidden.exe'; CreationDate = $null }
            [pscustomobject]@{ ProcessId = 900021; ParentProcessId = 900003; Name = 'hiddenGrandchild.exe'; CreationDate = $null }
            # Elsewhere: no readable parent, and an unreadable CreationDate below an unrelated process.
            [pscustomobject]@{ ProcessId = 900030; ParentProcessId = $null; Name = 'noParent.exe'; CreationDate = $null }
            [pscustomobject]@{ ProcessId = 900031; ParentProcessId = 900099; Name = 'unrelated.exe'; CreationDate = $null }
        )
        Mock -ModuleName Start-Octo Get-OctoWindowsProcessRow { $rows }.GetNewClosure()
        Use-RunningProcessMock -Rows $readable
        $jobHost = [pscustomobject]@{ ProcessId = $script:HostId; StartTimeUtc = $script:HostStartUtc }
        $output = InModuleScope Start-Octo -Parameters @{ jobHost = $jobHost } { param($jobHost) Stop-OctoOrphanedServiceProcess -JobName 'Gone' -JobHost $jobHost *>&1 | ForEach-Object { "$_" } }
        $output | Should -Be @(
            'hidden.exe (id 900020) was found below the host of job Gone, but its start time cannot be read; it could not be checked, was not ended and may still be running.'
            'hiddenGrandchild.exe (id 900021) was found below the host of job Gone, but its start time cannot be read; it could not be checked, was not ended and may still be running.'
            'Ended child.exe (id 900003), started by the host of job Gone'
            'False')
        Should -Invoke -ModuleName Start-Octo Stop-Process -Times 1 -Exactly
        # Only an unreadable row below the host: no "nothing is left" line, still $false.
        $onlyHidden = @($rows | Where-Object Name -eq 'hidden.exe')
        Mock -ModuleName Start-Octo Get-OctoWindowsProcessRow { $onlyHidden }.GetNewClosure()
        $hidden = InModuleScope Start-Octo -Parameters @{ jobHost = $jobHost } { param($jobHost) Stop-OctoOrphanedServiceProcess -JobName 'Gone' -JobHost $jobHost *>&1 | ForEach-Object { "$_" } }
        $hidden | Should -Be @('hidden.exe (id 900020) was found below the host of job Gone, but its start time cannot be read; it could not be checked, was not ended and may still be running.', 'False')
    }

    Context 'The second look at the process list after the found processes ended' {
        BeforeAll {
            # The first read of the process list gives the list the walk works on, every later read -Second; a script
            # block as -Second runs instead (a list that cannot be read gives nothing). Returns the list that counts
            # the reads.
            # -Running: the rows of the first list that run (default all of it; a row without a CreationDate cannot be
            # among them); -Survives as in Use-RunningProcessMock.
            function script:Use-TwoProcessListMock([object[]]$First, [object]$Second, [object[]]$Running = $First, [int[]]$Survives = @()) {
                $calls = [System.Collections.Generic.List[int]]::new()
                Mock -ModuleName Start-Octo Get-OctoWindowsProcessRow {
                    $calls.Add(1)
                    if ($calls.Count -eq 1) { return $First }
                    if ($Second -is [scriptblock]) { return & $Second }
                    $Second
                }.GetNewClosure()
                Use-RunningProcessMock -Rows $Running -Survives $Survives
                , $calls
            }
            # Rows as a second read of the process list gives them: equal values in other objects.
            function script:Copy-CimRow([object[]]$Rows) {
                foreach ($row in $Rows) {
                    $creation = if ($null -ne $row.CreationDate) { [datetime]::new($row.CreationDate.Ticks, $row.CreationDate.Kind) }
                    [pscustomobject]@{ ProcessId = $row.ProcessId; ParentProcessId = $row.ParentProcessId; Name = $row.Name; CreationDate = $creation }
                }
            }
            $script:EndedLines = @('Ended child.exe (id 900003), started by the host of job Gone', 'Ended grandchild.exe (id 900004), started by the host of job Gone')
        }

        It 'reports a process that a found process started after the list was taken, ends it not and returns $false' {
            # The ended processes are gone from the second list; what they started keeps the dead parent's id.
            $second = @(Copy-CimRow ($script:CimRows | Where-Object Name -notin 'child.exe', 'grandchild.exe')) + @(New-CimRow 900050 900003 'late.exe' 4)
            $calls = Use-TwoProcessListMock -First $script:CimRows -Second $second
            $output = InModuleScope Start-Octo -Parameters @{ jobHost = [pscustomobject]@{ ProcessId = $script:HostId; StartTimeUtc = $script:HostStartUtc } } {
                param($jobHost) Stop-OctoOrphanedServiceProcess -JobName 'Gone' -JobHost $jobHost *>&1 | ForEach-Object { "$_" }
            }
            $output | Should -Be ($script:EndedLines + @(
                    'late.exe (id 900050) was not in the process list when it was taken and may have been started by a process the host of job Gone had started; it was not ended and may still be running.'
                    'False'))
            Should -Invoke -ModuleName Start-Octo Stop-Process -Times 1 -Exactly -ParameterFilter { $Id -contains 900003 }
            Should -Invoke -ModuleName Start-Octo Stop-Process -Times 1 -Exactly -ParameterFilter { $Id -contains 900004 }
            Should -Invoke -ModuleName Start-Octo Stop-Process -Times 2 -Exactly
            $calls.Count | Should -Be 2
        }

        It 'returns $true when the second list shows nothing new below the found processes' {
            # The rows that are left without the ended processes (the unchanged 'early.exe' below the ended child
            # among them), a new process elsewhere, a new process that took the id of the ended grandchild below an
            # unrelated parent, and a child that process started: its parent id is the id of a found process, but
            # the process that runs there now is another one and is not older than its child.
            $second = @(Copy-CimRow ($script:CimRows | Where-Object Name -notin 'child.exe', 'grandchild.exe')) + @(
                New-CimRow 900060 900099 'elsewhere.exe' 5
                New-CimRow 900004 900099 'reuser.exe' 6
                New-CimRow 900061 900004 'reuserChild.exe' 6.5
            )
            $calls = Use-TwoProcessListMock -First $script:CimRows -Second $second
            $output = InModuleScope Start-Octo -Parameters @{ jobHost = [pscustomobject]@{ ProcessId = $script:HostId; StartTimeUtc = $script:HostStartUtc } } {
                param($jobHost) Stop-OctoOrphanedServiceProcess -JobName 'Gone' -JobHost $jobHost *>&1 | ForEach-Object { "$_" }
            }
            $output | Should -Be ($script:EndedLines + @('True'))
            $calls.Count | Should -Be 2
            Should -Invoke -ModuleName Start-Octo Stop-Process -Times 2 -Exactly
        }

        It 'reports a process that took the id of a listed one below a found process' {
            # The first list had 'early.exe' under 900006 below the found child; now another process runs there.
            $second = @(Copy-CimRow ($script:CimRows | Where-Object Name -notin 'child.exe', 'grandchild.exe', 'early.exe')) + @(New-CimRow 900006 900003 'other.exe' 7)
            $null = Use-TwoProcessListMock -First $script:CimRows -Second $second
            $output = InModuleScope Start-Octo -Parameters @{ jobHost = [pscustomobject]@{ ProcessId = $script:HostId; StartTimeUtc = $script:HostStartUtc } } {
                param($jobHost) Stop-OctoOrphanedServiceProcess -JobName 'Gone' -JobHost $jobHost *>&1 | ForEach-Object { "$_" }
            }
            $output | Should -Be ($script:EndedLines + @(
                    'other.exe (id 900006) was not in the process list when it was taken and may have been started by a process the host of job Gone had started; it was not ended and may still be running.'
                    'False'))
            Should -Invoke -ModuleName Start-Octo Stop-Process -Times 0 -Exactly -ParameterFilter { $Id -contains 900006 }
            Should -Invoke -ModuleName Start-Octo Stop-Process -Times 2 -Exactly
        }

        It 'reports a process a found process started before another process took its id' {
            # The id of the ended child is held by a newer process in the second list. A row below that id that is
            # older than the holder was started by the found child; a row that is not older is the holder's own.
            $second = @(Copy-CimRow ($script:CimRows | Where-Object Name -notin 'child.exe', 'grandchild.exe')) + @(
                New-CimRow 900003 900099 'holder.exe' 5
                New-CimRow 900052 900003 'before.exe' 4
                New-CimRow 900053 900003 'after.exe' 6
            )
            $null = Use-TwoProcessListMock -First $script:CimRows -Second $second
            $output = InModuleScope Start-Octo -Parameters @{ jobHost = [pscustomobject]@{ ProcessId = $script:HostId; StartTimeUtc = $script:HostStartUtc } } {
                param($jobHost) Stop-OctoOrphanedServiceProcess -JobName 'Gone' -JobHost $jobHost *>&1 | ForEach-Object { "$_" }
            }
            $output | Should -Be ($script:EndedLines + @(
                    'before.exe (id 900052) was not in the process list when it was taken and may have been started by a process the host of job Gone had started; it was not ended and may still be running.'
                    'False'))
            Should -Invoke -ModuleName Start-Octo Stop-Process -Times 2 -Exactly
        }

        It 'reports a process below the id of a found process that another process holds without a readable CreationDate' {
            # A process runs under the id of the ended child, but its creation time cannot be read: it is not known
            # to be another process than the found one, so it does not excuse the row below that id.
            $second = @(Copy-CimRow ($script:CimRows | Where-Object Name -notin 'child.exe', 'grandchild.exe')) + @(
                [pscustomobject]@{ ProcessId = 900003; ParentProcessId = 900099; Name = 'holder.exe'; CreationDate = $null }
                New-CimRow 900052 900003 'late.exe' 4
            )
            $null = Use-TwoProcessListMock -First $script:CimRows -Second $second
            $output = InModuleScope Start-Octo -Parameters @{ jobHost = [pscustomobject]@{ ProcessId = $script:HostId; StartTimeUtc = $script:HostStartUtc } } {
                param($jobHost) Stop-OctoOrphanedServiceProcess -JobName 'Gone' -JobHost $jobHost *>&1 | ForEach-Object { "$_" }
            }
            $output | Should -Be ($script:EndedLines + @(
                    'late.exe (id 900052) was not in the process list when it was taken and may have been started by a process the host of job Gone had started; it was not ended and may still be running.'
                    'False'))
        }

        It 'reports a process that appeared below a found process that could not be ended' {
            # The child survives its end and is still in the second list, with a process it started meanwhile.
            $second = @(Copy-CimRow ($script:CimRows | Where-Object Name -ne 'grandchild.exe')) + @(New-CimRow 900050 900003 'late.exe' 4)
            $null = Use-TwoProcessListMock -First $script:CimRows -Second $second -Survives 900003
            $output = InModuleScope Start-Octo -Parameters @{ jobHost = [pscustomobject]@{ ProcessId = $script:HostId; StartTimeUtc = $script:HostStartUtc } } {
                param($jobHost) Stop-OctoOrphanedServiceProcess -JobName 'Gone' -JobHost $jobHost *>&1 | ForEach-Object { "$_" }
            }
            $output | Should -Be @(
                'Could not end child.exe (id 900003), started by the host of job Gone.'
                'Ended grandchild.exe (id 900004), started by the host of job Gone'
                'late.exe (id 900050) was not in the process list when it was taken and may have been started by a process the host of job Gone had started; it was not ended and may still be running.'
                'False')
            Should -Invoke -ModuleName Start-Octo Stop-Process -Times 0 -Exactly -ParameterFilter { $Id -contains 900050 }
        }

        It 'reports a row below a found process whose CreationDate cannot be read in the second list as not checked' {
            # 900031 ran elsewhere in the first list, also without a readable CreationDate: two values that cannot be
            # read are not the same process. 900051 is new.
            $first = $script:CimRows + @([pscustomobject]@{ ProcessId = 900031; ParentProcessId = 900099; Name = 'elsewhere.exe'; CreationDate = $null })
            $second = @(Copy-CimRow ($script:CimRows | Where-Object Name -notin 'child.exe', 'grandchild.exe')) + @(
                [pscustomobject]@{ ProcessId = 900031; ParentProcessId = 900003; Name = 'moved.exe'; CreationDate = $null }
                [pscustomobject]@{ ProcessId = 900051; ParentProcessId = 900004; Name = 'unreadable.exe'; CreationDate = $null }
            )
            $null = Use-TwoProcessListMock -First $first -Second $second -Running $script:CimRows
            $output = InModuleScope Start-Octo -Parameters @{ jobHost = [pscustomobject]@{ ProcessId = $script:HostId; StartTimeUtc = $script:HostStartUtc } } {
                param($jobHost) Stop-OctoOrphanedServiceProcess -JobName 'Gone' -JobHost $jobHost *>&1 | ForEach-Object { "$_" }
            }
            $output | Should -Be ($script:EndedLines + @(
                    'moved.exe (id 900031) was found below the host of job Gone, but its start time cannot be read; it could not be checked, was not ended and may still be running.'
                    'unreadable.exe (id 900051) was found below the host of job Gone, but its start time cannot be read; it could not be checked, was not ended and may still be running.'
                    'False'))
            Should -Invoke -ModuleName Start-Octo Stop-Process -Times 0 -Exactly -ParameterFilter { $Id -contains 900031 -or $Id -contains 900051 }
            Should -Invoke -ModuleName Start-Octo Stop-Process -Times 2 -Exactly
        }

        It 'does not report twice a row the walk already reported as not checked' {
            # Below the found child without a readable CreationDate in the first list, and still there in the second.
            $hidden = [pscustomobject]@{ ProcessId = 900021; ParentProcessId = 900003; Name = 'hiddenGrandchild.exe'; CreationDate = $null }
            $second = @(Copy-CimRow (@($script:CimRows | Where-Object Name -notin 'child.exe', 'grandchild.exe') + @($hidden)))
            $null = Use-TwoProcessListMock -First ($script:CimRows + @($hidden)) -Second $second -Running $script:CimRows
            $output = InModuleScope Start-Octo -Parameters @{ jobHost = [pscustomobject]@{ ProcessId = $script:HostId; StartTimeUtc = $script:HostStartUtc } } {
                param($jobHost) Stop-OctoOrphanedServiceProcess -JobName 'Gone' -JobHost $jobHost *>&1 | ForEach-Object { "$_" }
            }
            $output | Should -Be (@('hiddenGrandchild.exe (id 900021) was found below the host of job Gone, but its start time cannot be read; it could not be checked, was not ended and may still be running.') + $script:EndedLines + @('False'))
            @($output | Where-Object { $_ -like '*900021*' }).Count | Should -Be 1
        }

        It 'warns and returns $false when the process list cannot be read again' {
            $calls = Use-TwoProcessListMock -First $script:CimRows -Second { }
            $output = InModuleScope Start-Octo -Parameters @{ jobHost = [pscustomobject]@{ ProcessId = $script:HostId; StartTimeUtc = $script:HostStartUtc } } {
                param($jobHost) Stop-OctoOrphanedServiceProcess -JobName 'Gone' -JobHost $jobHost *>&1 | ForEach-Object { "$_" }
            }
            $output | Should -Be ($script:EndedLines + @(
                    'The process list could not be read again; a process started below the host of job Gone while its processes were ended is not known and may still be running.'
                    'False'))
            $calls.Count | Should -Be 2
        }

        It 'reads the list once when nothing is found below the host' {
            $unrelated = @($script:CimRows | Where-Object Name -eq 'unrelated.exe')
            $calls = Use-TwoProcessListMock -First $unrelated -Second $unrelated
            $output = InModuleScope Start-Octo -Parameters @{ jobHost = [pscustomobject]@{ ProcessId = $script:HostId; StartTimeUtc = $script:HostStartUtc } } {
                param($jobHost) Stop-OctoOrphanedServiceProcess -JobName 'Gone' -JobHost $jobHost *>&1 | ForEach-Object { "$_" }
            }
            $output | Should -Be @('No process linked to the host of job Gone through running parents is left', 'True')
            $calls.Count | Should -Be 1
        }
    }

    It 'warns and looks for nothing when the host was not seen running' {
        Mock -ModuleName Start-Octo Get-Process { }
        Mock -ModuleName Start-Octo Get-OctoWindowsProcessRow { }
        Mock -ModuleName Start-Octo Stop-Process { }
        $output = InModuleScope Start-Octo -Parameters @{ jobHost = [pscustomobject]@{ ProcessId = $script:HostId; StartTimeUtc = $null } } {
            param($jobHost) Stop-OctoOrphanedServiceProcess -JobName 'Gone' -JobHost $jobHost *>&1 | ForEach-Object { "$_" }
        }
        $output | Should -Be @('The host of job Gone (id 900001) ended before Start-Octo saw it running; the processes it started were not looked for and may still be running.', 'False')
        Should -Invoke -ModuleName Start-Octo Get-OctoWindowsProcessRow -Times 0 -Exactly
        Should -Invoke -ModuleName Start-Octo Stop-Process -Times 0 -Exactly
    }
}

Describe 'The process list of the Windows clean-up (Get-CimInstance, Windows only)' -Skip:(-not $IsWindows) {
    It 'reads only the id, the parent id, the name and the creation time of the process list' {
        # The instance has more than is asked for, a command line among it: the rows must not carry it.
        Mock -ModuleName Start-Octo Get-CimInstance { [pscustomobject]@{ ProcessId = 900003; ParentProcessId = 900001; Name = 'child.exe'; CreationDate = [datetime]::Now; CommandLine = 'child.exe --secret'; Handle = '900003' } }
        $rows = @(InModuleScope Start-Octo { Get-OctoWindowsProcessRow })
        Should -Invoke -ModuleName Start-Octo Get-CimInstance -Times 1 -Exactly -ParameterFilter { $ClassName -eq 'Win32_Process' -and ($Property -join ', ') -ceq 'ProcessId, ParentProcessId, Name, CreationDate' -and $ErrorAction -eq 'Stop' }
        Should -Invoke -ModuleName Start-Octo Get-CimInstance -Times 1 -Exactly
        $rows.Count | Should -Be 1
        @($rows[0].PSObject.Properties | ForEach-Object Name) | Should -Be @('ProcessId', 'ParentProcessId', 'Name', 'CreationDate')
    }

    It 'gives nothing when the process list cannot be read' {
        Mock -ModuleName Start-Octo Get-CimInstance { throw 'WMI is broken' }
        # Every stream: no row and no error.
        $rows = @(InModuleScope Start-Octo { Get-OctoWindowsProcessRow *>&1 })
        $rows.Count | Should -Be 0
        Should -Invoke -ModuleName Start-Octo Get-CimInstance -Times 1 -Exactly
    }
}

Describe 'The time limit of a stop call' {
    BeforeEach {
        # A job whose StopJob() blocks until it is released (at most 300 s after the call): the shape of a stop that
        # does not return, without a dead host in this process. One per test, so no test meets a job an earlier
        # test's stop call has already stopped.
        $script:Blocking = [OctoTestBlockingStopJob]::new('BlockingStop')
    }
    AfterEach {
        $script:Blocking.Release.Set()
    }
    BeforeAll {
        $script:LimitHealthy = InModuleScope Start-Octo { Start-OctoServiceJob -Name 'LimitHealthy' -ScriptBlock { Start-Sleep -Seconds 300 } }
    }
    AfterAll {
        Remove-TestJob $script:LimitHealthy
    }

    It 'leaves the caller free after the limit when StopJob() does not return' {
        # The job lets its StopJob() return after 30 s: a limit of 30 s or more instead of the 1 s asked for would come
        # back with 'Stopped', and the job would no longer read Running. The wide gap between 1 s and 30 s keeps the
        # result the same on a machine under load; no time is asserted.
        $script:Blocking.ReleaseAfter(30000)
        $returned = InModuleScope Start-Octo -Parameters @{ job = $script:Blocking } { param($job) Invoke-OctoJobStop -Job $job -TimeoutSeconds 1 }
        $returned | Should -Be 'TimedOut'
        $script:Blocking.JobStateInfo.State | Should -Be 'Running'
    }

    It 'gives Stopped when StopJob() returns within the limit' {
        # The job lets its StopJob() return after 5 s: a limit of 5 s or less instead of the 60 s asked for would
        # give 'TimedOut'. The wide gap between 5 s and 60 s keeps the result the same on a machine under load.
        $script:Blocking.ReleaseAfter(5000)
        $returned = InModuleScope Start-Octo -Parameters @{ job = $script:Blocking } { param($job) Invoke-OctoJobStop -Job $job -TimeoutSeconds 60 }
        $returned | Should -Be 'Stopped'
        # The call really ran: the job's own StopJob() set the state.
        $script:Blocking.JobStateInfo.State | Should -Be 'Stopped'
    }

    It 'leaves a stop call that hit the limit to finish by itself' {
        $returned = InModuleScope Start-Octo -Parameters @{ job = $script:Blocking } { param($job) Invoke-OctoJobStop -Job $job -TimeoutSeconds 1 }
        $returned | Should -Be 'TimedOut'
        $script:Blocking.JobStateInfo.State | Should -Be 'Running'
        # Released: the call that was left behind returns and its job reaches Stopped, without anything waiting for it.
        $script:Blocking.Release.Set()
        $watch = [System.Diagnostics.Stopwatch]::StartNew()
        while ($watch.Elapsed.TotalSeconds -lt 60 -and $script:Blocking.JobStateInfo.State -ne 'Stopped') { Start-Sleep -Milliseconds 50 }
        $script:Blocking.JobStateInfo.State | Should -Be 'Stopped'
    }

    It 'waits for the stopped jobs only up to the wait limit and reports a job that is not stopped by then' {
        # Its StopJob() returns at once, but the job reaches Stopped only 60 s later: a wait of 60 s or more instead of
        # the 1 s asked for would find it stopped. The wide gap keeps the result the same on a machine under load.
        $late = [OctoTestLateStopJob]::new('LateStop', 60000)
        $output = InModuleScope Start-Octo -Parameters @{ job = $late } { param($job) Stop-OctoServiceJob -Jobs @($job) -StopTimeoutSeconds 5 -WaitTimeoutSeconds 1 *>&1 | ForEach-Object { "$_" } }
        $output | Should -Be @('Stopping job LateStop', 'Job LateStop did not reach a final state within 1 s after its stop call returned (state Running); its services may still be running.', 'False')
    }

    It 'passes its limits on to the stop call and to the final wait, 30 s each unless given' {
        $job = [OctoTestStateJob]::new('Limits')
        Mock -ModuleName Start-Octo Invoke-OctoJobStop { 'Stopped' }
        Mock -ModuleName Start-Octo Wait-Job { }
        $null = InModuleScope Start-Octo -Parameters @{ job = $job } { param($job) Stop-OctoServiceJob -Jobs @($job) -StopTimeoutSeconds 7 -WaitTimeoutSeconds 9 *>&1 }
        Should -Invoke -ModuleName Start-Octo Invoke-OctoJobStop -Times 1 -Exactly -ParameterFilter { $TimeoutSeconds -eq 7 }
        Should -Invoke -ModuleName Start-Octo Wait-Job -Times 1 -Exactly -ParameterFilter { $Timeout -eq 9 }
        # Without the parameters: the limits of the module, which are the 30 s the help names.
        $null = InModuleScope Start-Octo -Parameters @{ job = $job } { param($job) Stop-OctoServiceJob -Jobs @($job) *>&1 }
        Should -Invoke -ModuleName Start-Octo Invoke-OctoJobStop -Times 1 -Exactly -ParameterFilter { $TimeoutSeconds -eq 30 }
        Should -Invoke -ModuleName Start-Octo Wait-Job -Times 1 -Exactly -ParameterFilter { $Timeout -eq 30 }
        Should -Invoke -ModuleName Start-Octo Invoke-OctoJobStop -Times 2 -Exactly
        Should -Invoke -ModuleName Start-Octo Wait-Job -Times 2 -Exactly
    }

    It 'reports a job without a host report whose stop does not return, and stops the next job' {
        # The real wait, recorded: which jobs the stop waits for is asserted, not how long it took.
        Mock -ModuleName Start-Octo Wait-Job { Microsoft.PowerShell.Core\Wait-Job @PesterBoundParameters }
        $output = InModuleScope Start-Octo -Parameters @{ jobs = @($script:Blocking, $script:LimitHealthy) } {
            param($jobs) Stop-OctoServiceJob -Jobs $jobs -StopTimeoutSeconds 1 -WaitTimeoutSeconds 30 *>&1 | ForEach-Object { "$_" }
        }
        $output | Should -Contain 'Job BlockingStop did not stop within 1 s and its host process is not known; its services may still be running.'
        $output | Should -Contain 'Stopping job LimitHealthy'
        $output[-1] | Should -Be 'False'
        $script:LimitHealthy.State | Should -Be 'Stopped'
        # The stop came back while the blocked StopJob() still had not returned, and only the healthy job was waited for.
        $script:Blocking.JobStateInfo.State | Should -Be 'Running'
        Should -Invoke -ModuleName Start-Octo Wait-Job -Times 1 -Exactly
        Should -Invoke -ModuleName Start-Octo Wait-Job -Times 0 -Exactly -ParameterFilter { @($Job.Name) -contains 'BlockingStop' }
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
    # Start-StandInJob records every host and stand-in in $OwnedPath as soon as it is known; the test ends them.
    [Console]::Out.WriteLine('PHASE start')
    $started = [System.Collections.ArrayList]::new()
    $standIns = @()
    foreach ($name in 'FirstService', 'KilledService', 'LastService') {
        $standIns += Start-StandInJob -Name $name -Pwsh $Pwsh -ListenerPath $ListenerPath -WorkDir $WorkDir -Started $started -OwnedPath $OwnedPath
    }
    $jobs = @($standIns | ForEach-Object Job)
    $beforeKill = Get-OctoEndedServiceJob -Jobs $jobs
    $killed = $standIns[1]
    [Console]::Out.WriteLine('PHASE killed-poll')
    Stop-Process -Id $killed.HostId -Force
    # The poll runs until it reports a job, with a bound far above the time PowerShell needs to mark the job of a dead
    # host as ended by itself (about 60 s). No time is asserted: the job state at the report tells whether the poll
    # saw the dead host or only waited for the state.
    $watch = [System.Diagnostics.Stopwatch]::StartNew()
    $ended = $null
    while (-not $ended -and $watch.Elapsed.TotalSeconds -lt 300) {
        $ended = Get-OctoEndedServiceJob -Jobs $jobs
        if (-not $ended) { Start-Sleep -Milliseconds 250 }
    }
    $stateAtReport = "$($killed.Job.State)"
    $report = @(Write-OctoEndedServiceJob -Job $ended *>&1 | ForEach-Object { "$_" })
    # A report that waited for the job (Wait-Job, a blocking Receive-Job) would only return once its state changed.
    $stateAfterReport = "$($killed.Job.State)"
    $status = @(Write-OctoServiceJobStatus -Jobs $jobs 6>&1 | ForEach-Object { "$_" })
    # Every job the stop waits for is recorded, so a stop that waited for the killed job is seen however fast or slow
    # the machine is. The wrapper calls the real cmdlet: the healthy jobs are waited for as before.
    $script:OctoTestWaitedJobs = [System.Collections.Generic.List[string]]::new()
    function script:Wait-Job {
        param([System.Management.Automation.Job[]]$Job, [int]$Timeout = -1)
        foreach ($waited in $Job) { $script:OctoTestWaitedJobs.Add($waited.Name) }
        Microsoft.PowerShell.Core\Wait-Job -Job $Job -Timeout $Timeout
    }
    [Console]::Out.WriteLine('PHASE killed-stop')
    $stop = @(Stop-OctoServiceJob -Jobs $jobs -StopTimeoutSeconds 60 -WaitTimeoutSeconds 60 *>&1 | ForEach-Object { "$_" })
    $waitedJobs = @($script:OctoTestWaitedJobs)

    [Console]::Out.WriteLine('PHASE stuck')
    # Phase 2: a stop that does not return (the seam answers "not in time" for StuckService), with the real end of
    # its host and of the processes below it.
    $stuckIns = @()
    foreach ($name in 'StuckService', 'NextService') {
        $stuckIns += Start-StandInJob -Name $name -Pwsh $Pwsh -ListenerPath $ListenerPath -WorkDir $WorkDir -Started $started -OwnedPath $OwnedPath
    }
    $script:OctoTestRealStop = ${function:Invoke-OctoJobStop}
    function script:Invoke-OctoJobStop {
        param($Job, $TimeoutSeconds)
        if ($Job.Name -eq 'StuckService') { return 'TimedOut' }
        & $script:OctoTestRealStop -Job $Job -TimeoutSeconds $TimeoutSeconds
    }
    $stuckStop = @(Stop-OctoServiceJob -Jobs @($stuckIns | ForEach-Object Job) -StopTimeoutSeconds 2 -WaitTimeoutSeconds 15 *>&1 | ForEach-Object { "$_" })

    [Console]::Out.WriteLine('PHASE tick')
    # Phase 3: a host that dies after one tick of a start wait whose awaited job is another one, before anything else
    # looked at its job: the tick took its identity, so the stop finds what it had started.
    $tickIns = @()
    foreach ($name in 'AwaitedService', 'LateSeenService') {
        $tickIns += Start-StandInJob -Name $name -Pwsh $Pwsh -ListenerPath $ListenerPath -WorkDir $WorkDir -Started $started -OwnedPath $OwnedPath
    }
    # Start-StandInJob read the hosts to learn their ids; forget that, as if nothing had looked at the jobs yet.
    foreach ($standIn in $tickIns) { Remove-OctoJobHostIdentity -Job $standIn.Job }
    $runJobs = [System.Collections.ArrayList]::new()
    $null = $runJobs.Add($tickIns[0].Job)
    $check = Get-OctoServiceJobRunningCheck -Job $tickIns[0].Job -AllJobs $runJobs
    $null = $runJobs.Add($tickIns[1].Job)
    $tickRunning = & $check
    Stop-Process -Id $tickIns[1].HostId -Force
    Wait-Process -Id $tickIns[1].HostId -Timeout 120 -ErrorAction SilentlyContinue
    $tickStop = @(Stop-OctoServiceJob -Jobs @($runJobs) -StopTimeoutSeconds 60 -WaitTimeoutSeconds 60 *>&1 | ForEach-Object { "$_" })
    [pscustomobject]@{
        TickRunning     = $tickRunning
        TickStop        = $tickStop
        TickIns         = @($tickIns | ForEach-Object { [pscustomobject]@{ Name = $_.Name; HostId = $_.HostId; StandInId = $_.StandInId; Port = $_.Port; State = "$($_.Job.State)" } })
        StuckStop       = $stuckStop
        StuckIns        = @($stuckIns | ForEach-Object { [pscustomobject]@{ Name = $_.Name; HostId = $_.HostId; StandInId = $_.StandInId; Port = $_.Port; State = "$($_.Job.State)" } })
        BeforeKill      = if ($beforeKill) { $beforeKill.Name } else { $null }
        Ended           = if ($ended) { $ended.Name } else { $null }
        StateAtReport   = $stateAtReport
        StateAfterReport = $stateAfterReport
        Report          = $report
        Status          = $status
        Stop            = $stop
        WaitedJobs      = $waitedJobs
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

        # The child starts seven stand-in services and runs three scenarios: on a machine under heavy load that takes
        # minutes. The wait ends at the end marker or when the child exited; the bound is only a backstop for a child
        # that hangs, and the phase it reached names the step that did not return.
        $watch = [System.Diagnostics.Stopwatch]::StartNew()
        $script:EndMarker = $false
        while ($watch.Elapsed.TotalSeconds -lt 900 -and -not $script:Child.HasExited) {
            if ((Test-Path $stdout) -and (@(Get-Content $stdout) -contains 'END-MARKER')) { $script:EndMarker = $true; break }
            Start-Sleep -Milliseconds 250
        }
        $script:LastPhase = if (Test-Path $stdout) { @(Get-Content $stdout) -like 'PHASE *' | Select-Object -Last 1 } else { $null }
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
        $script:EndMarker | Should -BeTrue -Because "the scenario child reached '$($script:LastPhase)' (exited: $($script:Child.HasExited))"
        $script:Observation | Should -Not -BeNullOrEmpty
    }

    It 'reports the job by name with a line that says its host process ended, without waiting for the job state' {
        $killed = $script:Observation.StandIns | Where-Object Name -eq 'KilledService'
        $script:Observation.BeforeKill | Should -BeNullOrEmpty
        $script:Observation.Ended | Should -Be 'KilledService'
        # The poll saw the dead host while the job still read Running: a poll that only read the job state would
        # report it only after PowerShell changed that state (about 60 s; Windows: never while the stand-in lives).
        $script:Observation.StateAtReport | Should -Be 'Running'
        $script:Observation.Report | Should -Contain "Service KilledService: its host process (id $($killed.HostId)) ended; the job itself still reads Running"
        $script:Observation.Report | Should -Contain '--- Last output from KilledService: ---'
        # The report did not wait for the job either: it still read Running when the report returned.
        $script:Observation.StateAfterReport | Should -Be 'Running'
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
        # The stop waited for the stopped jobs only, never for the killed one.
        $script:Observation.WaitedJobs | Should -Not -Contain 'KilledService'
        $script:Observation.WaitedJobs | Should -Contain 'FirstService'
        foreach ($standIn in $script:Observation.StandIns | Where-Object Name -ne 'KilledService') {
            Wait-ProcessAndPortGone -ProcessId $standIn.StandInId -Port $standIn.Port | Should -BeTrue
        }
    }

    It 'ends the process the killed host had started, so its port is free (Windows)' -Skip:(-not $IsWindows) {
        $killed = $script:Observation.StandIns | Where-Object Name -eq 'KilledService'
        @($script:Observation.Stop | Where-Object { $_ -like "Ended pwsh* (id $($killed.StandInId)), started by the host of job KilledService" }).Count | Should -Be 1
        # Every process the clean-up ended belongs to the killed job, and none is another job's stand-in.
        $endedLines = @($script:Observation.Stop | Where-Object { $_ -like 'Ended *' })
        @($endedLines | Where-Object { $_ -notlike '*, started by the host of job KilledService' }) | Should -BeNullOrEmpty
        foreach ($other in $script:Observation.StandIns | Where-Object Name -ne 'KilledService') {
            @($endedLines | Where-Object { $_ -like "*(id $($other.StandInId))*" }) | Should -BeNullOrEmpty
        }
        Wait-ProcessAndPortGone -ProcessId $killed.StandInId -Port $killed.Port | Should -BeTrue
        # Its leftover process was ended, so every job counts as dealt with.
        $script:Observation.Stop[-1] | Should -Be 'True'
    }

    It 'warns that the services of the job may still be running (Linux and macOS)' -Skip:$IsWindows {
        $script:Observation.Stop | Should -Contain 'The host process of job KilledService ended without its job; services it started may still be running (they cannot be found from the ended host on this OS).'
        # No listing was taken for a host that died by itself, so nothing says that listed processes were ended.
        @($script:Observation.Stop | Where-Object { $_ -like 'The processes listed below the host*' }) | Should -BeNullOrEmpty
        $script:Observation.Stop[-1] | Should -Be 'False'
    }

    It 'ends the host of a stop that did not return and the service below it, then stops the next job (every OS)' {
        $stuck = $script:Observation.StuckIns | Where-Object Name -eq 'StuckService'
        $next = $script:Observation.StuckIns | Where-Object Name -eq 'NextService'
        $script:Observation.StuckStop | Should -Contain "Job StuckService did not stop within 2 s; ending its host process (id $($stuck.HostId))."
        $script:Observation.StuckStop | Where-Object { $_ -like "Ended pwsh* (id $($stuck.StandInId)), started by the host of job StuckService" } | Should -Not -BeNullOrEmpty
        # The Linux and macOS listing is a snapshot: after its processes ended, that is said, and only there.
        $snapshotLine = 'The processes listed below the host of job StuckService while it ran were ended; a process that was not in the listing is not known to Start-Octo and may still be running.'
        if ($IsWindows) { $script:Observation.StuckStop | Should -Not -Contain $snapshotLine }
        else { $script:Observation.StuckStop | Should -Contain $snapshotLine }
        @($script:Observation.StuckStop | Where-Object { ($_ -like '*may still be running*' -and $_ -ne $snapshotLine) -or $_ -like 'Could not end*' }) | Should -BeNullOrEmpty
        $script:Observation.StuckStop | Should -Contain 'Stopping job NextService'
        # Windows walks below the ended host; the Linux and macOS snapshot cannot confirm that nothing is left.
        $script:Observation.StuckStop[-1] | Should -Be $(if ($IsWindows) { 'True' } else { 'False' })
        $next.State | Should -Be 'Stopped'
        Get-Process -Id $stuck.HostId -ErrorAction SilentlyContinue | Should -BeNullOrEmpty
        Wait-ProcessAndPortGone -ProcessId $stuck.StandInId -Port $stuck.Port | Should -BeTrue
        Wait-ProcessAndPortGone -ProcessId $next.StandInId -Port $next.Port | Should -BeTrue
    }

    It 'cleans up after a host that died after a tick of a start wait for another job (Windows)' -Skip:(-not $IsWindows) {
        $late = $script:Observation.TickIns | Where-Object Name -eq 'LateSeenService'
        $awaited = $script:Observation.TickIns | Where-Object Name -eq 'AwaitedService'
        $script:Observation.TickRunning | Should -BeTrue
        $script:Observation.TickStop | Should -Contain "Not stopping job LateSeenService: its host process (id $($late.HostId)) ended"
        @($script:Observation.TickStop | Where-Object { $_ -like "Ended pwsh* (id $($late.StandInId)), started by the host of job LateSeenService" }).Count | Should -Be 1
        $script:Observation.TickStop | Should -Contain 'Stopping job AwaitedService'
        $script:Observation.TickStop[-1] | Should -Be 'True'
        $awaited.State | Should -Be 'Stopped'
        Wait-ProcessAndPortGone -ProcessId $late.StandInId -Port $late.Port | Should -BeTrue
        Wait-ProcessAndPortGone -ProcessId $awaited.StandInId -Port $awaited.Port | Should -BeTrue
    }
}
