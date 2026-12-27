<#
.SYNOPSIS
    Starts and stops the octo-devstack daemon, the local MCP server that runs the OctoMesh dev stack for
    several Claude Code sessions.

.DESCRIPTION
    Not a replacement for Start-Octo: Start-Octo starts the OctoMesh services in this shell. The octo-devstack
    daemon is a separate process that Claude Code sessions talk to (MCP at http://127.0.0.1:<port>/mcp,
    status page at http://127.0.0.1:<port>/); it starts and stops the OctoMesh services itself.

    The daemon is the folder devstack/ of this octo-tools checkout (AB#9711; formerly the repository
    meshmakers/octo-devstack); Start-OctoDevStackDaemon builds it with Invoke-Build when the build is missing.
    Stopping the daemon never stops the stack services it started; the next daemon adopts them. Builds go on
    too (the next daemon re-attaches to them), but other sessions poll them: Stop-OctoDevStackDaemon and
    Start-OctoDevStackDaemon -Restart ask the daemon first (GET /api/daemon, restart.safe) and refuse while a
    build runs or waits unless -Force is given (AB#8812).
#>

$script:DllRelativePath = 'bin/Release/net10.0/octo-devstack.dll'

# ---------------------------------------------------------------------------------------------------------
# Small wrappers (one per OS question or external effect) so the tests can mock them.
# ---------------------------------------------------------------------------------------------------------

function Test-OctoDevStackWindows { return [bool]$IsWindows }

function Get-OctoDevStackDefaultPath {
    # <octo-tools checkout>/devstack - the daemon is part of octo-tools (AB#9711).
    return Join-Path (Get-OctoDevStackToolsPath) 'devstack'
}

function Get-OctoDevStackToolsPath {
    # The octo-tools checkout this module belongs to: the one the daemon asks for the workspace.
    return [IO.Path]::TrimEndingDirectorySeparator([IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..')))
}

function Get-OctoDevStackStatePath {
    if ($env:OCTO_DEVSTACK_STATE) { return $env:OCTO_DEVSTACK_STATE }
    $home_ = [Environment]::GetFolderPath([Environment+SpecialFolder]::UserProfile)
    return Join-Path $home_ '.local/state/octo-devstack'
}

function Get-OctoDevStackNativeCommand([string]$Name) {
    # The native executable, never a PowerShell alias of the same name (on Windows `kill` and `ps` are
    # aliases of Stop-Process / Get-Process). $null when it is not installed.
    $app = Get-Command -Name $Name -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($app) { return $app.Source }
    return $null
}

function Test-OctoDevStackHealth([int]$Port) {
    try {
        $null = Invoke-RestMethod -Uri "http://127.0.0.1:$Port/health" -TimeoutSec 2 -ErrorAction Stop
        return $true
    }
    catch {
        return $false
    }
}

function Get-OctoDevStackHealth([int]$Port) {
    # The /health document ({ status, pid, version, commit, development, ... }), $null when nothing answers.
    try { return Invoke-RestMethod -Uri "http://127.0.0.1:$Port/health" -TimeoutSec 2 -ErrorAction Stop }
    catch { return $null }
}

function Get-OctoDevStackDaemonStatus([int]$Port) {
    # GET /api/daemon (read-only): { daemon: { pid, version, commit, development, ... }, restart: { safe, blockers,
    # warnings, builds, leases }, history }. $null when the daemon does not have the endpoint (a version before
    # AB#8812 answers 404) or does not answer in time. The tests mock this seam; they never call a daemon.
    try { return Invoke-RestMethod -Uri "http://127.0.0.1:$Port/api/daemon" -TimeoutSec 3 -ErrorAction Stop }
    catch { return $null }
}

function Get-OctoDevStackRestartCheck([int]$Port) {
    # What the daemon says about a restart now, in one shape: available = it has the check; safe = no build runs
    # or waits; blockers / warnings as it words them; version / commit / development of the running binaries.
    $status = Get-OctoDevStackDaemonStatus -Port $Port
    $restart = if ($status) { $status.restart } else { $null }
    if (-not $restart -or $null -eq $restart.safe) {
        return [pscustomobject]@{ available = $false; safe = $null; blockers = @(); warnings = @(); version = $null; commit = $null; development = $null }
    }
    return [pscustomobject]@{
        available   = $true
        safe        = [bool]$restart.safe
        blockers    = @($restart.blockers | Where-Object { $_ } | ForEach-Object { [string]$_ })
        warnings    = @($restart.warnings | Where-Object { $_ } | ForEach-Object { [string]$_ })
        version     = if ($status.daemon) { $status.daemon.version } else { $null }
        commit      = if ($status.daemon) { $status.daemon.commit } else { $null }
        development = if ($status.daemon) { $status.daemon.development } else { $null }
    }
}

function Get-OctoDevStackListener([int]$Port) {
    # The processes listening on the TCP port: [{ pid, commandLine }]. Never by process name.
    $result = @()
    if (Test-OctoDevStackWindows) {
        $pids = @(Get-NetTCPConnection -LocalPort $Port -State Listen -ErrorAction SilentlyContinue |
                Select-Object -ExpandProperty OwningProcess -Unique)
        foreach ($processId in $pids) {
            $commandLine = if ([int]$processId -eq 4) {
                # PID 4 (System) owns ports of http.sys: an HttpListener/IIS/WinRM URL reservation of some process.
                'http.sys (System) - the real owner is listed by: netsh http show servicestate'
            }
            else { (Get-CimInstance Win32_Process -Filter "ProcessId=$processId" -ErrorAction SilentlyContinue).CommandLine }
            $result += [pscustomobject]@{ pid = [int]$processId; commandLine = [string]$commandLine }
        }
        return $result
    }
    foreach ($processId in @(Get-OctoDevStackListeningPids -Port $Port)) {
        $result += [pscustomobject]@{ pid = [int]$processId; commandLine = (Get-OctoDevStackProcessCommandLine -ProcessId $processId) }
    }
    return $result
}

# macOS/Linux seams around lsof, ps and kill: the tests mock these, never the tools, because Pester cannot mock
# a command that does not exist (lsof on Windows) and `ps` / `kill` are aliases there.
function Get-OctoDevStackListeningPids([int]$Port) {
    $lsof = Get-OctoDevStackNativeCommand 'lsof'
    if (-not $lsof) {
        # Without lsof (minimal Linux, WSL; AB#9377) the daemon names its own pid (GET /api/daemon) - no second scan of
        # /proc here, the daemon has that. A daemon that does not answer cannot be found this way.
        $status = Get-OctoDevStackDaemonStatus -Port $Port
        if ($status -and $status.daemon.pid) { return @([int]$status.daemon.pid) }
        Write-Warning "lsof is not installed and nothing on port $Port answers as octo-devstack: cannot tell which process listens there."
        return @()
    }
    return @(& $lsof -nP "-iTCP:$Port" -sTCP:LISTEN -t 2>$null | Where-Object { $_ -match '^\d+$' } | ForEach-Object { [int]$_ } | Select-Object -Unique)
}

function Get-OctoDevStackProcessCommandLine([int]$ProcessId) {
    $ps = Get-OctoDevStackNativeCommand 'ps'
    if (-not $ps) { return '' }
    return (@(& $ps -o command= -p $ProcessId 2>$null) -join ' ').Trim()
}

function Send-OctoDevStackSignal([int]$ProcessId, [string]$Signal = 'TERM') {
    $kill = Get-OctoDevStackNativeCommand 'kill'
    if (-not $kill) { throw 'kill is not installed.' }
    & $kill "-$Signal" $ProcessId
    if ($LASTEXITCODE -ne 0) { throw "kill -$Signal $ProcessId failed (exit code $LASTEXITCODE)." }
}

function Get-OctoDevStackDllFromCommandLine([string]$CommandLine) {
    # The octo-devstack.dll a daemon runs, from its command line (quoted or not); $null when it names none.
    $match = [regex]::Match([string]$CommandLine, '"([^"]*octo-devstack\.dll)"|([^\s"]*octo-devstack\.dll)')
    if (-not $match.Success) { return $null }
    if ($match.Groups[1].Success) { return $match.Groups[1].Value }
    return $match.Groups[2].Value
}

function Send-OctoDevStackCtrlBreak([int]$ProcessId, [string]$Dll, [int]$TimeoutSeconds = 10) {
    # Windows (AB#9377): the daemon's own helper sends CTRL_BREAK to the console the daemon has to itself (hidden window
    # of Start-OctoDevStackDaemon) and refuses when anything else is attached to it, e.g. the shell of a daemon in the
    # foreground. $PID is the guard: the helper refuses when this session shares that console. $true = sent. Never throws
    # and never waits longer than -TimeoutSeconds (the helper is killed then): $false sends the caller to Stop-Process -
    # also when dotnet is not found or the dll is one without the helper mode.
    try {
        $dotnet = Get-OctoDevStackNativeCommand 'dotnet'
        if (-not $dotnet) { return $false }
        $psi = [System.Diagnostics.ProcessStartInfo]::new($dotnet)
        foreach ($argument in @($Dll, '--send-ctrl-break', [string]$ProcessId, [string]$PID, 'console')) { $psi.ArgumentList.Add($argument) }
        $psi.UseShellExecute = $false
        $psi.RedirectStandardOutput = $true
        $psi.RedirectStandardError = $true
        $helper = [System.Diagnostics.Process]::Start($psi)
        $null = $helper.StandardOutput.ReadToEndAsync()
        $null = $helper.StandardError.ReadToEndAsync()
        if (-not $helper.WaitForExit($TimeoutSeconds * 1000)) {
            try { $helper.Kill($true) } catch { }
            return $false
        }
        return ($helper.ExitCode -eq 0)
    }
    catch {
        return $false
    }
}

function Test-OctoDevStackSamePath([string]$A, [string]$B) {
    # Two folders or files are the same: full paths without a trailing separator, case-insensitive except on Linux.
    if ([string]::IsNullOrWhiteSpace($A) -or [string]::IsNullOrWhiteSpace($B)) { return $false }
    $comparison = if ($IsLinux) { [StringComparison]::Ordinal } else { [StringComparison]::OrdinalIgnoreCase }
    return [string]::Equals([IO.Path]::TrimEndingDirectorySeparator([IO.Path]::GetFullPath($A)), [IO.Path]::TrimEndingDirectorySeparator([IO.Path]::GetFullPath($B)), $comparison)
}

function Test-OctoDevStackTrustedDll([string]$Dll) {
    # The CTRL_BREAK helper runs code from the dll a listener's command line names: only a dll inside the devstack folder
    # this octo-tools resolves (any bin/<configuration>), never one another process points at - a copy of that
    # name elsewhere, or an octo-devstack of another account.
    if ([string]::IsNullOrWhiteSpace($Dll)) { return $false }
    try {
        $root = [IO.Path]::TrimEndingDirectorySeparator([IO.Path]::GetFullPath((Get-OctoDevStackDefaultPath))) + [IO.Path]::DirectorySeparatorChar
        $full = [IO.Path]::GetFullPath($Dll)
    }
    catch { return $false }
    $comparison = if ($IsLinux) { [StringComparison]::Ordinal } else { [StringComparison]::OrdinalIgnoreCase }
    return $full.StartsWith($root, $comparison)
}

function Test-OctoDevStackCommandLine([string]$CommandLine) {
    return $CommandLine -match '(^|[\\/\s"''])octo-devstack\.dll(["''\s]|$)'
}

function Start-OctoDevStackDetachedUnix([string]$WorkingDirectory, [string]$LogPath, [string]$Dll, [string]$Url) {
    # `dotnet <dll> --url <url>` in its own process group (`set -m`; a Start-Process child would stay in pwsh's
    # group and die with Ctrl+C in that terminal), surviving the window (`nohup`), output appended to the log.
    $script = 'log="$0"; cd "$1" || exit 1; shift; set -m; nohup "$@" >>"$log" 2>&1 </dev/null & echo $!'
    $output = & /bin/sh -c $script $LogPath $WorkingDirectory dotnet $Dll --url $Url
    $text = (@($output) -join '').Trim()
    if ($LASTEXITCODE -ne 0 -or $text -notmatch '^\d+$') { return $null }
    return [int]$text
}

$script:DetachedProcessSource = @'
using System;
using System.ComponentModel;
using System.IO;
using System.Runtime.InteropServices;
using System.Text;
using Microsoft.Win32.SafeHandles;

namespace OctoDevStackNative_SOURCEHASH
{
    // CreateProcessW with an explicit list of the handles the child inherits (AB#9922).
    public static class DetachedProcess
    {
        [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
        private struct STARTUPINFO
        {
            public int cb;
            public string lpReserved;
            public string lpDesktop;
            public string lpTitle;
            public int dwX, dwY, dwXSize, dwYSize, dwXCountChars, dwYCountChars, dwFillAttribute, dwFlags;
            public short wShowWindow, cbReserved2;
            public IntPtr lpReserved2, hStdInput, hStdOutput, hStdError;
        }

        [StructLayout(LayoutKind.Sequential)]
        private struct STARTUPINFOEX
        {
            public STARTUPINFO StartupInfo;
            public IntPtr lpAttributeList;
        }

        [StructLayout(LayoutKind.Sequential)]
        private struct PROCESS_INFORMATION
        {
            public IntPtr hProcess, hThread;
            public int dwProcessId, dwThreadId;
        }

        [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
        private static extern bool CreateProcessW(string lpApplicationName, StringBuilder lpCommandLine, IntPtr lpProcessAttributes,
            IntPtr lpThreadAttributes, bool bInheritHandles, uint dwCreationFlags, IntPtr lpEnvironment, string lpCurrentDirectory,
            ref STARTUPINFOEX lpStartupInfo, out PROCESS_INFORMATION lpProcessInformation);

        [DllImport("kernel32.dll", SetLastError = true)]
        private static extern bool InitializeProcThreadAttributeList(IntPtr lpAttributeList, int dwAttributeCount, int dwFlags, ref IntPtr lpSize);

        [DllImport("kernel32.dll", SetLastError = true)]
        private static extern bool UpdateProcThreadAttribute(IntPtr lpAttributeList, uint dwFlags, IntPtr attribute, IntPtr lpValue,
            IntPtr cbSize, IntPtr lpPreviousValue, IntPtr lpReturnSize);

        [DllImport("kernel32.dll")]
        private static extern void DeleteProcThreadAttributeList(IntPtr lpAttributeList);

        [DllImport("kernel32.dll", SetLastError = true)]
        private static extern bool CloseHandle(IntPtr hObject);

        private const uint CREATE_NEW_CONSOLE = 0x00000010;
        private const uint EXTENDED_STARTUPINFO_PRESENT = 0x00080000;
        private const int STARTF_USESHOWWINDOW = 0x00000001;
        private const int STARTF_USESTDHANDLES = 0x00000100;
        private const short SW_HIDE = 0;
        private static readonly IntPtr PROC_THREAD_ATTRIBUTE_HANDLE_LIST = (IntPtr)0x00020002;

        private static Win32Exception Failure(string call, string subject)
        {
            int code = Marshal.GetLastWin32Error();
            return new Win32Exception(code, call + " failed for " + subject + ": " + new Win32Exception(code).Message + " (Win32 error " + code + ")");
        }

        // Starts applicationPath with commandLine in a hidden console of its own (as Start-Process -WindowStyle Hidden
        // with redirection: CREATE_NEW_CONSOLE, STARTF_USESHOWWINDOW, SW_HIDE), standard output and error into the two
        // files, NUL as standard input. These three handles are the only ones the child inherits; they are closed here
        // afterwards, also on failure. The logs are created or truncated when they are opened, as Start-Process did (in
        // the daemon's start an existing log is only truncated when Save-OctoDevStackPreviousLog could not move it, which
        // it warns about). When nothing was started, the logs this call created are deleted again (the next start would
        // keep them as the previous logs); a log that existed before stays, but emptied, and a delete that fails is named
        // in the error. Returns the process id.
        public static int Start(string applicationPath, string commandLine, string workingDirectory, string outputPath, string errorPath)
        {
            SafeFileHandle input = null, output = null, error = null;
            IntPtr attributes = IntPtr.Zero, handles = IntPtr.Zero;
            bool attributesReady = false, outputCreated = false, errorCreated = false;
            var process = new PROCESS_INFORMATION();
            try
            {
                // Shared for reading and writing, as Start-Process opens its redirection files.
                const FileShare share = FileShare.ReadWrite | FileShare.Inheritable;
                outputCreated = !File.Exists(outputPath);
                output = File.OpenHandle(outputPath, FileMode.Create, FileAccess.Write, share, FileOptions.WriteThrough);
                errorCreated = !File.Exists(errorPath);
                error = File.OpenHandle(errorPath, FileMode.Create, FileAccess.Write, share, FileOptions.WriteThrough);
                input = File.OpenHandle(@"\\.\NUL", FileMode.Open, FileAccess.Read, share);

                IntPtr size = IntPtr.Zero;
                InitializeProcThreadAttributeList(IntPtr.Zero, 1, 0, ref size);
                attributes = Marshal.AllocHGlobal(size);
                if (!InitializeProcThreadAttributeList(attributes, 1, 0, ref size)) throw Failure("InitializeProcThreadAttributeList", applicationPath);
                attributesReady = true;
                handles = Marshal.AllocHGlobal(IntPtr.Size * 3);
                Marshal.WriteIntPtr(handles, 0, input.DangerousGetHandle());
                Marshal.WriteIntPtr(handles, IntPtr.Size, output.DangerousGetHandle());
                Marshal.WriteIntPtr(handles, IntPtr.Size * 2, error.DangerousGetHandle());
                if (!UpdateProcThreadAttribute(attributes, 0, PROC_THREAD_ATTRIBUTE_HANDLE_LIST, handles, (IntPtr)(IntPtr.Size * 3), IntPtr.Zero, IntPtr.Zero))
                    throw Failure("UpdateProcThreadAttribute", applicationPath);

                var startup = new STARTUPINFOEX();
                startup.StartupInfo.cb = Marshal.SizeOf(typeof(STARTUPINFOEX));
                startup.StartupInfo.dwFlags = STARTF_USESTDHANDLES | STARTF_USESHOWWINDOW;
                startup.StartupInfo.wShowWindow = SW_HIDE;
                startup.StartupInfo.hStdInput = input.DangerousGetHandle();
                startup.StartupInfo.hStdOutput = output.DangerousGetHandle();
                startup.StartupInfo.hStdError = error.DangerousGetHandle();
                startup.lpAttributeList = attributes;

                // bInheritHandles TRUE with the handle list: only the listed handles are inherited. lpEnvironment null:
                // the child gets this process's environment.
                if (!CreateProcessW(applicationPath, new StringBuilder(commandLine), IntPtr.Zero, IntPtr.Zero, true,
                        CREATE_NEW_CONSOLE | EXTENDED_STARTUPINFO_PRESENT, IntPtr.Zero, workingDirectory, ref startup, out process))
                    throw Failure("CreateProcessW", applicationPath + " (working directory " + workingDirectory + ")");
                return process.dwProcessId;
            }
            catch (Exception failure)
            {
                // Nothing runs: close the handles, then delete the logs this call created.
                if (output != null) output.Dispose();
                if (error != null) error.Dispose();
                string left = null;
                if (outputCreated && output != null) left = Delete(outputPath, left);
                if (errorCreated && error != null) left = Delete(errorPath, left);
                if (left == null) throw;
                throw new IOException(failure.Message + "; " + left, failure);
            }
            finally
            {
                if (process.hThread != IntPtr.Zero) CloseHandle(process.hThread);
                if (process.hProcess != IntPtr.Zero) CloseHandle(process.hProcess);
                if (attributesReady) DeleteProcThreadAttributeList(attributes);
                if (attributes != IntPtr.Zero) Marshal.FreeHGlobal(attributes);
                if (handles != IntPtr.Zero) Marshal.FreeHGlobal(handles);
                if (input != null) input.Dispose();
                if (output != null) output.Dispose();
                if (error != null) error.Dispose();
            }
        }

        private static string Delete(string path, string left)
        {
            try { File.Delete(path); return left; }
            catch (Exception e) when (e is IOException || e is UnauthorizedAccessException)
            {
                string clause = "an empty " + path + " may remain (" + e.Message + ")";
                return left == null ? clause : left + "; " + clause;
            }
        }
    }
}
'@

function ConvertTo-OctoDevStackWindowsArgument([string]$Argument) {
    # One argument as CommandLineToArgvW and the C runtime split it again: quoted when empty or with blanks or quotes,
    # a quote escaped, backslashes doubled only before a quote and at the end of a quoted argument.
    if ($Argument.Length -gt 0 -and $Argument -notmatch '[\s"]') { return $Argument }
    $builder = [System.Text.StringBuilder]::new('"')
    $backslashes = 0
    foreach ($character in $Argument.ToCharArray()) {
        if ($character -eq [char]92) { $backslashes++; continue }
        $count = if ($character -eq [char]34) { 2 * $backslashes + 1 } else { $backslashes }
        [void]$builder.Append([char]92, $count)
        $backslashes = 0
        [void]$builder.Append($character)
    }
    [void]$builder.Append([char]92, 2 * $backslashes).Append('"')
    return $builder.ToString()
}

function Join-OctoDevStackCommandLine([string]$FilePath, [string[]]$ArgumentList) {
    # The program in quotes (as Start-Process writes it), then each argument quoted on its own.
    $parts = @('"' + $FilePath + '"')
    if ($null -ne $ArgumentList) { $parts += @($ArgumentList | ForEach-Object { ConvertTo-OctoDevStackWindowsArgument $_ }) }
    return $parts -join ' '
}

function Get-OctoDevStackNativeTypeName([string]$Source) {
    # Add-Type keeps a compiled type for the life of the process: the namespace carries a hash of the source, so an
    # Import-Module -Force after a change of the source compiles the new one instead of using the old type.
    $bytes = [System.Security.Cryptography.SHA256]::HashData([System.Text.Encoding]::UTF8.GetBytes($Source))
    $hash = ([System.Convert]::ToHexString($bytes)).Substring(0, 12).ToLowerInvariant()
    return "OctoDevStackNative_$hash.DetachedProcess"
}

function Resolve-OctoDevStackFileSystemPath([string]$Path) {
    # A relative path against the PowerShell location, as Start-Process resolved it (the native call would take the
    # process folder). Outside the file system (Push-Location Env:) a relative path has no folder: refused.
    $provider = $null
    $drive = $null
    $resolved = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Path, [ref]$provider, [ref]$drive)
    if ($provider.Name -ne 'FileSystem') { throw "$Path is not a file system path (provider $($provider.Name)); give a full path or change to a folder first." }
    return $resolved
}

function Start-OctoDevStackDetachedWindows([string]$WorkingDirectory, [string]$LogPath, [string]$ErrorLogPath, [string]$FilePath, [string[]]$ArgumentList) {
    # Windows: starts the program (resolved from PATH like Start-Process does) in a hidden console of its own, standard
    # output into LogPath, standard error into ErrorLogPath; returns the pid. Start-Process -Redirect* would create it
    # with handle inheritance, passing every inheritable handle of this pwsh on - its standard handles and the handles
    # it inherited from its own callers. When a caller pipes or captures the output, those are its pipe ends, and the
    # daemon kept them open until it ended (AB#9922). CreateProcessW with a handle list passes on only the two log files
    # and NUL as input. A failed start throws with the Windows error.
    $program = (Get-Command -Name $FilePath -CommandType Application -ErrorAction Stop | Select-Object -First 1).Source
    $typeName = Get-OctoDevStackNativeTypeName -Source $script:DetachedProcessSource
    $type = $typeName -as [type]
    if (-not $type) {
        $namespace = $typeName.Substring(0, $typeName.LastIndexOf('.'))
        Add-Type -TypeDefinition ($script:DetachedProcessSource -replace 'OctoDevStackNative_SOURCEHASH', $namespace)
        $type = $typeName -as [type]
    }
    $workingPath = Resolve-OctoDevStackFileSystemPath $WorkingDirectory
    $outputPath = Resolve-OctoDevStackFileSystemPath $LogPath
    $errorPath = Resolve-OctoDevStackFileSystemPath $ErrorLogPath
    $commandLine = Join-OctoDevStackCommandLine -FilePath $program -ArgumentList $ArgumentList
    try {
        return $type::Start($program, $commandLine, $workingPath, $outputPath, $errorPath)
    }
    catch {
        throw $(if ($_.Exception.InnerException) { $_.Exception.InnerException.Message } else { $_.Exception.Message })
    }
}

function Save-OctoDevStackPreviousLog([string]$LogPath) {
    # Windows: Start-OctoDevStackDetachedWindows creates the log anew, so the previous run's log is kept as <name>.prev.log.
    if (-not (Test-Path -LiteralPath $LogPath)) { return }
    $previous = [IO.Path]::ChangeExtension($LogPath, '.prev.log')
    try { Move-Item -LiteralPath $LogPath -Destination $previous -Force -ErrorAction Stop }
    catch { Write-Warning "Could not keep $LogPath as $previous ($($_.Exception.Message)); it is overwritten." }
}

function Test-OctoDevStackProcessAlive([int]$ProcessId) {
    return [bool](Get-Process -Id $ProcessId -ErrorAction SilentlyContinue)
}

function Test-OctoDevStackStateLocked([string]$StatePath) {
    # Whether an octo-devstack holds <state>/daemon.lock (octo-devstack DaemonLock: exclusive for the daemon's lifetime,
    # a share-deny open on Windows, flock on macOS/Linux - the same open refuses here). A daemon that holds it runs on
    # another port or is still starting.
    $lock = Join-Path $StatePath 'daemon.lock'
    if (-not (Test-Path -LiteralPath $lock -PathType Leaf)) { return $false }
    try {
        [IO.File]::Open($lock, [IO.FileMode]::Open, [IO.FileAccess]::ReadWrite, [IO.FileShare]::None).Dispose()
        return $false
    }
    catch [System.IO.FileNotFoundException], [System.IO.DirectoryNotFoundException] {
        return $false
    }
    catch [System.IO.IOException] {
        # Held by another process: a sharing or lock violation on Windows (Win32 32, 33), the failed flock on macOS/Linux
        # (as octo-devstack's DaemonLock.IsHeldByAnother; the real OS decides, not the test seam).
        if (-not $IsWindows) { return $true }
        return (($_.Exception.HResult -band 0xFFFF) -in 32, 33)
    }
    catch [System.UnauthorizedAccessException] {
        # A lock file this user cannot write is no other daemon (the daemon's start reports it as an error), never "locked".
        return $false
    }
}

function Write-OctoDevStackResult([string]$Command, [bool]$Json, [bool]$Success, [hashtable]$Data, [string]$ErrorMessage) {
    $exitCode = [int](-not $Success)
    $global:LASTEXITCODE = $exitCode
    if ($ErrorMessage) { $Data.error = $ErrorMessage }
    if ($Json) { Write-OctoJson -Command $Command -Data (New-OctoActionResult -Success $Success -ExitCode $exitCode -Extra $Data) }
    if (-not $Success) { Write-Error $ErrorMessage }
}

# ---------------------------------------------------------------------------------------------------------

function Start-OctoDevStackDaemon {
    <#
    .SYNOPSIS
        Starts the octo-devstack daemon on http://127.0.0.1:<Port> (in the background by default).

    .DESCRIPTION
        - octo-devstack already answers on the port: nothing is started - unless -Restart is given: then the
          daemon is asked whether a restart is safe (GET /api/daemon); while a build runs or waits it is refused
          and the builds are named, -Force restarts anyway (the builds go on and the next daemon re-attaches to
          them). A daemon without that check (older version) is restarted with a warning.
        - A daemon that the service of Install-OctoDevStackDaemonService runs (launchd, systemd; AB#9377) is restarted by
          its service manager (launchctl kickstart -k, systemctl --user restart; with -Rebuild: stopped through it, built,
          started through it), never by a second daemon of this cmdlet. While that service runs it and nothing answers
          yet, the cmdlet waits for it instead of starting one. -Json service names it. Only the service of -Port counts
          (the --url of its unit or plist): a daemon on another port, such as a test daemon, is started and restarted
          by this cmdlet as without a service.
        - An installed service that does not run (Linux: the unit after Stop-OctoDevStackDaemon; macOS: the LaunchAgent
          not loaded) is started through its service manager (systemctl --user start, launchctl bootstrap), after the
          build of a missing dll; -Foreground still runs the daemon in this console. A daemon started by hand next to
          launchd's (launchd's waits for the state folder, another pid) is stopped by its signal on -Restart, and
          launchd's daemon takes over. A daemon that exits at its start is reported with the last line of its log.
        - -Rebuild: builds Release again before the start. Only together with -Restart or when no daemon runs
          on the port: the build replaces the binaries the running daemon was loaded from.
        - Another program holds the port: refused, the process is named.
        - No sources: the daemon is the folder devstack/ of octo-tools (or pass -Path).
        - No build: built with Invoke-Build -configuration Release.
        - Background start: macOS/Linux in its own process group (neither Ctrl+C nor closing the window stops
          it), output appended to <state>/daemon.log; Windows: hidden window, the previous log kept as
          daemon.prev.log, and the daemon inherits no handle of this pwsh but its two log files (and NUL as
          input), so a caller that pipes or captures the output, also through further processes, gets its end
          when the cmdlet returns (AB#9922). Then /health is polled for up to -HealthTimeoutSeconds.
        - -Foreground: runs in this console.
        Claude Code: `claude mcp add --transport http --scope user octo-devstack http://127.0.0.1:<Port>/mcp`.

    .PARAMETER Restart
        Stop a running octo-devstack on the port first (see above), then start.

    .PARAMETER Force
        With -Restart: restart although builds run or wait.

    .PARAMETER Rebuild
        Build Release again (Invoke-Build) before the start.

    .PARAMETER Json
        { success, exitCode, alreadyRunning, started, restarted, built, pid, port, mcpUrl, statusPage, logPath,
          version, commit, restartSafe, blockers, warnings[, refused][, error] }. version / commit are those of
        the daemon that answers after the call; restartSafe / blockers / warnings what the daemon that ran
        before said (restartSafe null: nothing ran, or it has no check).
    #>
    [CmdletBinding()]
    param(
        [string]$Path,
        [int]$Port = 5090,
        [switch]$Foreground,
        [int]$HealthTimeoutSeconds = 30,
        [switch]$Restart,
        [switch]$Force,
        [switch]$Rebuild,
        [switch]$Json
    )

    $command = 'Start-OctoDevStackDaemon'
    $repoPath = if ([string]::IsNullOrWhiteSpace($Path)) { Get-OctoDevStackDefaultPath } else { $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Path) }
    $dll = Join-Path $repoPath $script:DllRelativePath
    $url = "http://127.0.0.1:$Port"
    $statePath = Get-OctoDevStackStatePath
    $logPath = Join-Path $statePath 'daemon.log'
    $data = @{
        alreadyRunning = $false; started = $false; restarted = $false; built = $false; pid = $null; port = $Port; mcpUrl = "$url/mcp"; statusPage = "$url/"
        logPath = $logPath; version = $null; commit = $null; restartSafe = $null; blockers = @(); warnings = @()
    }

    if ($Foreground -and $Json) {
        Write-OctoDevStackResult $command $Json $false $data '-Foreground runs the daemon in this console and cannot be combined with -Json.'
        return
    }

    # A service of this port that launchd or systemd runs launches the checkout of its definition: that one is built and
    # started. A -Path that names another one is refused as soon as something would be built or started (the service
    # would go on starting the old one); a daemon that already answers stays a success. A unit no user manager can run
    # (WSL without systemd) does not count: the daemon is started by hand then, from -Path.
    $service = Get-OctoDevStackServiceState -Port $Port
    $pathConflict = $null
    if (-not $Foreground -and $service.installed -and $service.kind -in @('launchAgent', 'systemdUser') -and $service.repoPath -and
        -not (Test-OctoDevStackSamePath $service.repoPath $repoPath) -and
        ($service.supervised -or (Test-OctoDevStackServiceManager -Kind $service.kind))) {
        if (-not [string]::IsNullOrWhiteSpace($Path)) {
            $pathConflict = "The $($service.kind) ($($service.path)) runs octo-devstack from $($service.repoPath), not from ${repoPath}: nothing was built or started. " +
                "Register it for that checkout first (Install-OctoDevStackDaemonService -Path '$repoPath' -Port $Port), or leave -Path out."
        }
        else {
            $repoPath = $service.repoPath
            $dll = Join-Path $repoPath $script:DllRelativePath
        }
    }

    $listeners = @(Get-OctoDevStackListener -Port $Port)
    $ours = @($listeners | Where-Object { Test-OctoDevStackCommandLine $_.commandLine }) | Select-Object -First 1
    $stopped = $false
    if ($ours -and $Restart -and $pathConflict) {
        $data.alreadyRunning = $true
        $data.pid = $ours.pid
        Write-OctoDevStackResult $command $Json $false $data $pathConflict
        return
    }
    if ($ours -and $Restart) {
        # Nothing to start from: leave the running daemon alone (a stop here would take the shared daemon down for good).
        if (-not (Test-Path -LiteralPath (Join-Path $repoPath 'src'))) {
            $data.alreadyRunning = $true
            $data.pid = $ours.pid
            $health = Get-OctoDevStackHealth -Port $Port
            if ($health) { $data.version = $health.version; $data.commit = $health.commit }
            Write-OctoDevStackResult $command $Json $false $data "Not restarted: no octo-devstack sources in $repoPath - the running daemon (PID $($ours.pid)) was left alone. The daemon is the folder devstack/ of octo-tools; pull octo-tools or pass -Path."
            return
        }
        # A daemon its service manager runs (launchd, systemd; AB#9377) is restarted by it: a second daemon of our own would
        # race its KeepAlive / Restart for the port. A daemon started by hand next to launchd's (another pid; launchd's
        # waits for the state folder) is stopped below like one without a service, and launchd's takes over - not with
        # -Rebuild: launchd's daemon would start from the binaries before the build replaced them.
        $runsOurs = Test-OctoDevStackServiceRuns -Service $service -ProcessId $ours.pid
        if ($Rebuild -and $service.supervised -and -not $runsOurs) {
            $data.alreadyRunning = $true
            $data.pid = $ours.pid
            # launchd without a pid (between two KeepAlive starts) runs no daemon at this moment; it starts one once this one ended.
            $next = if ($service.pid) { "was started by hand next to the daemon of the $($service.kind) (PID $($service.pid)), which takes over when it ends" }
                    else { "was not started by the $($service.kind), which starts its own daemon once this one has ended" }
            Write-OctoDevStackResult $command $Json $false $data ("octo-devstack (PID $($ours.pid)) ${next}: " +
                'nothing was stopped or built. Stop the one started by hand first (Stop-OctoDevStackDaemon), then run -Restart -Rebuild.')
            return
        }
        if ($runsOurs) {
            $data.service = $service.kind
            $check = Get-OctoDevStackRestartCheck -Port $Port
            $data.restartSafe = $check.safe
            $data.blockers = @($check.blockers)
            $data.warnings = @($check.warnings)
            $data.version = $check.version
            $data.commit = $check.commit
            if ($check.available -and -not $check.safe -and -not $Force) {
                $data.alreadyRunning = $true
                $data.pid = $ours.pid
                $data.refused = $true
                Write-OctoDevStackResult $command $Json $false $data "Not restarted: octo-devstack (PID $($ours.pid)) is busy: $($check.blockers -join '; '). Wait for the builds (build_list) or pass -Force - they go on and the next daemon re-attaches to them."
                return
            }
            foreach ($warning in $data.warnings) { Write-Warning $warning }
            Write-OctoDevStackRestartNote -StatePath $statePath -ProcessId $ours.pid -By ("Start-OctoDevStackDaemon -Restart$(if ($Rebuild) { ' -Rebuild' }) through the $($service.kind)")
            try {
                if ($Rebuild) {
                    # The build replaces the binaries the daemon runs from: stop it through the service manager first.
                    Stop-OctoDevStackService -Service $service
                    $deadline = (Get-Date).AddSeconds($HealthTimeoutSeconds)
                    while ((Test-OctoDevStackProcessAlive -ProcessId $ours.pid) -and (Get-Date) -lt $deadline) { Start-Sleep -Milliseconds 500 }
                    if (Test-OctoDevStackProcessAlive -ProcessId $ours.pid) {
                        # Its binaries are still in use: no build. A service the stop unloaded is loaded again (its daemon
                        # waits for this one), so it is not left off.
                        if (-not (Get-OctoDevStackServiceState -Port $Port).supervised) { Start-OctoDevStackService -Service $service }
                        throw "octo-devstack (PID $($ours.pid)) did not end within $HealthTimeoutSeconds s of the stop; nothing was built."
                    }
                    if ($Json) { Invoke-Build -repositoryPath $repoPath -configuration Release -Json | Out-Null } else { Invoke-Build -repositoryPath $repoPath -configuration Release }
                    $buildFailed = ($LASTEXITCODE -ne 0 -or -not (Test-Path -LiteralPath $dll))
                    $data.built = -not $buildFailed
                    # Started again also after a failed build (from the binaries there are): the service must not stay off.
                    Start-OctoDevStackService -Service $service
                    if ($buildFailed) { throw "Invoke-Build -repositoryPath $repoPath -configuration Release failed (see $(Join-Path $repoPath 'Invoke-Build.log')); the service was started again from the binaries there are." }
                }
                else {
                    Restart-OctoDevStackService -Service $service
                }
            }
            catch {
                if (Test-OctoDevStackProcessAlive -ProcessId $ours.pid) { Remove-Item -LiteralPath (Join-Path $statePath 'restart-requested.json') -Force -ErrorAction SilentlyContinue }
                Write-OctoDevStackResult $command $Json $false $data "Not restarted through the $($service.kind): $($_.Exception.Message)"
                return
            }
            $health = Wait-OctoDevStackNewDaemon -Port $Port -PreviousPid $ours.pid -TimeoutSeconds $HealthTimeoutSeconds
            if (-not $health) {
                Write-OctoDevStackResult $command $Json $false $data "The $($service.kind) did not bring a new octo-devstack up on $url within $HealthTimeoutSeconds s; see $logPath."
                return
            }
            $data.pid = [int]$health.pid
            $data.version = $health.version
            $data.commit = $health.commit
            $data.started = $true
            $data.restarted = $true
            if (-not $Json) { Write-Host "octo-devstack restarted by the $($service.kind) (PID $($data.pid), version $($health.version) commit $($health.commit)) - MCP $url/mcp" -ForegroundColor Green }
            Write-OctoDevStackResult $command $Json $true $data $null
            return
        }
        # The stop asks the daemon first and refuses while builds run or wait (unless -Force).
        Write-OctoDevStackRestartNote -StatePath $statePath -ProcessId $ours.pid -By "Start-OctoDevStackDaemon -Restart$(if ($Rebuild) { ' -Rebuild' })"
        $stop = Stop-OctoDevStackDaemon -Port $Port -Force:$Force -Json -ErrorAction SilentlyContinue | ConvertFrom-Json
        $data.restartSafe = $stop.data.restartSafe
        $data.blockers = @($stop.data.blockers)
        $data.warnings = @($stop.data.warnings)
        if (-not $stop.data.success) {
            # Not stopped: the announcement must not explain a later crash of this run.
            Remove-Item -LiteralPath (Join-Path $statePath 'restart-requested.json') -Force -ErrorAction SilentlyContinue
            $data.alreadyRunning = $true
            $data.pid = $ours.pid
            $data.version = $stop.data.version
            $data.commit = $stop.data.commit
            if ($stop.data.refused) { $data.refused = $true }
            Write-OctoDevStackResult $command $Json $false $data "Not restarted: $($stop.data.error)"
            return
        }
        $stopped = $true
        $stoppedPid = $ours.pid
        $listeners = @()
        $ours = $null
    }
    if ($ours -or ($listeners.Count -eq 0 -and -not $stopped -and (Test-OctoDevStackHealth -Port $Port))) {
        $data.alreadyRunning = $true
        if ($ours) { $data.pid = $ours.pid }
        $health = Get-OctoDevStackHealth -Port $Port
        if ($health) { $data.version = $health.version; $data.commit = $health.commit }
        if ($Rebuild) {
            Write-OctoDevStackResult $command $Json $false $data "octo-devstack runs on $url from the binaries -Rebuild would replace. Pass -Restart with it (refused while builds run or wait), or stop the daemon first."
            return
        }
        if (-not $Json) { Write-Host "octo-devstack is already running on $url$(if ($ours) { " (PID $($ours.pid))" }) - MCP $url/mcp" -ForegroundColor Green }
        Write-OctoDevStackResult $command $Json $true $data $null
        return
    }
    if ($pathConflict) {
        # From here on something is waited for, built or started - from the service's checkout, not from -Path.
        Write-OctoDevStackResult $command $Json $false $data $pathConflict
        return
    }
    if ($listeners.Count -gt 0) {
        $who = ($listeners | ForEach-Object { "PID $($_.pid) ($($_.commandLine))" }) -join ', '
        Write-OctoDevStackResult $command $Json $false $data "Port $Port is in use by $who, which is not octo-devstack. Stop it or pass -Port."
        return
    }
    # Nothing listens, but a service manager runs octo-devstack (launchd between two of its starts, systemd while it comes
    # up, launchd's daemon taking over from one stopped above; AB#9377): its daemon is waited for, a second one is never
    # started next to it.
    $service = Get-OctoDevStackServiceState -Port $Port
    if ($service.supervised) {
        $data.service = $service.kind
        $health = Wait-OctoDevStackNewDaemon -Port $Port -PreviousPid $(if ($stopped) { $stoppedPid } else { 0 }) -TimeoutSeconds $HealthTimeoutSeconds
        if (-not $health) {
            Write-OctoDevStackResult $command $Json $false $data "The $($service.kind) runs octo-devstack, but nothing answers on $url within $HealthTimeoutSeconds s; see $logPath. No second daemon was started next to it."
            return
        }
        $data.alreadyRunning = -not $stopped
        $data.started = $stopped
        $data.restarted = $stopped
        $data.pid = [int]$health.pid
        $data.version = $health.version
        $data.commit = $health.commit
        if (-not $Json) { Write-Host "octo-devstack is running under the $($service.kind) on $url (PID $($data.pid))$(if ($stopped) { ' - it took over from the stopped one' }) - MCP $url/mcp" -ForegroundColor Green }
        Write-OctoDevStackResult $command $Json $true $data $null
        return
    }
    # Another daemon holds the state folder (on another port, or still starting - the logon task can come by then): a
    # start would only end at its daemon.lock, and on Windows its log redirection would first truncate that daemon's log.
    if (Test-OctoDevStackStateLocked -StatePath $statePath) {
        $data.stateLocked = $true
        Write-OctoDevStackResult $command $Json $false $data ("Another octo-devstack holds the state folder $statePath (daemon.lock): it runs on another port or is still starting. " +
            'Nothing was started or built. GET /api/daemon of it names its pid and url; a second daemon needs a state folder of its own (OCTO_DEVSTACK_STATE).')
        return
    }
    if (-not (Test-Path -LiteralPath (Join-Path $repoPath 'src'))) {
        Write-OctoDevStackResult $command $Json $false $data "No octo-devstack sources in $repoPath. The daemon is the folder devstack/ of octo-tools; pull octo-tools or pass -Path."
        return
    }
    if ($Rebuild -or -not (Test-Path -LiteralPath $dll)) {
        if ($Json) { Invoke-Build -repositoryPath $repoPath -configuration Release -Json | Out-Null } else { Invoke-Build -repositoryPath $repoPath -configuration Release }
        if ($LASTEXITCODE -ne 0 -or -not (Test-Path -LiteralPath $dll)) {
            Write-OctoDevStackResult $command $Json $false $data "Invoke-Build -repositoryPath $repoPath -configuration Release failed (see $(Join-Path $repoPath 'Invoke-Build.log'))."
            return
        }
        $data.built = $true
    }

    # An installed service that does not run (Linux: the unit after a stop; macOS: the agent not loaded) starts the daemon
    # (AB#9377): a daemon of our own would hold the state folder when the service starts its own at the next login.
    if (-not $Foreground -and $service.installed -and $service.kind -in @('launchAgent', 'systemdUser') -and (Test-OctoDevStackServiceManager -Kind $service.kind)) {
        $data.service = $service.kind
        try { Start-OctoDevStackService -Service $service }
        catch {
            Write-OctoDevStackResult $command $Json $false $data "Could not start the $($service.kind) $($service.path): $($_.Exception.Message)"
            return
        }
        $health = Wait-OctoDevStackNewDaemon -Port $Port -PreviousPid $(if ($stopped) { $stoppedPid } else { 0 }) -TimeoutSeconds $HealthTimeoutSeconds
        if (-not $health) {
            $last = Get-OctoDevStackLastLogLine -Paths @($logPath)
            Write-OctoDevStackResult $command $Json $false $data "The $($service.kind) was started, but nothing answers on $url within $HealthTimeoutSeconds s$(if ($last) { ": $last" }); see $logPath."
            return
        }
        $data.started = $true
        $data.restarted = $stopped
        $data.pid = [int]$health.pid
        $data.version = $health.version
        $data.commit = $health.commit
        if (-not $Json) { Write-Host "octo-devstack started by the $($service.kind) on $url (PID $($data.pid), version $($health.version) commit $($health.commit)) - MCP $url/mcp" -ForegroundColor Green }
        Write-OctoDevStackResult $command $Json $true $data $null
        return
    }

    # The daemon asks this octo-tools for the workspace (Get-OctoWorkspace, AB#9377): it inherits OCTO_TOOLS_PATH. Without
    # it, the daemon looks next to its own checkout, which -Path may have put somewhere else.
    $previousToolsPath = $env:OCTO_TOOLS_PATH
    $env:OCTO_TOOLS_PATH = Get-OctoDevStackToolsPath
    try {
        if ($Foreground) {
            Write-Host "octo-devstack in the foreground on $url (Ctrl+C stops it)" -ForegroundColor Cyan
            Push-Location $repoPath
            try { dotnet $dll --url $url }
            finally { Pop-Location }
            return
        }

        if (-not (Test-Path -LiteralPath $statePath)) { New-Item -ItemType Directory -Force -Path $statePath | Out-Null }
        $startError = $null
        if (Test-OctoDevStackWindows) {
            $errorLogPath = Join-Path $statePath 'daemon.err.log'
            Save-OctoDevStackPreviousLog -LogPath $logPath
            Save-OctoDevStackPreviousLog -LogPath $errorLogPath
            # The function quotes each argument itself (a path with blanks).
            try {
                $processId = Start-OctoDevStackDetachedWindows -WorkingDirectory $repoPath -LogPath $logPath -ErrorLogPath $errorLogPath `
                    -FilePath 'dotnet' -ArgumentList @($dll, '--url', $url)
            }
            catch { $processId = $null; $startError = $_.Exception.Message }
        }
        else {
            $processId = Start-OctoDevStackDetachedUnix -WorkingDirectory $repoPath -LogPath $logPath -Dll $dll -Url $url
        }
    }
    finally {
        $env:OCTO_TOOLS_PATH = $previousToolsPath
    }
    if (-not $processId) {
        $message = if ($startError) { "Could not start dotnet ${dll}: $startError" } else { "Could not start dotnet $dll; see $logPath." }
        Write-OctoDevStackResult $command $Json $false $data $message
        return
    }
    $data.pid = $processId

    $deadline = (Get-Date).AddSeconds($HealthTimeoutSeconds)
    while (-not (Test-OctoDevStackHealth -Port $Port)) {
        $alive = Test-OctoDevStackProcessAlive -ProcessId $processId
        if (-not $alive -or (Get-Date) -ge $deadline) {
            $why = if ($alive) { "does not answer after $HealthTimeoutSeconds s" } else { 'exited' }
            # What the daemon said last (a second daemon on the same state folder names the one that holds it).
            $last = Get-OctoDevStackLastLogLine -Paths @((Join-Path $statePath 'daemon.err.log'), $logPath)
            Write-OctoDevStackResult $command $Json $false $data "octo-devstack (PID $processId) $why$(if ($last) { ": $last" }); see $logPath."
            return
        }
        Start-Sleep -Milliseconds 500
    }
    $data.started = $true
    $data.restarted = $stopped
    $health = Get-OctoDevStackHealth -Port $Port
    if ($health) { $data.version = $health.version; $data.commit = $health.commit }
    if (-not $Json) {
        $what = if ($data.version) { ", version $($data.version)$(if ($data.commit) { " commit $($data.commit)" })" } else { '' }
        Write-Host "octo-devstack is running (PID $processId$what)$(if ($stopped) { ' - restarted' })" -ForegroundColor Green
        Write-Host "  MCP:         $url/mcp"
        Write-Host "  Status page: $url/"
        Write-Host "  Log:         $logPath"
    }
    Write-OctoDevStackResult $command $Json $true $data $null
}

function Stop-OctoDevStackDaemon {
    <#
    .SYNOPSIS
        Stops the octo-devstack daemon on the port; the stack services it started keep running and are adopted
        by the next start.

    .DESCRIPTION
        Only the process that listens on the port AND whose command line names octo-devstack.dll is stopped
        (lsof/ps on macOS/Linux, Get-NetTCPConnection/Win32_Process on Windows) - never by name. Another
        program on the port is refused. macOS/Linux: SIGTERM, SIGKILL after -TimeoutSeconds; Windows: CTRL_BREAK
        through the daemon's own helper (a clean shutdown with its STOP record), Stop-Process -Force after
        -TimeoutSeconds or when the helper refuses (an older daemon, a daemon that shares its console with a
        shell). "stopped" is reported only after the process is gone; -Json "graceful" says whether it shut down
        by itself.

        Before it stops anything it asks the daemon whether a restart is safe (GET /api/daemon, read-only):
        while a build runs or waits the stop is refused and the builds and their owners are named - other
        sessions poll them. -Force stops anyway (running builds go on, queued ones are restored, the next
        daemon re-attaches to them). Sessions that hold a stack lease are listed as a warning; they do not
        block. A daemon without that check (a version before AB#8812) is stopped with a warning.

        A daemon that the service of Install-OctoDevStackDaemonService runs (AB#9377): macOS refuses the stop - launchd
        (KeepAlive) would start it again at once; restart it with Start-OctoDevStackDaemon -Restart, remove it with
        Uninstall-OctoDevStackDaemonService. Linux stops the systemd unit (systemctl --user stop; it stays enabled for
        the next login). Windows stops it and warns that the logon task starts it again within 15 minutes. Only the
        service of -Port counts: a daemon on another port is stopped by its own signal, the service is left alone. So is
        a daemon started by hand while launchd's waits for the state folder (another pid): launchd's takes over.

    .PARAMETER Force
        Stop although builds run or wait.

    .PARAMETER Json
        { success, exitCode, stopped, pid, port, restartSafe, blockers, warnings, version, commit[, refused][, error] }.
        restartSafe is null when nothing ran or the daemon has no check; refused = true when the stop was
        refused because builds run or wait.
    #>
    [CmdletBinding()]
    param(
        [int]$Port = 5090,
        [int]$TimeoutSeconds = 15,
        [switch]$Force,
        [switch]$Json
    )

    $command = 'Stop-OctoDevStackDaemon'
    $data = @{ stopped = $false; graceful = $null; pid = $null; port = $Port; restartSafe = $null; blockers = @(); warnings = @(); version = $null; commit = $null }
    $listeners = @(Get-OctoDevStackListener -Port $Port)
    $target = @($listeners | Where-Object { Test-OctoDevStackCommandLine $_.commandLine }) | Select-Object -First 1
    if (-not $target) {
        if ($listeners.Count -gt 0) {
            $who = ($listeners | ForEach-Object { "PID $($_.pid) ($($_.commandLine))" }) -join ', '
            Write-OctoDevStackResult $command $Json $false $data "Port $Port is used by $who, not by octo-devstack; nothing stopped."
            return
        }
        if (-not $Json) { Write-Host "octo-devstack is not running on port $Port." -ForegroundColor DarkGray }
        Write-OctoDevStackResult $command $Json $true $data $null
        return
    }

    $data.pid = $target.pid
    $check = Get-OctoDevStackRestartCheck -Port $Port
    if ($check.available) {
        $data.restartSafe = $check.safe
        $data.blockers = @($check.blockers)
        $data.warnings = @($check.warnings)
        $data.version = $check.version
        $data.commit = $check.commit
        if (-not $check.safe -and -not $Force) {
            $data.refused = $true
            $why = if ($check.blockers.Count -gt 0) { $check.blockers -join '; ' } else { 'the daemon reports restart.safe = false' }
            Write-OctoDevStackResult $command $Json $false $data "octo-devstack (PID $($target.pid)) is busy, nothing stopped: $why. Wait for the builds (build_list) or pass -Force - they go on and the next daemon re-attaches to them."
            return
        }
        if (-not $check.safe) { Write-Warning "Stopping octo-devstack although it is busy (-Force): $($check.blockers -join '; ')" }
        foreach ($warning in $check.warnings) { Write-Warning $warning }
    }
    else {
        Write-Warning "octo-devstack on port $Port has no restart check (GET /api/daemon; a version before AB#8812, or it did not answer): it is stopped without knowing whether builds run."
    }

    # A daemon its service manager runs (AB#9377). launchd (KeepAlive) would start it again at once, so a stop is refused
    # there; systemd stops the unit, which stays enabled for the next login. A daemon started by hand while launchd's
    # waits for the state folder (another pid) is stopped by its own signal; launchd's takes over then.
    $service = Get-OctoDevStackServiceState -Port $Port
    $runsTarget = Test-OctoDevStackServiceRuns -Service $service -ProcessId $target.pid
    if ($runsTarget) { $data.service = $service.kind }
    elseif ($service.supervised) {
        $data.warnings = @($data.warnings) + $(if ($service.pid) {
                "The $($service.kind) runs octo-devstack PID $($service.pid), which waits for this one (PID $($target.pid), not started by it) and takes over when it has ended."
            }
            else {
                # launchd between two KeepAlive starts: no daemon of its own runs at this moment.
                "The $($service.kind) will start its daemon again once this one (PID $($target.pid), not started by it) has ended."
            })
    }
    if ($runsTarget -and $service.kind -eq 'launchAgent') {
        $data.refused = $true
        Write-OctoDevStackResult $command $Json $false $data ("octo-devstack (PID $($target.pid)) runs under launchd ($($service.path), KeepAlive): launchd would start it again at once, nothing stopped. " +
            'Restart it with Start-OctoDevStackDaemon -Restart; to stop it for good remove the service with Uninstall-OctoDevStackDaemonService.')
        return
    }
    if ($runsTarget -and $service.kind -eq 'systemdUser') {
        try { Stop-OctoDevStackService -Service $service }
        catch { Write-OctoDevStackResult $command $Json $false $data "Could not stop the systemd unit: $($_.Exception.Message)"; return }
        $deadline = (Get-Date).AddSeconds($TimeoutSeconds + 5)
        while ((Test-OctoDevStackProcessAlive -ProcessId $target.pid) -and (Get-Date) -lt $deadline) { Start-Sleep -Milliseconds 500 }
        if (Test-OctoDevStackProcessAlive -ProcessId $target.pid) {
            Write-OctoDevStackResult $command $Json $false $data "systemctl --user stop $script:ServiceName.service did not end octo-devstack (PID $($target.pid))."
            return
        }
        $data.stopped = $true
        # The unit's Result says how it ended: success = by itself on SIGTERM; timeout / signal = systemd had to kill it.
        # Unknown (no answer) stays null.
        $result = Get-OctoDevStackSystemdShow -Property 'Result'
        $data.graceful = if ($result -eq 'success') { $true } elseif ($result) { $false } else { $null }
        $data.warnings = @($data.warnings) + "The systemd unit stays enabled and starts octo-devstack again at the next login (Uninstall-OctoDevStackDaemonService removes it)."
        if (-not $Json) { Write-Host "octo-devstack stopped (systemd unit, PID $($target.pid)); the stack services keep running and are adopted by the next start." -ForegroundColor Green }
        Write-OctoDevStackResult $command $Json $true $data $null
        return
    }
    if ($service.installed -and $service.kind -eq 'scheduledTask') {
        $data.warnings = @($data.warnings) + "The logon task $($service.path) starts octo-devstack again within 15 minutes (Uninstall-OctoDevStackDaemonService removes it)."
    }
    try {
        if (Test-OctoDevStackWindows) {
            # The helper only from the octo-devstack checkout of this octo-tools (Test-OctoDevStackTrustedDll); any other dll the
            # command line names is not run - the daemon is ended with Stop-Process then.
            $dll = Get-OctoDevStackDllFromCommandLine $target.commandLine
            $data.graceful = [bool]($dll -and (Test-Path -LiteralPath $dll -PathType Leaf) -and (Test-OctoDevStackTrustedDll $dll) -and (Send-OctoDevStackCtrlBreak -ProcessId $target.pid -Dll $dll))
            if ($data.graceful) {
                $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
                while ((Test-OctoDevStackProcessAlive -ProcessId $target.pid) -and (Get-Date) -lt $deadline) { Start-Sleep -Milliseconds 500 }
            }
            if (-not $data.graceful -or (Test-OctoDevStackProcessAlive -ProcessId $target.pid)) {
                $data.graceful = $false
                Stop-Process -Id $target.pid -Force -ErrorAction Stop
            }
        }
        else {
            Send-OctoDevStackSignal -ProcessId $target.pid -Signal 'TERM'
            $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
            while ((Test-OctoDevStackProcessAlive -ProcessId $target.pid) -and (Get-Date) -lt $deadline) { Start-Sleep -Milliseconds 500 }
            $data.graceful = -not (Test-OctoDevStackProcessAlive -ProcessId $target.pid)
            if (-not $data.graceful) { Send-OctoDevStackSignal -ProcessId $target.pid -Signal 'KILL' }
        }
    }
    catch {
        Write-Verbose "Stopping PID $($target.pid): $($_.Exception.Message)"   # reported below if it is still alive
    }
    $deadline = (Get-Date).AddSeconds(5)
    while ((Test-OctoDevStackProcessAlive -ProcessId $target.pid) -and (Get-Date) -lt $deadline) { Start-Sleep -Milliseconds 200 }
    if (Test-OctoDevStackProcessAlive -ProcessId $target.pid) {
        Write-OctoDevStackResult $command $Json $false $data "Could not stop octo-devstack (PID $($target.pid))."
        return
    }
    $data.stopped = $true
    if (-not $Json) { Write-Host "octo-devstack stopped (PID $($target.pid)); the stack services keep running and are adopted by the next start." -ForegroundColor Green }
    Write-OctoDevStackResult $command $Json $true $data $null
}

# ---------------------------------------------------------------------------------------------------------
# Background service (AB#9377): the daemon starts at login on every OS. One wrapper per external effect, so the
# tests can mock them (the ScheduledTasks cmdlets exist on Windows only).
# ---------------------------------------------------------------------------------------------------------

$script:ServiceName = 'octo-devstack'
$script:WindowsTaskPath = '\OctoMesh\'

function Get-OctoDevStackServicePlatform {
    if ($IsWindows) { return 'windows' }
    if ($IsMacOS) { return 'macos' }
    return 'linux'
}

function Get-OctoDevStackSystemdUnitPath {
    $configHome = if ($env:XDG_CONFIG_HOME) { $env:XDG_CONFIG_HOME } else { Join-Path ([Environment]::GetFolderPath([Environment+SpecialFolder]::UserProfile)) '.config' }
    return Join-Path $configHome "systemd/user/$script:ServiceName.service"
}

function Get-OctoDevStackSystemdUnit([string]$RepoPath, [string]$Dll, [string]$Url, [string]$ToolsPath, [string]$Dotnet, [string]$StatePath, [string]$DotnetRoot) {
    # DotnetRoot: Get-OctoDevStackServiceDotnetRoot's answer, never the installing shell's DOTNET_ROOT; none = no line.
    # KillMode=process: a stop or restart of the unit ends the daemon only. The stack services it started are in the
    # unit's cgroup, and systemd's default (control-group) would kill them all; the next daemon adopts them instead,
    # like launchd's AbandonProcessGroup on macOS. Restart=on-failure: a crash restarts it, a stop (SIGTERM, exit 0) not.
    $lines = @(
        '[Unit]'
        'Description=octo-devstack - MCP daemon for the local OctoMesh dev stack'
        ''
        '[Service]'
        'Type=simple'
        "WorkingDirectory=$RepoPath"
        "ExecStart=`"$Dotnet`" `"$Dll`" --url $Url"
        "Environment=`"OCTO_TOOLS_PATH=$ToolsPath`""
        "Environment=`"PATH=$(Get-OctoDevStackServicePathValue)`""
        'Environment=DOTNET_CLI_TELEMETRY_OPTOUT=1'
        'Environment=OCTO_DEVSTACK_SERVICE=systemd'
    )
    if ($DotnetRoot) { $lines += "Environment=`"DOTNET_ROOT=$DotnetRoot`"" }
    # SuccessExitStatus=75: a daemon that finds its state folder held by another octo-devstack exits with 75 (its
    # daemon.lock): no failure, so Restart=on-failure does not start it again every 5 seconds while the other one runs.
    $lines += @(
        'KillMode=process'
        'Restart=on-failure'
        'RestartSec=5'
        'SuccessExitStatus=75'
        "StandardOutput=append:$StatePath/daemon.log"
        "StandardError=append:$StatePath/daemon.log"
        ''
        '[Install]'
        'WantedBy=default.target'
    )
    return ($lines -join "`n") + "`n"
}

function Invoke-OctoDevStackSystemctl([string[]]$Arguments) {
    $systemctl = Get-OctoDevStackNativeCommand 'systemctl'
    if (-not $systemctl) { throw 'systemctl is not installed: start the daemon in a terminal (Start-OctoDevStackDaemon) or with your own service manager.' }
    $output = & $systemctl --user @Arguments 2>&1
    if ($LASTEXITCODE -ne 0) { throw "systemctl --user $($Arguments -join ' ') failed: $(($output | Out-String).Trim())" }
}

function Get-OctoDevStackSystemdActive {
    # `systemctl --user is-active` answers with a non-zero exit code for every state but active: not an error here.
    $systemctl = Get-OctoDevStackNativeCommand 'systemctl'
    if (-not $systemctl) { return $false }
    $output = & $systemctl --user is-active "$script:ServiceName.service" 2>$null
    return ((@($output) -join '').Trim() -eq 'active')
}

function Get-OctoDevStackSystemdShow([string]$Property) {
    # One property of the unit (`systemctl --user show -p <Property> --value`: MainPID, Result, ...); $null when systemctl
    # is not there or does not answer.
    $systemctl = Get-OctoDevStackNativeCommand 'systemctl'
    if (-not $systemctl) { return $null }
    $output = & $systemctl --user show -p $Property --value "$script:ServiceName.service" 2>$null
    if ($LASTEXITCODE -ne 0) { return $null }
    $value = (@($output) -join '').Trim()
    if ($value) { return $value }
    return $null
}

function Test-OctoDevStackSystemdUserManager {
    # Whether the user's systemd manager answers: a unit file and systemctl are not enough - in a container, over SSH
    # without a user session or in WSL without systemd `systemctl --user` fails.
    $systemctl = Get-OctoDevStackNativeCommand 'systemctl'
    if (-not $systemctl) { return $false }
    & $systemctl --user show-environment *> $null
    return ($LASTEXITCODE -eq 0)
}

function Get-OctoDevStackLaunchAgentLabel { return "io.meshmakers.$script:ServiceName" }

function Get-OctoDevStackLaunchAgentPath {
    $home_ = [Environment]::GetFolderPath([Environment+SpecialFolder]::UserProfile)
    return Join-Path $home_ "Library/LaunchAgents/$(Get-OctoDevStackLaunchAgentLabel).plist"
}

function Get-OctoDevStackLaunchdDomain {
    # The user's GUI domain (gui/<uid>), where a LaunchAgent of the logged-on user lives.
    $id = Get-OctoDevStackNativeCommand 'id'
    return "gui/$((& $id -u).Trim())"
}

function Invoke-OctoDevStackLaunchctl([string[]]$Arguments, [switch]$AllowFailure) {
    # { exitCode, output }. -AllowFailure: a non-zero exit is an answer (print of a service that is not loaded), not an error.
    $launchctl = Get-OctoDevStackNativeCommand 'launchctl'
    if (-not $launchctl) { throw 'launchctl is not available: a LaunchAgent exists on macOS only.' }
    $output = & $launchctl @Arguments 2>&1
    $exitCode = $LASTEXITCODE
    $text = ($output | Out-String).Trim()
    if ($exitCode -ne 0 -and -not $AllowFailure) { throw "launchctl $($Arguments -join ' ') failed ($exitCode): $text" }
    return [pscustomobject]@{ exitCode = $exitCode; output = $text }
}

function Get-OctoDevStackLaunchAgentPlist([string]$Label, [string]$RepoPath, [string]$Dll, [string]$Url, [string]$ToolsPath, [string]$Dotnet, [string]$StatePath, [string]$PathValue, [string]$DotnetRoot) {
    # KeepAlive: launchd starts the daemon again whenever it exits. AbandonProcessGroup: stopping or restarting it never
    # ends the stack services it started (they are in its process group); the next daemon adopts them. Every value is
    # XML-escaped: a folder may hold '&' or '<'. OCTO_DEVSTACK_SERVICE=launchd: a daemon of launchd that finds its state
    # folder held by another octo-devstack waits for it instead of exiting (KeepAlive would start it again every 10 s).
    $e = { param([string]$value) [Security.SecurityElement]::Escape($value) }
    $log = & $e (Join-Path $StatePath 'daemon.log')
    $environment = [ordered]@{ PATH = $PathValue; HOME = [Environment]::GetFolderPath([Environment+SpecialFolder]::UserProfile); DOTNET_CLI_TELEMETRY_OPTOUT = '1'; OCTO_TOOLS_PATH = $ToolsPath; OCTO_DEVSTACK_SERVICE = 'launchd' }
    # DotnetRoot: Get-OctoDevStackServiceDotnetRoot's answer, never the installing shell's DOTNET_ROOT.
    if ($DotnetRoot) { $environment.DOTNET_ROOT = $DotnetRoot }
    $variables = ($environment.GetEnumerator() | ForEach-Object { "    <key>$($_.Key)</key><string>$(& $e $_.Value)</string>" }) -join "`n"
    return @"
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>$(& $e $Label)</string>
  <key>ProgramArguments</key>
  <array>
    <string>$(& $e $Dotnet)</string>
    <string>$(& $e $Dll)</string>
    <string>--url</string>
    <string>$(& $e $Url)</string>
  </array>
  <key>WorkingDirectory</key><string>$(& $e $RepoPath)</string>
  <key>EnvironmentVariables</key>
  <dict>
$variables
  </dict>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><true/>
  <key>AbandonProcessGroup</key><true/>
  <key>StandardOutPath</key><string>$log</string>
  <key>StandardErrorPath</key><string>$log</string>
</dict>
</plist>
"@.Replace("`r`n", "`n") + "`n"
}

function Resolve-OctoDevStackLinkedFolder([string]$Folder) {
    # The folder with every symbolic link on its way resolved (fnm's per-shell folder is a link to a node version).
    $current = $Folder
    $rest = @()
    while ($current -and $current -ne [IO.Path]::GetPathRoot($current)) {
        $item = Get-Item -LiteralPath $current -Force -ErrorAction SilentlyContinue
        if ($item -and $item.LinkTarget) {
            $target = $item.ResolveLinkTarget($true)
            if (-not $target) { return $Folder }
            $resolved = $target.FullName
            foreach ($part in $rest) { $resolved = Join-Path $resolved $part }
            return $resolved
        }
        $rest = @((Split-Path -Leaf $current)) + $rest
        $current = Split-Path -Parent $current
    }
    return $Folder
}

function Get-OctoDevStackServiceStablePath([string]$Path) {
    # A path for a service definition that survives an upgrade of the package it lies in: a versioned Homebrew
    # keg path (<prefix>/Cellar/<formula>/<version>/<rest>) becomes the stable link <prefix>/opt/<formula>/<rest>, which
    # Homebrew moves to the new version on every upgrade. $null when the path is a keg path whose stable link does not
    # exist (the definition must not name a version folder the next `brew upgrade` deletes). Any other path is returned as it is.
    if (-not $Path) { return $Path }
    $match = [regex]::Match($Path, '^(?<prefix>.+?)[\\/]Cellar[\\/](?<formula>[^\\/]+)[\\/][^\\/]+(?<rest>[\\/].*)?$')
    if (-not $match.Success) { return $Path }
    $stable = Join-Path (Join-Path $match.Groups['prefix'].Value 'opt') $match.Groups['formula'].Value
    if ($match.Groups['rest'].Success -and $match.Groups['rest'].Value.Trim('/', '\')) { $stable = Join-Path $stable $match.Groups['rest'].Value.Trim('/', '\') }
    if (Test-Path -LiteralPath $stable -ErrorAction SilentlyContinue) { return [IO.Path]::TrimEndingDirectorySeparator($stable) }
    return $null
}

function Get-OctoDevStackServicePathValue([string]$PathValue = $env:PATH) {
    # PATH for a service the OS starts later (LaunchAgent, systemd unit), from the PATH of the shell that installs it:
    # without duplicates, '~' expanded (launchd and systemd do not), only folders that exist, a folder of this shell
    # session only (fnm's fnm_multishells/<id>, removed when the shell ends) replaced by the folder it links to, and a
    # versioned Homebrew keg folder (Cellar/<formula>/<version>/...) replaced by its stable opt link, or left out when
    # there is none (a pwsh upgrade had deleted the Cellar folder a plist still named).
    $separator = [IO.Path]::PathSeparator
    $home_ = [Environment]::GetFolderPath([Environment+SpecialFolder]::UserProfile)
    $result = [System.Collections.Generic.List[string]]::new()
    foreach ($entry in @($PathValue -split [regex]::Escape([string]$separator))) {
        $folder = $entry.Trim()
        if (-not $folder) { continue }
        if ($folder -eq '~') { $folder = $home_ }
        elseif ($folder.StartsWith('~/')) { $folder = Join-Path $home_ $folder.Substring(2) }
        if (-not (Test-Path -LiteralPath $folder -PathType Container -ErrorAction SilentlyContinue)) { continue }   # also a folder this user may not read
        if ($folder -match '[\\/]fnm_multishells[\\/]') { $folder = Resolve-OctoDevStackLinkedFolder $folder }
        $folder = Get-OctoDevStackServiceStablePath $folder
        if (-not $folder) { continue }
        $folder = [IO.Path]::TrimEndingDirectorySeparator($folder)
        if (-not $result.Contains($folder)) { $result.Add($folder) }
    }
    return $result -join $separator
}

function Get-OctoDevStackDaemonRuntime([string]$Dll) {
    # The Microsoft.NETCore.App version the daemon's runtimeconfig.json asks for ([version], e.g. 10.0.0); $null when the
    # file is missing or names none.
    if (-not $Dll) { return $null }
    $config = [IO.Path]::ChangeExtension($Dll, '.runtimeconfig.json')
    if (-not (Test-Path -LiteralPath $config -PathType Leaf)) { return $null }
    try {
        $options = (Get-Content -LiteralPath $config -Raw -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop).runtimeOptions
        foreach ($framework in @($options.framework) + @($options.frameworks)) {
            if ($framework -and $framework.name -eq 'Microsoft.NETCore.App' -and $framework.version) {
                $version = $null
                if ([version]::TryParse(($framework.version -replace '-.*$', ''), [ref]$version)) { return $version }
            }
        }
    }
    catch { Write-Verbose "Reading $($config): $($_.Exception.Message)" }
    return $null
}

function Get-OctoDevStackRootRuntime([string]$Root, [version]$Runtime) {
    # The newest Microsoft.NETCore.App runtime in a .NET root that can run a program built for $Runtime (same major, at
    # least that version; every version when $Runtime is $null), as [version]; $null when the root holds none.
    if (-not $Root) { return $null }
    $shared = Join-Path $Root 'shared/Microsoft.NETCore.App'
    if (-not (Test-Path -LiteralPath $shared -PathType Container -ErrorAction SilentlyContinue)) { return $null }
    $best = $null
    foreach ($folder in @(Get-ChildItem -LiteralPath $shared -Directory -ErrorAction SilentlyContinue)) {
        $version = $null
        if (-not [version]::TryParse(($folder.Name -replace '-.*$', ''), [ref]$version)) { continue }
        if ($Runtime -and ($version.Major -ne $Runtime.Major -or $version -lt $Runtime)) { continue }
        if (-not $best -or $version -gt $best) { $best = $version }
    }
    return $best
}

function Get-OctoDevStackDotnetOwnRoots([string]$Dotnet) {
    # The .NET roots the dotnet a service starts uses by itself: the folder of the executable with every link followed
    # (the muxer takes its runtimes from there), and for a wrapper script such as Homebrew's bin/dotnet (it execs
    # ../libexec/dotnet with its own DOTNET_ROOT) the libexec folder next to it.
    if (-not $Dotnet -or -not (Test-Path -LiteralPath $Dotnet -PathType Leaf -ErrorAction SilentlyContinue)) { return @() }
    $file = Get-Item -LiteralPath $Dotnet -Force
    if ($file.LinkTarget) { $target = $file.ResolveLinkTarget($true); if ($target) { $file = Get-Item -LiteralPath $target.FullName -Force } }
    $folder = Split-Path -Parent $file.FullName
    return @($folder, (Join-Path (Split-Path -Parent $folder) 'libexec'))
}

function Get-OctoDevStackServiceDotnet {
    # The dotnet a service definition starts the daemon with: the one on PATH, as a stable path. Throws when
    # there is none, or when it lies in a versioned Homebrew keg folder without an opt link.
    $native = Get-OctoDevStackNativeCommand 'dotnet'
    if (-not $native) { throw 'dotnet is not on PATH.' }
    $dotnet = Get-OctoDevStackServiceStablePath $native
    if (-not $dotnet) { throw "dotnet on PATH ($native) lies in a versioned Homebrew folder without an opt link: put <prefix>/opt/<formula>/bin or <prefix>/bin on PATH first." }
    return $dotnet
}

function Get-OctoDevStackServiceDotnetRoot {
    <#
        The DOTNET_ROOT a service definition sets for the daemon, never the installing shell's value as it is:
        - left out ($null) when the dotnet that starts the daemon finds a runtime the daemon targets by itself;
        - else the root among the shell's DOTNET_ROOT and the usual install locations that has the newest runtime the
          daemon targets (same major as its runtimeconfig.json, at least that version), as a stable path (a Homebrew keg
          path becomes its opt link);
        - $null when no root has one.
        A DOTNET_ROOT of another major (dotnet@10 while pwsh runs on .NET 11) or of a versioned keg folder never reaches
        the plist or unit this way.
    #>
    param(
        [string]$Dotnet,
        [string]$Dll,
        [AllowEmptyString()] [AllowNull()] [string]$ShellDotnetRoot = $env:DOTNET_ROOT,
        [string[]]$CandidateRoots = @(
            '/opt/homebrew/opt/dotnet/libexec', '/usr/local/opt/dotnet/libexec', '/usr/local/share/dotnet', '/usr/share/dotnet',
            '/usr/lib/dotnet', (Join-Path ([Environment]::GetFolderPath([Environment+SpecialFolder]::UserProfile)) '.dotnet'))
    )
    $runtime = Get-OctoDevStackDaemonRuntime $Dll
    foreach ($own in @(Get-OctoDevStackDotnetOwnRoots $Dotnet)) {
        if (Get-OctoDevStackRootRuntime -Root $own -Runtime $runtime) { return $null }
    }
    $best = $null
    $bestVersion = $null
    foreach ($candidate in @(@($ShellDotnetRoot) + $CandidateRoots)) {
        if (-not $candidate) { continue }
        $root = Get-OctoDevStackServiceStablePath ([IO.Path]::TrimEndingDirectorySeparator($candidate))
        if (-not $root) { continue }
        $version = Get-OctoDevStackRootRuntime -Root $root -Runtime $runtime
        if ($version -and (-not $bestVersion -or $version -gt $bestVersion)) { $best = $root; $bestVersion = $version }
    }
    return $best
}

function Get-OctoDevStackServicePort([string]$Definition) {
    # The port of the daemon a service definition starts: `--url <url>` of a systemd unit, a plist or `launchctl print`,
    # `-Port <n>` of the logon task's command. $null when it names none (a plist of the removed install-launchagent.sh).
    foreach ($pattern in '--url(?:\s*</string>\s*<string>|\s+)\s*https?://[^\s<"'']*?:(\d+)', '-Port\s+(\d+)') {
        $match = [regex]::Match($Definition, $pattern)
        if ($match.Success) { return [int]$match.Groups[1].Value }
    }
    return $null
}

function Get-OctoDevStackServiceRepoPath([string]$Definition) {
    # The octo-devstack checkout a service definition launches: WorkingDirectory= of a unit, <key>WorkingDirectory</key> of a
    # plist (XML-unescaped), -Path '<folder>' of the logon task's command. $null when it names none.
    $unit = [regex]::Match($Definition, '(?m)^WorkingDirectory=(.+?)\s*$')
    if ($unit.Success) { return $unit.Groups[1].Value }
    $plist = [regex]::Match($Definition, '<key>WorkingDirectory</key>\s*<string>([^<]*)</string>')
    if ($plist.Success) { return [System.Net.WebUtility]::HtmlDecode($plist.Groups[1].Value) }
    $task = [regex]::Match($Definition, "-Path '((?:[^']|'')*)'")
    if ($task.Success) { return $task.Groups[1].Value.Replace("''", "'") }
    return $null
}

function Get-OctoDevStackServiceState([int]$Port = 5090) {
    # The background service Install-OctoDevStackDaemonService set up on this OS for the daemon on -Port: { platform, kind,
    # path, installed, supervised (the service manager runs the daemon now and starts it again when it exits), pid, port
    # (the port of the service's daemon, $null when its definition names none) }. A service of another port is neither
    # installed nor supervised here: a development or test daemon on its own port is started and stopped like one without
    # a service, and the service's daemon is left alone. A definition without a port counts for every port.
    # repoPath: the octo-devstack checkout the service launches (WorkingDirectory of the unit or plist, -Path of the task).
    $platform = Get-OctoDevStackServicePlatform
    $state = [pscustomobject]@{ platform = $platform; kind = $null; path = $null; installed = $false; supervised = $false; pid = $null; port = $null; repoPath = $null }
    $definition = ''
    switch ($platform) {
        'macos' {
            $state.kind = 'launchAgent'
            $state.path = Get-OctoDevStackLaunchAgentPath
            $state.installed = Test-Path -LiteralPath $state.path
            $print = Invoke-OctoDevStackLaunchctl @('print', "$(Get-OctoDevStackLaunchdDomain)/$(Get-OctoDevStackLaunchAgentLabel)") -AllowFailure
            if ($print.exitCode -eq 0) {
                $state.supervised = $true   # loaded with KeepAlive: launchd restarts it at once
                $match = [regex]::Match($print.output, '(?m)^\s*pid = (\d+)')
                if ($match.Success) { $state.pid = [int]$match.Groups[1].Value }
                $definition = $print.output   # what launchd runs, also when the plist changed since it was loaded
            }
            if ($state.installed) { $definition += "`n" + (Get-Content -LiteralPath $state.path -Raw -ErrorAction SilentlyContinue) }
        }
        'linux' {
            $state.kind = 'systemdUser'
            $state.path = Get-OctoDevStackSystemdUnitPath
            $state.installed = Test-Path -LiteralPath $state.path
            if ($state.installed) {
                $state.supervised = [bool](Get-OctoDevStackSystemdActive)
                if ($state.supervised) {
                    $mainPid = Get-OctoDevStackSystemdShow -Property 'MainPID'
                    if ($mainPid -match '^\d+$' -and [int]$mainPid -gt 0) { $state.pid = [int]$mainPid }
                }
                $definition = Get-Content -LiteralPath $state.path -Raw -ErrorAction SilentlyContinue
            }
        }
        'windows' {
            # The logon task starts the daemon every 15 minutes when it is gone; it does not run it, so it supervises nothing.
            $state.kind = 'scheduledTask'
            $state.path = "$($script:WindowsTaskPath)$($script:ServiceName)"
            $arguments = Get-OctoDevStackLogonTaskArguments -TaskName $script:ServiceName
            $state.installed = $null -ne $arguments
            $definition = $arguments
        }
    }
    $state.port = Get-OctoDevStackServicePort ([string]$definition)
    $state.repoPath = Get-OctoDevStackServiceRepoPath ([string]$definition)
    if ($null -ne $state.port -and $state.port -ne $Port) {
        $state.installed = $false
        $state.supervised = $false
        $state.pid = $null
    }
    return $state
}

function Write-OctoDevStackRestartNote([string]$StatePath, [int]$ProcessId, [string]$By) {
    # Announces a restart to the daemon's history (restart-requested.json, read once by the next start): a run its service
    # manager ends before it wrote its own stop record (launchd's exit timeout, kickstart -k) is then recorded as a stop with
    # trigger restart, not as lost. Never fails the restart.
    if (-not $ProcessId) { return }
    try {
        if (-not (Test-Path -LiteralPath $StatePath)) { New-Item -ItemType Directory -Force -Path $StatePath -ErrorAction Stop | Out-Null }
        $note = [ordered]@{ pid = [int]$ProcessId; at = (Get-Date).ToString('o'); by = $By }
        Set-Content -LiteralPath (Join-Path $StatePath 'restart-requested.json') -Value ($note | ConvertTo-Json -Compress) -NoNewline -ErrorAction Stop
    }
    catch { Write-Warning "The restart was not announced to the daemon's history ($($_.Exception.Message)); it may read as lost." }
}

function Restart-OctoDevStackService($Service) {
    # The service manager restarts the daemon (a second daemon of our own would race its KeepAlive/Restart for the port).
    if ($Service.kind -eq 'launchAgent') { Invoke-OctoDevStackLaunchctl @('kickstart', '-k', "$(Get-OctoDevStackLaunchdDomain)/$(Get-OctoDevStackLaunchAgentLabel)") | Out-Null }
    else { Invoke-OctoDevStackSystemctl @('restart', "$script:ServiceName.service") }
}

function Stop-OctoDevStackService($Service) {
    # Ends the daemon through its service manager and keeps it from coming back until Start-OctoDevStackService. launchd: a
    # bootout of a job that is not loaded is fine (nothing to stop); one that leaves the job loaded throws.
    if ($Service.kind -eq 'launchAgent') {
        $target = "$(Get-OctoDevStackLaunchdDomain)/$(Get-OctoDevStackLaunchAgentLabel)"
        $bootout = Invoke-OctoDevStackLaunchctl @('bootout', $target) -AllowFailure
        if ($bootout.exitCode -ne 0 -and (Invoke-OctoDevStackLaunchctl @('print', $target) -AllowFailure).exitCode -eq 0) {
            throw "launchctl bootout $target failed ($($bootout.exitCode)) and the job is still loaded: $($bootout.output)"
        }
    }
    else { Invoke-OctoDevStackSystemctl @('stop', "$script:ServiceName.service") }
}

function Start-OctoDevStackService($Service) {
    if ($Service.kind -eq 'launchAgent') { Invoke-OctoDevStackLaunchctl @('bootstrap', (Get-OctoDevStackLaunchdDomain), $Service.path) | Out-Null }
    else { Invoke-OctoDevStackSystemctl @('start', "$script:ServiceName.service") }
}

function Test-OctoDevStackServiceRuns($Service, $ProcessId) {
    # Whether the service manager runs the daemon with this pid. A pid the manager names (launchd's job pid, systemd's
    # MainPID) must be the listener's: launchd runs another pid when a daemon was started by hand while the agent was not
    # loaded (launchd's own then waits for the state folder and takes over when the other one has ended). launchd names a
    # pid whenever its job runs, so a job without one sits between two starts and the listener is not its daemon. An active
    # systemd unit without a MainPID (an older systemd) is the daemon of its state folder - a second one exits with 75.
    if (-not $Service.supervised) { return $false }
    if ($Service.pid) { return ($ProcessId -and [int]$Service.pid -eq [int]$ProcessId) }
    return ($Service.kind -ne 'launchAgent')
}

function Test-OctoDevStackServiceManager([string]$Kind) {
    # Whether the service manager of an installed service can be reached: a unit file without systemctl (WSL without
    # systemd) or without a user manager that answers cannot be started; the daemon is started by hand then.
    if ($Kind -eq 'systemdUser') { return [bool](Test-OctoDevStackSystemdUserManager) }
    return $true
}

function Get-OctoDevStackLastLogLine([string[]]$Paths) {
    # The last non-empty line of the first of these logs that has one (what a daemon that ended said last), without its
    # closing period: it goes into a sentence of the caller.
    foreach ($path in $Paths) {
        if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { continue }
        $line = @(Get-Content -LiteralPath $path -Tail 5 -ErrorAction SilentlyContinue | Where-Object { $_.Trim() }) | Select-Object -Last 1
        if ($line) { return $line.Trim().TrimEnd('.') }
    }
    return $null
}

function Wait-OctoDevStackNewDaemon([int]$Port, $PreviousPid, [int]$TimeoutSeconds) {
    # The /health of a daemon that is not $PreviousPid, $null after the timeout.
    $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
    do {
        $health = Get-OctoDevStackHealth -Port $Port
        if ($health -and $health.pid -and [int]$health.pid -ne [int]$PreviousPid) { return $health }
        Start-Sleep -Milliseconds 500
    } while ((Get-Date) -lt $deadline)
    return $null
}

function Get-OctoDevStackWindowsTaskCommand([string]$ToolsPath, [string]$RepoPath, [int]$Port) {
    # pwsh with the octo-tools profile running Start-OctoDevStackDaemon: it does nothing while the daemon answers,
    # builds a missing Release build and starts the daemon hidden (it outlives the task's pwsh).
    $profilePath = (Join-Path $ToolsPath 'modules/profile.ps1').Replace("'", "''")
    $repo = $RepoPath.Replace("'", "''")
    $script = ". '$profilePath' *> `$null; Start-OctoDevStackDaemon -Path '$repo' -Port $Port *> `$null"
    return [pscustomobject]@{ Execute = 'pwsh.exe'; Arguments = "-NoLogo -NoProfile -NonInteractive -WindowStyle Hidden -Command `"$script`"" }
}

function Register-OctoDevStackLogonTask([string]$TaskName, [string]$Execute, [string]$Arguments, [string]$WorkingDirectory) {
    $user = "$([Environment]::UserDomainName)\$([Environment]::UserName)"
    $action = New-ScheduledTaskAction -Execute $Execute -Argument $Arguments -WorkingDirectory $WorkingDirectory
    $trigger = New-ScheduledTaskTrigger -AtLogOn -User $user
    # Again every 15 minutes while the user is logged on: starts the daemon after a crash, does nothing otherwise.
    $trigger.Repetition = (New-ScheduledTaskTrigger -Once -At (Get-Date) -RepetitionInterval (New-TimeSpan -Minutes 15)).Repetition
    $settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -StartWhenAvailable -MultipleInstances IgnoreNew -ExecutionTimeLimit (New-TimeSpan -Minutes 30)
    $principal = New-ScheduledTaskPrincipal -UserId $user -LogonType Interactive -RunLevel Limited
    Register-ScheduledTask -TaskName $TaskName -TaskPath $script:WindowsTaskPath -Action $action -Trigger $trigger -Settings $settings -Principal $principal `
        -Description 'Starts the octo-devstack daemon (local OctoMesh dev stack, MCP on 127.0.0.1) at logon and after a crash. Install-OctoDevStackDaemonService (octo-tools).' -Force | Out-Null
}

function Get-OctoDevStackLogonTaskArguments([string]$TaskName) {
    # The arguments of the logon task's action (they name the port), $null when there is no such task.
    if (-not (Get-Command Get-ScheduledTask -ErrorAction SilentlyContinue)) { return $null }
    $task = Get-ScheduledTask -TaskName $TaskName -TaskPath $script:WindowsTaskPath -ErrorAction SilentlyContinue
    if (-not $task) { return $null }
    return [string](@($task.Actions)[0].Arguments)
}

function Unregister-OctoDevStackLogonTask([string]$TaskName) {
    $task = Get-ScheduledTask -TaskName $TaskName -TaskPath $script:WindowsTaskPath -ErrorAction SilentlyContinue
    if (-not $task) { return $false }
    Unregister-ScheduledTask -TaskName $TaskName -TaskPath $script:WindowsTaskPath -Confirm:$false
    return $true
}

function Install-OctoDevStackDaemonService {
    <#
    .SYNOPSIS
        Starts the octo-devstack daemon at login (and after a crash) on Windows, Linux and macOS (AB#9377).

    .DESCRIPTION
        - Windows: a scheduled task (\OctoMesh\octo-devstack) of the current user at logon, repeated every 15 minutes,
          that runs Start-OctoDevStackDaemon with the octo-tools profile (it does nothing while the daemon answers).
        - Linux: a systemd user unit (~/.config/systemd/user/octo-devstack.service, or below $XDG_CONFIG_HOME) with
          KillMode=process - stopping or restarting the unit never ends the stack services - and Restart=on-failure.
          The daemon then runs under systemd: restart it with `systemctl --user restart octo-devstack`. To keep it
          running without a login session: `loginctl enable-linger`.
        - macOS: a LaunchAgent (~/Library/LaunchAgents/io.meshmakers.octo-devstack.plist, loaded with launchctl bootstrap)
          with KeepAlive and AbandonProcessGroup - stopping or restarting it never ends the stack services.
        Every variant passes OCTO_TOOLS_PATH (this octo-tools checkout) to the daemon; systemd and launchd get the PATH of
        this shell without duplicates, missing folders and folders of this shell session (fnm_multishells: the folder they
        link to). A missing Release build is built
        first. A daemon that already runs on the port is left alone: on Linux the unit is only enabled (it takes over at
        the next login), on macOS the install is refused (launchd would start a second one at once) - stop it first.
        Register the MCP server in Claude Code once: `claude mcp add --transport http --scope user octo-devstack http://127.0.0.1:<Port>/mcp`.

    .PARAMETER NoStart
        Register only; start nothing now.

    .PARAMETER Json
        { success, exitCode, platform, kind (scheduledTask|systemdUser|launchAgent), name, path, started, alreadyRunning, mcpUrl, built[, error] }
    #>
    [CmdletBinding()]
    param(
        [string]$Path,
        [int]$Port = 5090,
        [switch]$NoStart,
        [int]$HealthTimeoutSeconds = 30,
        [switch]$Json
    )

    $command = 'Install-OctoDevStackDaemonService'
    $platform = Get-OctoDevStackServicePlatform
    $repoPath = if ([string]::IsNullOrWhiteSpace($Path)) { Get-OctoDevStackDefaultPath } else { $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Path) }
    $dll = Join-Path $repoPath $script:DllRelativePath
    $url = "http://127.0.0.1:$Port"
    $toolsPath = Get-OctoDevStackToolsPath
    $statePath = Get-OctoDevStackStatePath
    $data = @{ platform = $platform; kind = $null; name = $script:ServiceName; path = $null; started = $false; alreadyRunning = $false; mcpUrl = "$url/mcp"; built = $false }

    if (-not (Test-Path -LiteralPath (Join-Path $repoPath 'src'))) {
        Write-OctoDevStackResult $command $Json $false $data "No octo-devstack sources in $repoPath. The daemon is the folder devstack/ of octo-tools; pull octo-tools or pass -Path."
        return
    }
    if (-not (Test-Path -LiteralPath $dll)) {
        if ($Json) { Invoke-Build -repositoryPath $repoPath -configuration Release -Json | Out-Null } else { Invoke-Build -repositoryPath $repoPath -configuration Release }
        if ($LASTEXITCODE -ne 0 -or -not (Test-Path -LiteralPath $dll)) {
            Write-OctoDevStackResult $command $Json $false $data "Invoke-Build -repositoryPath $repoPath -configuration Release failed (see $(Join-Path $repoPath 'Invoke-Build.log'))."
            return
        }
        $data.built = $true
    }
    $data.alreadyRunning = [bool](Test-OctoDevStackHealth -Port $Port)

    try {
        switch ($platform) {
            'windows' {
                $data.kind = 'scheduledTask'
                $data.path = "$($script:WindowsTaskPath)$($script:ServiceName)"
                $task = Get-OctoDevStackWindowsTaskCommand -ToolsPath $toolsPath -RepoPath $repoPath -Port $Port
                Register-OctoDevStackLogonTask -TaskName $script:ServiceName -Execute $task.Execute -Arguments $task.Arguments -WorkingDirectory $toolsPath
                if (-not $NoStart -and -not $data.alreadyRunning) {
                    $start = Start-OctoDevStackDaemon -Path $repoPath -Port $Port -Json | ConvertFrom-Json
                    if (-not $start.data.success) { throw "the task is registered, but the daemon did not start: $($start.data.error)" }
                    $data.started = $true
                }
            }
            'linux' {
                $data.kind = 'systemdUser'
                $unitPath = Get-OctoDevStackSystemdUnitPath
                $data.path = $unitPath
                $dotnet = Get-OctoDevStackServiceDotnet
                if (-not (Test-Path -LiteralPath $statePath)) { New-Item -ItemType Directory -Force -Path $statePath -ErrorAction Stop | Out-Null }
                New-Item -ItemType Directory -Force -Path (Split-Path -Parent $unitPath) -ErrorAction Stop | Out-Null
                Set-Content -LiteralPath $unitPath -Value (Get-OctoDevStackSystemdUnit -RepoPath $repoPath -Dll $dll -Url $url -ToolsPath $toolsPath -Dotnet $dotnet -StatePath $statePath `
                    -DotnetRoot (Get-OctoDevStackServiceDotnetRoot -Dotnet $dotnet -Dll $dll)) -NoNewline -ErrorAction Stop
                Invoke-OctoDevStackSystemctl @('daemon-reload')
                if ($NoStart -or $data.alreadyRunning) {
                    Invoke-OctoDevStackSystemctl @('enable', "$script:ServiceName.service")
                }
                else {
                    Invoke-OctoDevStackSystemctl @('enable', '--now', "$script:ServiceName.service")
                    # Type=simple: systemd reports the start before the daemon is up - started means it answers.
                    if (-not (Wait-OctoDevStackNewDaemon -Port $Port -PreviousPid 0 -TimeoutSeconds $HealthTimeoutSeconds)) {
                        throw "the unit is enabled and started, but octo-devstack does not answer on $url within $HealthTimeoutSeconds s; see $(Join-Path $statePath 'daemon.log') and systemctl --user status $script:ServiceName"
                    }
                    $data.started = $true
                }
            }
            'macos' {
                $data.kind = 'launchAgent'
                $data.path = Get-OctoDevStackLaunchAgentPath
                if ($data.alreadyRunning) {
                    $service = Get-OctoDevStackServiceState -Port $Port
                    $how = if ($service.supervised) { 'remove the LaunchAgent that runs it first (Uninstall-OctoDevStackDaemonService)' } else { 'stop it first (Stop-OctoDevStackDaemon)' }
                    throw "octo-devstack already runs on $url and launchd would start a second one at once: $how, then install again."
                }
                if ($NoStart) { throw '-NoStart is not available on macOS: launchd loads the LaunchAgent at once.' }
                $dotnet = Get-OctoDevStackServiceDotnet
                if (-not (Test-Path -LiteralPath $statePath)) { New-Item -ItemType Directory -Force -Path $statePath -ErrorAction Stop | Out-Null }
                New-Item -ItemType Directory -Force -Path (Split-Path -Parent $data.path) -ErrorAction Stop | Out-Null
                $plist = Get-OctoDevStackLaunchAgentPlist -Label (Get-OctoDevStackLaunchAgentLabel) -RepoPath $repoPath -Dll $dll -Url $url -ToolsPath $toolsPath `
                    -Dotnet $dotnet -StatePath $statePath -PathValue (Get-OctoDevStackServicePathValue) -DotnetRoot (Get-OctoDevStackServiceDotnetRoot -Dotnet $dotnet -Dll $dll)
                Set-Content -LiteralPath $data.path -Value $plist -NoNewline -ErrorAction Stop
                $domain = Get-OctoDevStackLaunchdDomain
                Invoke-OctoDevStackLaunchctl @('bootout', "$domain/$(Get-OctoDevStackLaunchAgentLabel)") -AllowFailure | Out-Null   # an older copy of it
                Invoke-OctoDevStackLaunchctl @('bootstrap', $domain, $data.path) | Out-Null
                # launchd reports the bootstrap before the daemon is up - started means it answers.
                if (-not (Wait-OctoDevStackNewDaemon -Port $Port -PreviousPid 0 -TimeoutSeconds $HealthTimeoutSeconds)) {
                    throw "the LaunchAgent is loaded, but octo-devstack does not answer on $url within $HealthTimeoutSeconds s; see $(Join-Path $statePath 'daemon.log')"
                }
                $data.started = $true
            }
        }
    }
    catch {
        Write-OctoDevStackResult $command $Json $false $data "Could not install the $platform service: $($_.Exception.Message)"
        return
    }

    if (-not $Json) {
        Write-Host "octo-devstack starts at login ($($data.kind): $($data.path))." -ForegroundColor Green
        if ($data.alreadyRunning) { Write-Host '  A daemon already runs on the port; it was left alone.' }
        Write-Host "  MCP: $url/mcp - register once: claude mcp add --transport http --scope user octo-devstack $url/mcp"
    }
    Write-OctoDevStackResult $command $Json $true $data $null
}

function Uninstall-OctoDevStackDaemonService {
    <#
    .SYNOPSIS
        Removes what Install-OctoDevStackDaemonService set up. The stack services are left alone.

    .DESCRIPTION
        Windows: unregisters the scheduled task (a running daemon keeps running; Stop-OctoDevStackDaemon stops it).
        Linux: `systemctl --user disable --now` and the unit file (the daemon stops, its services keep running).
        macOS: launchctl bootout and the plist (launchd stops the daemon, its services keep running).

    .PARAMETER Json
        { success, exitCode, platform, kind, path, removed[, error] }
    #>
    [CmdletBinding()]
    param(
        [string]$Path,
        [switch]$Json
    )

    $command = 'Uninstall-OctoDevStackDaemonService'
    $platform = Get-OctoDevStackServicePlatform
    $repoPath = if ([string]::IsNullOrWhiteSpace($Path)) { Get-OctoDevStackDefaultPath } else { $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Path) }
    $data = @{ platform = $platform; kind = $null; path = $null; removed = $false }
    try {
        switch ($platform) {
            'windows' {
                $data.kind = 'scheduledTask'
                $data.path = "$($script:WindowsTaskPath)$($script:ServiceName)"
                $data.removed = [bool](Unregister-OctoDevStackLogonTask -TaskName $script:ServiceName)
            }
            'linux' {
                $data.kind = 'systemdUser'
                $unitPath = Get-OctoDevStackSystemdUnitPath
                $data.path = $unitPath
                if (Test-Path -LiteralPath $unitPath) {
                    Invoke-OctoDevStackSystemctl @('disable', '--now', "$script:ServiceName.service")
                    Remove-Item -LiteralPath $unitPath -Force -ErrorAction Stop
                    Invoke-OctoDevStackSystemctl @('daemon-reload')
                    $data.removed = $true
                }
            }
            'macos' {
                $data.kind = 'launchAgent'
                $data.path = Get-OctoDevStackLaunchAgentPath
                # bootout ends the daemon (SIGTERM; AbandonProcessGroup keeps the stack services) and unloads the agent; a job
                # that stays loaded throws and keeps its plist - removing it would leave launchd running a daemon nobody can
                # find the definition of, and report it as removed.
                Stop-OctoDevStackService -Service ([pscustomobject]@{ kind = 'launchAgent'; path = $data.path })
                if (Test-Path -LiteralPath $data.path) {
                    Remove-Item -LiteralPath $data.path -Force -ErrorAction Stop
                    $data.removed = $true
                }
            }
        }
    }
    catch {
        Write-OctoDevStackResult $command $Json $false $data "Could not remove the $platform service: $($_.Exception.Message)"
        return
    }
    if (-not $Json) {
        Write-Host $(if ($data.removed) { "Removed the octo-devstack service ($($data.kind): $($data.path)); the stack services were left alone." } else { "No octo-devstack service was installed ($($data.kind))." }) -ForegroundColor Green
    }
    Write-OctoDevStackResult $command $Json $true $data $null
}

Export-ModuleMember -Function @('Start-OctoDevStackDaemon', 'Stop-OctoDevStackDaemon', 'Install-OctoDevStackDaemonService', 'Uninstall-OctoDevStackDaemonService')
