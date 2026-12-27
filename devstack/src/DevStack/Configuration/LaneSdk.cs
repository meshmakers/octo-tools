using System.Text.Json;
using System.Text.RegularExpressions;

namespace Meshmakers.Octo.DevStack.Configuration;

/// <summary>The sdk section of a repository's global.json: the version it asks for, how far dotnet may roll forward from it.</summary>
public sealed record SdkPin(string Repo, string Version, string RollForward, bool AllowPrerelease)
{
    public override string ToString() => $"{Repo}: SDK {Version} (rollForward {RollForward})";
}

/// <summary>Where the daemon's dotnet is and which other dotnet roots this machine has (lane_create's choice, AB#11814).</summary>
public sealed record LaneSdkHost(string? DaemonRoot, IReadOnlyList<string> CandidateRoots)
{
    /// <summary>This machine: the daemon's dotnet from its PATH, and the usual install folders.</summary>
    public static LaneSdkHost Machine() =>
        new(LaneSdk.DaemonRoot(Environment.GetEnvironmentVariable("PATH")), LaneSdk.KnownRoots(Environment.GetFolderPath(Environment.SpecialFolder.UserProfile)));
}

/// <summary>What lane_create does about the SDK the lane's repos ask for.</summary>
/// <param name="Setting">The lane's .NET setting to write (a candidate root that satisfies every pin), or null.</param>
/// <param name="Note">What was decided, for the answer; null when no repo pins an SDK the daemon's dotnet lacks.</param>
/// <param name="Unmet">True when no known root satisfies the pins: lane_build refuses until lane_dotnet sets one.</param>
public sealed record LaneSdkDecision(LaneDotnet? Setting, string? Note, bool Unmet);

/// <summary>
///     The SDK a lane needs (AB#11814): the sdk.version and rollForward of the global.json in each of its repos, matched
///     against the SDKs of a dotnet root the way the dotnet muxer matches them. A lane whose repos ask for an SDK the daemon's
///     dotnet lacks (a move to .NET 11 while the daemon runs on .NET 10) failed with NETSDK1045 in the first build; lane_create
///     now writes the lane's .NET setting with a root that has one, and lane_build refuses with a message naming lane_dotnet
///     when neither the lane's root nor the daemon's satisfies the pins.
/// </summary>
public static partial class LaneSdk
{
    private static readonly HashSet<string> RollForwardValues = new(StringComparer.OrdinalIgnoreCase)
    {
        "patch", "feature", "minor", "major", "latestPatch", "latestFeature", "latestMinor", "latestMajor", "disable"
    };

    /// <summary>
    ///     The sdk pin of the global.json in <paramref name="repoPath"/>, or null without one (no file, no sdk.version, a file
    ///     that cannot be read - the build reports those itself). rollForward defaults to latestPatch as in the muxer.
    /// </summary>
    public static SdkPin? ReadPin(string repo, string repoPath)
    {
        var file = Path.Combine(repoPath, "global.json");
        if (!File.Exists(file))
        {
            return null;
        }

        try
        {
            using var doc = JsonDocument.Parse(File.ReadAllText(file), new JsonDocumentOptions { CommentHandling = JsonCommentHandling.Skip, AllowTrailingCommas = true });
            if (doc.RootElement.ValueKind != JsonValueKind.Object || !doc.RootElement.TryGetProperty("sdk", out var sdk) || sdk.ValueKind != JsonValueKind.Object ||
                !sdk.TryGetProperty("version", out var version) || version.ValueKind != JsonValueKind.String || Parse(version.GetString()) == null)
            {
                return null;
            }

            var rollForward = sdk.TryGetProperty("rollForward", out var roll) && roll.ValueKind == JsonValueKind.String && RollForwardValues.Contains(roll.GetString()!)
                ? roll.GetString()!
                : "latestPatch";
            var allowPrerelease = !sdk.TryGetProperty("allowPrerelease", out var pre) || pre.ValueKind != JsonValueKind.False;
            return new SdkPin(repo, version.GetString()!, rollForward, allowPrerelease);
        }
        catch (Exception e) when (e is JsonException or IOException or UnauthorizedAccessException)
        {
            return null;
        }
    }

    /// <summary>The pins of every repo of a lane (name -> folder), in name order.</summary>
    public static IReadOnlyList<SdkPin> ReadPins(IReadOnlyDictionary<string, string> repoPaths) =>
        repoPaths.OrderBy(r => r.Key, StringComparer.Ordinal).Select(r => ReadPin(r.Key, r.Value)).OfType<SdkPin>().ToList();

    /// <summary>Whether the installed SDK <paramref name="installed"/> satisfies <paramref name="pin"/> (dotnet's global.json rules).</summary>
    public static bool Satisfies(SdkPin pin, string installed)
    {
        if (Parse(pin.Version) is not { } wanted || Parse(installed) is not { } have)
        {
            return false;
        }

        if (have.Prerelease != null && !pin.AllowPrerelease && !string.Equals(pin.Version, installed, StringComparison.OrdinalIgnoreCase))
        {
            return false;
        }

        if (Compare(have, wanted) < 0)
        {
            return false;
        }

        return pin.RollForward.ToLowerInvariant() switch
        {
            "disable" => Compare(have, wanted) == 0,
            "patch" or "latestpatch" => have.Major == wanted.Major && have.Minor == wanted.Minor && have.Band == wanted.Band,
            "feature" or "latestfeature" => have.Major == wanted.Major && have.Minor == wanted.Minor,
            "minor" or "latestminor" => have.Major == wanted.Major,
            _ => true // major, latestMajor
        };
    }

    /// <summary>The pins none of <paramref name="sdks"/> satisfies.</summary>
    public static IReadOnlyList<SdkPin> Unsatisfied(IReadOnlyList<SdkPin> pins, IReadOnlyList<string> sdks) =>
        pins.Where(p => !sdks.Any(s => Satisfies(p, s))).ToList();

    /// <summary>
    ///     The dotnet root the daemon's processes use: the folder of the first dotnet on <paramref name="path"/>, followed through
    ///     symbolic links; a folder without sdk/ (Homebrew's bin/dotnet wrapper script) is tried as ../libexec. Null when none.
    /// </summary>
    public static string? DaemonRoot(string? path)
    {
        foreach (var folder in (path ?? "").Split(Path.PathSeparator, StringSplitOptions.RemoveEmptyEntries | StringSplitOptions.TrimEntries))
        {
            var host = Path.Combine(folder, OperatingSystem.IsWindows() ? "dotnet.exe" : "dotnet");
            if (!File.Exists(host))
            {
                continue;
            }

            string resolved;
            try
            {
                resolved = File.ResolveLinkTarget(host, returnFinalTarget: true)?.FullName ?? Path.GetFullPath(host);
            }
            catch (IOException)
            {
                resolved = Path.GetFullPath(host);
            }

            var root = Path.GetDirectoryName(resolved)!;
            if (Directory.Exists(Path.Combine(root, "sdk")))
            {
                return root;
            }

            var libexec = Path.GetFullPath(Path.Combine(root, "..", "libexec"));
            return Directory.Exists(Path.Combine(libexec, "sdk")) ? libexec : root;
        }

        return null;
    }

    /// <summary>The usual dotnet install folders of this platform, stable links first (Homebrew's opt/, not its Cellar/).</summary>
    public static IReadOnlyList<string> KnownRoots(string home)
    {
        if (OperatingSystem.IsWindows())
        {
            return [Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.ProgramFiles), "dotnet"), Path.Combine(home, ".dotnet")];
        }

        var roots = new List<string>();
        foreach (var brew in new[] { "/opt/homebrew/opt", "/usr/local/opt", "/home/linuxbrew/.linuxbrew/opt" })
        {
            roots.Add(Path.Combine(brew, "dotnet", "libexec"));
            if (Directory.Exists(brew))
            {
                try
                {
                    roots.AddRange(Directory.GetDirectories(brew, "dotnet@*").Order(StringComparer.Ordinal).Reverse().Select(d => Path.Combine(d, "libexec")));
                }
                catch (Exception e) when (e is IOException or UnauthorizedAccessException)
                {
                    // An unreadable folder adds no candidate.
                }
            }
        }

        roots.AddRange(["/usr/local/share/dotnet", "/usr/share/dotnet", "/usr/lib/dotnet", Path.Combine(home, ".dotnet")]);
        return roots;
    }

    /// <summary>
    ///     lane_create's choice: nothing when no pin is unmet by the daemon's dotnet; else the first candidate root that satisfies
    ///     every pin (with net&lt;major&gt;.0 as the lane's target framework when the pinned SDK is a newer major than
    ///     <paramref name="daemonFramework"/>); else a note that lane_build refuses until lane_dotnet names a root.
    /// </summary>
    public static LaneSdkDecision Decide(string lane, IReadOnlyList<SdkPin> pins, LaneSdkHost host, string? daemonFramework)
    {
        var daemonSdks = host.DaemonRoot == null ? [] : LaneDotnet.Sdks(host.DaemonRoot);
        if (pins.Count == 0 || (host.DaemonRoot != null && Unsatisfied(pins, daemonSdks).Count == 0))
        {
            return new LaneSdkDecision(null, null, false);
        }

        var asked = string.Join("; ", pins);
        var daemon = host.DaemonRoot == null ? "the daemon's dotnet (not found on its PATH)" : $"the daemon's dotnet {host.DaemonRoot} (SDKs {List(daemonSdks)})";
        foreach (var root in host.CandidateRoots.Distinct(StringComparer.Ordinal))
        {
            if (LaneDotnet.RootProblem(root) != null || Unsatisfied(pins, LaneDotnet.Sdks(root)).Count > 0)
            {
                continue;
            }

            var major = pins.Select(p => Parse(p.Version)!.Major).Max();
            var framework = FrameworkMajor(daemonFramework) is { } current && major > current ? $"net{major}.0" : null;
            var setting = new LaneDotnet(root, framework);
            return new LaneSdkDecision(setting,
                $"global.json asks for {asked}, which {daemon} lacks: the lane builds, tests and runs with {root} (SDKs {List(LaneDotnet.Sdks(root))})" +
                (framework != null ? $" and target framework {framework}" : "") + $". lane_dotnet(owner, lane=\"{lane}\", ...) changes it, clear=true goes back to the daemon's.",
                false);
        }

        return new LaneSdkDecision(null,
            $"global.json asks for {asked}; neither {daemon} nor a known dotnet root ({string.Join(", ", host.CandidateRoots.Distinct(StringComparer.Ordinal))}) has one. " +
            $"Install that SDK and set it with lane_dotnet(owner, lane=\"{lane}\", dotnetRoot=\"<root>\"): lane_build refuses until then.",
            true);
    }

    /// <summary>
    ///     lane_build's check: the message that refuses the build when the lane's root (its .NET setting) or else the daemon's
    ///     satisfies not every pin of the lane's repos; null when it does or when the daemon's root is unknown.
    /// </summary>
    public static string? BuildRefusal(string lane, IReadOnlyList<SdkPin> pins, LaneDotnet? setting, string? daemonRoot)
    {
        var root = setting?.DotnetRoot ?? daemonRoot;
        if (pins.Count == 0 || root == null)
        {
            return null;
        }

        var sdks = LaneDotnet.Sdks(root);
        var unmet = Unsatisfied(pins, sdks);
        if (unmet.Count == 0)
        {
            return null;
        }

        var whose = setting?.DotnetRoot != null ? "the lane's dotnet" : "the daemon's dotnet";
        return $"lane_build refused: global.json asks for {string.Join("; ", unmet)}, which {whose} {root} (SDKs {List(sdks)}) does not have, so no job was created " +
               $"(the build would fail with NETSDK1045 or 'A compatible .NET SDK was not found'). Set a dotnet root with that SDK: " +
               $"lane_dotnet(owner, lane=\"{lane}\", dotnetRoot=\"<root>\"), e.g. /opt/homebrew/opt/dotnet/libexec.";
    }

    private static string List(IReadOnlyList<string> sdks) => sdks.Count == 0 ? "none" : string.Join(", ", sdks);

    private static int? FrameworkMajor(string? framework) =>
        framework != null && FrameworkPattern().Match(framework) is { Success: true } m ? int.Parse(m.Groups[1].Value, System.Globalization.CultureInfo.InvariantCulture) : null;

    private sealed record SdkVersion(int Major, int Minor, int Band, int Patch, string? Prerelease);

    private static SdkVersion? Parse(string? text)
    {
        if (text == null || VersionPattern().Match(text.Trim()) is not { Success: true } m)
        {
            return null;
        }

        var inv = System.Globalization.CultureInfo.InvariantCulture;
        var patch = int.Parse(m.Groups[3].Value, inv);
        return new SdkVersion(int.Parse(m.Groups[1].Value, inv), int.Parse(m.Groups[2].Value, inv), patch / 100, patch % 100,
            m.Groups[4].Success ? m.Groups[4].Value : null);
    }

    private static int Compare(SdkVersion a, SdkVersion b)
    {
        var order = (a.Major, a.Minor, a.Band, a.Patch).CompareTo((b.Major, b.Minor, b.Band, b.Patch));
        if (order != 0)
        {
            return order;
        }

        // A release is newer than its prereleases.
        return (a.Prerelease, b.Prerelease) switch
        {
            (null, null) => 0,
            (null, _) => 1,
            (_, null) => -1,
            _ => string.CompareOrdinal(a.Prerelease, b.Prerelease)
        };
    }

    [GeneratedRegex(@"^(\d+)\.(\d+)\.(\d+)(?:-([0-9A-Za-z.\-]+))?$")]
    private static partial Regex VersionPattern();

    [GeneratedRegex(@"^net(\d+)\.\d+$")]
    private static partial Regex FrameworkPattern();
}
