using System.Collections.Concurrent;
using System.Globalization;
using System.Text.Json.Serialization;
using Meshmakers.Octo.DevStack.Configuration;
using Meshmakers.Octo.DevStack.Discovery;

namespace Meshmakers.Octo.DevStack.Runtime;

/// <summary>
///     The size of one lane folder on disk (measured in the background) and when a file in it was last written. sizeGb is the
///     apparent size (the sum of the file lengths); packageCacheGb the part of it in the lane's package cache (.nuget-packages),
///     which lane_create clones from the base lane's cache; freesGb what lane_remove is expected to free: the apparent size
///     without that cache where a clone shares its blocks with the base lane's cache (APFS on macOS), else the apparent size.
/// </summary>
public sealed record LaneDiskUsage(
    string Lane,
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    double? SizeGb,
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    DateTimeOffset? MeasuredAt,
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    DateTimeOffset? LastActivity)
{
    /// <summary>Minutes since the size was measured; null while the first measurement runs.</summary>
    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    public int? AgeMinutes { get; init; }

    /// <summary>The part of <see cref="SizeGb" /> in the lane's package cache (.nuget-packages); null when the lane has none.</summary>
    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    public double? PackageCacheGb { get; init; }

    /// <summary>The space lane_remove is expected to free (see the type); the lanes are ranked by it.</summary>
    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    public double? FreesGb { get; init; }
}

/// <summary>
///     The free-space check of the volume that holds the lanes: verdict ok | warn | refuse against diskSpace.minFreeGb (hard) and
///     diskSpace.warnFreeGb (soft), the largest lanes, and the Docker VM's free disk when it is known.
/// </summary>
public sealed record DiskCheck(
    string Verdict,
    string Volume,
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    double? FreeGb,
    double MinFreeGb,
    double WarnFreeGb,
    IReadOnlyList<LaneDiskUsage> LargestLanes,
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    string? Message)
{
    /// <summary>Free disk of the Docker VM (CrateDB and MongoDB data live there); null when Docker or the kind node does not answer.</summary>
    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    public double? DockerFreeGb { get; init; }

    /// <summary>Docker does not answer (docker info): no kind infrastructure, no CrateDB, MongoDB or RabbitMQ.</summary>
    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    public string? DockerProblem { get; init; }

    /// <summary>The Docker VM has less free disk than warnFreeGb.</summary>
    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    public string? DockerWarning { get; init; }
}

/// <summary>
///     Guards the disk the lanes fill: free space of the volume of rootPath, lane sizes measured in the background (a
///     call never waits for a measurement; lane_list shows the age of the value) and the Docker VM's disk. lane_create,
///     lane_add_repo and lane_build call <see cref="Guard" /> before they write anything.
/// </summary>
/// <param name="freeBytes">Free bytes of the volume of a path (tests pass a fake; null: unknown).</param>
/// <param name="measure">Size in bytes and newest write of a folder (tests pass a fake).</param>
/// <param name="docker">The Docker VM (its disk); null: not checked.</param>
public sealed class DiskSpace(ConfigStore store, Func<string, long?>? freeBytes = null, Func<string, (long Bytes, DateTimeOffset? LastWrite)>? measure = null,
    DockerVm? docker = null, Func<DateTimeOffset>? clock = null)
{
    private const double GiB = 1024d * 1024d * 1024d;

    /// <summary>A size older than this is measured again (in the background).</summary>
    public static TimeSpan SizeMaxAge { get; set; } = TimeSpan.FromMinutes(10);

    /// <summary>How long a refusal waits for lane sizes that are not measured yet, so it can name the largest lanes.</summary>
    public static TimeSpan RefuseMeasureWait { get; set; } = TimeSpan.FromSeconds(5);

    private readonly ConcurrentDictionary<string, LaneDiskUsage> _sizes = new(StringComparer.Ordinal);
    private readonly ConcurrentDictionary<string, Task> _measuring = new(StringComparer.Ordinal);

    /// <summary>Tests: measure with the fake in the background, as the daemon does with the real measurement.</summary>
    internal bool MeasureInBackground { get; init; }

    /// <summary>
    ///     Whether a lane's package cache shares its blocks with the base lane's (an APFS clone on macOS): then removing the lane
    ///     frees little of it. Elsewhere the seed may be a real copy, so the cache counts in full.
    /// </summary>
    internal bool ClonedCacheShared { get; init; } = OperatingSystem.IsMacOS();

    private DateTimeOffset Now =>(clock ?? (() => DateTimeOffset.Now))();

    /// <summary>Free GiB of the volume that holds <paramref name="path" />; null when it cannot be read.</summary>
    public double? FreeGb(string path)
    {
        var bytes = (freeBytes ?? ReadFreeBytes)(path);
        return bytes == null ? null : Math.Round(bytes.Value / GiB, 1);
    }

    /// <summary>The lane's last measured size (starts a measurement in the background when there is none or it is old).</summary>
    public LaneDiskUsage Usage(string lane, string folder)
    {
        var now = Now;
        _sizes.TryGetValue(lane, out var known);
        if (known?.MeasuredAt == null || now - known.MeasuredAt.Value > SizeMaxAge)
        {
            StartMeasuring(lane, folder);
            _sizes.TryGetValue(lane, out known);
        }

        known ??= new LaneDiskUsage(lane, null, null, null);
        return known with { AgeMinutes = known.MeasuredAt is { } at ? (int)Math.Max(0, (now - at).TotalMinutes) : null };
    }

    /// <summary>Waits for the measurements that run now (tests).</summary>
    internal Task MeasuringDone() => Task.WhenAll(_measuring.Values);

    private void StartMeasuring(string lane, string folder)
    {
        if (_measuring.ContainsKey(lane))
        {
            return;
        }

        var task = new Task(() =>
        {
            try
            {
                var (bytes, lastWrite) = (measure ?? Measure)(folder);
                var cacheFolder = Path.Combine(folder, ".nuget-packages");
                long? cache = Directory.Exists(cacheFolder) ? (measure ?? Measure)(cacheFolder).Bytes : null;
                var frees = ClonedCacheShared && cache is { } c ? Math.Max(0, bytes - c) : bytes;
                _sizes[lane] = new LaneDiskUsage(lane, Math.Round(bytes / GiB, 1), Now, lastWrite)
                {
                    PackageCacheGb = cache is { } shared ? Math.Round(shared / GiB, 1) : null, FreesGb = Math.Round(frees / GiB, 1)
                };
            }
            catch (Exception e) when (e is IOException or UnauthorizedAccessException or DirectoryNotFoundException)
            {
                // Not measurable now (removed meanwhile): no size.
            }
            finally
            {
                _measuring.TryRemove(lane, out _);
            }
        });
        if (_measuring.TryAdd(lane, task))
        {
            if (measure != null && !MeasureInBackground)
            {
                task.RunSynchronously(); // tests: deterministic
            }
            else
            {
                task.Start();
            }
        }
    }

    /// <summary>The check of the lanes' volume (and the Docker VM's disk) against the configured thresholds.</summary>
    public DiskCheck Check()
    {
        var config = store.Load();
        var limits = config.DiskSpace;
        var root = ServicePlanner.RootPath(config);
        var free = string.IsNullOrEmpty(root) ? null : FreeGb(root);
        var largest = EnvironmentDiscovery.Discover(config)
            .Select(e => Usage(e.Name, e.Path))
            .OrderByDescending(u => u.FreesGb ?? u.SizeGb ?? -1)
            .Take(5)
            .ToList();
        var verdict = Verdict(free, limits.MinFreeGb, limits.WarnFreeGb);
        var check = new DiskCheck(verdict, root, free, limits.MinFreeGb, limits.WarnFreeGb, largest, Message(verdict, root, free, limits, largest));
        var vm = docker?.Current();
        if (vm is { Available: false })
        {
            check = check with
            {
                DockerProblem = "Docker engine not reachable (docker info did not answer): the kind infrastructure (MongoDB, CrateDB, RabbitMQ) is down for every stack. Start Docker Desktop, then check infra_status."
            };
        }

        if (vm is { DiskFreeGb: { } dockerFree })
        {
            check = check with
            {
                DockerFreeGb = dockerFree,
                DockerWarning = dockerFree < limits.WarnFreeGb
                    ? Invariant($"The Docker VM has {dockerFree:0.#} GiB disk free (below {limits.WarnFreeGb:0.#}); CrateDB and MongoDB keep their data there and lose it when that disk runs full. Free space: docker image prune -a (unused images), or enlarge the disk (Docker Desktop: Settings > Resources).")
                    : null
            };
        }

        return check;
    }

    /// <summary>
    ///     Refuses (InvalidOperationException) below the hard threshold, before anything is written; returns the warning below
    ///     the soft one, else null.
    /// </summary>
    public string? Guard(string call)
    {
        var check = Check();
        if (check.Verdict == "refuse" && check.LargestLanes.Any(l => l.SizeGb == null))
        {
            // A refusal must name the largest lanes with their size: after a daemon restart no lane is measured yet, so wait
            // briefly for the measurements Check just started and judge again.
            try
            {
                MeasuringDone().Wait(RefuseMeasureWait);
            }
            catch (AggregateException)
            {
                // a failed measurement leaves that lane without a size
            }

            check = Check();
        }

        return check.Verdict switch
        {
            "refuse" => throw new InvalidOperationException($"{call} refused: {check.Message}"),
            "warn" => $"disk: {check.Message}",
            _ => null
        };
    }

    /// <summary>The rule (pure): refuse below minFreeGb, warn below warnFreeGb, ok above; an unknown free space is ok.</summary>
    internal static string Verdict(double? freeGb, double minFreeGb, double warnFreeGb) =>
        freeGb == null ? "ok" : freeGb < minFreeGb ? "refuse" : freeGb < warnFreeGb ? "warn" : "ok";

    private static string? Message(string verdict, string root, double? free, DiskSpaceLimits limits, IReadOnlyList<LaneDiskUsage> largest)
    {
        if (verdict == "ok")
        {
            return null;
        }

        var lanes = largest.Count == 0
            ? "no lanes"
            : string.Join("; ", largest.Select(l => l.Lane + " " +
                (l.SizeGb is not { } s ? "size not measured yet"
                    : l.FreesGb is { } f && f < s ? Invariant($"{f:0.#} GiB to free ({s:0.#} GiB apparent, {s - f:0.#} GiB of it the package cache cloned from the base lane)")
                    : Invariant($"{s:0.#} GiB")) +
                (l.LastActivity is { } a ? Invariant($", last write {a:yyyy-MM-dd HH:mm}") : "")));
        var threshold = verdict == "refuse" ? $"diskSpace.minFreeGb {limits.MinFreeGb:0.#}" : $"diskSpace.warnFreeGb {limits.WarnFreeGb:0.#}";
        return Invariant($"{free:0.#} GiB free on the volume of {root}, below {threshold}. Largest lanes (by the space lane_remove frees): {lanes}. ") +
               "Free space with lane_remove(owner, lane) for lanes whose work is merged (lane_list shows every lane's size).";
    }

    private static string Invariant(FormattableString s) => s.ToString(CultureInfo.InvariantCulture);

    private static long? ReadFreeBytes(string path)
    {
        try
        {
            // statfs of the path itself: the volume that holds it (on macOS the data volume, not '/').
            return new DriveInfo(path).AvailableFreeSpace;
        }
        catch (Exception e) when (e is IOException or ArgumentException or UnauthorizedAccessException)
        {
            return null;
        }
    }

    /// <summary>
    ///     Bytes of every file below <paramref name="folder" /> (symbolic links not followed) and the newest write. This is the
    ///     apparent size: a file the file system shares with another (an APFS clone of a package cache) counts in full.
    /// </summary>
    internal static (long Bytes, DateTimeOffset? LastWrite) Measure(string folder)
    {
        long bytes = 0;
        DateTime? newest = null;
        var options = new EnumerationOptions
        {
            RecurseSubdirectories = true, IgnoreInaccessible = true, AttributesToSkip = FileAttributes.ReparsePoint, ReturnSpecialDirectories = false
        };
        foreach (var file in new DirectoryInfo(folder).EnumerateFiles("*", options))
        {
            bytes += file.Length;
            if (newest == null || file.LastWriteTimeUtc > newest)
            {
                newest = file.LastWriteTimeUtc;
            }
        }

        return (bytes, newest == null ? null : new DateTimeOffset(newest.Value, TimeSpan.Zero).ToLocalTime());
    }
}
