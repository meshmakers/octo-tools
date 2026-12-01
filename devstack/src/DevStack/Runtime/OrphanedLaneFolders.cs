using System.ComponentModel;
using System.Text.Json.Serialization;
using Meshmakers.Octo.DevStack.Common;
using Meshmakers.Octo.DevStack.Configuration;
using Meshmakers.Octo.DevStack.Discovery;

namespace Meshmakers.Octo.DevStack.Runtime;

/// <summary>A git checkout in a lane folder that holds work no remote has.</summary>
public sealed record UnprotectedCheckout(
    string Path,
    bool Dirty,
    int Unpushed,
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    string? Problem);

/// <summary>A &lt;rootPath&gt;/wt-* folder without a lane (no manifest) that still holds checkouts with work no remote has.</summary>
public sealed record OrphanedLaneFolder(
    string Folder,
    IReadOnlyList<UnprotectedCheckout> Checkouts,
    bool KeptMarker);

/// <summary>
///     finds lane folders whose lane is gone (lane_remove with keepForeign, an interrupted removal, a folder made by hand)
///     but that still hold git checkouts with uncommitted changes or commits on no remote branch - a later clean-up of the
///     disk would delete that work silently. lane_list lists them as rows with orphaned=true, stack_attention as kind lane. A
///     wt-* folder that is itself a checkout (a flat worktree wt-&lt;lane&gt;-&lt;repo&gt;) is no lane folder. The scan runs git
///     per checkout, so its answer is kept for a minute.
/// </summary>
public sealed class OrphanedLaneFolders(Func<string, IReadOnlyList<string>, Task<(int ExitCode, string Output, string Error)>>? git = null,
    Func<DateTimeOffset>? clock = null)
{
    public const string KeptMarkerFile = "KEPT-UNPUSHED-WORK";
    private static readonly TimeSpan MaxAge = TimeSpan.FromMinutes(1);
    private static readonly TimeSpan GitTimeout = TimeSpan.FromSeconds(10);
    private static readonly string[] OwnItems = ["nuget", ".nuget-packages", "logFiles", ".octo"];
    private readonly SemaphoreSlim _gate = new(1, 1);
    private (string Root, DateTimeOffset At, IReadOnlyList<OrphanedLaneFolder> Folders)? _last;

    private DateTimeOffset Now => (clock ?? (() => DateTimeOffset.Now))();

    public async Task<IReadOnlyList<OrphanedLaneFolder>> FindAsync(DevStackConfig config)
    {
        var root = ServicePlanner.RootPath(config);
        await _gate.WaitAsync();
        try
        {
            if (_last is { } last && last.Root == root && Now - last.At < MaxAge)
            {
                return last.Folders;
            }

            var found = await ScanAsync(root);
            _last = (root, Now, found);
            return found;
        }
        finally
        {
            _gate.Release();
        }
    }

    private async Task<IReadOnlyList<OrphanedLaneFolder>> ScanAsync(string root)
    {
        if (string.IsNullOrEmpty(root) || !Directory.Exists(root))
        {
            return [];
        }

        var result = new List<OrphanedLaneFolder>();
        foreach (var folder in SafeDirectories(root, EnvironmentDiscovery.FolderPrefix + "*").OrderBy(f => f, StringComparer.Ordinal))
        {
            if (File.Exists(EnvironmentDiscovery.ManifestPath(folder)) || IsCheckout(folder))
            {
                continue; // a lane, or a flat worktree
            }

            var marker = File.Exists(Path.Combine(folder, ".octo", KeptMarkerFile));
            var unprotected = new List<UnprotectedCheckout>();
            foreach (var checkout in Checkouts(folder))
            {
                if (await StateAsync(checkout) is { } state)
                {
                    unprotected.Add(state);
                }
            }

            if (unprotected.Count > 0 || marker)
            {
                result.Add(new OrphanedLaneFolder(folder, unprotected, marker));
            }
        }

        return result;
    }

    /// <summary>The checkouts of a lane folder: its entries and one level below entries that are no checkout themselves.</summary>
    internal static IEnumerable<string> Checkouts(string folder)
    {
        foreach (var entry in SafeDirectories(folder, "*").Where(e => !OwnItems.Contains(Path.GetFileName(e))))
        {
            if (IsCheckout(entry))
            {
                yield return entry;
                continue;
            }

            foreach (var inner in SafeDirectories(entry, "*").Where(IsCheckout))
            {
                yield return inner;
            }
        }
    }

    private static bool IsCheckout(string folder) => File.Exists(Path.Combine(folder, ".git")) || Directory.Exists(Path.Combine(folder, ".git"));

    private static IEnumerable<string> SafeDirectories(string folder, string pattern)
    {
        try
        {
            return Directory.GetDirectories(folder, pattern);
        }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException)
        {
            return [];
        }
    }

    /// <summary>The checkout's state, or null when it is clean and everything is on a remote.</summary>
    private async Task<UnprotectedCheckout?> StateAsync(string checkout)
    {
        var status = await GitAsync(checkout, ["status", "--porcelain"]);
        if (status.ExitCode != 0)
        {
            return new UnprotectedCheckout(checkout, false, 0, $"git status failed: {status.Error.Trim()}");
        }

        var dirty = status.Output.Split('\n').Any(l => l.Trim().Length > 0);
        var unpushed = 0;
        if ((await GitAsync(checkout, ["rev-parse", "--verify", "--quiet", "HEAD"])).ExitCode == 0)
        {
            var count = await GitAsync(checkout, ["rev-list", "--count", "HEAD", "--not", "--remotes"]);
            if (count.ExitCode != 0 || !int.TryParse(count.Output.Trim(), out unpushed))
            {
                return new UnprotectedCheckout(checkout, dirty, 0, $"git rev-list failed: {count.Error.Trim()}");
            }
        }

        return dirty || unpushed > 0 ? new UnprotectedCheckout(checkout, dirty, unpushed, null) : null;
    }

    private async Task<(int ExitCode, string Output, string Error)> GitAsync(string folder, IReadOnlyList<string> arguments)
    {
        try
        {
            return await (git ?? ((f, a) => GitProcess.RunAsync(f, a, GitTimeout)))(folder, arguments);
        }
        catch (Exception e) when (e is Win32Exception or IOException or InvalidOperationException or TimeoutException)
        {
            return (-1, "", e.Message);
        }
    }

    /// <summary>The problem text of an orphaned folder's lane_list row.</summary>
    public static string Problem(OrphanedLaneFolder folder)
    {
        var rows = folder.Checkouts.Select(c =>
        {
            var what = new List<string>();
            if (c.Dirty)
            {
                what.Add("uncommitted changes");
            }

            if (c.Unpushed > 0)
            {
                what.Add($"{c.Unpushed} unpushed commit(s)");
            }

            if (c.Problem != null)
            {
                what.Add(c.Problem);
            }

            return $"{c.Path} ({string.Join(", ", what)})";
        }).ToList();
        var holds = rows.Count > 0 ? $"holds work no remote has: {string.Join("; ", rows)}" : $"has .octo/{KeptMarkerFile} (lane_remove keepForeign)";
        return $"No lane (removed or never registered), but the folder {holds}. Push or move that work before the folder is deleted; " +
               $"delete the folder by hand once nothing in it is needed.";
    }
}
