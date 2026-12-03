using System.Diagnostics;
using System.Globalization;

namespace Meshmakers.Octo.DevStack.Builds;

/// <summary>
///     The idle watchdog's look at the processor time of a step's processes (AB#9812): a test run that prints nothing for a
///     long time (one long test, a slow fixture) but whose processes keep working is alive. Every <paramref name="interval"/>
///     the processor time is read; each time it grew by at least <paramref name="threshold"/> since the last mark, that moment
///     counts as activity. A hung run (a deadlock, a wait that never ends) uses next to no processor time and is still ended
///     when nothing else moved for the idle time.
/// </summary>
internal sealed class BusyActivity(Func<TimeSpan?> cpu, TimeSpan threshold, TimeSpan interval)
{
    private readonly Lock _sync = new();
    private DateTimeOffset _sampledAt = DateTimeOffset.MinValue;
    private TimeSpan? _mark;
    private DateTimeOffset? _busyAt;

    /// <summary>The processor time at the last mark (for the outcome of a terminated step).</summary>
    public TimeSpan? Mark
    {
        get
        {
            lock (_sync)
            {
                return _mark;
            }
        }
    }

    /// <summary>
    ///     The last moment the processes counted as busy, sampling again when <paramref name="interval"/> passed since the last
    ///     sample. A sample that cannot be read keeps the earlier value; a smaller value than the mark (a busy child ended) is
    ///     the new mark and no activity.
    /// </summary>
    public DateTimeOffset? LastBusy(DateTimeOffset now)
    {
        lock (_sync)
        {
            if (now - _sampledAt < interval)
            {
                return _busyAt;
            }

            _sampledAt = now;
            TimeSpan? value;
            try
            {
                value = cpu();
            }
            catch (Exception e) when (e is IOException or InvalidOperationException or System.ComponentModel.Win32Exception or UnauthorizedAccessException)
            {
                value = null;
            }

            if (value is not { } current)
            {
                return _busyAt;
            }

            if (_mark is not { } mark || current < mark)
            {
                _mark = current;
                return _busyAt;
            }

            if (current - mark >= threshold)
            {
                _busyAt = now;
                _mark = current;
            }

            return _busyAt;
        }
    }
}

/// <summary>
///     The processor time of the processes of a WSL test run (AB#9812): the dotnet test, MSBuild and test host processes of the
///     snapshot run inside the distro, where the Windows process tree of the step (pwsh, wsl.exe) does not see them. They are
///     the processes whose working folder lies in the snapshot (<c>tests.wsl.workPath</c>); their utime + stime is read from
///     /proc/&lt;pid&gt;/stat. The script reads no command line and no environment of any process.
/// </summary>
internal static class WslCpu
{
    /// <summary>The script, run with <c>sh -s -- &lt;workPath&gt;</c> from stdin: prints "&lt;ticks&gt; &lt;ticks per second&gt;".</summary>
    internal const string Script =
        "W=\"$1\"; t=0\n" +
        "for p in /proc/[0-9]*; do\n" +
        "  c=$(readlink \"$p/cwd\" 2>/dev/null) || continue\n" +
        "  case \"$c\" in \"$W\"|\"$W\"/*) ;; *) continue ;; esac\n" +
        "  s=$(cat \"$p/stat\" 2>/dev/null) || continue\n" +
        "  set -- ${s##*)}\n" +
        "  t=$((t + ${12} + ${13}))\n" +
        "done\n" +
        "echo \"$t $(getconf CLK_TCK)\"\n";

    /// <summary>"&lt;ticks&gt; &lt;ticks per second&gt;" as processor time; null for anything else.</summary>
    internal static TimeSpan? Parse(string? output)
    {
        var parts = (output ?? "").Trim().Split((char[]?)null, StringSplitOptions.RemoveEmptyEntries);
        if (parts.Length != 2 || !long.TryParse(parts[0], NumberStyles.None, CultureInfo.InvariantCulture, out var ticks) ||
            !long.TryParse(parts[1], NumberStyles.None, CultureInfo.InvariantCulture, out var perSecond) || perSecond <= 0)
        {
            return null;
        }

        return TimeSpan.FromSeconds((double)ticks / perSecond);
    }

    /// <summary>
    ///     Runs <see cref="Script"/> with <paramref name="file"/> (wsl.exe, or sh where /proc is local) and the arguments before
    ///     <c>sh -s -- &lt;workPath&gt;</c>; null on a failure or after <paramref name="timeout"/>.
    /// </summary>
    internal static TimeSpan? Read(string file, IEnumerable<string> prefix, string workPath, TimeSpan timeout)
    {
        var info = new ProcessStartInfo(file)
        {
            RedirectStandardInput = true, RedirectStandardOutput = true, RedirectStandardError = true, UseShellExecute = false, CreateNoWindow = true
        };
        foreach (var argument in prefix.Concat(["sh", "-s", "--", workPath]))
        {
            info.ArgumentList.Add(argument);
        }

        using var process = Process.Start(info);
        if (process == null)
        {
            return null;
        }

        process.StandardInput.Write(Script);
        process.StandardInput.Close();
        var output = process.StandardOutput.ReadToEndAsync();
        _ = process.StandardError.ReadToEndAsync();
        if (!process.WaitForExit(timeout))
        {
            try
            {
                process.Kill(entireProcessTree: true);
            }
            catch (InvalidOperationException)
            {
                // Ended meanwhile.
            }

            return null;
        }

        return process.ExitCode == 0 ? Parse(output.GetAwaiter().GetResult()) : null;
    }

    /// <summary>The processor time of a WSL run's processes in <paramref name="distro"/> below <paramref name="workPath"/>.</summary>
    public static TimeSpan? Of(string distro, string workPath) =>
        Read("wsl.exe", ["-d", distro, "-e"], workPath, TimeSpan.FromSeconds(15));
}
