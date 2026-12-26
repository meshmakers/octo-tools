using System.Text.Json;
using System.Text.RegularExpressions;
using Meshmakers.Octo.DevStack.Common;

namespace Meshmakers.Octo.DevStack.Configuration;

/// <summary>
///     The .NET SDK of one lane (AB#9580): the dotnet root its builds, test runs and services use, and the target framework of
///     its own repos' build output. Without it a lane uses what the daemon has - the first <c>dotnet</c> on the daemon's PATH and
///     <see cref="DevStackConfig.TargetFramework"/> - exactly as before, so a lane that moves to a new .NET major (net11.0)
///     changes nothing for the other lanes, the base lane or the shared stack.
///     <para>
///         The dotnet muxer picks the SDK from its own folder (and a global.json), not from DOTNET_ROOT: the lane's root goes
///         first on PATH, DOTNET_ROOT names it for apphosts, and the variables that would pin MSBuild to the daemon's SDK are
///         removed. The setting is kept in <c>&lt;lane&gt;/.octo/devstack-lane.json</c> (the lane folder's, removed with it; octo-tools
///         never writes that file), written by lane_dotnet for the lane's owner.
///     </para>
/// </summary>
public sealed partial record LaneDotnet(string? DotnetRoot, string? TargetFramework)
{
    public const string FileName = "devstack-lane.json";

    /// <summary>Variables that tie MSBuild or the SDK resolver to another dotnet; removed for a lane with its own root.</summary>
    internal static readonly string[] PinnedVariables =
    [
        "DOTNET_HOST_PATH", "MSBuildSDKsPath", "MSBUILD_EXE_PATH", "MSBuildExtensionsPath", "DOTNET_MSBUILD_SDK_RESOLVER_SDKS_DIR",
        "DOTNET_MSBUILD_SDK_RESOLVER_CLI_DIR", "DOTNET_MSBUILD_SDK_RESOLVER_SDKS_VER"
    ];

    private static readonly JsonSerializerOptions Json = new(JsonSerializerDefaults.Web) { WriteIndented = true };

    public bool IsEmpty => DotnetRoot == null && TargetFramework == null;

    public static string PathOf(string laneFolder) => Path.Combine(laneFolder, ".octo", FileName);

    /// <summary>The lane's setting; null when the lane has none. A file that cannot be used throws: a build must not fall back silently.</summary>
    public static LaneDotnet? Read(string? laneFolder)
    {
        if (string.IsNullOrWhiteSpace(laneFolder) || !File.Exists(PathOf(laneFolder)))
        {
            return null;
        }

        var file = PathOf(laneFolder);
        LaneDotnet? read;
        try
        {
            read = JsonSerializer.Deserialize<LaneDotnet>(SharedFile.ReadAllText(file), Json);
        }
        catch (JsonException e)
        {
            throw new InvalidOperationException($"The lane's .NET setting {file} cannot be read ({e.Message}); set it again with lane_dotnet.");
        }

        if (read == null || read.IsEmpty)
        {
            return null;
        }

        var problem = (read.DotnetRoot == null ? null : RootProblem(read.DotnetRoot)) ?? (read.TargetFramework == null ? null : FrameworkProblem(read.TargetFramework));
        return problem == null
            ? read
            : throw new InvalidOperationException($"The lane's .NET setting {file} cannot be used: {problem} Set it again with lane_dotnet.");
    }

    /// <summary>Writes the setting; an empty one deletes the file (the lane is back on the daemon's SDK).</summary>
    public static void Write(string laneFolder, LaneDotnet setting)
    {
        var file = PathOf(laneFolder);
        if (setting.IsEmpty)
        {
            File.Delete(file);
            return;
        }

        Directory.CreateDirectory(Path.GetDirectoryName(file)!);
        SharedFile.WriteAllText(file, JsonSerializer.Serialize(setting, Json));
    }

    /// <summary>Why <paramref name="root"/> is no usable dotnet root (absolute folder with the dotnet host and an sdk folder), else null.</summary>
    public static string? RootProblem(string root)
    {
        if (!Path.IsPathFullyQualified(root))
        {
            return $"dotnetRoot '{root}' is not an absolute path.";
        }

        if (!Directory.Exists(root))
        {
            return $"dotnetRoot '{root}' does not exist.";
        }

        if (!File.Exists(Path.Combine(root, OperatingSystem.IsWindows() ? "dotnet.exe" : "dotnet")))
        {
            return $"dotnetRoot '{root}' holds no dotnet host ({(OperatingSystem.IsWindows() ? "dotnet.exe" : "dotnet")}).";
        }

        return Sdks(root).Count == 0 ? $"dotnetRoot '{root}' holds no SDK (no folder below {Path.Combine(root, "sdk")})." : null;
    }

    /// <summary>Why <paramref name="framework"/> is no plain target framework such as net11.0, else null.</summary>
    public static string? FrameworkProblem(string framework) =>
        FrameworkPattern().IsMatch(framework) ? null : $"targetFramework '{framework}' is no target framework such as 'net11.0'.";

    /// <summary>The SDK versions of a dotnet root (its sdk/* folders), newest last.</summary>
    public static List<string> Sdks(string root)
    {
        var sdk = Path.Combine(root, "sdk");
        return Directory.Exists(sdk)
            ? Directory.GetDirectories(sdk).Select(Path.GetFileName).OfType<string>().Where(n => n.Length > 0 && char.IsDigit(n[0])).Order(StringComparer.Ordinal).ToList()
            : [];
    }

    /// <summary>
    ///     The variables a build step, test run or service of the lane gets: the root first on PATH (in front of
    ///     <paramref name="path"/>, the PATH the process would get otherwise), DOTNET_ROOT, and the pinning variables removed
    ///     (null removes). Empty without a root.
    /// </summary>
    public Dictionary<string, string?> Variables(string? path)
    {
        var env = new Dictionary<string, string?>(StringComparer.Ordinal);
        if (DotnetRoot == null)
        {
            return env;
        }

        env["PATH"] = string.IsNullOrEmpty(path) ? DotnetRoot : DotnetRoot + Path.PathSeparator + path;
        env["DOTNET_ROOT"] = DotnetRoot;
        foreach (var name in PinnedVariables)
        {
            env[name] = null;
        }

        return env;
    }

    /// <summary>
    ///     <paramref name="baseEnv"/> with the lane's variables on top: PATH is prefixed to the PATH of <paramref name="baseEnv"/>,
    ///     else to <paramref name="daemonPath"/> (the daemon's own, which the process inherits).
    /// </summary>
    public Dictionary<string, string?> Apply(IReadOnlyDictionary<string, string?> baseEnv, string? daemonPath)
    {
        var merged = new Dictionary<string, string?>(baseEnv, StringComparer.Ordinal);
        var path = baseEnv.TryGetValue("PATH", out var own) ? own : daemonPath;
        foreach (var (key, value) in Variables(path))
        {
            merged[key] = value;
        }

        return merged;
    }

    [GeneratedRegex(@"^net\d+\.\d+$")]
    private static partial Regex FrameworkPattern();
}
