using System.Diagnostics;
using System.Globalization;

namespace Meshmakers.Octo.DevStack.Builds;

/// <summary>
///     The idle watchdog's look at the processor time of a step's processes (AB#9812): a test run that prints nothing for a
///     long time (one long test, a slow fixture) but whose processes keep working is alive. Every <paramref name="interval"/>
///     the processor time is read; when it grew by at least <paramref name="threshold"/> within that one sample interval,
///     that moment counts as activity - a rate, so the light periodic work of a hung run (background threads, the docker
///     limiter) never adds up to activity over time. A hung run (a deadlock, a wait that never ends) is still ended when
///     nothing else moved for the idle time.
/// </summary>
internal sealed class BusyActivity(Func<CpuSample?> cpu, TimeSpan threshold, TimeSpan interval)
{
    private readonly Lock _sync = new();
    private DateTimeOffset _sampledAt = DateTimeOffset.MinValue;
    private CpuSample? _mark;
    private DateTimeOffset _markAt = DateTimeOffset.MinValue;
    private DateTimeOffset? _busyAt;

    /// <summary>A reading of one source only (no change of sources possible).</summary>
    public BusyActivity(Func<TimeSpan?> cpu, TimeSpan threshold, TimeSpan interval)
        : this(() => cpu() is { } total ? new CpuSample(total, "") : null, threshold, interval)
    {
    }

    /// <summary>The processor time at the last mark (for the outcome of a terminated step).</summary>
    public TimeSpan? Mark
    {
        get
        {
            lock (_sync)
            {
                return _mark?.Total;
            }
        }
    }

    /// <summary>
    ///     The last moment the processes counted as busy, sampling again when <paramref name="interval"/> passed since the last
    ///     sample. A sample that cannot be read keeps the earlier value and drops the mark, so the next readable sample is a
    ///     new mark and the growth over two intervals never counts as one; a smaller value than the mark (a busy child ended)
    ///     and a sample of other sources than the mark (the WSL processes joined or left the sum) are the new mark and no
    ///     activity.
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
            CpuSample? value;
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
                _mark = null;
                return _busyAt;
            }

            // Every sample is the next mark: only what was used within one interval counts. A mark older than two intervals
            // (the run printed meanwhile, nothing was sampled) is a new start, never activity.
            var fresh = _mark is { } mark && current.Sources == mark.Sources && current.Total >= mark.Total && now - _markAt <= interval + interval;
            if (fresh && current.Total - _mark!.Value.Total >= threshold)
            {
                _busyAt = now;
            }

            _mark = current;
            _markAt = now;
            return _busyAt;
        }
    }
}

/// <summary>
///     One reading of the watchdog (AB#9812): the processor time summed over its sources, and which sources it sums (e.g.
///     "tree" or "tree+wsl") - a sum over other sources than the mark is a new mark, not growth.
/// </summary>
internal readonly record struct CpuSample(TimeSpan Total, string Sources);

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

/// <summary>
///     Runs a slow probe (wsl.exe) off the caller's thread (AB#9812): <see cref="Value"/> answers at once with the last value
///     a finished probe read (null before the first) and starts the next probe when none runs, so the watchdog loop never
///     waits for the distro.
/// </summary>
internal sealed class BackgroundProbe(Func<TimeSpan?> probe)
{
    private readonly Lock _sync = new();
    private Task? _running;
    private TimeSpan? _last;

    public TimeSpan? Value()
    {
        lock (_sync)
        {
            if (_running == null || _running.IsCompleted)
            {
                _running = Task.Run(() =>
                {
                    TimeSpan? value = null;
                    try
                    {
                        value = probe();
                    }
                    catch (Exception e) when (e is IOException or InvalidOperationException or System.ComponentModel.Win32Exception)
                    {
                        // No value this time.
                    }

                    lock (_sync)
                    {
                        _last = value ?? _last;
                    }
                });
            }

            return _last;
        }
    }

    /// <summary>For tests: waits for the running probe.</summary>
    internal Task Settled
    {
        get
        {
            lock (_sync)
            {
                return _running ?? Task.CompletedTask;
            }
        }
    }
}
