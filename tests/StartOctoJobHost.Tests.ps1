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

    # Ends only processes this file started: id and start time as recorded when they were started.
    function script:Stop-RecordedProcess([string]$OwnedPath) {
        if (-not (Test-Path $OwnedPath)) { return }
        foreach ($line in Get-Content $OwnedPath) {
            $id, $ticks = $line.Split(' ')
            $process = Get-Process -Id ([int]$id) -ErrorAction SilentlyContinue
            if ($process -and $process.StartTime.ToUniversalTime().Ticks -eq [long]$ticks) {
                Stop-Process -Id $process.Id -Force -ErrorAction SilentlyContinue
            }
        }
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
        Stop-RecordedProcess $script:HealthyOwned
        $script:Healthy | ForEach-Object { Remove-Job -Job $_.Job -Force -ErrorAction SilentlyContinue }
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

    It 'reports the job by name, ends its host process, goes on with the next job and returns' {
        $script:Seam.StuckHost | Should -Not -BeNullOrEmpty
        $hostId = $script:Seam.StuckHost.ProcessId
        # The seam stands in for a StopJob() that blocks; ending the host is observed, not done, so this process
        # holds no job with a dead host.
        Mock -ModuleName Start-Octo Invoke-OctoJobStop { $false } -ParameterFilter { $Job.Name -eq 'SeamStuck' }
        Mock -ModuleName Start-Octo Stop-Process { }
        Mock -ModuleName Start-Octo Wait-Process { }
        Mock -ModuleName Start-Octo Stop-OctoOrphanedServiceProcess { }

        $watch = [System.Diagnostics.Stopwatch]::StartNew()
        $output = InModuleScope Start-Octo -Parameters @{ jobs = @($script:Seam.Stuck, $script:Seam.Healthy) } {
            param($jobs) Stop-OctoServiceJob -Jobs $jobs -StopTimeoutSeconds 1 -WaitTimeoutSeconds 30 *>&1 | ForEach-Object { "$_" }
        }
        $watch.Stop()

        $output | Should -Contain "Job SeamStuck did not stop within 1 s; ending its host process (id $hostId)."
        $output | Should -Contain 'Stopping job SeamHealthy'
        Should -Invoke -ModuleName Start-Octo Stop-Process -Times 1 -Exactly -ParameterFilter ([scriptblock]::Create("`$Id -eq $hostId -and `$Force"))
        $script:Seam.Healthy.State | Should -Be 'Stopped'
        if ($IsWindows) {
            Should -Invoke -ModuleName Start-Octo Stop-OctoOrphanedServiceProcess -Times 1 -Exactly -ParameterFilter { $JobName -eq 'SeamStuck' }
        }
        else {
            $output | Should -Contain 'The host process of job SeamStuck ended without its job; services it started may still be running (they cannot be found from the ended host on this OS).'
        }
        # Generous: the healthy stop takes well under a second; unfixed, a blocking stop never returns.
        $watch.Elapsed.TotalSeconds | Should -BeLessThan 30
    }
}

Describe 'The time limit of a stop call' {
    BeforeAll {
        # A job whose StopJob() blocks until it is released (at most 20 s): the shape of a stop that does not
        # return, without a dead host in this process.
        if (-not ('OctoTestBlockingStopJob' -as [type])) {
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
'@
        }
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
    [pscustomobject]@{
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
}
