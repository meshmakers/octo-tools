<#
    Steerable test runs (AB#8813): Invoke-OctoTestRun runs the tests of ONE repository of a lane or feature
    environment - all test projects, single ones (-project) and/or a `dotnet test --filter` expression - without
    rebuilding everything, and returns a result a session can read: per test project the totals, the duration and the
    failed tests by full name with the first error message and stack frame (parsed from TRX).

    Docker-heavy suites (Testcontainers) of several sessions must not run at the same time: their containers starve
    each other and tests fail falsely. Such projects run under a machine-wide lock (Enter-OctoTestLock /
    Exit-OctoTestLock, Get-OctoTestLock, Remove-OctoTestLock): one file below the user's state folder that names its
    owner (pid, process start time, since when, which run).

    Invoke-BuildRange / Invoke-BuildEnvironment never run a test (-includeTests builds the test projects,
    -verifyTests compiles them), so this module is the only place that takes the lock.

    Layout of the results, below the lane (or environment) folder:
        <lane>/logFiles/test-results/<repo>/<project>/<run>/   *.trx, dotnet-test.log   (the newest 10 runs are kept)
        <lane>/logFiles/test-results/<repo>/<project>/last-result.json                  (read by -rerunFailed)
#>

$script:TestResultSchemaVersion = 1
$script:TestLockSchemaVersion = 1
# a holder past this is overdue (flagged, never killed); see Get-OctoTestLockMaxHoldSeconds.
$script:TestLockDefaultMaxHoldSeconds = 10800
$script:KeptTestRuns = 10
$script:MaxMessageLength = 1000
$script:MaxErrorLines = 10
# Folders a source walk never enters (same set as the package graph of OctoEnvironment.psm1).
$script:TestScanSkippedFolders = [System.Collections.Generic.HashSet[string]]::new([string[]]@('node_modules', 'bin', 'obj', '.git', '.vs', '.idea', 'TestResults', 'packages', '.nuget-packages', 'dist', '.angular', 'artifacts', 'coverage', '.nx', '.cache'), [StringComparer]::OrdinalIgnoreCase)
# Files whose change makes a build stale.
$script:TestSourceExtensions = [System.Collections.Generic.HashSet[string]]::new([string[]]@('.cs', '.csproj', '.props', '.targets', '.resx', '.razor', '.cshtml', '.proto', '.json', '.yaml', '.yml', '.xml', '.graphql', '.sql', '.sln', '.slnx'), [StringComparer]::OrdinalIgnoreCase)

# ---------------------------------------------------------------------------------------------------------------
# Shared plumbing
# ---------------------------------------------------------------------------------------------------------------

function Invoke-OctoModuleFunction {
    # Calls a function of another octo-tools module that the module does not export (the environment and build-range
    # helpers), so their logic is reused instead of copied. The module must be loaded (profile.ps1 loads all of them).
    param(
        [Parameter(Mandatory = $true)] [string]$module,
        [Parameter(Mandatory = $true)] [string]$name,
        [System.Collections.IDictionary]$arguments = @{}
    )
    $loaded = Get-Module -Name $module | Select-Object -First 1
    if ($null -eq $loaded) { throw "Module $module is not loaded - load modules/profile.ps1 first." }
    return & $loaded { param($functionName, $functionArguments) & $functionName @functionArguments } $name $arguments
}

function Get-OctoTestUtcNow {
    # A wrapper so tests can move the clock.
    return [DateTime]::UtcNow
}

function ConvertTo-OctoTestUtc {
    # ISO-8601 text (or a DateTime) as a UTC DateTime; $null when it cannot be read. ConvertFrom-Json turns
    # ISO-8601 strings into DateTime values of either kind, so both forms arrive here.
    param($value)
    if ($null -eq $value) { return $null }
    if ($value -is [DateTime]) {
        if ($value.Kind -eq [DateTimeKind]::Unspecified) { return [DateTime]::SpecifyKind($value, [DateTimeKind]::Utc) }
        return $value.ToUniversalTime()
    }
    $parsed = [DateTimeOffset]::MinValue
    if ([DateTimeOffset]::TryParse([string]$value, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::AssumeUniversal, [ref]$parsed)) {
        return $parsed.UtcDateTime
    }
    return $null
}

# ---------------------------------------------------------------------------------------------------------------
# Machine-wide lock for Docker-heavy test suites
# ---------------------------------------------------------------------------------------------------------------

function Get-OctoTestLockPath {
    <#
    .SYNOPSIS
        The file of the machine-wide lock for Docker-heavy test suites.
    .DESCRIPTION
        $env:OCTO_TEST_LOCK_PATH when set; otherwise <state>/octo-tools/locks/docker-tests.lock with <state> =
        %LOCALAPPDATA% on Windows and $XDG_STATE_HOME or ~/.local/state elsewhere. One file per user account: every
        session of the developer (and every agent) on this machine shares it.
    #>
    if (-not [string]::IsNullOrWhiteSpace($env:OCTO_TEST_LOCK_PATH)) { return $env:OCTO_TEST_LOCK_PATH }
    if ($IsWindows) {
        $state = $env:LOCALAPPDATA
        if ([string]::IsNullOrWhiteSpace($state)) { $state = [Environment]::GetFolderPath([Environment+SpecialFolder]::LocalApplicationData) }
    }
    else {
        $state = $env:XDG_STATE_HOME
        if ([string]::IsNullOrWhiteSpace($state)) {
            $state = Join-Path ([Environment]::GetFolderPath([Environment+SpecialFolder]::UserProfile)) '.local/state'
        }
    }
    return Join-Path $state 'octo-tools/locks/docker-tests.lock'
}

function Get-OctoTestProcessStartTime {
    # UTC start time of a running process; $null when no process has the id. A process whose start time cannot be
    # read (access denied) counts as running with an unknown start time ([DateTime]::MinValue).
    param([Parameter(Mandatory = $true)] [int]$processId)
    try { $process = [System.Diagnostics.Process]::GetProcessById($processId) }
    catch { return $null }
    try { return $process.StartTime.ToUniversalTime() }
    catch { return [DateTime]::MinValue }
    finally { $process.Dispose() }
}

function Read-OctoTestLockFile {
    # The lock file as an ordered hashtable; $null when it does not exist; @{ unreadable = $true } when it holds no
    # JSON object (written by something else, or truncated).
    param([Parameter(Mandatory = $true)] [string]$path)
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { return $null }
    try {
        $text = [IO.File]::ReadAllText($path)
        $owner = $text | ConvertFrom-Json -AsHashtable -ErrorAction Stop
        if ($owner -isnot [System.Collections.IDictionary] -or -not $owner.Contains('pid')) { throw 'no owner record' }
        return $owner
    }
    catch [System.IO.FileNotFoundException] { return $null }
    catch [System.IO.DirectoryNotFoundException] { return $null }
    catch { return @{ unreadable = $true } }
}

function Test-OctoTestLockOwnerAlive {
    # $true while the process that wrote the lock still runs: same pid AND same process start time (a recycled pid
    # has another start time). An unreadable lock file counts as alive for 30 seconds after its last write.
    param(
        [Parameter(Mandatory = $true)] [System.Collections.IDictionary]$owner,
        [Parameter(Mandatory = $true)] [string]$path
    )
    if ($owner['unreadable']) {
        try { $age = (Get-OctoTestUtcNow) - [IO.File]::GetLastWriteTimeUtc($path) } catch { return $false }
        return $age.TotalSeconds -lt 30
    }
    $started = Get-OctoTestProcessStartTime -processId ([int]$owner['pid'])
    if ($null -eq $started) { return $false }
    $recorded = ConvertTo-OctoTestUtc $owner['processStartTime']
    # Unknown on either side: the pid runs, that is all we know - never take a lock away from a live process.
    if ($null -eq $recorded -or $started -eq [DateTime]::MinValue) { return $true }
    return [Math]::Abs(($started - $recorded).TotalSeconds) -lt 2
}

function Get-OctoTestLockMaxHoldSeconds {
    <#
        The maximum time one run may hold the test lock before it counts as overdue: -value when above 0,
        else $env:OCTO_TEST_LOCK_MAX_HOLD_SECONDS when it is a number above 0, else 10800 (3 h - above the longest known
        full integration run, octo-identity-services about 80-93 min, and equal to octo-devstack's test step timeout).
    #>
    param([int]$value = 0)
    if ($value -gt 0) { return $value }
    $fromEnv = 0
    if ([int]::TryParse([string]$env:OCTO_TEST_LOCK_MAX_HOLD_SECONDS, [ref]$fromEnv) -and $fromEnv -gt 0) { return $fromEnv }
    return $script:TestLockDefaultMaxHoldSeconds
}

function Get-OctoTestLockHolderMaxHold {
    # The max hold time that applies to a holder: the one it recorded, else the default of this session.
    param([System.Collections.IDictionary]$owner, [int]$fallback = 0)
    $recorded = 0
    if ($null -ne $owner -and $null -ne $owner['maxHoldSeconds'] -and [int]::TryParse([string]$owner['maxHoldSeconds'], [ref]$recorded) -and $recorded -gt 0) { return $recorded }
    return Get-OctoTestLockMaxHoldSeconds -value $fallback
}

function Get-OctoTestLockEndCommand {
    <#
        What the holder's owner runs to end a run that holds the lock: a run octo-devstack started is ended
        with job_cancel by its owner, a run started by hand with Stop-Process in the session that started it. Text only:
        nothing here (or anywhere in this module) ends another session's process.
    #>
    param([System.Collections.IDictionary]$owner)
    if ($null -eq $owner -or $owner['unreadable']) { return $null }
    if ($owner['job']) {
        $who = @($(if ($owner['devstackOwner']) { "owner $($owner['devstackOwner'])" }), $(if ($owner['session']) { "session $($owner['session'])" })) | Where-Object { $_ }
        return "job_cancel(id=""$($owner['job'])"")$(if ($who) { " - by $($who -join ', ')" })"
    }
    return "Stop-Process -Id $($owner['pid']) - by $(if ($owner['user']) { "user $($owner['user'])" } else { 'the user' }) on $(if ($owner['host']) { $owner['host'] } else { 'this machine' }), in the session that started it"
}

function ConvertTo-OctoTestLockReport {
    # The owner record for -Json / events (no id: it is the owner's handle).
    param([System.Collections.IDictionary]$owner, [int]$maxHoldSeconds = 0)
    if ($null -eq $owner) { return $null }
    if ($owner['unreadable']) { return [ordered]@{ unreadable = $true } }
    $since = ConvertTo-OctoTestUtc $owner['since']
    $started = ConvertTo-OctoTestUtc $owner['processStartTime']
    $held = if ($null -ne $since) { [Math]::Round(((Get-OctoTestUtcNow) - $since).TotalSeconds, 1) } else { $null }
    $maxHold = Get-OctoTestLockHolderMaxHold -owner $owner -fallback $maxHoldSeconds
    return [ordered]@{
        pid              = [int]$owner['pid']
        processStartTime = if ($null -ne $started) { $started.ToString('o') } else { $null }
        since            = if ($null -ne $since) { $since.ToString('o') } else { $null }
        heldSeconds      = $held
        maxHoldSeconds   = $maxHold
        overdue          = ($null -ne $held -and $held -gt $maxHold)
        user             = $owner['user']
        host             = $owner['host']
        command          = $owner['command']
        lane             = $owner['lane']
        environment      = $owner['environment']
        repo             = $owner['repo']
        projects         = @($owner['projects'] | Where-Object { $null -ne $_ })
        job              = $owner['job']
        devstackOwner    = $owner['devstackOwner']
        session          = $owner['session']
        endCommand       = Get-OctoTestLockEndCommand -owner $owner
    }
}

function Format-OctoTestLockOwner {
    param([System.Collections.IDictionary]$owner)
    if ($null -eq $owner) { return 'nobody' }
    if ($owner['unreadable']) { return 'an unreadable lock file' }
    $what = @($owner['repo'], (@($owner['projects']) -join ', ')) | Where-Object { $_ }
    $where = if ($owner['environment']) { "environment $($owner['environment'])" } else { [string]$owner['lane'] }
    $since = ConvertTo-OctoTestUtc $owner['since']
    $sinceText = if ($null -ne $since) { $since.ToLocalTime().ToString('yyyy-MM-dd HH:mm:ss') } else { 'unknown' }
    $by = @($(if ($owner['job']) { "job $($owner['job'])" }), $(if ($owner['devstackOwner']) { "owner $($owner['devstackOwner'])" }), $(if ($owner['session']) { "session $($owner['session'])" })) | Where-Object { $_ }
    return "pid $($owner['pid']) ($($owner['command']): $($what -join ' / ') in $where, since $sinceText$(if ($by) { ", $($by -join ', ')" }))"
}

# ---------------------------------------------------------------------------------------------------------------
# The queue of the test lock: waiting runs take the lock in request order
# ---------------------------------------------------------------------------------------------------------------

function Get-OctoTestLockQueuePath {
    # The queue folder beside the lock file: one <number>.ticket per waiting run.
    param([Parameter(Mandatory = $true)] [string]$path)
    return "$path.queue"
}

function Get-OctoTestLockTickets {
    # The tickets of the queue in request order (number ascending): { Number; Path; Record ($null when it is gone) }.
    param([Parameter(Mandatory = $true)] [string]$queuePath)
    if (-not [IO.Directory]::Exists($queuePath)) { return @() }
    $tickets = foreach ($file in @(try { [IO.Directory]::GetFiles($queuePath, '*.ticket') } catch { @() })) {
        $name = [IO.Path]::GetFileName($file)
        if ($name -notmatch '^(\d{1,18})\.ticket$') { continue }
        [pscustomobject]@{ Number = [long]$Matches[1]; Path = $file; Record = (Read-OctoTestLockFile -path $file) }
    }
    return @($tickets | Where-Object { $null -ne $_.Record } | Sort-Object Number)
}

function Test-OctoTestLockTicketAlive {
    <#
        A ticket counts while its waiter runs (pid with the same start time) and refreshed its ticket within
        -staleSeconds (a waiter writes it at every poll, every 2 s by default). A waiter whose process is gone, or that
        stopped polling, no longer holds its place: the waiters behind it remove the ticket.
    #>
    param(
        [Parameter(Mandatory = $true)] [object]$ticket,
        [int]$staleSeconds = 300
    )
    if ($null -eq $ticket.Record) { return $false }
    if (-not (Test-OctoTestLockOwnerAlive -owner $ticket.Record -path $ticket.Path)) { return $false }
    try { $age = (Get-OctoTestUtcNow) - [IO.File]::GetLastWriteTimeUtc($ticket.Path) } catch { return $false }
    return $age.TotalSeconds -lt $staleSeconds
}

function ConvertTo-OctoTestLockTicketReport {
    param([Parameter(Mandatory = $true)] [object]$ticket, [int]$position = 0, [Nullable[bool]]$alive = $null)
    $record = $ticket.Record
    if ($null -eq $record -or $record['unreadable']) { return [ordered]@{ position = $position; number = $ticket.Number; unreadable = $true; alive = $alive } }
    $requested = ConvertTo-OctoTestUtc $record['requestedAt']
    $seen = try { [IO.File]::GetLastWriteTimeUtc($ticket.Path) } catch { $null }
    return [ordered]@{
        position        = $position
        number          = $ticket.Number
        alive           = $alive
        pid             = [int]$record['pid']
        requestedAt     = if ($null -ne $requested) { $requested.ToString('o') } else { $null }
        waitingSeconds  = if ($null -ne $requested) { [Math]::Round(((Get-OctoTestUtcNow) - $requested).TotalSeconds, 1) } else { $null }
        lastSeenSeconds = if ($null -ne $seen) { [Math]::Round(((Get-OctoTestUtcNow) - $seen).TotalSeconds, 1) } else { $null }
        command         = $record['command']
        lane            = $record['lane']
        environment     = $record['environment']
        repo            = $record['repo']
        projects        = @($record['projects'] | Where-Object { $null -ne $_ })
        job             = $record['job']
        devstackOwner   = $record['devstackOwner']
        session         = $record['session']
    }
}

function New-OctoTestLockTicket {
    <#
        Puts a waiting run at the end of the queue: an exclusive create of <n>.ticket with n = the highest number in the
        folder + 1. Two waiters that pick the same number collide on the create and the loser takes the next one, so the
        numbers of the tickets that exist are strictly in request order. Returns the ticket's path.
    #>
    param(
        [Parameter(Mandatory = $true)] [string]$queuePath,
        [Parameter(Mandatory = $true)] [System.Collections.IDictionary]$record
    )
    $json = [Text.UTF8Encoding]::new($false).GetBytes((ConvertTo-Json -InputObject $record -Depth 5))
    for ($attempt = 0; $attempt -lt 1000; $attempt++) {
        if (-not [IO.Directory]::Exists($queuePath)) { [void][IO.Directory]::CreateDirectory($queuePath) }
        $highest = 0L
        foreach ($file in @(try { [IO.Directory]::GetFiles($queuePath, '*.ticket*') } catch { @() })) {
            # Aside copies (<n>.ticket.stale-<guid>) count too: a ticket moved aside for a check may come back.
            if ([IO.Path]::GetFileName($file) -match '^(\d{1,18})\.ticket') { $highest = [Math]::Max($highest, [long]$Matches[1]) }
        }
        $path = Join-Path $queuePath ('{0:D10}.ticket' -f ($highest + 1))
        try {
            $stream = [IO.FileStream]::new($path, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write, [IO.FileShare]::Read)
        }
        catch [System.IO.IOException] { continue }   # taken by another waiter (or the folder went away): next number
        try { $stream.Write($json, 0, $json.Length) } finally { $stream.Dispose() }
        [IO.File]::SetLastWriteTimeUtc($path, (Get-OctoTestUtcNow))
        return $path
    }
    throw "Could not add a ticket to the test lock queue $queuePath."
}

function Update-OctoTestLockTicket {
    # The waiter's heartbeat: refreshes the write time of its own ticket. $false when the ticket is gone or no longer
    # its own (removed as stale by another waiter) - the waiter then queues again at the end.
    param([Parameter(Mandatory = $true)] [string]$path, [Parameter(Mandatory = $true)] [string]$id)
    $record = Read-OctoTestLockFile -path $path
    if ($null -eq $record -or $record['unreadable'] -or [string]$record['id'] -ne $id) { return $false }
    try { [IO.File]::SetLastWriteTimeUtc($path, (Get-OctoTestUtcNow)); return $true } catch { return $false }
}

function Remove-OctoTestLockFile {
    <#
        Takes a lock file away whose owner is gone. Two waiting sessions may see the same stale file: only one wins
        the rename to a private name; it then checks that the file it moved is the one it judged (same id) and puts it
        back when another session had already replaced it. Returns $true when the stale file is gone.
    #>
    param(
        [Parameter(Mandatory = $true)] [string]$path,
        [Parameter(Mandatory = $true)] [System.Collections.IDictionary]$owner
    )
    $aside = "$path.stale-$([guid]::NewGuid().ToString('N'))"
    try { [IO.File]::Move($path, $aside) }
    catch { return -not (Test-Path -LiteralPath $path -PathType Leaf) }
    $moved = Read-OctoTestLockFile -path $aside
    $same = ($null -ne $moved) -and (([bool]$moved['unreadable'] -and [bool]$owner['unreadable']) -or ([string]$moved['id'] -eq [string]$owner['id'] -and -not $moved['unreadable']))
    if (-not $same) {
        # Not the file that was judged stale: a live owner took the lock in between. Give it back.
        try { [IO.File]::Move($aside, $path) } catch { Write-Warning "Could not restore the test lock $path that another session took: $($_.Exception.Message)" }
        return $false
    }
    Remove-Item -LiteralPath $aside -Force -ErrorAction SilentlyContinue
    return $true
}

function Enter-OctoTestLock {
    <#
    .SYNOPSIS
        Takes the machine-wide lock for Docker-heavy test suites; waiting runs take it in request order.
    .DESCRIPTION
        The lock is one JSON file (Get-OctoTestLockPath). It is written completely under a private name and then
        moved into place without overwriting, so it either names its owner or does not exist. A lock whose owner
        process is gone (pid not running, or running with another start time) is stale and is replaced.

        Waiting runs queue: a run that has to wait puts a ticket into <lock>.queue (New-OctoTestLockTicket), refreshes
        it at every poll and tries the lock only while no live ticket is in front of it; it removes its ticket when it
        got the lock, gave up or was interrupted. Tickets of waiters whose process is gone or that stopped polling for
        -TicketStaleSeconds are removed by the waiters behind them. A run whose ticket was removed queues again at the
        end (Requeued). A run of an older module without the queue can still take a free lock between two queued runs.

        The holder records its max hold time (-MaxHoldSeconds, Get-OctoTestLockMaxHoldSeconds). A live holder past it
        is overdue: with the queue-bound wait (-TimeoutSeconds below 0) the waiting run gives up at once and names it.
        Nothing here ends the holder's process or takes the lock from a live holder.

        Returns { Acquired; Id; Path; WaitedSeconds; Owner (the blocking owner when not acquired, $null when the lock
        was free but other runs were in front); StaleRemoved; TicketsRemoved; Reason (timeout | overdue | noWait when not
        acquired); Overdue; Position; QueueLength; Ahead (the tickets in front at the end); Requeued; QueuePath; MaxHoldSeconds }.
        Release it with Exit-OctoTestLock -Id <Id> in a finally block.
    .PARAMETER Run
        What the lock is taken for, recorded in the lock file and the ticket: command, lane, environment, repo, projects,
        job, devstackOwner, session.
    .PARAMETER TimeoutSeconds
        Below 0 (default): wait as long as the queue moves - until the lock is taken, or the holder is overdue.
        0: do not wait (and do not jump a queue: fails when a live ticket waits). Above 0: wait at most that long.
    .PARAMETER MaxHoldSeconds
        The max hold time this run records as holder (0 = Get-OctoTestLockMaxHoldSeconds).
    .PARAMETER OnWait
        Called once, when the wait starts, with the blocking owner (hashtable or $null) and the queue state
        { position; queueLength; ahead; queuePath; ticket }.
    .PARAMETER OnQueue
        Called with the queue state whenever the position of this run changes during the wait.
    #>
    param(
        [System.Collections.IDictionary]$Run = @{},
        [int]$TimeoutSeconds = -1,
        [int]$PollMilliseconds = 2000,
        [string]$LockPath = '',
        [int]$MaxHoldSeconds = 0,
        [int]$TicketStaleSeconds = 300,
        [scriptblock]$OnWait = $null,
        [scriptblock]$OnQueue = $null
    )
    $path = if ([string]::IsNullOrWhiteSpace($LockPath)) { Get-OctoTestLockPath } else { $LockPath }
    $path = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($path)
    $directory = [IO.Path]::GetDirectoryName($path)
    if ($directory -and -not [IO.Directory]::Exists($directory)) { [void][IO.Directory]::CreateDirectory($directory) }
    $queuePath = Get-OctoTestLockQueuePath -path $path
    $maxHold = Get-OctoTestLockMaxHoldSeconds -value $MaxHoldSeconds

    $id = [guid]::NewGuid().ToString('N')
    $started = Get-OctoTestProcessStartTime -processId $PID
    $record = [ordered]@{
        schemaVersion    = $script:TestLockSchemaVersion
        id               = $id
        pid              = $PID
        processStartTime = if ($null -ne $started -and $started -ne [DateTime]::MinValue) { $started.ToString('o') } else { $null }
        since            = $null
        maxHoldSeconds   = $maxHold
        user             = [Environment]::UserName
        host             = [Environment]::MachineName
        command          = [string]$Run['command']
        lane             = $Run['lane']
        environment      = $Run['environment']
        repo             = $Run['repo']
        projects         = @($Run['projects'] | Where-Object { $null -ne $_ })
        job              = $Run['job']
        devstackOwner    = $Run['devstackOwner']
        session          = $Run['session']
    }
    $ticketRecord = [ordered]@{
        schemaVersion = $script:TestLockSchemaVersion; id = $id; pid = $record.pid; processStartTime = $record.processStartTime
        requestedAt = (Get-OctoTestUtcNow).ToString('o'); user = $record.user; host = $record.host; command = $record.command
        lane = $record.lane; environment = $record.environment; repo = $record.repo; projects = $record.projects
        job = $record.job; devstackOwner = $record.devstackOwner; session = $record.session
    }
    $watch = [System.Diagnostics.Stopwatch]::StartNew()
    $staleRemoved = [System.Collections.Generic.List[object]]::new()
    $ticketsRemoved = [System.Collections.Generic.List[object]]::new()
    $announced = $false
    $blocking = $null
    $reason = $null
    $overdue = $false
    $ticket = $null
    $myNumber = [long]::MaxValue
    $requeued = 0
    $lastPosition = 0
    $ahead = @()
    $queueLength = 0
    try {
        # A run that may wait queues first; one that may not (0) never takes a place nor jumps the queue.
        if ($TimeoutSeconds -ne 0) {
            $ticket = New-OctoTestLockTicket -queuePath $queuePath -record $ticketRecord
            $myNumber = [long]([IO.Path]::GetFileNameWithoutExtension($ticket))
        }
        while ($true) {
            if ($null -ne $ticket -and -not (Update-OctoTestLockTicket -path $ticket -id $id)) {
                # Removed as stale by another waiter (this run stopped polling for a while): queue again at the end.
                $ticket = New-OctoTestLockTicket -queuePath $queuePath -record $ticketRecord
                $myNumber = [long]([IO.Path]::GetFileNameWithoutExtension($ticket))
                $requeued++
            }
            $tickets = @(Get-OctoTestLockTickets -queuePath $queuePath)
            $queueLength = $tickets.Count
            $aheadList = [System.Collections.Generic.List[object]]::new()
            foreach ($t in $tickets) {
                if ($t.Number -ge $myNumber) { continue }
                if (Test-OctoTestLockTicketAlive -ticket $t -staleSeconds $TicketStaleSeconds) { $aheadList.Add($t); continue }
                # A waiter that is gone keeps no place (rename-and-verify, as for a stale lock).
                $owner = if ($t.Record['unreadable']) { @{ unreadable = $true } } else { $t.Record }
                if (Remove-OctoTestLockFile -path $t.Path -owner $owner) { $ticketsRemoved.Add((ConvertTo-OctoTestLockTicketReport -ticket $t -alive $false)) }
            }
            $ahead = @($aheadList)
            $position = $ahead.Count + 1

            if ($ahead.Count -eq 0) {
                $record['since'] = (Get-OctoTestUtcNow).ToString('o')
                $pending = "$path.new-$id"
                [IO.File]::WriteAllText($pending, (ConvertTo-Json -InputObject $record -Depth 5), [Text.UTF8Encoding]::new($false))
                try {
                    # Move without overwrite: fails when the lock exists, so exactly one session gets it.
                    [IO.File]::Move($pending, $path)
                    if ($null -ne $ticket) { [void](Remove-OctoTestLockFile -path $ticket -owner @{ id = $id }); $ticket = $null }
                    return [pscustomobject]@{
                        Acquired = $true; Id = $id; Path = $path; WaitedSeconds = $watch.Elapsed.TotalSeconds; Owner = $null; StaleRemoved = @($staleRemoved)
                        TicketsRemoved = @($ticketsRemoved); Reason = $null; Overdue = $false; Position = 1; QueueLength = $queueLength; Ahead = @()
                        Requeued = $requeued; QueuePath = $queuePath; MaxHoldSeconds = $maxHold
                    }
                }
                catch [System.IO.IOException] { Remove-Item -LiteralPath $pending -Force -ErrorAction SilentlyContinue }
                catch { Remove-Item -LiteralPath $pending -Force -ErrorAction SilentlyContinue; throw }

                $owner = Read-OctoTestLockFile -path $path
                if ($null -eq $owner) { continue }   # released in between: try again at once
                if (-not (Test-OctoTestLockOwnerAlive -owner $owner -path $path)) {
                    if (Remove-OctoTestLockFile -path $path -owner $owner) { $staleRemoved.Add((ConvertTo-OctoTestLockReport -owner $owner -maxHoldSeconds $maxHold)) }
                    continue
                }
                $blocking = $owner
            }
            else {
                # Not first: the run in front takes the lock; only the holder is read for the report.
                $owner = Read-OctoTestLockFile -path $path
                $blocking = if ($null -ne $owner -and (Test-OctoTestLockOwnerAlive -owner $owner -path $path)) { $owner } else { $null }
            }

            $overdue = $false
            if ($null -ne $blocking -and -not $blocking['unreadable']) {
                $overdue = [bool](ConvertTo-OctoTestLockReport -owner $blocking -maxHoldSeconds $maxHold).overdue
            }
            if ($TimeoutSeconds -eq 0) { $reason = 'noWait'; break }
            if ($TimeoutSeconds -gt 0 -and $watch.Elapsed.TotalSeconds -ge $TimeoutSeconds) { $reason = 'timeout'; break }
            if ($TimeoutSeconds -lt 0 -and $overdue) { $reason = 'overdue'; break }

            $state = [ordered]@{ position = $position; queueLength = $queueLength; ahead = $ahead.Count; queuePath = $queuePath; ticket = $ticket }
            if (-not $announced) {
                if ($null -ne $OnWait) { & $OnWait $blocking $state }
            }
            elseif ($position -ne $lastPosition -and $null -ne $OnQueue) { & $OnQueue $state }
            $announced = $true
            $lastPosition = $position
            Start-Sleep -Milliseconds ([Math]::Max(1, $PollMilliseconds))
        }
    }
    finally {
        # Given up or interrupted (Ctrl+C, a canceled job): the place in the queue goes - only this run's own ticket.
        if ($null -ne $ticket) { [void](Remove-OctoTestLockFile -path $ticket -owner @{ id = $id }) }
    }
    return [pscustomobject]@{
        Acquired = $false; Id = $null; Path = $path; WaitedSeconds = $watch.Elapsed.TotalSeconds; Owner = $blocking; StaleRemoved = @($staleRemoved)
        TicketsRemoved = @($ticketsRemoved); Reason = $reason; Overdue = $overdue; Position = $ahead.Count + 1; QueueLength = $queueLength
        Ahead = @($ahead | ForEach-Object { ConvertTo-OctoTestLockTicketReport -ticket $_ -alive $true }); Requeued = $requeued; QueuePath = $queuePath; MaxHoldSeconds = $maxHold
    }
}

function Exit-OctoTestLock {
    <#
    .SYNOPSIS
        Releases the machine-wide test lock taken with Enter-OctoTestLock; only the owner's own file (-Id) is removed.
    #>
    param(
        [Parameter(Mandatory = $true)] [string]$Id,
        [string]$LockPath = ''
    )
    $path = if ([string]::IsNullOrWhiteSpace($LockPath)) { Get-OctoTestLockPath } else { $LockPath }
    $path = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($path)
    $owner = Read-OctoTestLockFile -path $path
    if ($null -eq $owner -or $owner['unreadable'] -or [string]$owner['id'] -ne $Id) { return $false }
    Remove-Item -LiteralPath $path -Force -ErrorAction SilentlyContinue
    return -not (Test-Path -LiteralPath $path -PathType Leaf)
}

function Get-OctoTestLockState {
    param([string]$LockPath = '', [int]$TicketStaleSeconds = 300)
    $path = if ([string]::IsNullOrWhiteSpace($LockPath)) { Get-OctoTestLockPath } else { $LockPath }
    $path = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($path)
    $owner = Read-OctoTestLockFile -path $path
    $alive = if ($null -ne $owner) { Test-OctoTestLockOwnerAlive -owner $owner -path $path } else { $false }
    $queuePath = Get-OctoTestLockQueuePath -path $path
    $position = 0
    $queue = @(foreach ($ticket in @(Get-OctoTestLockTickets -queuePath $queuePath)) {
            $ticketAlive = Test-OctoTestLockTicketAlive -ticket $ticket -staleSeconds $TicketStaleSeconds
            if ($ticketAlive) { $position++ }
            ConvertTo-OctoTestLockTicketReport -ticket $ticket -position $(if ($ticketAlive) { $position } else { 0 }) -alive $ticketAlive
        })
    return [pscustomobject]@{ Path = $path; Owner = $owner; Alive = $alive; QueuePath = $queuePath; Queue = $queue }
}

<#
.SYNOPSIS
    Shows the machine-wide lock for Docker-heavy test suites: who holds it, since when, for which run.
.DESCRIPTION
    Invoke-OctoTestRun takes the lock while it runs test projects that start containers (Testcontainers), so only one
    such suite runs on this machine at a time. `stale` is true when the lock file is still there but its owner
    process is gone (pid not running, or running with another start time); the next run replaces it on its own,
    Remove-OctoTestLock removes it now. Runs that wait for the lock queue in request order; `queue` lists
    them, position 1 takes the lock next (a ticket whose waiter is gone or stopped polling has alive false, position 0,
    and is removed by the waiters behind it). `overdue` is true when the live holder has held the lock longer than its
    max hold time (default 3 h, OCTO_TEST_LOCK_MAX_HOLD_SECONDS): waiting runs then give up and name it, and
    owner.endCommand says what the holder's owner runs to end it - nothing ends it on its own.
    -Json data: { locked, stale, ownerAlive, overdue, maxHoldSeconds, path, queuePath, owner { pid, processStartTime,
    since, heldSeconds, maxHoldSeconds, overdue, user, host, command, lane, environment, repo, projects, job,
    devstackOwner, session, endCommand } | null, queue [{ position, number, alive, pid, requestedAt, waitingSeconds,
    lastSeenSeconds, command, lane, environment, repo, projects, job, devstackOwner, session }] }.
.EXAMPLE
    Get-OctoTestLock
#>
function Get-OctoTestLock {
    [CmdletBinding()]
    param(
        [string]$LockPath = '',
        [switch]$Json
    )
    $state = Get-OctoTestLockState -LockPath $LockPath
    $locked = $null -ne $state.Owner
    $owner = ConvertTo-OctoTestLockReport -owner $state.Owner
    $overdue = $locked -and $state.Alive -and $null -ne $owner -and [bool]$owner['overdue']
    $data = [ordered]@{
        locked         = $locked
        stale          = $locked -and -not $state.Alive
        ownerAlive     = $locked -and $state.Alive
        overdue        = $overdue
        maxHoldSeconds = if ($null -ne $owner -and $null -ne $owner['maxHoldSeconds']) { $owner['maxHoldSeconds'] } else { Get-OctoTestLockMaxHoldSeconds }
        path           = $state.Path
        queuePath      = $state.QueuePath
        owner          = $owner
        queue          = @($state.Queue)
    }
    $global:LASTEXITCODE = 0
    if ($Json) { Write-OctoJson -Command 'Get-OctoTestLock' -Data $data; return }
    if (-not $locked) { Write-Host "Test lock is free ($($state.Path))." -ForegroundColor Green }
    else {
        $color = if ($state.Alive -and -not $overdue) { 'Yellow' } else { 'Red' }
        Write-Host "Test lock $($state.Path) is held by $(Format-OctoTestLockOwner -owner $state.Owner)" -ForegroundColor $color
        if (-not $state.Alive) { Write-Host "  The owner process is gone: the lock is stale. The next test run replaces it; Remove-OctoTestLock removes it now." -ForegroundColor Red }
        elseif ($overdue) {
            Write-Host "  OVERDUE: held $([Math]::Round($owner['heldSeconds'] / 60)) min, more than its max hold time of $([Math]::Round($owner['maxHoldSeconds'] / 60)) min. Waiting runs give up; it is not ended on its own." -ForegroundColor Red
            Write-Host "  Its owner ends it with: $($owner['endCommand'])" -ForegroundColor Red
        }
    }
    foreach ($entry in @($state.Queue)) {
        $where = if ($entry['environment']) { $entry['environment'] } else { $entry['lane'] }
        $label = if ($entry['alive']) { "  #$($entry['position'])" } else { '  (gone)' }
        Write-Host "$label pid $($entry['pid']) $($entry['repo']) in $where, waiting $([Math]::Round([double]$entry['waitingSeconds'])) s" -ForegroundColor $(if ($entry['alive']) { 'Gray' } else { 'DarkGray' })
    }
}

<#
.SYNOPSIS
    Removes the machine-wide test lock - only when its owner process is gone.
.DESCRIPTION
    A lock whose owner still runs is never removed (there is no -Force): stop that run instead. Without a lock file
    nothing happens. -Json data: { success, exitCode, removed, locked, ownerAlive, path, owner }.
.EXAMPLE
    Remove-OctoTestLock
#>
function Remove-OctoTestLock {
    [CmdletBinding(SupportsShouldProcess = $true)]
    param(
        [string]$LockPath = '',
        [switch]$Json
    )
    $state = Get-OctoTestLockState -LockPath $LockPath
    $locked = $null -ne $state.Owner
    $removed = $false
    $success = $true
    $message = "Test lock is free ($($state.Path)) - nothing to remove."
    if ($locked -and $state.Alive) {
        $success = $false
        $message = "Test lock $($state.Path) is held by $(Format-OctoTestLockOwner -owner $state.Owner), and that process is running - not removed. Stop that run instead."
    }
    elseif ($locked) {
        $message = "Removed the stale test lock of $(Format-OctoTestLockOwner -owner $state.Owner)."
        if ($PSCmdlet.ShouldProcess($state.Path, 'Remove the stale test lock')) {
            $removed = Remove-OctoTestLockFile -path $state.Path -owner $state.Owner
            if (-not $removed) {
                $success = $false
                $message = "Test lock $($state.Path) changed while it was removed (another session took it) - not removed."
            }
        }
        else { $message = "WhatIf: the stale test lock of $(Format-OctoTestLockOwner -owner $state.Owner) would be removed." }
    }
    $global:LASTEXITCODE = if ($success) { 0 } else { 1 }
    if ($Json) {
        Write-OctoJson -Command 'Remove-OctoTestLock' -Data (New-OctoActionResult -Success $success -ExitCode $global:LASTEXITCODE -Extra ([ordered]@{
                    removed    = $removed
                    locked     = $locked
                    ownerAlive = $locked -and $state.Alive
                    path       = $state.Path
                    owner      = ConvertTo-OctoTestLockReport -owner $state.Owner
                    message    = $message
                }))
        return
    }
    if ($success) { Write-Host $message -ForegroundColor Green } else { Write-Error $message }
}

function Format-OctoTestLockWait {
    param([int]$timeoutSeconds)
    if ($timeoutSeconds -lt 0) { return 'wait in the queue until its turn, unless the holder is overdue' }
    if ($timeoutSeconds -eq 0) { return 'no wait' }
    return "wait up to $timeoutSeconds s"
}

function Format-OctoTestLockFailure {
    # Why a run did not get the test lock: the holder (lane, repo, since, job/owner), how long it waited, and
    # for an overdue holder what its owner runs to end it.
    param(
        [Parameter(Mandatory = $true)] [object]$lock,
        [Parameter(Mandatory = $true)] [string]$lockFile,
        [int]$timeoutSeconds = -1,
        [int]$maxHoldSeconds = 0
    )
    $waited = [Math]::Round($lock.WaitedSeconds)
    $holder = Format-OctoTestLockOwner -owner $lock.Owner
    $behind = @($lock.Ahead).Count
    $queueText = if ($behind -gt 0) { " $behind run(s) were in front of it in the queue." } else { '' }
    switch ($lock.Reason) {
        'overdue' {
            $report = ConvertTo-OctoTestLockReport -owner $lock.Owner -maxHoldSeconds $maxHoldSeconds
            return "The machine-wide test lock $lockFile is held by $holder, which is overdue: held $([Math]::Round([double]$report['heldSeconds'] / 60)) min, more than its max hold time of $([Math]::Round([double]$report['maxHoldSeconds'] / 60)) min. Waited $waited s; the holder is not ended by this run - its owner ends it with: $($report['endCommand']).$queueText"
        }
        'noWait' { return "The machine-wide test lock $lockFile is held by $holder or other runs wait for it (-lockTimeoutSeconds 0).$queueText" }
        default { return "The machine-wide test lock $lockFile is held by $holder; waited $waited s (-lockTimeoutSeconds $timeoutSeconds).$queueText" }
    }
}

# ---------------------------------------------------------------------------------------------------------------
# Docker capacity and limits for test containers (AB#8835)
# ---------------------------------------------------------------------------------------------------------------

function Invoke-OctoDocker {
    # The one place that calls the docker CLI (tests mock it). Returns { ExitCode; Output (string[]) }; exit code 127
    # when docker is not installed.
    param([Parameter(Mandatory = $true)] [string[]]$arguments)
    if (-not (Get-Command docker -CommandType Application -ErrorAction SilentlyContinue)) {
        return [pscustomobject]@{ ExitCode = 127; Output = @('the docker command is not on PATH') }
    }
    $output = @(& docker @arguments 2>&1 | ForEach-Object { "$_" })
    return [pscustomobject]@{ ExitCode = $LASTEXITCODE; Output = $output }
}

function ConvertTo-OctoByteCount {
    # "6.154GiB", "572KiB", "3g", "1.5 GB", "2048" -> bytes; $null when it is no size.
    param([string]$text)
    if ([string]$text -notmatch '^\s*(?<number>\d+(\.\d+)?)\s*(?<unit>[kKmMgGtT]?)(?<binary>i?)[bB]?\s*$') { return $null }
    $number = [double]::Parse($Matches['number'], [Globalization.CultureInfo]::InvariantCulture)
    $power = switch ($Matches['unit'].ToLowerInvariant()) { 'k' { 1 } 'm' { 2 } 'g' { 3 } 't' { 4 } default { 0 } }
    # docker prints kB/MB/GB (1000) and KiB/MiB/GiB (1024); a bare "3g" as in `docker run --memory 3g` is 1024-based.
    $base = if ($Matches['binary'] -or $text -notmatch '[bB]\s*$') { 1024 } else { 1000 }
    return [long]($number * [Math]::Pow($base, $power))
}

function Get-OctoDockerCapacity {
    <#
        What the Docker engine has and what its running containers use right now: { Available; Error; MemoryBytes;
        Cpus; UsedBytes; FreeBytes; Containers = @({ Name; MemoryBytes }) }. On Docker Desktop the engine is one VM
        that the kind cluster (MongoDB, CrateDB, RabbitMQ of the local stack) and every test container share.
        Available is $false when docker cannot be asked; the caller decides what that means.
    #>
    $info = Invoke-OctoDocker -arguments @('info', '--format', '{{.MemTotal}} {{.NCPU}}')
    $line = @($info.Output | Where-Object { $_ -match '^\d+ \d+$' }) | Select-Object -Last 1
    if ($info.ExitCode -ne 0 -or -not $line) {
        return [pscustomobject]@{ Available = $false; Error = "docker info failed: $((@($info.Output) | Select-Object -Last 1))"; MemoryBytes = $null; Cpus = $null; UsedBytes = $null; FreeBytes = $null; Containers = @() }
    }
    $memory = [long]($line -split ' ')[0]
    $cpus = [int]($line -split ' ')[1]
    $stats = Invoke-OctoDocker -arguments @('stats', '--no-stream', '--format', '{{.Name}}|{{.MemUsage}}')
    $containers = @()
    if ($stats.ExitCode -eq 0) {
        $containers = @(foreach ($row in $stats.Output) {
                if ($row -notmatch '^(?<name>[^|]+)\|(?<used>[^/]+)/') { continue }
                $used = ConvertTo-OctoByteCount -text $Matches['used']
                if ($null -ne $used) { [pscustomobject]@{ Name = $Matches['name']; MemoryBytes = $used } }
            })
    }
    $usedTotal = [long](($containers | Measure-Object MemoryBytes -Sum).Sum)
    return [pscustomobject]@{
        Available = $true; Error = $(if ($stats.ExitCode -ne 0) { "docker stats failed: $((@($stats.Output) | Select-Object -Last 1))" })
        MemoryBytes = $memory; Cpus = $cpus; UsedBytes = $usedTotal; FreeBytes = [Math]::Max([long]0, [long]($memory - $usedTotal)); Containers = $containers
    }
}

function Invoke-OctoDockerLimitPass {
    <#
        One pass of the limiter: every running container Testcontainers started (label org.testcontainers=true) that
        was not seen before gets its CPU and memory limit with `docker update` - from outside the test code. The
        resource reaper (ryuk) is left alone. $State.Seen remembers the ids, $State.Limited collects
        { id; name; image; success; error }.
        Only containers of this run are touched. Docker cannot tell which run started a container, so two facts stand
        in for it: the label, and the creation time - a container created before $State.Since (the moment the run
        took the test lock; 5 seconds of clock difference to the engine are allowed) is never changed, nor is one
        whose creation time cannot be read. With the lock held, no other Invoke-OctoTestRun starts containers in that
        window; a Testcontainers suite somebody starts by hand in that window is limited too.
        A limit set this way starts a moment after the container did: a process that sized itself to the whole VM at
        start (a JVM heap, a database cache) keeps that size; a memory limit then is a ceiling that kills it when it
        grows past it. mongod sizes its WiredTiger cache to the whole VM at start and is OOM-killed (exit 137) under a
        memory limit set afterwards, so Invoke-OctoTestRun passes no memory by default (AB#8835). Limits at creation
        need the test fixture (see the readme).
    #>
    param(
        [Parameter(Mandatory = $true)] [System.Collections.IDictionary]$State,
        [double]$Cpus = 0,
        [string]$Memory = ''
    )
    if ($Cpus -le 0 -and -not $Memory) { return }
    $list = Invoke-OctoDocker -arguments @('ps', '--no-trunc', '--filter', 'label=org.testcontainers=true', '--filter', 'status=running', '--format', '{{.ID}}|{{.Image}}|{{.Names}}|{{.CreatedAt}}')
    if ($list.ExitCode -ne 0) { return }
    foreach ($row in $list.Output) {
        $parts = ([string]$row) -split '\|', 4
        if ($parts.Count -lt 4 -or $parts[0] -notmatch '^[0-9a-f]{12,}$') { continue }
        $id = $parts[0]
        if ($State.Seen.Contains($id)) { continue }
        [void]$State.Seen.Add($id)
        if ($parts[1] -match '(^|/)ryuk(:|$)|testcontainers/ryuk') { continue }
        # "2026-11-11 16:34:50 +0100 CET": created before this run took the lock = not ours.
        $created = [DateTimeOffset]::MinValue
        $stamp = if ($parts[3] -match '^(?<time>\d{4}-\d\d-\d\d \d\d:\d\d:\d\d) (?<sign>[+-])(?<hours>\d\d):?(?<minutes>\d\d)') { "$($Matches['time']) $($Matches['sign'])$($Matches['hours']):$($Matches['minutes'])" } else { '' }
        if (-not [DateTimeOffset]::TryParseExact($stamp, 'yyyy-MM-dd HH:mm:ss zzz', [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::None, [ref]$created)) { continue }
        if ($State.Since -is [DateTimeOffset] -and $created -lt $State.Since.AddSeconds(-5)) { continue }
        $arguments = @('update')
        if ($Cpus -gt 0) { $arguments += @('--cpus', $Cpus.ToString([Globalization.CultureInfo]::InvariantCulture)) }
        if ($Memory) { $arguments += @('--memory', $Memory, '--memory-swap', $Memory) }
        $arguments += $id
        $update = Invoke-OctoDocker -arguments $arguments
        [void]$State.Limited.Add([ordered]@{
                id = $id.Substring(0, 12); name = $parts[2]; image = $parts[1]; success = ($update.ExitCode -eq 0)
                error = $(if ($update.ExitCode -ne 0) { [string](@($update.Output) | Select-Object -Last 1) })
            })
    }
}

function Start-OctoDockerLimiter {
    # Runs Invoke-OctoDockerLimitPass every second in a background thread until Stop-OctoDockerLimiter. Returns the
    # handle { Job; State }, or $null when no limit is set.
    param([double]$Cpus = 0, [string]$Memory = '')
    if ($Cpus -le 0 -and -not $Memory) { return $null }
    $state = [hashtable]::Synchronized(@{
            Stop    = $false
            # Containers created before this moment are not this run's.
            Since   = [DateTimeOffset]::Now
            Seen    = [System.Collections.Generic.HashSet[string]]::new()
            Limited = [System.Collections.ArrayList]::Synchronized([System.Collections.ArrayList]::new())
        })
    $job = Start-ThreadJob -ArgumentList $PSCommandPath, $state, $Cpus, $Memory -ScriptBlock {
        param([string]$modulePath, $state, [double]$cpus, [string]$memory)
        $module = Import-Module $modulePath -PassThru -Force
        while (-not $state.Stop) {
            try { & $module { param($s, $c, $m) Invoke-OctoDockerLimitPass -State $s -Cpus $c -Memory $m } $state $cpus $memory } catch { $null = $_ }
            Start-Sleep -Milliseconds 1000
        }
    }
    return [pscustomobject]@{ Job = $job; State = $state }
}

function Stop-OctoDockerLimiter {
    # Stops the limiter thread and returns what it limited.
    param($Limiter)
    if ($null -eq $Limiter) { return @() }
    $Limiter.State.Stop = $true
    [void](Wait-Job -Job $Limiter.Job -Timeout 10)
    Remove-Job -Job $Limiter.Job -Force -ErrorAction SilentlyContinue
    return @($Limiter.State.Limited)
}

# ---------------------------------------------------------------------------------------------------------------
# Test projects of a repository
# ---------------------------------------------------------------------------------------------------------------

function Get-OctoTestRepoFiles {
    # Every file below a repository with one of the given extensions; never enters node_modules, bin, obj, .git,
    # generated output or symbolic links (a plain recursive Get-ChildItem would enumerate node_modules completely).
    param(
        [Parameter(Mandatory = $true)] [string]$path,
        [Parameter(Mandatory = $true)] [System.Collections.Generic.HashSet[string]]$extensions
    )
    $files = [System.Collections.Generic.List[string]]::new()
    $stack = [System.Collections.Generic.Stack[string]]::new()
    $stack.Push($path)
    while ($stack.Count -gt 0) {
        $directory = $stack.Pop()
        try {
            foreach ($file in [IO.Directory]::EnumerateFiles($directory)) {
                if ($extensions.Contains([IO.Path]::GetExtension($file))) { $files.Add($file) }
            }
            foreach ($child in [IO.Directory]::EnumerateDirectories($directory)) {
                if ($script:TestScanSkippedFolders.Contains([IO.Path]::GetFileName($child))) { continue }
                if (([IO.File]::GetAttributes($child) -band [IO.FileAttributes]::ReparsePoint) -ne 0) { continue }
                $stack.Push($child)
            }
        }
        catch [System.UnauthorizedAccessException] { continue }
        catch [System.IO.IOException] { continue }
    }
    return @($files)
}

function Read-OctoTestProjectFile {
    # What a csproj or Directory.Build.props says about tests: IsTestProject, AssemblyName, package and project
    # references. Unparsable files yield nothing (a warning names the file).
    param(
        [Parameter(Mandatory = $true)] [string]$path,
        # Directory.Build.props applies to many projects: there only elements without a Condition (on themselves or
        # their group) count, so a rule such as "projects named *Tests are test projects" marks nothing by mistake.
        [switch]$unconditionalOnly
    )
    $info = [pscustomobject]@{ IsTestProject = $null; AssemblyName = $null; OutputType = $null; Packages = @(); ProjectReferences = @() }
    try { [xml]$xml = Get-Content -LiteralPath $path -Raw }
    catch { Write-Warning "Cannot parse $path - ignored for the test project detection: $($_.Exception.Message)"; return $info }
    if ($unconditionalOnly) {
        foreach ($node in @($xml.SelectNodes("//*[@Condition]"))) { [void]$node.ParentNode.RemoveChild($node) }
    }
    $flag = @($xml.SelectNodes("//*[local-name()='IsTestProject']")) | Select-Object -Last 1
    if ($null -ne $flag) { $info.IsTestProject = ([string]$flag.InnerText).Trim() -ieq 'true' }
    $assembly = @($xml.SelectNodes("//*[local-name()='AssemblyName']")) | Select-Object -Last 1
    if ($null -ne $assembly -and ([string]$assembly.InnerText).Trim() -notmatch '\$\(') { $info.AssemblyName = ([string]$assembly.InnerText).Trim() }
    $outputType = @($xml.SelectNodes("//*[local-name()='OutputType']")) | Select-Object -Last 1
    if ($null -ne $outputType) { $info.OutputType = ([string]$outputType.InnerText).Trim() }
    $info.Packages = @($xml.SelectNodes("//*[local-name()='PackageReference']") | ForEach-Object { [string]$_.GetAttribute('Include') } | Where-Object { $_ })
    $directory = Split-Path -Parent $path
    $info.ProjectReferences = @($xml.SelectNodes("//*[local-name()='ProjectReference']") | ForEach-Object { [string]$_.GetAttribute('Include') } | Where-Object { $_ -and $_ -notmatch '\$\(' } |
        ForEach-Object { [IO.Path]::GetFullPath((Join-Path $directory ($_ -replace '\\', '/'))) })
    return $info
}

function Test-OctoTestPackageSet {
    <#
        Do these package references make a project a test project? Microsoft.NET.Test.Sdk (VSTest), or a framework
        that brings its own runner on Microsoft.Testing.Platform: TUnit (the package that carries the engine and the TRX
        report; TUnit.Engine alone does not count), MSTest, or xunit.v3 in an executable
        (-outputType Exe). octo-communication-operator's tests reference only TUnit - no Test.Sdk, no IsTestProject.
    #>
    param([string[]]$packages = @(), [string]$outputType = '')
    if ($packages -contains 'Microsoft.NET.Test.Sdk') { return $true }
    if (@($packages | Where-Object { $_ -ieq 'TUnit' -or $_ -ieq 'MSTest' }).Count -gt 0) { return $true }
    return ($outputType -ieq 'Exe' -and @($packages | Where-Object { $_ -match '^xunit\.v3($|\.)' }).Count -gt 0)
}

function Get-OctoTestRunner {
    <#
        'mtp' when the nearest global.json from the project folder up to the repository root selects
        Microsoft.Testing.Platform ({ "test": { "runner": "Microsoft.Testing.Platform" } }): with the .NET 10 SDK
        `dotnet test` then runs the test applications themselves and takes other arguments. Otherwise 'vstest'.
    #>
    param([Parameter(Mandatory = $true)] [string]$projectDirectory, [Parameter(Mandatory = $true)] [string]$repositoryRoot)
    # Returns { Runner; Directory }: Directory is the folder of the global.json that decided (the repository root
    # without one) - `dotnet test` must start there, because the CLI reads global.json from its current folder up.
    # The search goes on above the repository (a global.json in the lane folder applies to every repository below it);
    # dotnet then starts in the repository root, from where the CLI finds that file.
    $directory = $projectDirectory
    while ($directory) {
        $file = Join-Path $directory 'global.json'
        if (Test-Path -LiteralPath $file -PathType Leaf) {
            $runner = 'vstest'
            try {
                $json = Get-Content -LiteralPath $file -Raw | ConvertFrom-Json -AsHashtable
                if ($json -is [System.Collections.IDictionary] -and $json['test'] -is [System.Collections.IDictionary] -and [string]$json['test']['runner'] -ieq 'Microsoft.Testing.Platform') { $runner = 'mtp' }
            }
            catch { Write-Warning "Cannot parse $file - the test runner counts as VSTest: $($_.Exception.Message)" }
            $inside = $directory.Length -ge $repositoryRoot.Length -and $directory.StartsWith($repositoryRoot, [StringComparison]::OrdinalIgnoreCase)
            return [pscustomobject]@{ Runner = $runner; Directory = $(if ($inside) { $directory } else { $repositoryRoot }) }
        }
        $parent = Split-Path -Parent $directory
        if (-not $parent -or $parent -eq $directory) { break }
        $directory = $parent
    }
    return [pscustomobject]@{ Runner = 'vstest'; Directory = $repositoryRoot }
}

function Get-OctoTestProjects {
    <#
        The test projects of a repository: every csproj (outside bin/obj/node_modules/...) that sets
        <IsTestProject>true</IsTestProject> or references Microsoft.NET.Test.Sdk - in the project itself or in a
        Directory.Build.props between it and the repository root; an explicit <IsTestProject>false</IsTestProject> in
        the project wins. Each entry: Name (csproj name), Path, RelativePath, Directory, AssemblyName, Docker,
        DockerReason, ProjectReferences (transitive, existing files).
        Docker marker: a PackageReference to Testcontainers or Testcontainers.* in the project, in such a
        Directory.Build.props, or in a project it references (transitively).
    #>
    param([Parameter(Mandatory = $true)] [string]$repositoryPath)
    # Relative to $PWD (AB#8954): [IO.Path]::GetFullPath would resolve against the process start directory.
    $root = [IO.Path]::TrimEndingDirectorySeparator([IO.Path]::GetFullPath($ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($repositoryPath)))
    $extensions = [System.Collections.Generic.HashSet[string]]::new([string[]]@('.csproj'), [StringComparer]::OrdinalIgnoreCase)
    $cache = @{}
    $read = {
        param([string]$file)
        if (-not $cache.ContainsKey($file)) {
            $cache[$file] = Read-OctoTestProjectFile -path $file -unconditionalOnly:([IO.Path]::GetExtension($file) -ieq '.props')
        }
        return $cache[$file]
    }
    $projects = @()
    foreach ($file in @(Get-OctoTestRepoFiles -path $root -extensions $extensions | Sort-Object)) {
        $own = & $read $file
        # Directory.Build.props files from the project folder up to the repository root.
        $inherited = @()
        $directory = Split-Path -Parent $file
        while ($directory -and $directory.Length -ge $root.Length) {
            $props = Join-Path $directory 'Directory.Build.props'
            if (Test-Path -LiteralPath $props -PathType Leaf) { $inherited += (& $read $props) }
            if ($directory -ieq $root) { break }
            $directory = Split-Path -Parent $directory
        }
        $isTest = $own.IsTestProject
        $allPackages = @($own.Packages) + @($inherited | ForEach-Object { $_.Packages })
        if ($null -eq $isTest) {
            $isTest = (Test-OctoTestPackageSet -packages $allPackages -outputType $own.OutputType) -or
                @($inherited | Where-Object { $_.IsTestProject -eq $true }).Count -gt 0
        }
        if (-not $isTest) { continue }

        # Transitive project references (breadth first, each file once).
        $references = [System.Collections.Generic.List[string]]::new()
        $queue = [System.Collections.Generic.Queue[string]]::new()
        foreach ($reference in $own.ProjectReferences) { $queue.Enqueue($reference) }
        while ($queue.Count -gt 0) {
            $reference = $queue.Dequeue()
            if ($references.Contains($reference) -or -not (Test-Path -LiteralPath $reference -PathType Leaf)) { continue }
            $references.Add($reference)
            foreach ($next in (& $read $reference).ProjectReferences) { $queue.Enqueue($next) }
        }

        $dockerReason = $null
        $sources = @([pscustomobject]@{ File = $file; Info = $own }) + @($references | ForEach-Object { [pscustomobject]@{ File = $_; Info = (& $read $_) } })
        foreach ($source in $sources) {
            $package = @($source.Info.Packages | Where-Object { $_ -match '^Testcontainers(\.|$)' }) | Select-Object -First 1
            if ($package) { $dockerReason = "PackageReference $package in $([IO.Path]::GetFileName($source.File))"; break }
        }
        if (-not $dockerReason -and @($inherited | Where-Object { @($_.Packages | Where-Object { $_ -match '^Testcontainers(\.|$)' }).Count -gt 0 }).Count -gt 0) {
            $dockerReason = 'PackageReference Testcontainers in a Directory.Build.props'
        }

        $name = [IO.Path]::GetFileNameWithoutExtension($file)
        $runner = Get-OctoTestRunner -projectDirectory (Split-Path -Parent $file) -repositoryRoot $root
        $projects += [pscustomobject]@{
            Name              = $name
            Path              = $file
            RelativePath      = ([IO.Path]::GetRelativePath($root, $file) -replace '\\', '/')
            Directory         = (Split-Path -Parent $file)
            AssemblyName      = if ($own.AssemblyName) { $own.AssemblyName } else { $name }
            Docker            = [bool]$dockerReason
            DockerReason      = $dockerReason
            # How `dotnet test` runs it (vstest | mtp) and which framework's filter and report options apply.
            Runner            = $runner.Runner
            # Where `dotnet test` starts: the folder whose global.json selected the runner.
            RunnerDirectory   = $runner.Directory
            Framework         = if (@($allPackages | Where-Object { $_ -ieq 'TUnit' }).Count -gt 0) { 'tunit' } elseif (@($allPackages | Where-Object { $_ -match '^xunit\.v3($|\.)' }).Count -gt 0) { 'xunit3' } else { 'other' }
            ProjectReferences = @($references | ForEach-Object { [pscustomobject]@{ Path = $_; Directory = (Split-Path -Parent $_); AssemblyName = $(if ((& $read $_).AssemblyName) { (& $read $_).AssemblyName } else { [IO.Path]::GetFileNameWithoutExtension($_) }) } })
        }
    }
    return $projects
}

function Get-OctoAngularWorkspaces {
    <#
        The Angular workspaces of a repository: every folder (outside node_modules/dist/..., at most four levels deep)
        that holds an angular.json and a package.json. The search does not go below a workspace with a "test" script
        (it holds no further one) and goes on below every other folder. Each entry: Name (the folder name), Directory,
        Package (its package.json), Scripts (the "scripts" object or $null), HasTest.
    #>
    param([Parameter(Mandatory = $true)] [string]$root)
    $skip = @('node_modules', 'dist', 'bin', 'obj', '.git', '.angular', 'coverage', 'artifacts', 'test-results', '.claude')
    $found = @()
    $queue = [System.Collections.Generic.Queue[object]]::new()
    $queue.Enqueue([pscustomobject]@{ Path = $root; Depth = 0 })
    while ($queue.Count -gt 0) {
        $item = $queue.Dequeue()
        $package = Join-Path $item.Path 'package.json'
        if ((Test-Path -LiteralPath $package -PathType Leaf) -and (Test-Path -LiteralPath (Join-Path $item.Path 'angular.json') -PathType Leaf)) {
            $scripts = $null
            try { $scripts = (Get-Content -LiteralPath $package -Raw | ConvertFrom-Json).scripts } catch { $scripts = $null }
            $hasTest = [bool]($scripts -and $scripts.PSObject.Properties['test'])
            $found += [pscustomobject]@{ Name = (Split-Path -Leaf $item.Path); Directory = $item.Path; Package = $package; Scripts = $scripts; HasTest = $hasTest }
            if ($hasTest) { continue }   # an Angular workspace with tests holds no further one
        }
        if ($item.Depth -ge 4) { continue }
        foreach ($child in @(Get-ChildItem -LiteralPath $item.Path -Directory -ErrorAction SilentlyContinue | Where-Object { $skip -notcontains $_.Name -and -not $_.LinkType } | Sort-Object Name)) {
            $queue.Enqueue([pscustomobject]@{ Path = $child.FullName; Depth = $item.Depth + 1 })
        }
    }
    return $found
}

function Set-OctoUniqueWorkspaceNames {
    # Two workspaces in folders of the same name (apps/web, tools/web) would share the results folder, last-result.json
    # and the -project name: those get their folder path relative to the repository as the name (apps.web, tools.web).
    param([object[]]$entries, [Parameter(Mandatory = $true)] [string]$root, [string]$property = 'Name')
    foreach ($group in @($entries | Where-Object { $_ } | Group-Object $property | Where-Object Count -gt 1)) {
        foreach ($entry in $group.Group) {
            $relative = ([IO.Path]::GetRelativePath($root, $entry.Directory) -replace '[\\/]+', '.').Trim('.')
            if ($relative) { $entry.$property = $relative }
        }
    }
}

function Get-OctoFrontendTestProjects {
    <#
        The frontend test projects of a repository (AB#8819): every Angular workspace (Get-OctoAngularWorkspaces) whose
        package.json has a "test" script. Each entry has the shape of Get-OctoTestProjects plus Kind = 'frontend': Name
        (the folder name; the folder path relative to the repository, with dots, when two workspaces share a folder
        name), Path (its package.json), Directory.
    #>
    param([Parameter(Mandatory = $true)] [string]$repositoryPath)
    # Relative to $PWD (AB#8954): [IO.Path]::GetFullPath would resolve against the process start directory.
    $root = [IO.Path]::TrimEndingDirectorySeparator([IO.Path]::GetFullPath($ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($repositoryPath)))
    $projects = @(Get-OctoAngularWorkspaces -root $root | Where-Object HasTest | ForEach-Object {
            [pscustomobject]@{
                Kind = 'frontend'; Name = $_.Name; Path = $_.Package
                RelativePath = ([IO.Path]::GetRelativePath($root, $_.Package) -replace '\\', '/'); Directory = $_.Directory
                AssemblyName = $_.Name; Docker = $false; DockerReason = $null; ProjectReferences = @()
            }
        })
    Set-OctoUniqueWorkspaceNames -entries $projects -root $root
    foreach ($entry in $projects) { $entry.AssemblyName = $entry.Name }
    return $projects
}

function Test-OctoFrontendTestProject {
    param($project)
    return ($null -ne $project.PSObject.Properties['Kind'] -and $project.Kind -eq 'frontend')
}

# The npm scripts of an Angular workspace that run as check projects (AB#10969): the repository's own definition of its
# lint (Studio: the check:* scripts, i18n:check and ng lint; the libraries: check:system-ck, i18n:check and ng lint of
# every project) and the i18n check on its own, so a failing i18n check does not hide the lint findings.
$script:OctoFrontendChecks = @(
    [pscustomobject]@{ Script = 'lint'; Suffix = 'lint' }
    [pscustomobject]@{ Script = 'i18n:check'; Suffix = 'i18n-check' }
)

function Get-OctoFrontendCheckProjects {
    <#
        The check projects of a repository (AB#10969): per Angular workspace (Get-OctoAngularWorkspaces, also one without
        a "test" script) one project per npm script of $script:OctoFrontendChecks it has - '<workspace>.lint' runs
        `npm run lint`, '<workspace>.i18n-check' runs `npm run i18n:check`. Kind = 'check', Script = the npm script,
        Workspace = the workspace name, Path = its package.json, RelativePath = '<package.json>#<suffix>' (unique, so
        -project with the package.json path still names the test project).
    #>
    param([Parameter(Mandatory = $true)] [string]$repositoryPath)
    $root = [IO.Path]::TrimEndingDirectorySeparator([IO.Path]::GetFullPath($ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($repositoryPath)))
    $workspaces = @(Get-OctoAngularWorkspaces -root $root | Where-Object {
            $scripts = $_.Scripts
            $scripts -and @($script:OctoFrontendChecks | Where-Object { $scripts.PSObject.Properties[$_.Script] }).Count -gt 0
        })
    Set-OctoUniqueWorkspaceNames -entries $workspaces -root $root
    $projects = @()
    foreach ($workspace in $workspaces) {
        foreach ($check in $script:OctoFrontendChecks) {
            if (-not $workspace.Scripts.PSObject.Properties[$check.Script]) { continue }
            $name = "$($workspace.Name).$($check.Suffix)"
            $projects += [pscustomobject]@{
                Kind = 'check'; Name = $name; Script = $check.Script; Workspace = $workspace.Name; Path = $workspace.Package
                RelativePath = (([IO.Path]::GetRelativePath($root, $workspace.Package) -replace '\\', '/') + '#' + $check.Suffix)
                Directory = $workspace.Directory; AssemblyName = $name; Docker = $false; DockerReason = $null; ProjectReferences = @()
            }
        }
    }
    return $projects
}

function Test-OctoFrontendCheckProject {
    param($project)
    return ($null -ne $project.PSObject.Properties['Kind'] -and $project.Kind -eq 'check')
}

function Get-OctoAngularTestTargets {
    <#
        The projects of an Angular workspace with a test target (AB#10972), in the order of angular.json: Name and Root
        (forward slashes, no trailing slash). `ng test` without a project runs every one of them in turn, and each one
        writes the same --output-file, so the runner calls `ng test <project>` once per project when there are several.
        An angular.json that cannot be read gives none (the runner then makes one call, as before).
    #>
    param([Parameter(Mandatory = $true)] [string]$directory)
    $file = Join-Path $directory 'angular.json'
    if (-not (Test-Path -LiteralPath $file -PathType Leaf)) { return @() }
    try { $json = Get-Content -LiteralPath $file -Raw | ConvertFrom-Json }
    catch { return @() }
    if ($null -eq $json -or $null -eq $json.PSObject.Properties['projects'] -or $null -eq $json.projects) { return @() }
    $targets = @()
    foreach ($entry in $json.projects.PSObject.Properties) {
        $value = $entry.Value
        if ($null -eq $value) { continue }
        $architect = if ($value.PSObject.Properties['architect']) { $value.architect } elseif ($value.PSObject.Properties['targets']) { $value.targets } else { $null }
        if ($null -eq $architect -or -not $architect.PSObject.Properties['test']) { continue }
        $projectRoot = if ($value.PSObject.Properties['root']) { ([string]$value.root -replace '\\', '/').Trim('/') } else { '' }
        $targets += [pscustomobject]@{ Name = $entry.Name; Root = $projectRoot }
    }
    return $targets
}

function Get-OctoNgTestCalls {
    <#
        The `ng test` calls of a frontend test project (AB#10972): one call without a project name when the workspace has
        at most one project with a test target (as before), else one call per such project. A rerun (-rerunFailed) gives
        each spec file to the project whose root holds it and calls only those projects; a spec file that no project root
        holds makes it one call with every file, as before. Each call: Project ($null for the single call), Files (the
        spec files for --include), OutputFile (the JUnit file name in the run folder).
    #>
    param(
        [Parameter(Mandatory = $true)] [string]$directory,
        [string[]]$rerunFiles = @(),
        [bool]$rerun = $false
    )
    $single = @([pscustomobject]@{ Project = $null; Files = @($rerunFiles | Where-Object { $_ }); OutputFile = 'results.junit.xml' })
    $targets = @(Get-OctoAngularTestTargets -directory $directory)
    if ($targets.Count -le 1) { return $single }
    $calls = [System.Collections.Generic.List[object]]::new()
    $assigned = @{}
    foreach ($target in $targets) {
        $files = @()
        if ($rerun) {
            # The longest root wins (projects/a and projects/a-b): the file belongs to the project whose folder holds it.
            $files = @($rerunFiles | Where-Object { $_ } | Where-Object {
                    $file = ([string]$_ -replace '\\', '/')
                    $owner = @($targets | Where-Object { $_.Root -and $file.StartsWith($_.Root + '/', [StringComparison]::Ordinal) } | Sort-Object { $_.Root.Length } -Descending | Select-Object -First 1)
                    $owner.Count -eq 1 -and $owner[0].Name -eq $target.Name
                })
            foreach ($file in $files) { $assigned[[string]$file] = $true }
            if ($files.Count -eq 0) { continue }
        }
        $safe = ($target.Name -replace '[^A-Za-z0-9._-]+', '_').Trim('_')
        if (-not $safe) { $safe = 'project' }
        $calls.Add([pscustomobject]@{ Project = $target.Name; Files = $files; OutputFile = "results.$safe.junit.xml" })
    }
    if ($rerun -and @($rerunFiles | Where-Object { $_ -and -not $assigned.ContainsKey([string]$_) }).Count -gt 0) { return $single }
    return @($calls)
}

function Invoke-OctoFrontendCheck {
    # The one place that starts a check project (tests mock it): `npm run <script>` in the workspace folder, after
    # `npm ci` when it has no node_modules. All output goes to the log; returns the exit code.
    param(
        [Parameter(Mandatory = $true)] [string]$directory,
        [Parameter(Mandatory = $true)] [string]$script,
        [Parameter(Mandatory = $true)] [string]$logFile
    )
    # Without npm, `& npm` sets no $LASTEXITCODE and the function would return a stale value (0 after an earlier
    # successful native call): a check that never ran would count as passed. Fail closed instead.
    if (-not (Get-Command -Name npm -CommandType Application -ErrorAction SilentlyContinue)) {
        'Invoke-OctoTestRun: npm is not on PATH; the check did not run' | Add-Content -LiteralPath $logFile
        return 127
    }
    Push-Location -LiteralPath $directory
    try {
        if (-not (Test-Path -LiteralPath (Join-Path $directory 'node_modules') -PathType Container)) {
            'Invoke-OctoTestRun: npm ci (no node_modules)' | Add-Content -LiteralPath $logFile
            & npm ci *>> $logFile
            if ($LASTEXITCODE -ne 0) { return $LASTEXITCODE }
        }
        & npm run $script *>> $logFile
        return $LASTEXITCODE
    }
    finally { Pop-Location }
}

function Read-OctoFrontendCheckLog {
    <#
        The findings in the log of a check project (AB#10969), as failed tests (Name, DisplayName, Outcome, Message,
        StackFrame, DurationSeconds): ESLint's stylish format (ng lint prints a file path, then one line per finding
        '  12:10  error  message  rule') becomes '<file>:<line>:<col> <rule>' with the file relative to the workspace;
        the i18n check's error list ('i18n-check: N error(s)' in Studio, 'i18n-check: N problem(s)' in the libraries,
        followed by '  - <message>' lines) becomes
        'i18n-check :: <message>'. Errors only; ESLint warnings are counted (Warnings), and listed only when the log holds
        no error finding (a lint run with --max-warnings fails on them). ANSI colour codes are removed first.
    #>
    param(
        [Parameter(Mandatory = $true)] [string]$logFile,
        [string]$directory
    )
    $errors = [System.Collections.Generic.List[object]]::new()
    $warnings = [System.Collections.Generic.List[object]]::new()
    if (-not (Test-Path -LiteralPath $logFile -PathType Leaf)) { return [pscustomobject]@{ Findings = @(); Warnings = 0 } }
    $root = if ($directory) { [IO.Path]::TrimEndingDirectorySeparator($directory) } else { $null }
    $currentFile = $null
    $inI18n = $false
    $newFinding = {
        param([string]$name, [string]$message, [string]$frame)
        if ($message.Length -gt $script:MaxMessageLength) { $message = $message.Substring(0, $script:MaxMessageLength) + ' ...' }
        [pscustomobject]@{ Name = $name; DisplayName = $name; Outcome = 'Failed'; Message = $message; StackFrame = $frame; DurationSeconds = $null }
    }
    foreach ($raw in [IO.File]::ReadAllLines($logFile)) {
        $line = ($raw -replace '\x1B\[[0-9;?]*[A-Za-z]', '').TrimEnd()
        if ($inI18n) {
            if ($line -match '^\s+- (?<msg>.+)$') {
                $message = $Matches['msg'].Trim()
                $short = if ($message.Length -gt 300) { $message.Substring(0, 300) + ' ...' } else { $message }
                $errors.Add((& $newFinding "i18n-check :: $short" $message $null))
                continue
            }
            $inI18n = $false
        }
        if ($line -match '^i18n-check: \d+ (?:error|problem)\(s\)\s*$') { $inI18n = $true; $currentFile = $null; continue }
        if ($line -match '^(?:/|[A-Za-z]:[\\/]|\\\\)\S.*$') { $currentFile = $line.Trim(); continue }
        if ($currentFile -and $line -match '^\s+(?<line>\d+):(?<col>\d+)\s+(?<sev>error|warning)\s+(?<msg>.+?)(?:\s{2,}(?<rule>@?[\w-]+(?:/[\w-]+)*))?\s*$') {
            $file = $currentFile
            if ($root -and $file.StartsWith($root, [StringComparison]::OrdinalIgnoreCase)) { $file = [IO.Path]::GetRelativePath($root, $file) }
            $file = $file -replace '\\', '/'
            $rule = if ($Matches['rule']) { $Matches['rule'] } else { 'eslint' }
            $place = "${file}:$($Matches['line']):$($Matches['col'])"
            $finding = & $newFinding "$place $rule" $Matches['msg'].Trim() $place
            if ($Matches['sev'] -eq 'error') { $errors.Add($finding) } else { $warnings.Add($finding) }
            continue
        }
        if ($line -eq '') { continue }
        # Anything else ends a file block of the stylish format (the "N problems" summary, the next "Linting ..." line).
        if ($line -notmatch '^\s') { $currentFile = $null }
    }
    $findings = if ($errors.Count -gt 0) { @($errors) } else { @($warnings) }
    return [pscustomobject]@{ Findings = $findings; Warnings = $warnings.Count }
}

function Get-OctoPesterTestProjects {
    <#
        The Pester tests of a repository (AB#9808): <repo>/tests/*.Tests.ps1 as one test project named 'Pester' (Kind =
        'pester'), so a change of a PowerShell module is tested like the code of the other projects. None without such files.
    #>
    param([Parameter(Mandatory = $true)] [string]$repositoryPath)
    $root = [IO.Path]::TrimEndingDirectorySeparator([IO.Path]::GetFullPath($ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($repositoryPath)))
    $folder = Join-Path $root 'tests'
    if (-not (Test-Path -LiteralPath $folder -PathType Container)) { return @() }
    if (@(Get-ChildItem -LiteralPath $folder -Filter '*.Tests.ps1' -File -ErrorAction SilentlyContinue).Count -eq 0) { return @() }
    return @([pscustomobject]@{
            Kind = 'pester'; Name = 'Pester'; Path = $folder; RelativePath = 'tests'; Directory = $folder
            AssemblyName = 'Pester'; Docker = $false; DockerReason = $null; ProjectReferences = @()
        })
}

function Get-OctoOtherTestMarkers {
    <#
        Files below a repository that show it has tests this cmdlet cannot run: a .octo-test-providers.json, Python
        tests (test_*.py, *_test.py, conftest.py), JavaScript/TypeScript spec files (*.test.*, *.spec.*), Go tests
        (*_test.go), Pester files outside tests/ (*.Tests.ps1), test scripts (any *test*.sh) and any file below a folder
        named test, tests, __tests__ or spec (render-test scripts, fixtures). Folders .git, node_modules, bin, obj and dist
        are skipped. Returns the relative paths, at most -limit of them. A repository with such a file is never reported
        as one without tests (noTestProject): it needs a run that tests it.
    #>
    param([Parameter(Mandatory = $true)] [string]$repositoryPath, [int]$limit = 5)
    $root = [IO.Path]::TrimEndingDirectorySeparator([IO.Path]::GetFullPath($ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($repositoryPath)))
    $skip = @('.git', 'node_modules', 'bin', 'obj', 'dist')
    $testFolders = @('test', 'tests', '__tests__', 'spec')
    $found = [System.Collections.Generic.List[string]]::new()
    $pending = [System.Collections.Generic.Stack[string]]::new()
    $pending.Push($root)
    while ($pending.Count -gt 0 -and $found.Count -lt $limit) {
        $folder = $pending.Pop()
        foreach ($item in @(Get-ChildItem -LiteralPath $folder -Force -ErrorAction SilentlyContinue)) {
            if ($item.PSIsContainer) {
                if ($skip -notcontains $item.Name) { $pending.Push($item.FullName) }
                continue
            }
            $name = $item.Name
            $relative = [IO.Path]::GetRelativePath($root, $item.FullName).Replace('\', '/')
            $parents = @($relative -split '/' | Select-Object -SkipLast 1)
            $inTestFolder = @($parents | Where-Object { $testFolders -contains $_.ToLowerInvariant() }).Count -gt 0
            if ($inTestFolder -or $name -like '*test*.sh' -or $name -ieq '.octo-test-providers.json' -or $name -ieq 'conftest.py' -or $name -like 'test_*.py' -or
                $name -like '*_test.py' -or $name -like '*_test.go' -or $name -like '*.test.*' -or $name -like '*.spec.*' -or
                $name -like '*.Tests.ps1') {
                $found.Add($relative)
                if ($found.Count -ge $limit) { break }
            }
        }
    }
    return @($found)
}

function Test-OctoPesterTestProject {
    param($project)
    return ($null -ne $project.PSObject.Properties['Kind'] -and $project.Kind -eq 'pester')
}

function Resolve-OctoPesterFileSelection {
    <#
        The test files a -filter selects in the Pester project: Pester runs whole files, so its filter is a file
        selection. -filter holds one or more terms separated by ',' or ';'; a term is a file name with or without
        '.Tests.ps1', or a path ending in one (only the file name counts), with '*' and '?' as wildcards - e.g.
        'StartOctoJobHost', 'tests/StartOctoJobHost.Tests.ps1', 'Octo*'. The files are searched recursively below
        -directory, like the runners do.
        Returns { Files (full paths, sorted); Mismatch } - Mismatch is set (and Files empty) when the filter is written in a
        runner's expression form ('/...', '=', '~', '!', '&', '|', '(') or a term matches no file: the run must not
        quietly test less than was asked for. Its text names the known files.
    #>
    param(
        [Parameter(Mandatory = $true)] [string]$directory,
        [Parameter(Mandatory = $true)] [string]$filter
    )
    $all = @(Get-ChildItem -LiteralPath $directory -Filter '*.Tests.ps1' -File -Recurse -ErrorAction SilentlyContinue | Sort-Object FullName)
    $known = (@($all | ForEach-Object Name | Sort-Object -Unique) -join ', ')
    $terms = @($filter -split '[,;]' | ForEach-Object { $_.Trim() } | Where-Object { $_ })
    if ($filter.TrimStart().StartsWith('/') -or $filter -match '[=~!&|()]') {
        return [pscustomobject]@{ Files = @(); Mismatch = "Pester takes a file selection (file names or paths of tests/*.Tests.ps1, ',' between them, '*' as wildcard), not the runner expression '$filter'; known files: $known" }
    }
    $files = [System.Collections.Generic.List[string]]::new()
    $unmatched = [System.Collections.Generic.List[string]]::new()
    foreach ($term in $terms) {
        $leaf = Split-Path -Leaf ($term -replace '\\', '/')
        $matched = @($all | Where-Object { $_.Name -like $leaf -or $_.Name -like "$leaf.Tests.ps1" })
        if ($matched.Count -eq 0) { $unmatched.Add($term); continue }
        foreach ($file in $matched) { if (-not $files.Contains($file.FullName)) { $files.Add($file.FullName) } }
    }
    if ($unmatched.Count -gt 0 -or $files.Count -eq 0) {
        $what = if ($unmatched.Count -gt 0) { "no test file matches $(($unmatched | ForEach-Object { "'$_'" }) -join ', ')" } else { "the filter '$filter' names no test file" }
        return [pscustomobject]@{ Files = @(); Mismatch = "$what; known files: $known" }
    }
    return [pscustomobject]@{ Files = @($files | Sort-Object); Mismatch = $null }
}

function Test-OctoPester5 {
    # Whether pwsh has Pester 5.5-5.99, the version the tests are written for (docs/testing.md). Windows PowerShell's
    # built-in Pester 3 cannot run them, and Pester 6 throws where Pester 5 falls through to the real command.
    return @(Get-Module -ListAvailable -Name Pester | Where-Object { $_.Version -ge [version]'5.5' -and $_.Version.Major -eq 5 }).Count -gt 0
}

# The install command of docs/testing.md: without -MaximumVersion Install-Module takes Pester 6.
$script:OctoPester5Install = 'Install-Module Pester -MinimumVersion 5.5 -MaximumVersion 5.99 -Scope CurrentUser -Force'

function Invoke-OctoPesterTest {
    <#
        The one place that starts the Pester tests of a repository (tests mock it), in a pwsh of its own - the tests change
        process-wide state: tests/Invoke-ParallelPester.ps1 when the repository has it, else Invoke-Pester. Writes
        { total, passed, failed, skipped, success, failedTests[{ name, message }] } as JSON to $resultFile and every line of
        output to the log. Invoke-ParallelPester.ps1 prints a line per finished test file (with its seconds); an older runner
        prints none with -PassThru, so its log stays quiet until the run ends.
        A test file that failed as a whole (it ran no test, its process died, a container or block failed) is reported in
        failedTests as '<file> (file)' with the runner's reason, so a run that is red without a failed test says why.
        -path runs only these test files (a file selection, Resolve-OctoPesterFileSelection) instead of every file of
        -directory. The result also holds seconds (the wall time of the run), files[{ file, total, passed, failed, skipped,
        seconds }] (the files that ran; seconds is null from an older runner that reports no time) and, with
        -includePassed, passedTests (the names of the passed tests).
        Returns the exit code: 0 only when the run succeeded.
    #>
    param(
        [Parameter(Mandatory = $true)] [string]$directory,
        [Parameter(Mandatory = $true)] [string]$resultFile,
        [Parameter(Mandatory = $true)] [string]$logFile,
        [string[]]$path = @(),
        [switch]$includePassed
    )
    $quote = { param([string]$text) "'" + $text.Replace("'", "''") + "'" }
    $parallel = Join-Path $directory 'Invoke-ParallelPester.ps1'
    $paths = @($path | Where-Object { $_ })
    $pathList = if ($paths.Count -gt 0) { '@(' + (@($paths | ForEach-Object { & $quote $_ }) -join ', ') + ')' } else { & $quote $directory }
    $isParallel = Test-Path -LiteralPath $parallel -PathType Leaf
    # The runner is the tested repository's own: an older one has no -IncludePassed, and its run must not break on it.
    if ($isParallel -and $includePassed) {
        # A runner that does not parse fails in the child with its own error, not here.
        try {
            $runner = Get-Command -Name $parallel -ErrorAction Stop
            $includePassed = [bool]($null -ne $runner -and $runner.Parameters.ContainsKey('IncludePassed'))
        }
        catch { $includePassed = $false }
    }
    $run = if ($isParallel) {
        "`$r = & $(& $quote $parallel) -PassThru$(if ($paths.Count -gt 0) { " -Path $pathList" })$(if ($includePassed) { ' -IncludePassed' }); `$failedTests = @(`$r.Files | ForEach-Object { `$_.FailedTests; if (`$_.Error) { [pscustomobject]@{ Name = [string]`$_.File + ' (file)'; Error = [string]`$_.Error } } } | Where-Object { `$_ } | ForEach-Object { [ordered]@{ name = [string]`$_.Name; message = [string]`$_.Error } }); `$success = [bool]`$r.Success"
    }
    else {
        "Import-Module Pester -MinimumVersion 5.5 -MaximumVersion 5.99; `"Pester `$((Get-Module Pester).Version)`"; `$r = Invoke-Pester -Path $pathList -PassThru -Output Detailed; `$failedTests = @(`$r.Failed | ForEach-Object { [ordered]@{ name = [string]`$_.ExpandedPath; message = [string]`$_.ErrorRecord } }); `$success = `$r.Result -eq 'Passed'"
    }
    # Which files ran, with their counts: the parallel runner reports them per file, Invoke-Pester per container.
    $files = if ($isParallel) {
        "`$files = @(`$r.Files | ForEach-Object { [ordered]@{ file = [string]`$_.File; total = [int]`$_.TotalCount; passed = [int]`$_.PassedCount; failed = [int]`$_.FailedCount; skipped = [int]`$_.SkippedCount; seconds = `$(if (`$_.PSObject.Properties['Seconds']) { [double]`$_.Seconds } else { `$null }) } }); `$seconds = `$(if (`$r.PSObject.Properties['Seconds']) { [double]`$r.Seconds } else { `$null })"
    }
    else {
        "`$files = @(`$r.Containers | ForEach-Object { [ordered]@{ file = [string]`$_.Item.Name; total = [int]`$_.TotalCount; passed = [int]`$_.PassedCount; failed = [int]`$_.FailedCount; skipped = [int]`$_.SkippedCount; seconds = [Math]::Round(`$_.Duration.TotalSeconds, 2) } }); `$seconds = [Math]::Round(`$r.Duration.TotalSeconds, 2)"
    }
    $passed = if (-not $includePassed) { "`$passedTests = @()" }
    elseif ($isParallel) { "`$passedTests = @(`$r.Files | ForEach-Object { `$_.PassedTests } | Where-Object { `$_ } | ForEach-Object { [string]`$_ })" }
    else { "`$passedTests = @(`$r.Passed | ForEach-Object { [string]`$_.ExpandedPath })" }
    $script = "$run; $files; $passed; [ordered]@{ total = `$r.TotalCount; passed = `$r.PassedCount; failed = `$r.FailedCount; skipped = `$r.SkippedCount; seconds = `$seconds; success = `$success; failedTests = `$failedTests; files = `$files; passedTests = `$passedTests } | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $(& $quote $resultFile); exit ([int](-not `$success))"
    & pwsh -NoProfile -NonInteractive -Command $script *>> $logFile
    return $LASTEXITCODE
}

function Read-OctoJUnitFile {
    <#
        Reads one JUnit XML report (vitest / `ng test --reporters=junit`). Same shape as Read-OctoTrxFile. A failed test's
        Name is "<spec file> :: <test name>" - the spec file is what -rerunFailed runs again.
    #>
    param([Parameter(Mandatory = $true)] [string]$path)
    [xml]$xml = Get-Content -LiteralPath $path -Raw
    $total = 0; $passed = 0; $failed = 0; $skipped = 0; $seconds = 0.0
    $failedTests = [System.Collections.Generic.List[object]]::new()
    $passedTests = [System.Collections.Generic.List[string]]::new()
    foreach ($case in @($xml.SelectNodes('//testcase'))) {
        $total++
        $time = 0.0
        [void][double]::TryParse([string]$case.GetAttribute('time'), [Globalization.NumberStyles]::Float, [Globalization.CultureInfo]::InvariantCulture, [ref]$time)
        $seconds += $time
        $problem = $case.SelectSingleNode('failure')
        if ($null -eq $problem) { $problem = $case.SelectSingleNode('error') }
        if ($null -eq $problem) {
            if ($null -ne $case.SelectSingleNode('skipped')) { $skipped++ }
            else {
                $passed++
                $passedFile = [string]$case.GetAttribute('classname'); $passedName = [string]$case.GetAttribute('name')
                $passedTests.Add($(if ($passedFile -and $passedFile -ne $passedName) { "$passedFile :: $passedName" } else { $passedName }))
            }
            continue
        }
        $failed++
        $file = [string]$case.GetAttribute('classname')
        $testName = [string]$case.GetAttribute('name')
        $message = ([string]$problem.GetAttribute('message')).Trim()
        if ($message.Length -gt $script:MaxMessageLength) { $message = $message.Substring(0, $script:MaxMessageLength) + ' ...' }
        # The first line of the body that names a place (vitest marks it with an arrow), else the first line after the message.
        $lines = @(([string]$problem.InnerText) -split "`r?`n" | ForEach-Object { $_.Trim() } | Where-Object { $_ })
        $frame = @($lines | Where-Object { $_ -match '^(\u276f|at )\s*\S' -or $_ -match '\.(ts|js|mjs):\d+' }) | Select-Object -First 1
        $frameText = $null
        if ($frame) { $frameText = (([string]$frame) -replace '^\u276f\s*', '') }
        $failedTests.Add([pscustomobject]@{
                Name            = if ($file -and $file -ne $testName) { "$file :: $testName" } else { $testName }
                DisplayName     = $testName
                Outcome         = 'Failed'
                Message         = if ($message) { $message } else { $null }
                StackFrame      = $frameText
                DurationSeconds = $time
            })
    }
    return [pscustomobject]@{
        Path = $path; Total = $total; Passed = $passed; Failed = $failed; Skipped = $skipped
        DurationSeconds = $seconds; FailedTests = @($failedTests); PassedTests = @($passedTests); RunErrors = @()
    }
}

function Invoke-OctoFrontendTest {
    # The one place that starts a frontend test run (tests mock it): `npx ng test ...` in the app's folder, after
    # `npm ci` when it has no node_modules. All output goes to the log; returns the exit code.
    param(
        [Parameter(Mandatory = $true)] [string]$directory,
        [Parameter(Mandatory = $true)] [string[]]$arguments,
        [Parameter(Mandatory = $true)] [string]$logFile
    )
    Push-Location -LiteralPath $directory
    try {
        if (-not (Test-Path -LiteralPath (Join-Path $directory 'node_modules') -PathType Container)) {
            'Invoke-OctoTestRun: npm ci (no node_modules)' | Add-Content -LiteralPath $logFile
            & npm ci *>> $logFile
            if ($LASTEXITCODE -ne 0) { return $LASTEXITCODE }
        }
        & npx @arguments *>> $logFile
        return $LASTEXITCODE
    }
    finally { Pop-Location }
}

function Resolve-OctoTestProject {
    # -project: the csproj name, its path relative to the repository, or a unique part of the name.
    param(
        [Parameter(Mandatory = $true)] [string]$name,
        [Parameter(Mandatory = $true)] [object[]]$projects
    )
    $wanted = ($name -replace '\\', '/') -replace '\.csproj$', ''
    $exact = @($projects | Where-Object { $_.Name -ieq $wanted -or ($_.RelativePath -replace '\.csproj$', '') -ieq $wanted })
    if ($exact.Count -eq 1) { return $exact[0] }
    $partial = @($projects | Where-Object { $_.Name -like "*$wanted*" })
    if ($partial.Count -eq 1) { return $partial[0] }
    if ($partial.Count -gt 1) { throw "Test project '$name' is ambiguous. Candidates: $(($partial.Name) -join ', ')" }
    throw "Test project '$name' not found. Test projects of the repository: $(($projects.Name) -join ', ')"
}

function Get-OctoTestOutputFile {
    # Newest <AssemblyName>.dll below <project>/bin/<configuration> or, for repositories whose Directory.Build.props put
    # every project's output into one folder at the repository root (AB#9659), <repository>/bin/<configuration> (UTC), or
    # $null without a build output. Only the project's own assembly name counts, so test projects that share the
    # repository folder are never judged by each other's dll. The newest, not the oldest: folders of a target framework
    # the project no longer builds (or of the other layout) stay behind after an upgrade. Reference assemblies
    # (ref/, refint/ below bin with ProduceReferenceAssemblyInOutDir) are no output. With -framework (a target
    # framework folder such as net10.0) the output of that framework, when there is one. Returns the FileInfo.
    param(
        [Parameter(Mandatory = $true)] [string]$projectDirectory,
        [Parameter(Mandatory = $true)] [string]$assemblyName,
        [Parameter(Mandatory = $true)] [string]$configuration,
        [string]$repositoryPath = '',
        [string]$framework = ''
    )
    $bins = @(Join-Path $projectDirectory "bin/$configuration")
    if ($repositoryPath) { $bins += Join-Path $repositoryPath "bin/$configuration" }
    $bins = @($bins | Where-Object { Test-Path -LiteralPath $_ -PathType Container })
    if ($bins.Count -eq 0) { return $null }
    $files = @($bins | ForEach-Object { Get-ChildItem -LiteralPath $_ -Recurse -File -Filter "$assemblyName.dll" -ErrorAction SilentlyContinue } |
            Where-Object { $_.Directory.Name -notin @('ref', 'refint') })
    if ($framework) {
        $inFramework = @($files | Where-Object { $_.Directory.Name -ieq $framework })
        if ($inFramework.Count -gt 0) { $files = $inFramework }
    }
    return ($files | Sort-Object LastWriteTimeUtc -Descending | Select-Object -First 1)
}

function Get-OctoTestFileTime {
    # LastWriteTimeUtc of a file, or $null when it does not exist.
    param([string]$path)
    if ($path -and (Test-Path -LiteralPath $path -PathType Leaf)) { return [IO.File]::GetLastWriteTimeUtc($path) }
    return $null
}

function Get-OctoTestReferenceAssemblyTime {
    # Newest reference assembly <AssemblyName>.dll in a ref/ folder of a project (obj/<configuration>/<tfm>/ref, or
    # bin/<configuration>/<tfm>/ref with ProduceReferenceAssemblyInOutDir, also in <repository>/bin when every project
    # builds into one folder): CopyRefAssembly rewrites it only when the
    # public API changed, and only then does MSBuild recompile the projects that compile against it. Not refint/: the
    # compiler writes that one on every compile. With -framework the one of that target framework, when there is one.
    # $null without one.
    param([string]$projectDirectory, [string]$assemblyName, [string]$configuration, [string]$framework = '', [string]$repositoryPath = '')
    $folders = @((Join-Path $projectDirectory "obj/$configuration"), (Join-Path $projectDirectory "bin/$configuration"))
    if ($repositoryPath) { $folders += Join-Path $repositoryPath "bin/$configuration" }
    $folders = @($folders | Where-Object { Test-Path -LiteralPath $_ -PathType Container })
    $files = @($folders | ForEach-Object { Get-ChildItem -LiteralPath $_ -Recurse -File -Filter "$assemblyName.dll" -ErrorAction SilentlyContinue } |
            Where-Object { $_.Directory.Name -eq 'ref' })
    if ($framework) {
        $inFramework = @($files | Where-Object { $_.Directory.Parent.Name -ieq $framework })
        if ($inFramework.Count -gt 0) { $files = $inFramework }
    }
    $newest = $files | Sort-Object LastWriteTimeUtc -Descending | Select-Object -First 1
    if ($null -eq $newest) { return $null }
    return $newest.LastWriteTimeUtc
}

function Get-OctoTestBuildFiles {
    # Directory.Build.props / .targets and Directory.Packages.props between the repository root and a project folder
    # (the project folder itself is scanned with its sources). MSBuild imports them, so a change recompiles the project.
    param([string]$repositoryPath, [string]$projectDirectory)
    $root = [IO.Path]::TrimEndingDirectorySeparator([IO.Path]::GetFullPath($repositoryPath))
    $directory = [IO.Path]::GetDirectoryName([IO.Path]::TrimEndingDirectorySeparator([IO.Path]::GetFullPath($projectDirectory)))
    $files = @()
    while ($directory -and $directory.StartsWith($root, [StringComparison]::OrdinalIgnoreCase)) {
        foreach ($name in @('Directory.Build.props', 'Directory.Build.targets', 'Directory.Packages.props')) {
            $file = Join-Path $directory $name
            if (Test-Path -LiteralPath $file -PathType Leaf) { $files += $file }
        }
        if ($directory -ieq $root) { break }
        $directory = [IO.Path]::GetDirectoryName($directory)
    }
    return $files
}

function Get-OctoTestNewestSource {
    # The most recently written source file of a repository: { Time (UTC); File } or $null.
    param([Parameter(Mandatory = $true)] [string]$repositoryPath)
    $newestTime = [DateTime]::MinValue
    $newestFile = $null
    foreach ($file in @(Get-OctoTestRepoFiles -path $repositoryPath -extensions $script:TestSourceExtensions)) {
        $time = [IO.File]::GetLastWriteTimeUtc($file)
        if ($time -gt $newestTime) { $newestTime = $time; $newestFile = $file }
    }
    if ($null -eq $newestFile) { return $null }
    return [pscustomobject]@{ Time = $newestTime; File = $newestFile }
}

function Get-OctoTestBuildState {
    <#
        Is the build of a test project current, so `dotnet test --no-build` runs what the sources say? MSBuild does not
        rewrite the test assembly when a referenced project changed only inside (its reference assembly stays), so each
        source is judged against the output the build writes for it (AB#9659):
        - the test project's own sources (and the Directory.*.props/targets above it) against its own <AssemblyName>.dll
          (below <project>/bin/<configuration> or <repository>/bin/<configuration>);
        - a referenced project's sources (and the Directory.*.props/targets above it) against its own output;
        - its dll next to the test assembly must be at least as new as its own output (else a build that skipped the test
          project ran after it: "<ref> was built after <test>"), and its reference assembly (obj/<cfg>/<tfm>/ref, which
          CopyRefAssembly rewrites only on an API change) must not be newer than the test assembly (the test project must
          recompile); a multi-targeted reference is judged in the target framework of the test assembly;
        - (DebugL) the lane feed must not hold a newer build of a 999.0.0 package the project restored (entries of
          type "package" in obj/project.assets.json; a project reference of the same name does not count; an unreadable
          project.assets.json is "not current").
        Sources of projects the test project does not reference do not count. Returns { Current; Reason }.
    #>
    param(
        [Parameter(Mandatory = $true)] [object]$project,
        [Parameter(Mandatory = $true)] [string]$repositoryPath,
        [Parameter(Mandatory = $true)] [string]$configuration,
        [string]$laneFeed = ''
    )
    $ownFile = Get-OctoTestOutputFile -projectDirectory $project.Directory -assemblyName $project.AssemblyName -configuration $configuration -repositoryPath $repositoryPath
    if ($null -eq $ownFile) {
        # A build with -verifyTests compiles the solution's projects: one that is not in the solution stays unbuilt.
        $hint = ''
        try {
            $solution = Invoke-OctoModuleFunction -module 'Invoke-BuildRange' -name 'Get-OctoRepoSolution' -arguments @{ path = $repositoryPath }
            if ($solution -and $project.PSObject.Properties['RelativePath']) {
                $inSolution = @(Invoke-OctoModuleFunction -module 'Invoke-BuildRange' -name 'Get-OctoSolutionProjects' -arguments @{ solutionPath = $solution.FullName } | ForEach-Object { $_ -replace '\\', '/' })
                if ($inSolution -notcontains $project.RelativePath) { $hint = " (the project is not in $($solution.Name): a build with -verifyTests or -includeTests does not compile it)" }
            }
        }
        catch { $hint = '' }
        return [pscustomobject]@{ Current = $false; Reason = "no $configuration build output of $($project.Name)$hint" }
    }
    $ownTime = $ownFile.LastWriteTimeUtc
    $sourceChanged = {
        param($newest)
        $relative = [IO.Path]::GetRelativePath($repositoryPath, $newest.File) -replace '\\', '/'
        return [pscustomobject]@{ Current = $false; Reason = "source changed after the last build ($relative)" }
    }
    $ownSource = Get-OctoTestNewestSource -repositoryPath $project.Directory
    if ($null -ne $ownSource -and $ownSource.Time -gt $ownTime) { return (& $sourceChanged $ownSource) }
    foreach ($file in @(Get-OctoTestBuildFiles -repositoryPath $repositoryPath -projectDirectory $project.Directory)) {
        if ([IO.File]::GetLastWriteTimeUtc($file) -gt $ownTime) { return (& $sourceChanged ([pscustomobject]@{ File = $file })) }
    }
    foreach ($reference in @($project.ProjectReferences)) {
        $name = [IO.Path]::GetFileNameWithoutExtension($reference.Path)
        # Of the target framework the test assembly was built for (a multi-targeted library builds several).
        $referenceFile = Get-OctoTestOutputFile -projectDirectory $reference.Directory -assemblyName $reference.AssemblyName -configuration $configuration -repositoryPath $repositoryPath -framework $ownFile.Directory.Name
        $referenceTime = if ($referenceFile) { $referenceFile.LastWriteTimeUtc } else { $null }
        # Its sources against the build that wrote its output; never built: against the test assembly.
        $referenceSource = Get-OctoTestNewestSource -repositoryPath $reference.Directory
        $builtAt = if ($null -ne $referenceTime) { $referenceTime } else { $ownTime }
        if ($null -ne $referenceSource -and $referenceSource.Time -gt $builtAt) { return (& $sourceChanged $referenceSource) }
        # Its own Directory.Build.* / Directory.Packages.props chain (e.g. src/Directory.Build.props above src/<lib>).
        foreach ($file in @(Get-OctoTestBuildFiles -repositoryPath $repositoryPath -projectDirectory $reference.Directory)) {
            if ([IO.File]::GetLastWriteTimeUtc($file) -gt $builtAt) { return (& $sourceChanged ([pscustomobject]@{ File = $file })) }
        }
        if ($null -eq $referenceTime) { continue }
        # The copy next to the test assembly (the same file when every project builds into one folder).
        $copyTime = Get-OctoTestFileTime -path (Join-Path $ownFile.DirectoryName "$($reference.AssemblyName).dll")
        if ($null -eq $copyTime) { $copyTime = $ownTime }
        if ($referenceTime -gt $copyTime) {
            return [pscustomobject]@{ Current = $false; Reason = "$name was built after $($project.Name)" }
        }
        $referenceApi = Get-OctoTestReferenceAssemblyTime -projectDirectory $reference.Directory -assemblyName $reference.AssemblyName -configuration $configuration -framework $referenceFile.Directory.Name -repositoryPath $repositoryPath
        # Without a reference assembly every rebuild of the reference counts as a change of its API.
        if ($null -eq $referenceApi) { $referenceApi = $referenceTime }
        if ($referenceApi -gt $ownTime) {
            return [pscustomobject]@{ Current = $false; Reason = "$name was built after $($project.Name)" }
        }
    }
    if ($configuration -ieq 'DebugL' -and $laneFeed -and (Test-Path -LiteralPath $laneFeed -PathType Container)) {
        $assets = Join-Path $project.Directory 'obj/project.assets.json'
        if (Test-Path -LiteralPath $assets -PathType Leaf) {
            # Only restored packages ("type": "package"): a project reference of the same name (the repository packs
            # its own projects into the lane feed right after building them) is no package the project consumes.
            $libraries = $null
            try { $libraries = (Get-Content -LiteralPath $assets -Raw | ConvertFrom-Json -AsHashtable)['libraries'] }
            catch { return [pscustomobject]@{ Current = $false; Reason = 'obj/project.assets.json is unreadable (a restore may be writing it)' } }
            $ids = @(foreach ($key in @($(if ($libraries) { $libraries.Keys }))) {
                    if ($key -match '^(?<id>[^/]+)/999\.0\.0$' -and [string]$libraries[$key]['type'] -eq 'package') { $Matches['id'] }
                }) | Sort-Object -Unique
            foreach ($id in $ids) {
                $package = Join-Path $laneFeed "$id.999.0.0.nupkg"
                if ((Test-Path -LiteralPath $package -PathType Leaf) -and [IO.File]::GetLastWriteTimeUtc($package) -gt $ownTime) {
                    return [pscustomobject]@{ Current = $false; Reason = "the lane feed holds a newer $id.999.0.0.nupkg" }
                }
            }
        }
    }
    return [pscustomobject]@{ Current = $true; Reason = 'build output is newer than the sources, the referenced projects and the lane packages' }
}

# ---------------------------------------------------------------------------------------------------------------
# TRX
# ---------------------------------------------------------------------------------------------------------------

function Get-OctoTestFilterName {
    # The name `dotnet test --filter FullyQualifiedName=` matches: <class>.<method>, without theory arguments.
    param([string]$className, [string]$methodName, [string]$testName)
    $method = [string]$methodName
    $cut = $method.IndexOf('(')
    if ($cut -gt 0) { $method = $method.Substring(0, $cut) }
    if ($className -and $method) {
        if ($method.StartsWith("$className.", [StringComparison]::Ordinal)) { return $method }
        return "$className.$method"
    }
    $name = [string]$testName
    $cut = $name.IndexOf('(')
    if ($cut -gt 0) { $name = $name.Substring(0, $cut) }
    return $name.Trim()
}

function Read-OctoTrxFile {
    <#
        Reads one TRX file (`dotnet test --logger trx`). Returns Total / Passed / Failed / Skipped (counted from the
        results; the summary counters when the file lists none), DurationSeconds, FailedTests (every one: Name =
        <class>.<method> for filters, DisplayName, Message, StackFrame, DurationSeconds) and RunErrors (run-level
        messages, e.g. an aborted test host).
    #>
    param(
        [Parameter(Mandatory = $true)] [string]$path,
        # Names of passed tests to collect (-includePassed); 0 = none.
        [int]$maxPassed = 0
    )
    [xml]$xml = Get-Content -LiteralPath $path -Raw
    $methods = @{}
    foreach ($unitTest in @($xml.SelectNodes("//*[local-name()='TestDefinitions']/*[local-name()='UnitTest']"))) {
        $method = $unitTest.SelectSingleNode("*[local-name()='TestMethod']")
        if ($null -ne $method) { $methods[[string]$unitTest.GetAttribute('id')] = $method }
    }
    $total = 0; $passed = 0; $failed = 0; $skipped = 0
    $failedTests = [System.Collections.Generic.List[object]]::new()
    $passedTests = [System.Collections.Generic.List[string]]::new()
    $durationSum = [TimeSpan]::Zero
    foreach ($result in @($xml.SelectNodes("//*[local-name()='Results']/*[local-name()='UnitTestResult']"))) {
        $total++
        $duration = [TimeSpan]::Zero
        [void][TimeSpan]::TryParse([string]$result.GetAttribute('duration'), [Globalization.CultureInfo]::InvariantCulture, [ref]$duration)
        $durationSum += $duration
        $outcome = [string]$result.GetAttribute('outcome')
        if ($outcome -in @('Passed', 'PassedButRunAborted', 'Warning', 'Completed')) {
            $passed++
            if ($passedTests.Count -lt $maxPassed) {
                $method = $methods[[string]$result.GetAttribute('testId')]
                $passedTests.Add((Get-OctoTestFilterName -className $(if ($method) { $method.GetAttribute('className') }) -methodName $(if ($method) { $method.GetAttribute('name') }) -testName $result.GetAttribute('testName')))
            }
            continue
        }
        if ($outcome -notin @('Failed', 'Error', 'Timeout', 'Aborted')) { $skipped++; continue }
        $failed++
        $method = $methods[[string]$result.GetAttribute('testId')]
        $message = [string]$result.SelectSingleNode("*[local-name()='Output']/*[local-name()='ErrorInfo']/*[local-name()='Message']").InnerText
        $stack = [string]$result.SelectSingleNode("*[local-name()='Output']/*[local-name()='ErrorInfo']/*[local-name()='StackTrace']").InnerText
        $message = $message.Trim()
        if ($message.Length -gt $script:MaxMessageLength) { $message = $message.Substring(0, $script:MaxMessageLength) + ' ...' }
        $frame = @($stack -split "`r?`n" | ForEach-Object { $_.Trim() } | Where-Object { $_ }) | Select-Object -First 1
        $failedTests.Add([pscustomobject]@{
                Name            = Get-OctoTestFilterName -className $(if ($method) { $method.GetAttribute('className') }) -methodName $(if ($method) { $method.GetAttribute('name') }) -testName $result.GetAttribute('testName')
                DisplayName     = [string]$result.GetAttribute('testName')
                Outcome         = $outcome
                Message         = if ($message) { $message } else { $null }
                StackFrame      = if ($frame) { [string]$frame } else { $null }
                DurationSeconds = $duration.TotalSeconds
            })
    }
    $counters = $xml.SelectSingleNode("//*[local-name()='ResultSummary']/*[local-name()='Counters']")
    if ($total -eq 0 -and $null -ne $counters) {
        $total = [int]$counters.GetAttribute('total')
        $passed = [int]$counters.GetAttribute('passed')
        $failed = [int]$counters.GetAttribute('failed') + [int]$counters.GetAttribute('error') + [int]$counters.GetAttribute('timeout') + [int]$counters.GetAttribute('aborted')
        $skipped = [Math]::Max(0, $total - $passed - $failed)
    }
    $seconds = $durationSum.TotalSeconds
    $times = $xml.SelectSingleNode("//*[local-name()='Times']")
    if ($null -ne $times) {
        $start = [DateTimeOffset]::MinValue; $finish = [DateTimeOffset]::MinValue
        if ([DateTimeOffset]::TryParse([string]$times.GetAttribute('start'), [ref]$start) -and [DateTimeOffset]::TryParse([string]$times.GetAttribute('finish'), [ref]$finish) -and $finish -ge $start) {
            $seconds = ($finish - $start).TotalSeconds
        }
    }
    $runErrors = @($xml.SelectNodes("//*[local-name()='ResultSummary']/*[local-name()='RunInfos']/*[local-name()='RunInfo'][@outcome='Error' or @outcome='Failed']/*[local-name()='Text']") |
        ForEach-Object { ([string]$_.InnerText).Trim() } |
        # xunit repeats every failed test as a run-level "[xUnit.net 00:00:01.14]  <test> [FAIL]" line: not a run error.
        # Microsoft.Testing.Platform repeats its exit code there: no news either.
        Where-Object { $_ -and $_ -notmatch '^\[xUnit\.net [\d:.]+\]\s+.*\[FAIL\]$' -and $_ -notmatch '^Exit code indicates failure' } |
        ForEach-Object { if ($_.Length -gt $script:MaxMessageLength) { $_.Substring(0, $script:MaxMessageLength) + ' ...' } else { $_ } })
    return [pscustomobject]@{
        Path = $path; Total = $total; Passed = $passed; Failed = $failed; Skipped = $skipped
        DurationSeconds = $seconds; FailedTests = @($failedTests); PassedTests = @($passedTests); RunErrors = $runErrors
    }
}

# ---------------------------------------------------------------------------------------------------------------
# Filters
# ---------------------------------------------------------------------------------------------------------------

function ConvertTo-OctoTestFilterValue {
    # Escapes the characters that are operators in a `dotnet test --filter` expression.
    param([Parameter(Mandatory = $true)] [string]$value)
    return [regex]::Replace($value, '[\\()&|=!~]', { param($m) '\' + $m.Value })
}

function Get-OctoTestFilterChunks {
    <#
        Filters that run exactly the given tests: FullyQualifiedName=<a>|FullyQualifiedName=<b>|..., split into
        several filters so that none is longer than -maxLength (a command line has a length limit), each combined
        with the caller's own -filter as (<filter>)&(<names>). A single name longer than the limit gets its own
        filter. Returns one string per `dotnet test` call.
    #>
    param(
        [string[]]$names = @(),
        [string]$filter = '',
        [int]$maxLength = 6000
    )
    $clauses = @($names | Where-Object { $_ } | Sort-Object -Unique | ForEach-Object { "FullyQualifiedName=$(ConvertTo-OctoTestFilterValue -value $_)" })
    $wrap = {
        param([string[]]$group)
        $joined = $group -join '|'
        if ([string]::IsNullOrWhiteSpace($filter)) { return $joined }
        return "($filter)&($joined)"
    }
    $overhead = if ([string]::IsNullOrWhiteSpace($filter)) { 0 } else { $filter.Length + 5 }
    $chunks = [System.Collections.Generic.List[string]]::new()
    $group = [System.Collections.Generic.List[string]]::new()
    $length = $overhead
    foreach ($clause in $clauses) {
        $added = $clause.Length + $(if ($group.Count -gt 0) { 1 } else { 0 })
        if ($group.Count -gt 0 -and ($length + $added) -gt $maxLength) {
            $chunks.Add((& $wrap $group.ToArray()))
            $group.Clear()
            $length = $overhead
            $added = $clause.Length
        }
        $group.Add($clause)
        $length += $added
    }
    if ($group.Count -gt 0) { $chunks.Add((& $wrap $group.ToArray())) }
    return @($chunks)
}

function Get-OctoTestFilterCalls {
    <#
        The `dotnet test` calls of one test project: per call the filter arguments and how they read.
        Returns { Calls = @({ Display; Arguments }); Mismatch } - Mismatch is set (and Calls empty) when -filter is
        written in a form the project's runner does not take.

        -filter is passed through in the project's own filter language:
          VSTest (and MSTest/NUnit on Microsoft.Testing.Platform): an expression, --filter FullyQualifiedName~Name
          TUnit:   a tree-node filter,  --treenode-filter /*/*/ClassName/*      (starts with "/")
          xunit.v3 on Microsoft.Testing.Platform: a query filter, --filter-query /*/*/ClassName/*   (starts with "/")
        -failedNames (-rerunFailed, <namespace>.<class>.<method>) become calls that run exactly those tests:
          VSTest:   FullyQualifiedName=..|.. clauses, combined with -filter, split at -maxLength
          TUnit:    one tree-node filter per class, /*/<namespace>/<class>/(<method>|<method>)
          xunit.v3: --filter-method <name> per test, split at -maxLength
        For the two Microsoft.Testing.Platform forms -filter is not combined with the rerun (no AND there).
        -excludeCategories (AB#9829) leaves out the tests with one of these Category traits, only in a run without
        -filter and -failedNames (a filter or a rerun runs what it names):
          VSTest:   --filter Category!=<a>&Category!=<b>
          xunit.v3: --filter-not-trait Category=<a> per category
          TUnit:    not left out (ExcludeNote says so)
        The result then also carries Excluded (the categories left out, empty when none) and ExcludeNote.
    #>
    param(
        [Parameter(Mandatory = $true)] $project,
        [string]$filter = '',
        [string[]]$failedNames = $null,
        [int]$maxLength = 6000,
        [string[]]$excludeCategories = @()
    )
    $runner = if ($project.PSObject.Properties['Runner']) { [string]$project.Runner } else { 'vstest' }
    $framework = if ($project.PSObject.Properties['Framework']) { [string]$project.Framework } else { 'other' }
    $kind = if ($runner -ne 'mtp') { 'expression' } elseif ($framework -eq 'tunit') { 'treenode' } elseif ($framework -eq 'xunit3') { 'query' } else { 'expression' }
    $call = { param([string]$display, [string[]]$arguments) [pscustomobject]@{ Display = $display; Arguments = @($arguments) } }
    $isTree = $filter.TrimStart().StartsWith('/')
    $mismatch = $null
    if ($filter) {
        if ($kind -eq 'expression' -and $isTree) { $mismatch = "the filter '$filter' is a tree filter; $($project.Name) takes a filter expression such as FullyQualifiedName~ClassName" }
        elseif ($kind -eq 'treenode' -and -not $isTree) { $mismatch = "the filter '$filter' is a filter expression; $($project.Name) (TUnit on Microsoft.Testing.Platform) takes a tree-node filter such as /*/*/ClassName/* or /*/*/*/MethodName" }
        elseif ($kind -eq 'query' -and -not $isTree) { $mismatch = "the filter '$filter' is a filter expression; $($project.Name) (xunit.v3 on Microsoft.Testing.Platform) takes a query filter such as /*/*/ClassName/* or /*/*/*/MethodName" }
    }

    if ($null -eq $failedNames) {
        if ($mismatch) { return [pscustomobject]@{ Calls = @(); Mismatch = $mismatch } }
        $categories = @($excludeCategories | Where-Object { -not [string]::IsNullOrWhiteSpace($_) } | ForEach-Object { $_.Trim() } | Select-Object -Unique)
        if (-not $filter -and $categories.Count -gt 0 -and $kind -eq 'expression') {
            $text = ($categories | ForEach-Object { "Category!=$(ConvertTo-OctoTestFilterValue -value $_)" }) -join '&'
            return [pscustomobject]@{ Calls = @((& $call $text @('--filter', $text))); Mismatch = $null; Excluded = $categories; ExcludeNote = $null }
        }
        if (-not $filter -and $categories.Count -gt 0 -and $kind -eq 'query') {
            $arguments = @(foreach ($category in $categories) { '--filter-not-trait'; "Category=$category" })
            return [pscustomobject]@{ Calls = @((& $call ($arguments -join ' ') $arguments)); Mismatch = $null; Excluded = $categories; ExcludeNote = $null }
        }
        if (-not $filter) {
            $note = if ($categories.Count -gt 0) { "TUnit: the categories $($categories -join ', ') are not left out, every test runs" }
            return [pscustomobject]@{ Calls = @((& $call '' @())); Mismatch = $null; Excluded = @(); ExcludeNote = $note }
        }
        $option = switch ($kind) { 'treenode' { '--treenode-filter' } 'query' { '--filter-query' } default { '--filter' } }
        return [pscustomobject]@{ Calls = @((& $call $filter @($option, $filter))); Mismatch = $null }
    }

    $names = @($failedNames | Where-Object { $_ } | Sort-Object -Unique)
    $calls = [System.Collections.Generic.List[object]]::new()
    if ($kind -eq 'expression') {
        # The rerun is combined with -filter here: a filter this runner cannot take matches nothing, also in a rerun.
        if ($mismatch) { return [pscustomobject]@{ Calls = @(); Mismatch = $mismatch } }
        foreach ($chunk in @(Get-OctoTestFilterChunks -names $names -filter $filter -maxLength $maxLength)) { $calls.Add((& $call $chunk @('--filter', $chunk))) }
    }
    elseif ($kind -eq 'treenode') {
        # <namespace>.<class>.<method>: one filter per class, its methods as alternatives.
        $classes = [ordered]@{}
        foreach ($name in $names) {
            $cut = $name.LastIndexOf('.')
            $class = if ($cut -gt 0) { $name.Substring(0, $cut) } else { '' }
            $method = if ($cut -gt 0) { $name.Substring($cut + 1) } else { $name }
            if (-not $classes.Contains($class)) { $classes[$class] = [System.Collections.Generic.List[string]]::new() }
            $classes[$class].Add($method)
        }
        foreach ($class in $classes.Keys) {
            $cut = $class.LastIndexOf('.')
            $namespace = if ($cut -gt 0) { $class.Substring(0, $cut) } else { '*' }
            $className = if ($cut -gt 0) { $class.Substring($cut + 1) } elseif ($class) { $class } else { '*' }
            $prefix = "/*/$namespace/$className/"
            $group = [System.Collections.Generic.List[string]]::new()
            $length = $prefix.Length + 2
            foreach ($method in $classes[$class]) {
                if ($group.Count -gt 0 -and ($length + $method.Length + 1) -gt $maxLength) {
                    $text = "$prefix($($group -join '|'))"; $calls.Add((& $call $text @('--treenode-filter', $text)))
                    $group.Clear(); $length = $prefix.Length + 2
                }
                $group.Add($method); $length += $method.Length + 1
            }
            if ($group.Count -gt 0) { $text = "$prefix($($group -join '|'))"; $calls.Add((& $call $text @('--treenode-filter', $text))) }
        }
    }
    else {
        $group = [System.Collections.Generic.List[string]]::new()
        $length = 0
        $flush = {
            $arguments = @(foreach ($name in $group) { '--filter-method'; $name })
            $calls.Add((& $call (($group | ForEach-Object { "--filter-method $_" }) -join ' ') $arguments))
        }
        foreach ($name in $names) {
            $added = $name.Length + 17
            if ($group.Count -gt 0 -and ($length + $added) -gt $maxLength) { & $flush; $group.Clear(); $length = 0 }
            $group.Add($name); $length += $added
        }
        if ($group.Count -gt 0) { & $flush }
    }
    return [pscustomobject]@{ Calls = @($calls); Mismatch = $null }
}

# ---------------------------------------------------------------------------------------------------------------
# Running
# ---------------------------------------------------------------------------------------------------------------

function Invoke-OctoDotnetTest {
    # The one place that starts `dotnet test` (tests mock it). All output goes to the log; returns the exit code.
    # -workingDirectory: the repository - `dotnet test` reads global.json (the test runner) from the current folder up.
    param(
        [Parameter(Mandatory = $true)] [string[]]$arguments,
        [Parameter(Mandatory = $true)] [string]$logFile,
        [string]$workingDirectory = ''
    )
    if ($workingDirectory) { Push-Location -LiteralPath $workingDirectory }
    try {
        & dotnet @arguments *>> $logFile
        return $LASTEXITCODE
    }
    finally { if ($workingDirectory) { Pop-Location } }
}

function Invoke-OctoWslDotnetTest {
    # The one place that starts `dotnet test` in WSL (tests mock it). All output goes to the log; returns the exit code.
    # -workingDirectory and the paths in -arguments are paths of the distro.
    param(
        [Parameter(Mandatory = $true)] [string]$distro,
        [Parameter(Mandatory = $true)] [string[]]$arguments,
        [Parameter(Mandatory = $true)] [string]$logFile,
        [Parameter(Mandatory = $true)] [string]$workingDirectory,
        [System.Collections.IDictionary]$environment = @{}
    )
    $wslArguments = Get-OctoWslDotnetArguments -distro $distro -workingDirectory $workingDirectory -arguments $arguments -environment $environment
    return (Invoke-OctoWslExe -arguments $wslArguments -logFile $logFile).ExitCode
}

function Get-OctoWslRunEnvironment {
    <#
        The environment of `dotnet test` in WSL: none of the Windows session's variables (RestoreSources and the lane's
        cache are Windows paths; the lane's Octo.User.props in WSL names the feed), only the container limits of the run,
        the WSL package cache of the lane and the quiet dotnet switches. OctoRefreshRemoteCatalogs=false: the CK
        compiles in WSL read the remote catalog caches the snapshot copied from Windows (as a Windows run of the build
        cmdlets does, OctoCkCatalogRefresh.psm1) instead of refreshing them over the network.
    #>
    param([Parameter(Mandatory = $true)] [string]$workPath, [System.Collections.IDictionary]$runEnvironment = @{})
    $root = $workPath.Substring(0, $workPath.LastIndexOf('/'))
    $environment = [ordered]@{ DOTNET_CLI_TELEMETRY_OPTOUT = '1'; DOTNET_NOLOGO = '1'; MSBUILDDISABLENODEREUSE = '1'; NUGET_PACKAGES = "$root/.nuget-packages/"; OctoRefreshRemoteCatalogs = 'false' }
    foreach ($name in @($runEnvironment.Keys | Where-Object { $_ -like 'OCTO_TEST_CONTAINER_*' })) { $environment[$name] = [string]$runEnvironment[$name] }
    return $environment
}

function Get-OctoTestLogErrors {
    # Up to 10 distinct error lines of a dotnet log (the tail when it has none), feed credentials masked.
    param([string]$logFile)
    if (-not $logFile -or -not (Test-Path -LiteralPath $logFile -PathType Leaf)) { return @() }
    $lines = @(Get-Content -LiteralPath $logFile -ErrorAction SilentlyContinue)
    # "  Passed <name>" lines of the console logger are never errors, also when a test name holds such a word.
    $errors = @($lines | Where-Object { $_ -match '(\berror\b|\bFAILED\b|aborted|Unhandled exception)' -and $_ -notmatch '^\s*Passed\s' } | ForEach-Object { $_.Trim() } | Select-Object -Unique -First $script:MaxErrorLines)
    if ($errors.Count -eq 0) { $errors = @($lines | Where-Object { $_.Trim() } | Select-Object -Last 5 | ForEach-Object { $_.Trim() }) }
    return @($errors | ForEach-Object {
            $line = Hide-OctoUrlCredentials $_
            if ($line.Length -gt 500) { $line.Substring(0, 500) + ' ...' } else { $line }
        })
}

function Get-OctoTestResultsRoot {
    param([Parameter(Mandatory = $true)] [string]$lanePath, [Parameter(Mandatory = $true)] [string]$repo)
    return Join-Path $lanePath "logFiles/test-results/$repo"
}

function Read-OctoTestLastResult {
    # last-result.json of a test project, or $null.
    param([Parameter(Mandatory = $true)] [string]$projectResultsPath)
    $file = Join-Path $projectResultsPath 'last-result.json'
    if (-not (Test-Path -LiteralPath $file -PathType Leaf)) { return $null }
    try { return Get-Content -LiteralPath $file -Raw | ConvertFrom-Json -AsHashtable -ErrorAction Stop }
    catch { Write-Warning "Cannot read $file - treated as no previous result: $($_.Exception.Message)"; return $null }
}

function Remove-OctoTestOldRuns {
    # Keeps the newest run folders of a test project.
    param([Parameter(Mandatory = $true)] [string]$projectResultsPath, [int]$keep = $script:KeptTestRuns)
    $runs = @(Get-ChildItem -LiteralPath $projectResultsPath -Directory -ErrorAction SilentlyContinue | Sort-Object Name -Descending)
    foreach ($run in @($runs | Select-Object -Skip $keep)) {
        Remove-Item -LiteralPath $run.FullName -Recurse -Force -ErrorAction SilentlyContinue
    }
}

function Get-OctoTestInPlaceProperties {
    <#
        The global MSBuild properties of an in-place worktree of a feature environment, the same ones
        Invoke-BuildEnvironment passes: RestoreSources (Get-OctoInPlaceRestoreSources, credentials split off),
        RestorePackagesPath and OctoLocalCatalogRootPath of the environment. Returns { Properties; Sources;
        Credentials } - the caller writes the credentials into an owner-only RestoreConfigFile.
    #>
    param(
        [Parameter(Mandatory = $true)] [string]$repositoryPath,
        [Parameter(Mandatory = $true)] [string]$environmentPath,
        [Parameter(Mandatory = $true)] [string]$basePath
    )
    $sources = Invoke-OctoModuleFunction -module 'OctoEnvironment' -name 'Get-OctoInPlaceRestoreSources' -arguments @{
        repositoryPath  = $repositoryPath
        environmentFeed = (Join-Path $environmentPath 'nuget')
        userPropsPaths  = @((Join-Path $basePath 'Octo.User.props'), (Join-Path $environmentPath 'Octo.User.props'))
    }
    $split = Invoke-OctoModuleFunction -module 'OctoEnvironment' -name 'Split-OctoSourceCredentials' -arguments @{ restoreSources = $sources }
    return [pscustomobject]@{
        Properties  = @{
            RestoreSources           = ($split.Sources -join ';')
            RestorePackagesPath      = (Join-Path $environmentPath '.nuget-packages')
            OctoLocalCatalogRootPath = (Join-Path $environmentPath '.octo/local-catalog')
        }
        Sources     = @($split.Sources)
        Credentials = $split.Credentials
    }
}

function Resolve-OctoTestTarget {
    <#
        Where the tests run: the lane folder (results, feed, isolation), the repository folder and, for a feature
        environment, whether the repository is an in-place worktree. Throws with a message for the caller.
    #>
    param([string]$env = '', [string]$branch = '', [Parameter(Mandatory = $true)] [string]$repo)
    if ($env -and $branch) { throw 'Pass either -env or -branch, not both.' }
    if (-not $env -and -not $branch) { throw 'Pass -env <environment> or -branch <lane> (e.g. -branch branches/main).' }

    if ($env) {
        $manifest = Invoke-OctoModuleFunction -module 'OctoEnvironment' -name 'Read-OctoEnvironmentManifest' -arguments @{ env = $env }
        if ($null -eq $manifest) { throw "Environment $env does not exist." }
        $environmentPath = Invoke-OctoModuleFunction -module 'OctoEnvironment' -name 'Get-OctoEnvironmentPath' -arguments @{ env = $env }
        $basePath = Invoke-OctoModuleFunction -module 'OctoEnvironment' -name 'Get-OctoEnvironmentBasePath' -arguments @{ base = ([string]$manifest['base']) }
        $order = @($manifest['repos'] | Where-Object { $null -ne $_ } | ForEach-Object { [pscustomobject]@{ Name = [string]$_['name']; Path = [string]$_['path']; Entry = $_ } })
        if ($order.Count -eq 0) { throw "Environment $env holds no repository - add one with Add-OctoEnvironmentRepo -env $env -repo <name>." }
        $broken = @($order | Where-Object { [string]::IsNullOrWhiteSpace($_.Name) -or [string]::IsNullOrWhiteSpace($_.Path) })
        if ($broken.Count -gt 0) { throw "The manifest of environment $env lists a repository without name or path ($environmentPath/.octo/environment.json)." }
        try { $selected = Invoke-OctoModuleFunction -module 'Invoke-BuildRange' -name 'Resolve-OctoBuildRangeRepo' -arguments @{ name = $repo; order = $order } }
        catch { throw "$($_.Exception.Message -replace 'the build order', "environment $env") Tests of a repository outside the environment run in its base lane (-branch $($manifest['base']))." }
        $inPlace = [bool](Invoke-OctoModuleFunction -module 'OctoEnvironment' -name 'Test-OctoEnvironmentRepoInPlace' -arguments @{ repo = $selected.Entry; environmentPath = $environmentPath })
        return [pscustomobject]@{ Environment = $env; LanePath = $environmentPath; BasePath = $basePath; Repo = $selected.Name; RepoPath = $selected.Path; InPlace = $inPlace }
    }

    $root = Get-Variable -Name rootPath -Scope Global -ValueOnly -ErrorAction SilentlyContinue
    if ([string]::IsNullOrWhiteSpace([string]$root)) { throw "`$rootPath is not set - load modules/profile.ps1 first." }
    $resolved = Resolve-OctoBranchRootPath -branch $branch -root ([string]$root)
    $lanePath = [IO.Path]::TrimEndingDirectorySeparator([IO.Path]::GetFullPath($resolved.BranchRootPath))
    if (-not (Test-Path -LiteralPath $lanePath -PathType Container)) { throw "Checkout $lanePath does not exist." }
    $order = @(Get-OctoBuildOrder -branchRootPath $lanePath -excludeFrontend $false -excludeAdditional $false | Where-Object { $null -ne $_ })
    # Only folders named octo-* / mm-* are repositories of a lane (Get-OctoBuildOrder); say so instead of failing on
    # an empty list or a name that cannot match.
    $outside = ''
    if (Test-Path -LiteralPath (Join-Path $lanePath $repo) -PathType Container) {
        # A consumer app (energy-community, voest-app): not part of a lane's build order, but its tests run here.
        if (Test-Path -LiteralPath (Join-Path (Join-Path $lanePath $repo) '.git')) {
            return [pscustomobject]@{ Environment = $null; LanePath = $lanePath; BasePath = $null; Repo = $repo; RepoPath = (Join-Path $lanePath $repo); InPlace = $false }
        }
        $outside = " The folder $(Join-Path $lanePath $repo) exists, but only folders named octo-* or mm-* (or a git repository named exactly) are repositories of a lane."
    }
    if ($order.Count -eq 0) {
        throw "Lane $lanePath holds no repository (no folder named octo-* or mm-*) - '$repo' cannot be resolved.$outside Pass the lane that holds the repositories with -branch (e.g. branches/main), or -env <environment>."
    }
    try { $selected = Invoke-OctoModuleFunction -module 'Invoke-BuildRange' -name 'Resolve-OctoBuildRangeRepo' -arguments @{ name = $repo; order = $order } }
    catch { throw "$($_.Exception.Message -replace 'the build order', "the build order of $lanePath")$outside" }
    return [pscustomobject]@{ Environment = $null; LanePath = $lanePath; BasePath = $null; Repo = $selected.Name; RepoPath = $selected.Path; InPlace = $false }
}

function Write-OctoTestRunSummary {
    # Human output: the failed tests first, then one line per test project.
    param([Parameter(Mandatory = $true)] [System.Collections.IDictionary]$data)
    $failedProjects = @($data.projects | Where-Object { @($_.failedTests).Count -gt 0 -or $_.state -in @('error', 'noTests') })
    if ($failedProjects.Count -gt 0) {
        Write-Host ''
        Write-Host 'Failed tests:' -ForegroundColor Red
        foreach ($project in $failedProjects) {
            Write-Host "  $($project.project)" -ForegroundColor Red
            foreach ($test in @($project.failedTests)) {
                Write-Host "    x $($test.name)" -ForegroundColor Red
                if ($test.displayName -and $test.displayName -ne $test.name) { Write-Host "        $($test.displayName)" -ForegroundColor DarkGray }
                if ($test.message) { Write-Host "        $(($test.message -split "`r?`n")[0])" }
                if ($test.stackFrame) { Write-Host "        $($test.stackFrame)" -ForegroundColor DarkGray }
            }
            if ($project.truncated) { Write-Host "    ... $($project.failed - @($project.failedTests).Count) more failed test(s), see $(@($project.trx) -join ', ')" -ForegroundColor Red }
            foreach ($line in @($project.errors)) { Write-Host "    $line" -ForegroundColor Red }
        }
    }
    Write-Host ''
    Write-Host "Summary (Invoke-OctoTestRun, $($data.repo), $($data.configuration)):"
    Write-Host '---------------------------------'
    foreach ($project in @($data.projects)) {
        $color = switch ($project.state) { 'passed' { 'Green' } 'failed' { 'Red' } 'error' { 'Red' } 'noTests' { 'Red' } default { 'DarkGray' } }
        $line = '{0,-55} {1,-8} total {2,5}  passed {3,5}  failed {4,4}  skipped {5,4}  {6,8}' -f $project.project, $project.state, $project.total, $project.passed, $project.failed, $project.skipped, (Format-OctoTestDuration -seconds $project.durationSeconds)
        Write-Host $line -ForegroundColor $color
        if ($project.note) { Write-Host "    $($project.note)" -ForegroundColor DarkGray }
        if ($project.state -in @('failed', 'error', 'noTests')) {
            foreach ($file in @($project.trx)) { Write-Host "    trx: $file" -ForegroundColor DarkGray }
            if ($project.logFile) { Write-Host "    log: $($project.logFile)" -ForegroundColor DarkGray }
        }
    }
    Write-Host '---------------------------------'
    Write-Host ("Total: {0} test(s), {1} passed, {2} failed, {3} skipped in {4}" -f $data.totals.total, $data.totals.passed, $data.totals.failed, $data.totals.skipped, (Format-OctoTestDuration -seconds $data.elapsedSeconds))
    if ($data.totals.failed -gt 0) { Write-Host 'Run only the failed tests again: add -rerunFailed to the same call.' -ForegroundColor Yellow }
}

function Format-OctoTestDuration {
    param([double]$seconds)
    if ($seconds -ge 60) { return '{0:N0}m {1:N0}s' -f [Math]::Floor($seconds / 60), ($seconds % 60) }
    return '{0:N1}s' -f $seconds
}

<#
.SYNOPSIS
    Runs the tests of one repository of a lane or feature environment and returns a readable result.

.DESCRIPTION
    Runs `dotnet test` for the test projects of -repo (all of them, or the ones named with -project), optionally with
    a `dotnet test --filter` expression, and reports per test project the totals, the duration and the failed tests
    by full name with the first error message and stack frame.

    Pester (AB#9808): a repository with tests/*.Tests.ps1 has one more test project, 'Pester'. It runs those files in a
    pwsh of its own (tests/Invoke-ParallelPester.ps1 when the repository has it, else Invoke-Pester), needs Pester 5
    (without it the project fails, naming the install command) and builds nothing. It runs whole files, so its -filter
    is a file selection (see -filter); a filter that names no file (or is a runner expression) leaves it out (noMatch,
    the note names the known files), and -rerunFailed skips it. Its log is pester-test.log.

    No full rebuild: with -build Auto (default) a project whose build is current runs with --no-build; otherwise
    `dotnet test` builds it first (incremental) and the result says why ("source changed after the last build
    (src/X/Y.cs)", "the lane feed holds a newer <package>", "no DebugL build output"). -build Always never passes
    --no-build, -build Never always does.

    Isolation is the lane's, as in Invoke-BuildRange / Invoke-BuildEnvironment: an isolated lane (every feature
    environment) runs with NUGET_PACKAGES=<lane>/.nuget-packages, MSBUILDDISABLENODEREUSE=1 and, in DebugL for a
    repository without its own <RestoreSources>, RestoreSources=<lane>/nuget;nuget.org. An in-place worktree of an
    environment gets the environment's RestoreSources, RestorePackagesPath and OctoLocalCatalogRootPath as global
    properties, credentials in an owner-only RestoreConfigFile that is deleted afterwards. These variables are for
    dotnet only: the Pester project starts with the session's own values. The process environment is restored after
    the run.

    Docker-heavy projects (a Testcontainers package reference in the project or a project it references; -dockerLock
    Always / Never overrides the detection) run one at a time on this machine: the run takes the machine-wide test
    lock before the first of them and releases it after the last one. Projects that need no Docker run first,
    without the lock. When another run holds the lock, this one queues: waiting runs take the lock in request order
    and the run waits as long as the queue moves. It fails with failedStep "lock" and the holder (see
    Get-OctoTestLock) only when the holder is overdue (held longer than its max hold time, -lockMaxHoldSeconds) or an
    explicit -lockTimeoutSeconds passes; a lock whose owner process is gone is replaced. Under octo-devstack the lock
    file and the ticket also name the job, its owner and session (OCTO_DEVSTACK_JOB, OCTO_DEVSTACK_OWNER,
    OCTO_DEVSTACK_SESSION), so an overdue holder can be ended by its owner (owner.endCommand of Get-OctoTestLock).

    Results: <lane>/logFiles/test-results/<repo>/<project>/<run>/ holds the TRX file(s) and dotnet-test.log (the
    newest 10 runs are kept); last-result.json next to the run folders holds the last result of the project with
    every failed test name. -rerunFailed reads it and runs only those tests (FullyQualifiedName filters, split into
    several `dotnet test` calls when the filter would get too long); the result of that run then replaces it, so
    repeated -rerunFailed calls narrow down to what still fails.

    All test projects are run, also after one failed. $LASTEXITCODE is 0 when every executed test passed, else 1.
    A run with -filter or -rerunFailed in which no test ran at all fails (the filter matches nothing). Without a
    filter, a project that runs no test fails the run (state noTests): it is never reported green.

    Slow tests (AB#9829): a run without -filter and -rerunFailed leaves out the tests whose Category trait is one of
    -slowCategories (default Performance, Stress and LoadSensitive - the wall-clock budget and memory-pressure tests CI
    leaves out as well and runs in its own performance pipeline, and the tests whose result depends on the load of the
    machine, which the repositories' local full suite leaves out with --filter "Category!=LoadSensitive", AB#10482).
    VSTest projects get that filter, xunit.v3 on Microsoft.Testing.Platform --filter-not-trait Category=<name>;
    TUnit, frontend and Pester projects run unchanged (a TUnit project notes it). -includeSlow runs them too; a
    -filter or -rerunFailed runs exactly what it names, without this exclusion. The result lists the categories
    left out (excludedCategories); a project that then runs no test stays noTests (a failure, as a broken discovery
    looks the same) and its note names the categories left out.

    Projects on Microsoft.Testing.Platform (the repository's global.json selects that runner: TUnit, xunit.v3) are
    run with `dotnet test --project <csproj> ... -- --report-trx`, VSTest projects with `dotnet test <csproj>
    --logger trx`; the result names the runner of each project.

    A repository without any test project (no csproj with <IsTestProject>true</IsTestProject> or a
    Microsoft.NET.Test.Sdk, TUnit, MSTest or xunit.v3 reference, no Angular workspace with a test, lint or i18n:check
    script, no tests/*.Tests.ps1) and without other tests (Get-OctoOtherTestMarkers: .octo-test-providers.json, Python
    tests, *.test.*/*.spec.* files, Go tests, Pester files elsewhere) is no error in a run without -project, -filter and -rerunFailed: the run succeeds with noTestProject = $true,
    totals of 0, no projects and `searched` naming what was looked for and where. It tests nothing; octo-devstack
    reports it as "no test project - build only, nothing tested". With -project, -filter or -rerunFailed a repository
    without test projects stays a preflight error (a selection that matches nothing is a mistake).

.PARAMETER env
    Feature environment (wt-<env>). Either -env or -branch.

.PARAMETER branch
    Lane checkout, resolved like Invoke-BuildRange -branch (e.g. branches/main).

.PARAMETER repo
    Repository: the folder name, the name without "octo-", or a unique part of it.

.PARAMETER project
    Test project(s): csproj name, path relative to the repository, or a unique part of the name. Default: all.

.PARAMETER filter
    A filter in the language of the project's runner: for VSTest projects a `dotnet test --filter` expression, e.g.
    'FullyQualifiedName~RtEntityTests' or 'Category!=Slow'; for TUnit a tree-node filter and for xunit.v3 on
    Microsoft.Testing.Platform a query filter, both of the form '/<assembly>/<namespace>/<class>/<method>' with '*'
    as wildcard, e.g. '/*/*/RtEntityTests/*'. A project whose runner cannot take the given form is not started
    (state noMatch). Projects in which the filter matches no test are noMatch too; the run fails only when no test
    ran in any project.
    For the Pester project the filter is a file selection: one or more test files, ',' or ';' between them, each a
    file name with or without '.Tests.ps1' or a path ending in one, '*' and '?' as wildcards - e.g.
    -project Pester -filter 'StartOctoJobHost' or 'tests/OctoTests.Tests.ps1, Build*'. Only those files run; the
    project's filters and note name them. A term that matches no file, or a runner expression, makes the project
    noMatch with a note naming the known files. Pass -project Pester with it: the .NET projects of the repository
    would otherwise get the same text as their filter.

.PARAMETER includePassed
    Also list the names of the passed tests per project (passedTests), at most -maxPassed (default 200).

.PARAMETER rerunFailed
    Run only the tests that failed in the last result of each selected project. Projects without failed tests in
    their last result are skipped.

.PARAMETER includeSlow
    Also run the tests of -slowCategories, which a run without -filter and -rerunFailed leaves out by default.

.PARAMETER slowCategories
    The Category trait values a plain run leaves out (default Performance, Stress, LoadSensitive). @() leaves out nothing.

.PARAMETER build
    Auto (default): --no-build when the build is current. Always: build. Never: --no-build. It governs the build of the
    Windows work tree only: a project that runs in WSL (-wslDistro) is always built there, from its own snapshot of HEAD,
    which never touches the Windows outputs (the daemon starts a run next to a lane build with -build Never).

.PARAMETER dockerLock
    Auto (default): lock for projects with a Testcontainers reference. Always: for every project. Never: no lock.

.PARAMETER dockerCheck
    Refuse (default): do not start the Docker-heavy projects when the Docker engine has less free memory than
    -minDockerFreeMemoryGiB (failedStep "docker"). Warn: start them anyway. Off: do not ask docker. The test
    containers share the engine (on Docker Desktop one VM) with the kind cluster of the local stack.

.PARAMETER minDockerFreeMemoryGiB
    Free memory of the Docker engine the Docker-heavy projects need: its total memory minus what the running
    containers use (default 3).

.PARAMETER dockerCpus
    CPU limit for every container Testcontainers starts during the run (default 4, 0 = none), set with
    `docker update` about a second after the container started. Safe after the start: a CPU limit only slows a
    container down.

.PARAMETER dockerMemory
    Opt-in memory limit for those containers (default '' = none; 0 = none). Not safe for every image: it is set with
    `docker update` after the container started, when a process has already sized itself to the whole Docker VM -
    mongod sizes its WiredTiger cache that way and is OOM-killed (exit 137) under the limit, the tests then hang in
    database timeouts. Use it only for containers whose memory use is bounded at creation (for MongoDB a
    `--wiredTigerCacheSizeGB` the fixture sets); the run warns when it is set and passes the value to the test
    process as OCTO_TEST_CONTAINER_MEMORY_BYTES, so a fixture can set the limit at creation instead.

.PARAMETER lockTimeoutSeconds
    How long to wait for the machine-wide test lock. -1 (default) = as long as the queue moves: until the run's turn
    comes, or the holder is overdue. 0 = fail at once when it is taken or other runs wait. Above 0 = at most that long.

.PARAMETER lockMaxHoldSeconds
    The max hold time this run records when it holds the lock (0 = Get-OctoTestLockMaxHoldSeconds: the
    OCTO_TEST_LOCK_MAX_HOLD_SECONDS environment variable, else 10800 = 3 h). A holder past its max hold time is overdue:
    flagged, never ended by another run.

.PARAMETER maxFailures
    Failed tests listed per project (default 50); `truncated` tells when there are more. last-result.json and the
    TRX always hold all of them.

.PARAMETER EventsFile
    Append progress events (one JSON object per line, Write-OctoBuildEvent, command "Invoke-OctoTestRun"):
    plan, lockWait, lockAcquired, testProjectStart, testProjectDone, lockReleased, done. Nothing under -WhatIf.

.PARAMETER WhatIf
    Print the plan (projects, Docker marker, build or --no-build and why, the dotnet calls) and run nothing.

.PARAMETER Json
    Emit a single JSON document (standard envelope).

.EXAMPLE
    Invoke-OctoTestRun -env ab8625-enum-null -repo construction-kit-engine -project Engine.Tests -filter 'FullyQualifiedName~EnumTests'

.EXAMPLE
    Invoke-OctoTestRun -branch branches/main -repo octo-asset-repo-services -Json

.EXAMPLE
    Invoke-OctoTestRun -env ab8625-enum-null -repo construction-kit-engine -rerunFailed

.EXAMPLE
    Invoke-OctoTestRun -env ab9829-slow-tests -repo construction-kit-engine-mongodb -includeSlow
#>
function Invoke-OctoTestRun {
    [CmdletBinding(SupportsShouldProcess = $true)]
    param(
        [string]$env = '',
        [string]$branch = '',
        [Parameter(Mandatory = $true)] [string]$repo,
        [string[]]$project = @(),
        [string]$filter = '',
        [switch]$rerunFailed,
        [switch]$includeSlow,
        [string[]]$slowCategories = @('Performance', 'Stress', 'LoadSensitive'),
        [ValidateSet('Auto', 'Always', 'Never')] [string]$build = 'Auto',
        [ValidateSet('Auto', 'Always', 'Never')] [string]$dockerLock = 'Auto',
        [int]$lockTimeoutSeconds = -1,
        [int]$lockMaxHoldSeconds = 0,
        [int]$lockPollMilliseconds = 2000,
        [string]$lockPath = '',
        [ValidateSet('Refuse', 'Warn', 'Off')] [string]$dockerCheck = 'Refuse',
        [double]$minDockerFreeMemoryGiB = 3,
        [double]$dockerCpus = 4,
        [string]$dockerMemory = '',
        [string]$configuration = 'DebugL',
        [int]$maxFailures = 50,
        [switch]$includePassed,
        [int]$maxPassed = 200,
        [int]$maxFilterLength = 6000,
        [string]$wslDistro = '',
        [string[]]$wslProject = @(),
        [string]$EventsFile = '',
        [switch]$Json
    )
    $command = 'Invoke-OctoTestRun'
    $whatIf = [bool]$WhatIfPreference
    $watch = [System.Diagnostics.Stopwatch]::StartNew()
    $eventsPath = if ($whatIf) { '' } else { $EventsFile }
    $emit = {
        param([string]$name, [System.Collections.IDictionary]$data)
        Write-OctoBuildEvent -Path $eventsPath -Command $command -Event $name -Data $data
    }
    $totals = [ordered]@{ total = 0; passed = 0; failed = 0; skipped = 0 }
    $fail = {
        param([string]$message, [string]$step = 'preflight')
        $global:LASTEXITCODE = 1
        & $emit 'done' ([ordered]@{ success = $false; failedRepo = $repo; failedProject = $null; failedStep = $step; elapsedSeconds = $watch.Elapsed.TotalSeconds; total = 0; passed = 0; failed = 0; skipped = 0 })
        if ($Json) {
            Write-OctoJson -Command $command -Data ([ordered]@{ success = $false; exitCode = 1; error = $message; failedStep = $step; repo = $repo; totals = $totals; wsl = $(if ($wslDistro) { $wslState } else { $null }); projects = @() })
        }
        else { Write-Error $message }
    }

    try {
        $target = Resolve-OctoTestTarget -env $env -branch $branch -repo $repo
        if (-not (Test-Path -LiteralPath $target.RepoPath -PathType Container)) { throw "Repository folder $($target.RepoPath) does not exist." }
        $repo = $target.Repo
        $allProjects = @(Get-OctoTestProjects -repositoryPath $target.RepoPath) + @(Get-OctoFrontendTestProjects -repositoryPath $target.RepoPath) +
            @(Get-OctoPesterTestProjects -repositoryPath $target.RepoPath) + @(Get-OctoFrontendCheckProjects -repositoryPath $target.RepoPath)
        $noTestProject = $allProjects.Count -eq 0
        $noTestProjectText = "$repo has no test project (no csproj with <IsTestProject>true</IsTestProject> or a Microsoft.NET.Test.Sdk, TUnit, MSTest or xunit.v3 reference, no Angular workspace with a ""test"", ""lint"" or ""i18n:check"" script in its package.json, and no tests/*.Tests.ps1, below $($target.RepoPath))."
        if ($noTestProject) {
            # Tests this cmdlet cannot run (Python, spec files, declared test providers) are no "repository without tests":
            # the run stays a preflight error, so octo-devstack never reports such a repository as tested-nothing-needed.
            $other = @(Get-OctoOtherTestMarkers -repositoryPath $target.RepoPath)
            if ($other.Count -gt 0) {
                throw "$noTestProjectText But it holds tests this cmdlet cannot run ($($other -join ', ')): it is no repository without tests; test it with its own runner."
            }
        }
        # Only a run of the whole repository may find no test project; a selection that matches nothing stays a mistake.
        if ($noTestProject -and (@($project | Where-Object { $_ }).Count -gt 0 -or $filter -or $rerunFailed)) { throw $noTestProjectText }
        $selected = $allProjects
        if (@($project | Where-Object { $_ }).Count -gt 0) {
            $names = @($project | Where-Object { $_ } | ForEach-Object { (Resolve-OctoTestProject -name $_ -projects $allProjects).Name })
            $selected = @($allProjects | Where-Object { $names -contains $_.Name })
        }
    }
    catch { & $fail $_.Exception.Message; return }

    if ($noTestProject) {
        # A repository without any test project is no error for a run of the whole repository: it succeeds, tests
        # nothing and says so in a structured field (noTestProject) with what was searched - octo-devstack and the
        # verification record read that field, never the text.
        $searched = [ordered]@{
            root     = $target.RepoPath
            patterns = @(
                '*.csproj with <IsTestProject>true</IsTestProject> or a Microsoft.NET.Test.Sdk, TUnit, MSTest or xunit.v3 (Exe) reference (also via Directory.Build.props)',
                'Angular workspace (angular.json) with a test, lint or i18n:check script in its package.json',
                'tests/*.Tests.ps1 (Pester)',
                'no other tests: .octo-test-providers.json, test_*.py, *_test.py, conftest.py, *.test.*, *.spec.*, *_test.go, *.Tests.ps1 (outside .git, node_modules, bin, obj, dist)')
        }
        $global:LASTEXITCODE = 0
        if (-not $whatIf) {
            & $emit 'done' ([ordered]@{ success = $true; failedRepo = $null; failedProject = $null; failedStep = $null; noTestProject = $true; elapsedSeconds = $watch.Elapsed.TotalSeconds; total = 0; passed = 0; failed = 0; skipped = 0 })
        }
        if ($Json) {
            Write-OctoJson -Command $command -Data ([ordered]@{
                    success        = $true
                    exitCode       = 0
                    whatIf         = $whatIf
                    noTestProject  = $true
                    searched       = $searched
                    failedStep     = $null
                    failedProject  = $null
                    error          = $null
                    environment    = $target.Environment
                    lanePath       = $target.LanePath
                    repo           = $repo
                    repoPath       = $target.RepoPath
                    inPlace        = $target.InPlace
                    configuration  = $configuration
                    filter         = $null
                    rerunFailed    = $false
                    includeSlow    = [bool]$includeSlow
                    totals         = $totals
                    elapsedSeconds = $watch.Elapsed.TotalSeconds
                    projects       = @()
                })
            return
        }
        Write-Host "Invoke-OctoTestRun: $noTestProjectText Nothing tested." -ForegroundColor Yellow
        return
    }

    $resultsRoot = Get-OctoTestResultsRoot -lanePath $target.LanePath -repo $repo
    $laneSettings = Get-OctoLaneBuildSettings -laneRootPath $target.LanePath

    # AB#9829: the slow categories (CI leaves them out too) stay out of a plain run; a filter or a rerun runs what it names.
    $leftOut = if ($includeSlow -or $filter -or $rerunFailed) { @() } else { @($slowCategories | Where-Object { -not [string]::IsNullOrWhiteSpace($_) } | ForEach-Object { $_.Trim() } | Select-Object -Unique) }

    # The plan: per project what runs (filters), whether it builds and whether it needs the lock.
    $plan = @()
    foreach ($entry in $selected) {
        $projectResults = Join-Path $resultsRoot $entry.Name
        $frontendEntry = Test-OctoFrontendTestProject $entry
        $calls = @()
        $noMatch = $null
        $skip = $null
        $rerunCount = $null
        $rerunFiles = @()
        $pesterFiles = @()
        $excluded = @()
        $excludeNote = $null
        $pesterEntry = Test-OctoPesterTestProject $entry
        $checkEntry = Test-OctoFrontendCheckProject $entry
        $ngCalls = @()
        if ($checkEntry) {
            # A check runs whole (AB#10969): a filter selects tests, not checks, and a rerun repeats a check that failed.
            if ($filter) { $skip = "a check runs whole; -filter does not apply - run it with -project $($entry.Name) and no filter" }
            elseif ($rerunFailed) {
                $last = Read-OctoTestLastResult -projectResultsPath $projectResults
                if ($null -eq $last) { $skip = 'no previous result - run the project without -rerunFailed first' }
                elseif ($last['state'] -notin @('failed', 'error')) { $skip = 'the check passed in the last result' }
                else { $rerunCount = @($last['failedTests'] | Where-Object { $_ }).Count }
            }
        }
        elseif ($pesterEntry) {
            # Pester runs whole test files: its filter is a file selection, and the failed tests of a last result do not
            # reach it (a file reruns with -filter <file>).
            if ($rerunFailed) { $skip = 'Pester runs whole test files; -rerunFailed does not apply - rerun a file with -filter <file name>' }
            elseif ($filter) {
                $selection = Resolve-OctoPesterFileSelection -directory $entry.Directory -filter $filter
                $noMatch = $selection.Mismatch
                $pesterFiles = @($selection.Files)
            }
        }
        elseif ($rerunFailed) {
            $last = Read-OctoTestLastResult -projectResultsPath $projectResults
            $failedNames = @()
            if ($null -ne $last) { $failedNames = @($last['failedTests'] | Where-Object { $_ }) }
            if ($null -eq $last) { $skip = 'no previous result - run the project without -rerunFailed first' }
            elseif ($failedNames.Count -eq 0 -and $last['state'] -eq 'error') { $skip = 'the last run produced no test result (state error) - run the project without -rerunFailed' }
            elseif ($failedNames.Count -eq 0) { $skip = 'no failed test in the last result' }
            elseif ($frontendEntry) {
                # A frontend rerun runs the spec files that held a failed test ("<spec file> :: <test name>").
                $rerunFiles = @($failedNames | ForEach-Object { ([string]$_ -split ' :: ', 2)[0] } | Where-Object { $_ } | Sort-Object -Unique)
                $rerunCount = @($failedNames | Sort-Object -Unique).Count
            }
            else {
                $callPlan = Get-OctoTestFilterCalls -project $entry -filter $filter -failedNames $failedNames -maxLength $maxFilterLength
                $calls = @($callPlan.Calls)
                $noMatch = $callPlan.Mismatch
                $rerunCount = @($failedNames | Sort-Object -Unique).Count
            }
        }
        elseif (-not $frontendEntry) {
            $callPlan = Get-OctoTestFilterCalls -project $entry -filter $filter -maxLength $maxFilterLength -excludeCategories $leftOut
            $calls = @($callPlan.Calls)
            # A filter in a form this project's runner does not take cannot match here: not run, not a failure.
            $noMatch = $callPlan.Mismatch
            if ($callPlan.PSObject.Properties['Excluded']) { $excluded = @($callPlan.Excluded) }
            if ($callPlan.PSObject.Properties['ExcludeNote']) { $excludeNote = $callPlan.ExcludeNote }
        }
        # AB#10972: one `ng test <project>` call per project with a test target, each with its own JUnit file.
        if ($frontendEntry -and -not $skip) { $ngCalls = @(Get-OctoNgTestCalls -directory $entry.Directory -rerunFiles $rerunFiles -rerun ($null -ne $rerunCount)) }
        # A Pester selection reads as the files it runs.
        $filters = if ($frontendEntry) { @($filter) } elseif ($pesterEntry) { @($pesterFiles | ForEach-Object { Split-Path -Leaf $_ }) } elseif ($checkEntry) { @() } else { @($calls | ForEach-Object { $_.Display }) }
        $buildState = if (Test-OctoFrontendTestProject $entry) {
            [pscustomobject]@{ Current = $false; Reason = 'frontend tests: ng test builds the test bundle itself' }
        }
        elseif ($checkEntry) {
            [pscustomobject]@{ Current = $true; Reason = "check: npm run $($entry.Script), nothing to build" }
        }
        elseif ($pesterEntry) {
            [pscustomobject]@{ Current = $true; Reason = 'Pester tests: nothing to build' }
        }
        else {
            switch ($build) {
                'Always' { [pscustomobject]@{ Current = $false; Reason = '-build Always' } }
                'Never' { [pscustomobject]@{ Current = $true; Reason = '-build Never' } }
                default { Get-OctoTestBuildState -project $entry -repositoryPath $target.RepoPath -configuration $configuration -laneFeed $laneSettings.laneFeed }
            }
        }
        $docker = switch ($dockerLock) { 'Always' { $true } 'Never' { $false } default { $entry.Docker } }
        $plan += [pscustomobject]@{
            Project     = $entry
            ResultsPath = $projectResults
            Filters     = $filters
            Calls       = $calls
            NoMatch     = $noMatch
            Runner      = if ($frontendEntry) { 'ng' } elseif ($pesterEntry) { 'pester' } elseif ($checkEntry) { 'npm' } elseif ($entry.PSObject.Properties['Runner']) { $entry.Runner } else { 'vstest' }
            NgCalls     = $ngCalls
            RerunFiles  = $rerunFiles
            PesterFiles = $pesterFiles
            Excluded    = $excluded
            ExcludeNote = $excludeNote
            Skip        = $skip
            RerunCount  = $rerunCount
            NoBuild     = [bool]$buildState.Current
            BuildReason = $buildState.Reason
            Docker      = [bool]$docker
            DockerReason = switch ($dockerLock) { 'Always' { '-dockerLock Always' } 'Never' { '-dockerLock Never' } default { $entry.DockerReason } }
            TestHost    = if ($IsWindows) { 'windows' } elseif ($IsMacOS) { 'macos' } else { 'linux' }
        }
    }
    # -wslDistro: the selected .NET projects run in WSL (a snapshot of HEAD, built there); the rest stays on Windows.
    $wslSelection = @($wslProject | Where-Object { -not [string]::IsNullOrWhiteSpace($_) } | ForEach-Object { $_.Trim() })
    if ($wslDistro) {
        try {
            if (-not $IsWindows) { throw '-wslDistro runs test projects in WSL, which exists only on Windows - leave it out on this machine.' }
            if ($wslSelection.Count -eq 0) { throw "-wslDistro $wslDistro needs -wslProject: project names, or 'docker' for every project that starts containers." }
            $named = @($wslSelection | Where-Object { $_ -ine 'docker' } | ForEach-Object { (Resolve-OctoTestProject -name $_ -projects $allProjects).Name })
            foreach ($item in $plan) {
                if ((Test-OctoFrontendTestProject $item.Project) -or (Test-OctoPesterTestProject $item.Project)) { continue }
                $selectedForWsl = ($named -contains $item.Project.Name) -or (($wslSelection -icontains 'docker') -and [bool]$item.Project.Docker)
                if (-not $selectedForWsl) { continue }
                $item.TestHost = "wsl:$wslDistro"
                # Built in the distro from the snapshot: the Windows build state says nothing about it.
                $item.NoBuild = $false
                $item.BuildReason = "runs in WSL $($wslDistro): dotnet test builds the snapshot of HEAD there (incremental)"
            }
        }
        catch { & $fail $_.Exception.Message 'wsl'; return }
    }
    # What the run as a whole left out: only categories some project really left out (TUnit, frontend and Pester leave out none).
    $leftOutRun = @($plan | ForEach-Object { @($_.Excluded) } | Where-Object { $_ } | Select-Object -Unique)
    # Projects without Docker first, so the lock is held only while the Docker-heavy ones run.
    $plan = @(@($plan | Where-Object { -not $_.Docker }) + @($plan | Where-Object { $_.Docker }))
    $runnable = @($plan | Where-Object { -not $_.Skip -and -not $_.NoMatch })
    if ($rerunFailed -and $runnable.Count -eq 0) {
        $withoutResult = @($plan | Where-Object { $_.Skip -like 'no previous result*' })
        if ($withoutResult.Count -eq $plan.Count) {
            & $fail "-rerunFailed: no previous result for $(($plan | ForEach-Object { $_.Project.Name }) -join ', ') in $resultsRoot - run the tests without -rerunFailed first."
            return
        }
    }

    # Isolation: the lane's environment, plus the global properties of an in-place worktree.
    $runEnvironment = [ordered]@{}
    foreach ($name in @($laneSettings.environment.Keys)) { $runEnvironment[$name] = $laneSettings.environment[$name] }
    $properties = @{}
    $inPlace = $null
    try {
        if ($target.InPlace) {
            $inPlace = Get-OctoTestInPlaceProperties -repositoryPath $target.RepoPath -environmentPath $target.LanePath -basePath $target.BasePath
            $properties = $inPlace.Properties
        }
        elseif ($configuration -ieq 'DebugL') {
            $restoreSources = Get-OctoRepoRestoreSourcesOverride -repositoryPath $target.RepoPath -laneSettings $laneSettings
            if ($restoreSources) { $runEnvironment['RestoreSources'] = $restoreSources }
        }
    }
    catch { & $fail $_.Exception.Message; return }
    $displayProperties = @(ConvertTo-OctoMsBuildPropertyArgs -properties $properties | ForEach-Object { Hide-OctoUrlCredentials $_ })
    $lockNeeded = @($runnable | Where-Object { $_.Docker }).Count -gt 0
    if ($dockerMemory -and $null -eq (ConvertTo-OctoByteCount -text $dockerMemory)) { & $fail "-dockerMemory '$dockerMemory' is no size (e.g. 4g, 2048m, or '' for no limit)."; return }
    # AB#8835: 0 is no limit, as '' (octo-devstack passes '0' for "none").
    if ($dockerMemory -and (ConvertTo-OctoByteCount -text $dockerMemory) -eq 0) { $dockerMemory = '' }
    # A memory limit set after the start kills a process that sized itself to the whole VM (mongod): opt-in only.
    $memoryWarning = if ($dockerMemory) { "-dockerMemory $dockerMemory is applied with docker update after each test container started: a process that already sized itself to the whole Docker VM (mongod's WiredTiger cache) is OOM-killed (exit 137) under it and the tests hang in timeouts. Use it only for containers whose memory is bounded at creation." }
    if ($lockNeeded) {
        # For test fixtures that set the limits when they create a container (the only way to limit it from its first
        # moment): the same values the run applies from outside afterwards.
        if ($dockerCpus -gt 0) { $runEnvironment['OCTO_TEST_CONTAINER_CPUS'] = $dockerCpus.ToString([Globalization.CultureInfo]::InvariantCulture) }
        if ($dockerMemory) { $runEnvironment['OCTO_TEST_CONTAINER_MEMORY_BYTES'] = [string](ConvertTo-OctoByteCount -text $dockerMemory) }
    }
    $lockFile = if ([string]::IsNullOrWhiteSpace($lockPath)) { Get-OctoTestLockPath } else { $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($lockPath) }

    $planReport = @($plan | ForEach-Object {
            [ordered]@{
                project      = $_.Project.Name
                path         = $_.Project.Path
                docker       = $_.Docker
                dockerReason = $_.DockerReason
                noBuild      = $_.NoBuild
                buildReason  = $_.BuildReason
                filters      = @($_.Filters | Where-Object { $_ })
                rerunCount   = $_.RerunCount
                rerunFiles   = @($_.RerunFiles | Where-Object { $_ })
                excludedCategories = @($_.Excluded)
                skip         = $_.Skip
                runner       = $_.Runner
                host         = $_.TestHost
                noMatch      = $_.NoMatch
                ngProjects   = @($_.NgCalls | Where-Object { $_.Project } | ForEach-Object { $_.Project })
                script       = if (Test-OctoFrontendCheckProject $_.Project) { $_.Project.Script } else { $null }
            }
        })
    $wslRunnable = @($runnable | Where-Object { $_.TestHost -like 'wsl:*' })
    # The WSL part of the run: the distro, the projects, and (once synced) the commit it tested. A run where no project
    # goes to WSL (e.g. -wslProject docker for a repository without container projects) is a Windows run: no wsl block.
    $wslState = if ($wslDistro -and $wslRunnable.Count -gt 0) {
        [ordered]@{ distro = $wslDistro; projects = @($wslRunnable | ForEach-Object { $_.Project.Name }); head = $null; workPath = $null; laneKey = $null; snapshotSeconds = $null; sdk = $null }
    }
    else { $null }

    if ($whatIf) {
        $global:LASTEXITCODE = 0
        if ($Json) {
            Write-OctoJson -Command $command -Data ([ordered]@{
                    whatIf        = $true
                    environment   = $target.Environment
                    lanePath      = $target.LanePath
                    repo          = $repo
                    repoPath      = $target.RepoPath
                    inPlace       = $target.InPlace
                    configuration = $configuration
                    filter        = if ($filter) { $filter } else { $null }
                    rerunFailed   = [bool]$rerunFailed
                    includeSlow   = [bool]$includeSlow
                    excludedCategories = @($leftOutRun)
                    lane          = [ordered]@{ isolated = $laneSettings.isolated; reason = $laneSettings.reason; environment = $runEnvironment }
                    msbuildProperties = $displayProperties
                    lock          = [ordered]@{ required = $lockNeeded; path = $lockFile; timeoutSeconds = $lockTimeoutSeconds; maxHoldSeconds = (Get-OctoTestLockMaxHoldSeconds -value $lockMaxHoldSeconds) }
                    resultsPath   = $resultsRoot
                    wsl           = $wslState
                    projects      = $planReport
                })
            return
        }
        Write-Host "Invoke-OctoTestRun plan ($configuration): $repo in $($target.LanePath)" -ForegroundColor Cyan
        Write-Host "  Lane isolated: $($laneSettings.isolated) ($($laneSettings.reason))" -ForegroundColor DarkGray
        foreach ($name in $runEnvironment.Keys) { Write-Host "    env $name=$(Hide-OctoUrlCredentials ([string]$runEnvironment[$name]))" -ForegroundColor DarkGray }
        if ($displayProperties.Count -gt 0) { Write-Host "  MSBuild properties (in-place worktree): $($displayProperties -join ' ')" -ForegroundColor DarkGray }
        Write-Host "  Results: $resultsRoot" -ForegroundColor DarkGray
        if ($lockNeeded) { Write-Host "  Machine-wide test lock: $lockFile ($(Format-OctoTestLockWait -timeoutSeconds $lockTimeoutSeconds))" -ForegroundColor DarkGray }
        foreach ($item in $plan) {
            Write-Host ''
            Write-Host "  $($item.Project.Name)$(if ($item.Docker) { '  [docker: ' + $item.DockerReason + ']' })$(if ($item.TestHost -like 'wsl:*') { '  [' + $item.TestHost + ']' })" -ForegroundColor Green
            if ($item.Skip) { Write-Host "    skipped: $($item.Skip)" -ForegroundColor Yellow; continue }
            if ($item.NoMatch) { Write-Host "    not run: $($item.NoMatch)" -ForegroundColor Yellow; continue }
            Write-Host "    $(if ($item.NoBuild) { '--no-build' } else { 'builds first' }): $($item.BuildReason)"
            $ngProjects = @($item.NgCalls | Where-Object { $_.Project } | ForEach-Object { $_.Project })
            if ($ngProjects.Count -gt 0) { Write-Host "    npx ng test once per project ($($ngProjects.Count)): $($ngProjects -join ', ')" }
            if (Test-OctoFrontendCheckProject $item.Project) { Write-Host "    check: npm run $($item.Project.Script) in $($item.Project.Directory)$(if ($null -ne $item.RerunCount) { ' (failed in the last result)' })" }
            elseif ($null -ne $item.RerunCount -and (Test-OctoFrontendTestProject $item.Project)) {
                Write-Host "    reruns $($item.RerunCount) failed test(s): npx ng test with --include for $(@($item.RerunFiles).Count) spec file(s)"
                foreach ($file in @($item.RerunFiles)) { Write-Host "      --include $file" }
            }
            elseif ($null -ne $item.RerunCount) { Write-Host "    reruns $($item.RerunCount) failed test(s) in $(@($item.Filters).Count) dotnet test call(s)" }
            elseif ($filter) { Write-Host "    filter: $filter" }
            if (@($item.Excluded).Count -gt 0) { Write-Host "    leaves out Category $(@($item.Excluded) -join ', ') (-includeSlow runs them)" }
            if ($item.ExcludeNote) { Write-Host "    $($item.ExcludeNote)" -ForegroundColor Yellow }
        }
        Write-Host ''
        Write-Host 'WhatIf: nothing was built or run.' -ForegroundColor Cyan
        return
    }

    # WSL: the host must be ready and the repository's HEAD is put into the distro before anything runs, so a missing
    # prerequisite or a dirty work tree fails the run at once with the reason (failedStep wsl).
    if ($wslRunnable.Count -gt 0) {
        $requirement = Get-OctoWslSdkRequirement -repositoryPath $target.RepoPath
        $wslState.sdk = $requirement.Version
        $hostCheck = Test-OctoWslTestHost -distro $wslDistro -sdkVersion $requirement.Version -sdkRollForward $requirement.RollForward -PassThru
        if (-not $hostCheck.ok) {
            $missing = @($hostCheck.items | Where-Object { $_.state -ne 'ok' } | ForEach-Object { "$($_.name): $($_.detail)$(if ($_.fix) { " - fix: $($_.fix)" })" })
            & $fail "The WSL test host $wslDistro is not ready for $(@($wslRunnable | ForEach-Object { $_.Project.Name }) -join ', '): $($missing -join '; ') (setup_check / Test-OctoWslTestHost list the one-time setup)" 'wsl'
            return
        }
        $wslCache = if ($laneSettings.isolated) { $laneSettings.laneCache }
        elseif ($env:NUGET_PACKAGES) { $env:NUGET_PACKAGES }
        else { Join-Path ([Environment]::GetFolderPath([Environment+SpecialFolder]::UserProfile)) '.nuget/packages' }
        $wslState.laneKey = Get-OctoWslLaneKey -environment ([string]$target.Environment) -lanePath $target.LanePath
        # So the lane's removal deletes the work folder in the distro too - recorded before the snapshot, so a snapshot
        # that fails half-way (folders made, rsync failed) is still found by the removal.
        try { Register-OctoWslLaneFolder -lanePath $target.LanePath -distro $wslDistro -laneKey $wslState.laneKey }
        catch { Write-Warning "Cannot record the WSL work folder of $($target.LanePath): $($_.Exception.Message)" }
        $snapshot = Sync-OctoWslSnapshot -distro $wslDistro -repositoryPath $target.RepoPath -repo $repo -laneKey $wslState.laneKey -laneFeed $laneSettings.laneFeed `
            -laneCache $wslCache -laneCatalog (Join-Path $target.LanePath '.octo/local-catalog') -scratchFolder (Join-Path $resultsRoot 'wsl-snapshot')
        $wslState.head = $snapshot.Head
        $wslState.snapshotSeconds = $snapshot.Seconds
        if (-not $snapshot.Success) { & $fail "WSL run of ${repo}: $($snapshot.Error)" 'wsl'; return }
        $wslState.workPath = $snapshot.WorkPath
        & $emit 'wslSnapshot' ([ordered]@{ repo = $repo; distro = $wslDistro; head = $snapshot.Head; workPath = $snapshot.WorkPath; seconds = $snapshot.Seconds })
        if (-not $Json) { Write-Host "  WSL $($wslDistro): HEAD $($snapshot.Head) of $repo in $($snapshot.WorkPath) ($($snapshot.Seconds) s)" -ForegroundColor DarkGray }
    }

    & $emit 'plan' ([ordered]@{ repo = $repo; environment = $target.Environment; projects = @($planReport | ForEach-Object { [ordered]@{ project = $_.project; runner = $_.runner; host = $_.host; docker = $_.docker; noBuild = $_.noBuild; buildReason = $_.buildReason; skip = $_.skip; noMatch = $_.noMatch } }); count = $plan.Count })
    if (-not $Json) {
        Write-Host "Invoke-OctoTestRun ($configuration): $repo in $($target.LanePath) - $($runnable.Count) test project(s)" -ForegroundColor Cyan
        if ($leftOutRun.Count -gt 0) { Write-Host "  Leaves out the tests of Category $($leftOutRun -join ', ') (-includeSlow runs them)" -ForegroundColor DarkGray }
    }

    $results = [System.Collections.Generic.List[object]]::new()
    $lockState = [ordered]@{
        required = $lockNeeded; path = $lockFile; acquired = $false; waitedSeconds = 0.0; staleRemoved = @(); blockedBy = $null
        timeoutSeconds = $lockTimeoutSeconds; maxHoldSeconds = (Get-OctoTestLockMaxHoldSeconds -value $lockMaxHoldSeconds); reason = $null; overdue = $false
        position = $null; queueLength = $null; queuedBehind = @(); ticketsRemoved = @(); requeued = 0
    }
    $lockId = $null
    $limiter = $null
    # AB#8835: what the Docker engine had when the Docker-heavy projects started, and what was limited.
    $dockerState = [ordered]@{
        required = $lockNeeded; checked = $false; check = $(if ($dockerCheck -eq 'Off') { 'off' } else { $null }); available = $null
        memoryGiB = $null; cpus = $null; usedGiB = $null; freeGiB = $null; minFreeGiB = $minDockerFreeMemoryGiB; containers = @(); message = $null
        limits = [ordered]@{ cpus = $(if ($dockerCpus -gt 0) { $dockerCpus } else { $null }); memory = $(if ($dockerMemory) { $dockerMemory } else { $null }); memoryWarning = $memoryWarning }
        limited = @()
    }
    # The projects from $from on (0-based index into the plan) did not run.
    $markNotRun = {
        param([int]$from, [string]$note)
        foreach ($pending in @($plan | Select-Object -Skip $from)) {
            $results.Add([ordered]@{
                    project = $pending.Project.Name; path = $pending.Project.Path; state = 'notRun'; success = $false; exitCode = $null
                    docker = $pending.Docker; dockerReason = $pending.DockerReason; noBuild = $pending.NoBuild; buildReason = $pending.BuildReason
                    filters = @($pending.Filters | Where-Object { $_ }); rerunCount = $pending.RerunCount; excludedCategories = @($pending.Excluded)
                    total = 0; passed = 0; failed = 0; skipped = 0; durationSeconds = 0.0; failedTests = @(); truncated = $false
                    passedTests = @(); passedTruncated = $false; errors = @(); runner = $pending.Runner; host = $pending.TestHost
                    note = $note; resultsPath = $null; trx = @(); logFile = $null
                })
        }
    }
    $failedStep = $null
    $failedProject = $null
    $runError = $null
    $restoreConfig = $null
    $finished = $false   # reached the end of the try block (not cut off by Ctrl+C)
    $savedEnvironment = Set-OctoBuildEnvironment -environment $runEnvironment
    try {
        if ($null -ne $inPlace -and $inPlace.Credentials.Count -gt 0) {
            $restoreConfig = Invoke-OctoModuleFunction -module 'OctoEnvironment' -name 'New-OctoRestoreConfigFile' -arguments @{ sources = @($inPlace.Sources); credentials = $inPlace.Credentials }
            $properties['RestoreConfigFile'] = $restoreConfig
        }
        $propertyArgs = @(ConvertTo-OctoMsBuildPropertyArgs -properties $properties)
        $runStamp = '{0}-{1}' -f (Get-Date).ToUniversalTime().ToString('yyyyMMdd-HHmmss-fff'), $PID
        $index = 0
        foreach ($item in $plan) {
            $index++
            $name = $item.Project.Name
            $result = [ordered]@{
                project         = $name
                path            = $item.Project.Path
                state           = 'skipped'
                success         = $true
                exitCode        = $null
                docker          = $item.Docker
                dockerReason    = $item.DockerReason
                noBuild         = $item.NoBuild
                buildReason     = $item.BuildReason
                filters         = @($item.Filters | Where-Object { $_ })
                rerunCount      = $item.RerunCount
                excludedCategories = @($item.Excluded)
                total           = 0
                passed          = 0
                failed          = 0
                skipped         = 0
                durationSeconds = 0.0
                failedTests     = @()
                truncated       = $false
                passedTests     = @()
                passedTruncated = $false
                errors          = @()
                runner          = $item.Runner
                host            = $item.TestHost
                note            = $item.Skip
                resultsPath     = $null
                trx             = @()
                logFile         = $null
                ngProjects      = @()
            }
            if ($item.Skip) {
                $results.Add($result)
                continue
            }
            if ($item.NoMatch) {
                $result.state = 'noMatch'
                $result.note = $item.NoMatch
                $results.Add($result)
                continue
            }

            if ($item.Docker -and -not $lockId) {
                $lock = Enter-OctoTestLock -LockPath $lockFile -TimeoutSeconds $lockTimeoutSeconds -PollMilliseconds $lockPollMilliseconds -MaxHoldSeconds $lockMaxHoldSeconds -Run ([ordered]@{
                        command       = $command
                        lane          = $target.LanePath
                        environment   = $target.Environment
                        repo          = $repo
                        projects      = @($runnable | Where-Object { $_.Docker } | ForEach-Object { $_.Project.Name })
                        job           = if ([string]::IsNullOrWhiteSpace($env:OCTO_DEVSTACK_JOB)) { $null } else { $env:OCTO_DEVSTACK_JOB }
                        devstackOwner = if ([string]::IsNullOrWhiteSpace($env:OCTO_DEVSTACK_OWNER)) { $null } else { $env:OCTO_DEVSTACK_OWNER }
                        session       = if ([string]::IsNullOrWhiteSpace($env:OCTO_DEVSTACK_SESSION)) { $null } else { $env:OCTO_DEVSTACK_SESSION }
                    }) -OnWait {
                    param($owner, $queue)
                    $lockState.position = $queue.position
                    $lockState.queueLength = $queue.queueLength
                    & $emit 'lockWait' ([ordered]@{
                            path = $lockFile; timeoutSeconds = $lockTimeoutSeconds; owner = (ConvertTo-OctoTestLockReport -owner $owner -maxHoldSeconds $lockMaxHoldSeconds)
                            position = $queue.position; queueLength = $queue.queueLength; ahead = $queue.ahead; queuePath = $queue.queuePath
                        })
                    if (-not $Json) { Write-Host "Waiting for the machine-wide test lock ($(Format-OctoTestLockWait -timeoutSeconds $lockTimeoutSeconds)): held by $(Format-OctoTestLockOwner -owner $owner), position $($queue.position) in the queue" -ForegroundColor Yellow }
                } -OnQueue {
                    param($queue)
                    $lockState.position = $queue.position
                    $lockState.queueLength = $queue.queueLength
                    & $emit 'lockQueue' ([ordered]@{ path = $lockFile; position = $queue.position; queueLength = $queue.queueLength; ahead = $queue.ahead })
                    if (-not $Json) { Write-Host "  Test lock queue: now position $($queue.position)" -ForegroundColor DarkYellow }
                }
                $lockState.waitedSeconds = $lock.WaitedSeconds
                $lockState.staleRemoved = @($lock.StaleRemoved)
                $lockState.ticketsRemoved = @($lock.TicketsRemoved)
                $lockState.requeued = $lock.Requeued
                $lockState.maxHoldSeconds = $lock.MaxHoldSeconds
                if (-not $lock.Acquired) {
                    $lockState.blockedBy = ConvertTo-OctoTestLockReport -owner $lock.Owner -maxHoldSeconds $lockMaxHoldSeconds
                    $lockState.reason = $lock.Reason
                    $lockState.overdue = [bool]$lock.Overdue
                    $lockState.position = $lock.Position
                    $lockState.queueLength = $lock.QueueLength
                    $lockState.queuedBehind = @($lock.Ahead)
                    $failedStep = 'lock'
                    $failedProject = $name
                    $runError = "$(Format-OctoTestLockFailure -lock $lock -lockFile $lockFile -timeoutSeconds $lockTimeoutSeconds -maxHoldSeconds $lockMaxHoldSeconds) The Docker-heavy project(s) $((@($runnable | Where-Object { $_.Docker } | ForEach-Object { $_.Project.Name })) -join ', ') were not run."
                    & $markNotRun ($index - 1) 'not run: the machine-wide test lock was not available'
                    break   # reported below like every other result
                }
                $lockId = $lock.Id
                $lockState.acquired = $true
                & $emit 'lockAcquired' ([ordered]@{ path = $lockFile; waitedSeconds = $lock.WaitedSeconds })

                # AB#8835: the test containers share the Docker engine (on Docker Desktop one VM) with the kind cluster
                # of the local stack. Checked with the lock held, so no other test run changes the picture.
                if ($dockerCheck -ne 'Off') {
                    $capacity = Get-OctoDockerCapacity
                    $dockerState.checked = $true
                    $dockerState.available = [bool]$capacity.Available
                    if (-not $capacity.Available) {
                        # Cannot be judged from here (no CLI, another Docker host): the tests decide.
                        $dockerState.check = 'unavailable'
                        $dockerState.message = "Docker capacity not checked: $($capacity.Error)"
                        if (-not $Json) { Write-Warning $dockerState.message }
                    }
                    else {
                        $gib = { param([long]$bytes) [Math]::Round($bytes / 1GB, 1) }
                        $dockerState.memoryGiB = & $gib $capacity.MemoryBytes
                        $dockerState.cpus = $capacity.Cpus
                        $dockerState.usedGiB = & $gib $capacity.UsedBytes
                        $dockerState.freeGiB = & $gib $capacity.FreeBytes
                        $dockerState.containers = @($capacity.Containers | Sort-Object MemoryBytes -Descending | Select-Object -First 5 | ForEach-Object { [ordered]@{ name = $_.Name; memoryGiB = (& $gib $_.MemoryBytes) } })
                        if ($capacity.FreeBytes -lt ($minDockerFreeMemoryGiB * 1GB)) {
                            $top = @($dockerState.containers | ForEach-Object { "$($_.name) $($_.memoryGiB) GiB" }) -join ', '
                            $dockerState.message = "The Docker engine has $($dockerState.freeGiB) GiB of $($dockerState.memoryGiB) GiB free (running containers use $($dockerState.usedGiB) GiB: $top); the Docker-heavy tests need at least $minDockerFreeMemoryGiB GiB (-minDockerFreeMemoryGiB) or they starve the local stack's MongoDB, CrateDB and RabbitMQ in the same engine. Stop a stack you do not need, give the Docker VM more memory, or pass -dockerCheck Warn to run anyway."
                            if ($dockerCheck -eq 'Refuse') {
                                $dockerState.check = 'refused'
                                $failedStep = 'docker'
                                $failedProject = $name
                                $runError = "$($dockerState.message) The Docker-heavy project(s) $((@($runnable | Where-Object { $_.Docker } | ForEach-Object { $_.Project.Name })) -join ', ') were not run."
                                & $markNotRun ($index - 1) 'not run: the Docker engine has too little free memory'
                                break
                            }
                            $dockerState.check = 'warned'
                            if (-not $Json) { Write-Warning $dockerState.message }
                        }
                        else { $dockerState.check = 'ok' }
                    }
                }
                if ($memoryWarning -and -not $Json) { Write-Warning $memoryWarning }
                $limiter = Start-OctoDockerLimiter -Cpus $dockerCpus -Memory $dockerMemory
            }

            $runPath = Join-Path $item.ResultsPath $runStamp
            [void][IO.Directory]::CreateDirectory($runPath)
            $frontend = Test-OctoFrontendTestProject $item.Project
            $pester = Test-OctoPesterTestProject $item.Project
            $pesterResult = Join-Path $runPath 'pester-result.json'
            $pesterMissing = $null
            $pesterNote = $null
            $check = Test-OctoFrontendCheckProject $item.Project
            $ngParts = [System.Collections.Generic.List[object]]::new()
            $logFile = Join-Path $runPath $(if ($frontend) { 'ng-test.log' } elseif ($pester) { 'pester-test.log' } elseif ($check) { 'npm-check.log' } else { 'dotnet-test.log' })
            $result.resultsPath = $runPath
            $result.logFile = $logFile
            & $emit 'testProjectStart' ([ordered]@{ repo = $repo; project = $name; index = $index; count = $plan.Count; runner = $item.Runner; docker = $item.Docker; noBuild = $item.NoBuild; buildReason = $item.BuildReason; calls = $(if ($frontend) { [Math]::Max(1, @($item.NgCalls).Count) } elseif ($check) { 1 } else { @($item.Calls).Count }) })
            if (-not $Json) {
                $mode = if ($item.NoBuild) { '--no-build' } else { "builds first: $($item.BuildReason)" }
                Write-Host "==> $name ($mode)$(if ($item.Docker) { ' [test lock held]' })" -ForegroundColor Cyan
            }
            $projectWatch = [System.Diagnostics.Stopwatch]::StartNew()
            $exitCode = 0
            $call = 0
            $zeroTestCalls = 0
            if ($frontend) {
                # One `ng test` call per project with a test target (AB#10972; one call without a project name when the
                # workspace has a single one): headless (no watch), the JUnit report first (--output-file belongs to the
                # first reporter), each call its own report. Every call runs, also after a failed one.
                $ngCallList = @($item.NgCalls)
                if ($ngCallList.Count -eq 0) { $ngCallList = @([pscustomobject]@{ Project = $null; Files = @($item.RerunFiles); OutputFile = 'results.junit.xml' }) }
                foreach ($ngCall in $ngCallList) {
                    $output = Join-Path $runPath $ngCall.OutputFile
                    $arguments = @('ng', 'test')
                    if ($ngCall.Project) { $arguments += $ngCall.Project }
                    $arguments += @('--watch=false', '--reporters=junit', "--output-file=$output", '--reporters=default')
                    if ($filter) { $arguments += @('--filter', $filter) }
                    foreach ($file in @($ngCall.Files)) { $arguments += @('--include', $file) }
                    "Invoke-OctoTestRun: npx $($arguments -join ' ') (in $($item.Project.Directory))" | Add-Content -LiteralPath $logFile
                    $callExit = Invoke-OctoFrontendTest -directory $item.Project.Directory -arguments $arguments -logFile $logFile
                    if ($callExit -ne 0 -and $exitCode -eq 0) { $exitCode = $callExit }
                    if ($ngCall.Project) { $ngParts.Add([pscustomobject]@{ Project = $ngCall.Project; File = $output; ExitCode = $callExit }) }
                }
            }
            elseif ($check) {
                "Invoke-OctoTestRun: npm run $($item.Project.Script) (in $($item.Project.Directory))" | Add-Content -LiteralPath $logFile
                $exitCode = Invoke-OctoFrontendCheck -directory $item.Project.Directory -script $item.Project.Script -logFile $logFile
            }
            elseif ($pester) {
                if (-not (Test-OctoPester5)) {
                    # Refused with the way out: the tests need Pester 5 syntax.
                    $pesterMissing = "Pester 5.5-5.99 is not installed for pwsh (Pester 6 cannot run these tests) - install it with: $script:OctoPester5Install"
                    "Invoke-OctoTestRun: $pesterMissing" | Add-Content -LiteralPath $logFile
                    $exitCode = 1
                }
                else {
                    "Invoke-OctoTestRun: Pester tests of $($item.Project.Directory)" | Add-Content -LiteralPath $logFile
                    # The lane's build variables (RestoreSources, NUGET_PACKAGES, ...) are for dotnet only: the Pester
                    # child starts with the session's own values, else tests that read them see the lane's.
                    Restore-OctoBuildEnvironment -saved $savedEnvironment
                    try { $exitCode = Invoke-OctoPesterTest -directory $item.Project.Directory -resultFile $pesterResult -logFile $logFile -path @($item.PesterFiles) -includePassed:$includePassed }
                    finally { $null = Set-OctoBuildEnvironment -environment $runEnvironment }
                }
            }
            $mtp = $item.Runner -eq 'mtp'
            # WSL: the same dotnet test call on the snapshot in the distro; results land in the run folder through /mnt.
            $inWsl = $item.TestHost -like 'wsl:*'
            $projectPathForRun = $item.Project.Path
            $resultsPathForRun = $runPath
            $propertyArgsForRun = $propertyArgs
            if ($inWsl) {
                $projectPathForRun = ConvertTo-OctoWslRepoPath -workPath $wslState.workPath -repositoryPath $target.RepoPath -path $item.Project.Path
                $resultsPathForRun = ConvertTo-OctoWslPath -path $runPath
                $propertyArgsForRun = @()
            }
            foreach ($testCall in @($(if (-not $frontend) { $item.Calls }))) {
                $call++
                $trxName = if (@($item.Calls).Count -gt 1) { "results-$call.trx" } else { 'results.trx' }
                if ($mtp) {
                    # Microsoft.Testing.Platform (global.json): `dotnet test --project`, the report and filter options
                    # belong to the test application and follow `--`. No -nodeReuse here: it would reach the application.
                    $arguments = @('test', '--project', $projectPathForRun, '-c', $configuration)
                    if ($item.NoBuild -or $call -gt 1) { $arguments += '--no-build' }
                    $arguments += @('--results-directory', $resultsPathForRun)
                    $arguments += $propertyArgsForRun
                    $arguments += '--'
                    $arguments += if ($item.Project.Framework -eq 'xunit3') { @('--report-xunit-trx', '--report-xunit-trx-filename', $trxName) } else { @('--report-trx', '--report-trx-filename', $trxName) }
                    $arguments += @($testCall.Arguments)
                }
                else {
                    $arguments = @('test', $projectPathForRun, '-c', $configuration)
                    # Only the first call of a chunked rerun may build.
                    if ($item.NoBuild -or $call -gt 1) { $arguments += '--no-build' }
                    # The console logger at normal verbosity prints a line per test into the log (AB#9808): a suite that writes its
                    # TRX only at the end still shows progress, so octo-devstack's idle watchdog does not take it for a hang.
                    $arguments += @('--results-directory', $resultsPathForRun, '--logger', "trx;LogFileName=$trxName", '--logger', 'console;verbosity=normal', '-nodeReuse:false')
                    $arguments += @($testCall.Arguments)
                    $arguments += $propertyArgsForRun
                }
                $startIn = if ($item.Project.PSObject.Properties['RunnerDirectory'] -and $item.Project.RunnerDirectory) { $item.Project.RunnerDirectory } else { $target.RepoPath }
                if ($inWsl) {
                    $startIn = ConvertTo-OctoWslRepoPath -workPath $wslState.workPath -repositoryPath $target.RepoPath -path $startIn
                    "Invoke-OctoTestRun: [$($item.TestHost)] dotnet $(Hide-OctoUrlCredentials ($arguments -join ' ')) (in $startIn)" | Add-Content -LiteralPath $logFile
                    $callExit = Invoke-OctoWslDotnetTest -distro $wslDistro -arguments $arguments -logFile $logFile -workingDirectory $startIn -environment (Get-OctoWslRunEnvironment -workPath $wslState.workPath -runEnvironment $runEnvironment)
                }
                else {
                    "Invoke-OctoTestRun: dotnet $(Hide-OctoUrlCredentials ($arguments -join ' ')) (in $startIn)" | Add-Content -LiteralPath $logFile
                    $callExit = Invoke-OctoDotnetTest -arguments $arguments -logFile $logFile -workingDirectory $startIn
                }
                # Microsoft.Testing.Platform: 8 = no test ran (a filter that matches nothing in this call) - judged below.
                if ($mtp -and $callExit -eq 8) { $callExit = 0; $zeroTestCalls++ }
                if ($callExit -ne 0 -and $exitCode -eq 0) { $exitCode = $callExit }
            }
            $projectWatch.Stop()

            $trxFiles = if ($check) { @() } else { @(Get-ChildItem -LiteralPath $runPath -Recurse -File -Filter $(if ($frontend) { '*.junit.xml' } else { '*.trx' }) -ErrorAction SilentlyContinue | Sort-Object FullName) }
            $failedTests = [System.Collections.Generic.List[object]]::new()
            $passedTests = [System.Collections.Generic.List[string]]::new()
            # One more than is reported, so `passedTruncated` can tell that there were more.
            $passedLimit = if ($includePassed) { [Math]::Max(0, $maxPassed) + 1 } else { 0 }
            $errors = [System.Collections.Generic.List[string]]::new()
            $reportCounts = @{}
            foreach ($file in $trxFiles) {
                try { $trx = if ($frontend) { Read-OctoJUnitFile -path $file.FullName } else { Read-OctoTrxFile -path $file.FullName -maxPassed $passedLimit } }
                catch { $errors.Add("Cannot read $($file.FullName): $($_.Exception.Message)"); continue }
                $reportCounts[$file.Name] = $trx
                $result.total += $trx.Total; $result.passed += $trx.Passed; $result.failed += $trx.Failed; $result.skipped += $trx.Skipped
                foreach ($test in $trx.FailedTests) { $failedTests.Add($test) }
                if ($trx.PSObject.Properties['PassedTests']) { foreach ($test in @($trx.PassedTests)) { if ($passedTests.Count -lt $passedLimit) { $passedTests.Add([string]$test) } } }
                foreach ($line in $trx.RunErrors) { $errors.Add($line) }
            }
            if ($pesterMissing) { $errors.Add($pesterMissing) }
            elseif ($pester -and (Test-Path -LiteralPath $pesterResult -PathType Leaf)) {
                try {
                    $counts = Get-Content -LiteralPath $pesterResult -Raw | ConvertFrom-Json
                    $result.total += [int]$counts.total; $result.passed += [int]$counts.passed; $result.failed += [int]$counts.failed; $result.skipped += [int]$counts.skipped
                    foreach ($test in @($counts.failedTests | Where-Object { $_ })) {
                        $failedTests.Add([pscustomobject]@{ Name = [string]$test.name; DisplayName = [string]$test.name; Outcome = 'Failed'; Message = [string]$test.message; StackFrame = $null; DurationSeconds = $null })
                    }
                    if ($counts.PSObject.Properties['passedTests']) { foreach ($test in @($counts.passedTests | Where-Object { $_ })) { if ($passedTests.Count -lt $passedLimit) { $passedTests.Add([string]$test) } } }
                    # A file selection says which files ran, with their tests.
                    if (@($item.PesterFiles).Count -gt 0 -and $counts.PSObject.Properties['files']) {
                        $ran = @($counts.files | Where-Object { $_ } | ForEach-Object { "$($_.file) ($($_.total) tests)" })
                        $pesterNote = "ran $($ran.Count) of the selected $(@($item.PesterFiles).Count) file(s): $($ran -join ', ')"
                    }
                }
                catch { $errors.Add("Cannot read $($pesterResult): $($_.Exception.Message)") }
            }
            $checkNote = $null
            if ($check) {
                # A check counts as one test when it passes; when it fails, every finding it printed is a failed test
                # (AB#10969). A failure without a finding the parser knows is state error with the log's error lines.
                $parsed = Read-OctoFrontendCheckLog -logFile $logFile -directory $item.Project.Directory
                if ($exitCode -eq 0) {
                    $result.total = 1; $result.passed = 1
                    $checkNote = "npm run $($item.Project.Script) passed$(if ($parsed.Warnings -gt 0) { " ($($parsed.Warnings) warning(s))" })"
                }
                else {
                    foreach ($finding in @($parsed.Findings)) { $failedTests.Add($finding) }
                    $result.total = $failedTests.Count; $result.failed = $failedTests.Count
                    $checkNote = "npm run $($item.Project.Script) failed (exit $exitCode)$(if ($failedTests.Count -gt 0) { " with $($failedTests.Count) finding(s)" } else { ' - no finding in a known format, see errors and the log' })"
                }
            }
            # AB#10972: the counts of every ng project of a workspace, so a report shows what each one contributed.
            $ngProjectReport = @()
            if ($ngParts.Count -gt 0) {
                $ngProjectReport = @($ngParts | ForEach-Object {
                        $leaf = Split-Path -Leaf $_.File
                        $counts = if ($reportCounts.ContainsKey($leaf)) { $reportCounts[$leaf] } else { $null }
                        [ordered]@{
                            project = $_.Project; exitCode = $_.ExitCode; report = [bool]$counts
                            total = if ($counts) { $counts.Total } else { 0 }; passed = if ($counts) { $counts.Passed } else { 0 }
                            failed = if ($counts) { $counts.Failed } else { 0 }; skipped = if ($counts) { $counts.Skipped } else { 0 }
                        }
                    })
                $parts = @($ngProjectReport | ForEach-Object {
                        if (-not $_.report) { "$($_.project) no report (exit $($_.exitCode))" }
                        else { "$($_.project) $($_.passed) passed$(if ($_.failed) { ", $($_.failed) failed" })$(if ($_.skipped) { ", $($_.skipped) skipped" })" }
                    })
                $checkNote = "$($ngParts.Count) ng projects: $($parts -join '; ')"
            }
            $result.ngProjects = $ngProjectReport
            $result.exitCode = $exitCode
            $result.trx = @($trxFiles | ForEach-Object FullName)
            $result.durationSeconds = $projectWatch.Elapsed.TotalSeconds
            $result.failedTests = @($failedTests | Select-Object -First ([Math]::Max(0, $maxFailures)) | ForEach-Object {
                    [ordered]@{ name = $_.Name; displayName = $_.DisplayName; outcome = $_.Outcome; message = $_.Message; stackFrame = $_.StackFrame; durationSeconds = $_.DurationSeconds }
                })
            $result.truncated = $failedTests.Count -gt @($result.failedTests).Count
            if ($includePassed) {
                $result.passedTests = @($passedTests | Select-Object -First ([Math]::Max(0, $maxPassed)))
                $result.passedTruncated = $result.passed -gt @($result.passedTests).Count
            }
            $filteredRun = [bool]$filter -or $null -ne $item.RerunCount
            if ($result.failed -gt 0) { $result.state = 'failed' }
            elseif ($exitCode -ne 0) {
                # No failed test, but dotnet failed: the build broke, the test host crashed, or no TRX was written.
                $result.state = 'error'
                foreach ($line in @(Get-OctoTestLogErrors -logFile $logFile)) { if (-not $errors.Contains($line)) { $errors.Add($line) } }
            }
            elseif ($result.total -eq 0 -and $filteredRun) {
                # Not a failure of this project: another project of the run may hold the tests the filter means.
                $result.state = 'noMatch'
                $result.note = 'no test matched the filter'
            }
            elseif ($result.total -eq 0) {
                # Without a filter a project that runs nothing is broken (wrong runner, discovery failed): never green -
                # also when the slow categories were left out (AB#9829): a broken discovery looks the same, so it is named.
                $result.state = 'noTests'
                $result.note = if (@($item.Excluded).Count -gt 0) {
                    "the project ran no test although no filter was given (the categories $(@($item.Excluded) -join ', ') were left out; if every test is in one of them, run with -includeSlow, in octo-devstack includeSlow=true)"
                }
                else { 'the project ran no test although no filter was given' }
                foreach ($line in @(Get-OctoTestLogErrors -logFile $logFile)) { if (-not $errors.Contains($line)) { $errors.Add($line) } }
            }
            else { $result.state = 'passed' }
            if ($item.ExcludeNote -and -not $result.note) { $result.note = $item.ExcludeNote }
            if ($pesterNote -and -not $result.note) { $result.note = $pesterNote }
            if ($checkNote -and -not $result.note) { $result.note = $checkNote }
            $result.success = $result.state -in @('passed', 'noMatch')
            $result.errors = @($errors | Select-Object -First $script:MaxErrorLines)
            if (-not $result.success -and -not $failedProject) {
                $failedProject = $name
                $failedStep = if ($result.state -eq 'error' -and -not $item.NoBuild -and $trxFiles.Count -eq 0) { 'build' } else { 'tests' }
            }

            # The last result of the project, with every failed test name (-rerunFailed reads it).
            $last = [ordered]@{
                schemaVersion = $script:TestResultSchemaVersion
                timestamp     = (Get-Date).ToUniversalTime().ToString('o')
                repo          = $repo
                project       = $name
                configuration = $configuration
                filter        = if ($filter) { $filter } else { $null }
                rerunFailed   = [bool]$rerunFailed
                excludedCategories = @($item.Excluded)
                state         = $result.state
                total         = $result.total
                passed        = $result.passed
                failed        = $result.failed
                skipped       = $result.skipped
                failedTests   = @($failedTests | ForEach-Object { $_.Name } | Where-Object { $_ } | Sort-Object -Unique)
                resultsPath   = $runPath
                trx           = $result.trx
                logFile       = $logFile
            }
            [IO.File]::WriteAllText((Join-Path $item.ResultsPath 'last-result.json'), (ConvertTo-Json -InputObject $last -Depth 5) + "`n", [Text.UTF8Encoding]::new($false))
            Remove-OctoTestOldRuns -projectResultsPath $item.ResultsPath

            $results.Add($result)
            & $emit 'testProjectDone' ([ordered]@{
                    repo = $repo; project = $name; index = $index; count = $plan.Count; success = [bool]$result.success; state = $result.state
                    total = $result.total; passed = $result.passed; failed = $result.failed; skipped = $result.skipped
                    seconds = $result.durationSeconds; trx = $result.trx; logFile = $logFile
                })
            if (-not $Json) {
                $color = if ($result.success) { 'Green' } else { 'Red' }
                Write-Host ("    {0}: {1} test(s), {2} passed, {3} failed, {4} skipped in {5}" -f $result.state, $result.total, $result.passed, $result.failed, $result.skipped, (Format-OctoTestDuration -seconds $result.durationSeconds)) -ForegroundColor $color
            }

            # Release the lock as soon as the last Docker-heavy project is through.
            if ($lockId -and @($plan | Select-Object -Skip $index | Where-Object { $_.Docker -and -not $_.Skip }).Count -eq 0) {
                $dockerState.limited = @(Stop-OctoDockerLimiter -Limiter $limiter)
                $limiter = $null
                [void](Exit-OctoTestLock -Id $lockId -LockPath $lockFile)
                $lockId = $null
                & $emit 'lockReleased' ([ordered]@{ path = $lockFile })
            }
        }
        $finished = $true
    }
    catch {
        # e.g. the results folder cannot be written: report it like every other failure (also with -Json).
        if (-not $failedStep) { $failedStep = 'tests' }
        $runError = "Invoke-OctoTestRun stopped: $($_.Exception.Message)"
        $finished = $true
    }
    finally {
        if ($limiter) { $dockerState.limited = @(Stop-OctoDockerLimiter -Limiter $limiter) }
        if ($lockId) {
            [void](Exit-OctoTestLock -Id $lockId -LockPath $lockFile)
            & $emit 'lockReleased' ([ordered]@{ path = $lockFile })
        }
        if ($restoreConfig) { Remove-Item -LiteralPath (Split-Path -Parent $restoreConfig) -Recurse -Force -ErrorAction SilentlyContinue }
        Restore-OctoBuildEnvironment -saved $savedEnvironment
        $watch.Stop()
        foreach ($result in $results) {
            $totals.total += $result.total; $totals.passed += $result.passed; $totals.failed += $result.failed; $totals.skipped += $result.skipped
        }
        if (-not $finished) {
            # Cut off (Ctrl+C, a stopped pipeline): the closing event still goes out, best effort.
            & $emit 'done' ([ordered]@{ success = $false; failedRepo = $repo; failedProject = $failedProject; failedStep = 'canceled'; elapsedSeconds = $watch.Elapsed.TotalSeconds; total = $totals.total; passed = $totals.passed; failed = $totals.failed; skipped = $totals.skipped })
        }
    }

    # A filter (or a rerun) that matched nothing at all is a mistake, not a green run.
    $filtered = [bool]$filter -or [bool]$rerunFailed
    $unmatched = @($results | Where-Object { $_.state -eq 'noMatch' })
    if (-not $failedStep -and $filtered -and $totals.total -eq 0 -and $unmatched.Count -gt 0) {
        $failedStep = 'tests'
        $reasons = @($unmatched | ForEach-Object { $_.note } | Where-Object { $_ -and $_ -ne 'no test matched the filter' } | Select-Object -Unique)
        $runError = "No test ran: $(if ($rerunFailed) { 'the failed tests of the last result no longer exist' } else { "the filter '$filter' matches no test" }) in $(($unmatched | ForEach-Object { $_.project }) -join ', ').$(if ($reasons.Count -gt 0) { ' ' + ($reasons -join '; ') + '.' })"
    }
    $success = -not $failedStep
    $global:LASTEXITCODE = if ($success) { 0 } else { 1 }
    $data = [ordered]@{
        success        = $success
        exitCode       = $global:LASTEXITCODE
        failedStep     = $failedStep
        failedProject  = $failedProject
        error          = $runError
        environment    = $target.Environment
        lanePath       = $target.LanePath
        repo           = $repo
        repoPath       = $target.RepoPath
        inPlace        = $target.InPlace
        configuration  = $configuration
        filter         = if ($filter) { $filter } else { $null }
        rerunFailed    = [bool]$rerunFailed
        includeSlow    = [bool]$includeSlow
        excludedCategories = @($leftOutRun)
        totals         = $totals
        elapsedSeconds = $watch.Elapsed.TotalSeconds
        lane           = [ordered]@{ isolated = $laneSettings.isolated; reason = $laneSettings.reason; environment = $runEnvironment }
        msbuildProperties = $displayProperties
        lock           = $lockState
        docker         = $dockerState
        resultsPath    = $resultsRoot
        wsl            = $wslState
        projects       = @($results)
    }
    & $emit 'done' ([ordered]@{ success = $success; failedRepo = if ($success) { $null } else { $repo }; failedProject = $failedProject; failedStep = $failedStep; elapsedSeconds = $watch.Elapsed.TotalSeconds; total = $totals.total; passed = $totals.passed; failed = $totals.failed; skipped = $totals.skipped })
    if ($Json) {
        Write-OctoJson -Command $command -Data $data
        return
    }
    Write-OctoTestRunSummary -data $data
    if ($runError) { Write-Error $runError }
    elseif (-not $success) { Write-Error "Invoke-OctoTestRun: $($totals.failed) test(s) failed in $repo$(if ($failedProject) { " (first failing project: $failedProject)" })." }
}

Export-ModuleMember -Function @(
    'Invoke-OctoTestRun',
    'Get-OctoTestLock',
    'Remove-OctoTestLock',
    'Enter-OctoTestLock',
    'Exit-OctoTestLock'
)
