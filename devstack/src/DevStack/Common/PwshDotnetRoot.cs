using System.Runtime.InteropServices;
using System.Text.Json;
using System.Text.Json.Nodes;

namespace Meshmakers.Octo.DevStack.Common;

/// <summary>
///     The .NET root a pwsh process the daemon starts sees. A framework-dependent pwsh (Homebrew's 7.7.1 runs on .NET 11) is an
///     apphost that takes its runtime from <c>DOTNET_ROOT_&lt;ARCH&gt;</c>, then <c>DOTNET_ROOT</c>, and only without them from
///     the machine's install location. A process that runs pwsh from its own folder (pwsh puts <c>$PSHOME</c> first on the PATH
///     of everything it starts, so Homebrew's wrapper script is bypassed) and carries a <c>DOTNET_ROOT</c> of another major -
///     the test host of <c>dotnet test</c> on the dotnet@10 SDK hands its own root to its children - started a pwsh that exited
///     with 150 ("You must install or update .NET to run this application") before it ran a line.
/// </summary>
/// <remarks>
///     So a pwsh process gets neither variable when the root it names does not hold pwsh's runtime (same major, at least the
///     version of its runtimeconfig); pwsh then finds its runtime where it is installed. A root that holds it stays (a lane's
///     own .NET root, a root with several runtimes), and so does everything when pwsh is no framework-dependent apphost
///     (self-contained, or a wrapper script that sets its own <c>DOTNET_ROOT</c>). Other programs keep their environment.
/// </remarks>
public static class PwshDotnetRoot
{
    public const string DotnetRoot = "DOTNET_ROOT";

    private const string RuntimeFramework = "Microsoft.NETCore.App";

    /// <summary>The variable an apphost of this process's architecture reads before <c>DOTNET_ROOT</c>.</summary>
    public static string ArchitectureVariable => "DOTNET_ROOT_" + RuntimeInformation.ProcessArchitecture.ToString().ToUpperInvariant();

    /// <summary>True when <paramref name="program"/> is pwsh (a name or a path, with or without .exe).</summary>
    public static bool IsPwsh(string? program) =>
        !string.IsNullOrWhiteSpace(program) &&
        string.Equals(Path.GetFileNameWithoutExtension(program.Trim()), "pwsh", StringComparison.OrdinalIgnoreCase);

    /// <summary>
    ///     Applies the rule to the environment of a process that is about to start, when <paramref name="program"/> is pwsh: the
    ///     pwsh the environment's PATH finds decides which runtime is needed. Any other program is left alone.
    /// </summary>
    public static void ApplyTo(IDictionary<string, string?> environment, string? program)
    {
        if (!IsPwsh(program) || Resolve(program!, Value(environment, "PATH")) is not { } pwsh || RequiredRuntime(pwsh) is not { } runtime)
        {
            return;
        }

        foreach (var name in new[] { ArchitectureVariable, DotnetRoot })
        {
            if (Value(environment, name) is { Length: > 0 } root && !Holds(root, runtime))
            {
                foreach (var key in environment.Keys.Where(k => NameComparer.Equals(k, name)).ToList())
                {
                    environment.Remove(key);
                }
            }
        }
    }

    /// <summary>
    ///     The file <paramref name="program"/> starts: the path itself when it names a folder, else the first match on
    ///     <paramref name="path"/> (the process's own PATH when null), with symbolic links followed. Null when none is found.
    /// </summary>
    public static string? Resolve(string program, string? path)
    {
        IEnumerable<string> candidates = program.IndexOfAny(['/', '\\']) >= 0
            ? [program]
            : (path ?? Environment.GetEnvironmentVariable("PATH") ?? "")
            .Split(Path.PathSeparator, StringSplitOptions.RemoveEmptyEntries | StringSplitOptions.TrimEntries)
            .SelectMany(dir => OperatingSystem.IsWindows() && !program.EndsWith(".exe", StringComparison.OrdinalIgnoreCase)
                ? new[] { Path.Combine(dir, program + ".exe"), Path.Combine(dir, program) }
                : new[] { Path.Combine(dir, program) });
        foreach (var candidate in candidates)
        {
            try
            {
                if (File.Exists(candidate))
                {
                    return new FileInfo(candidate).ResolveLinkTarget(returnFinalTarget: true)?.FullName ?? Path.GetFullPath(candidate);
                }
            }
            catch (Exception e) when (e is IOException or UnauthorizedAccessException or ArgumentException)
            {
                // an unreadable PATH entry: try the next one
            }
        }

        return null;
    }

    /// <summary>
    ///     The <c>Microsoft.NETCore.App</c> version a framework-dependent apphost asks for in the runtimeconfig next to it; null
    ///     for a self-contained program, a script or a file without one.
    /// </summary>
    public static Version? RequiredRuntime(string apphost)
    {
        var config = Path.Combine(Path.GetDirectoryName(apphost) ?? ".", Path.GetFileNameWithoutExtension(apphost) + ".runtimeconfig.json");
        try
        {
            if (!File.Exists(config) || JsonNode.Parse(File.ReadAllText(config))?["runtimeOptions"] is not JsonObject options)
            {
                return null;
            }

            var frameworks = new List<JsonNode?>();
            if (options["frameworks"] is JsonArray several)
            {
                frameworks.AddRange(several);
            }

            frameworks.Add(options["framework"]);
            return frameworks.OfType<JsonObject>()
                .Where(f => f["name"]?.GetValue<string>() == RuntimeFramework)
                .Select(f => Version.TryParse(f["version"]?.GetValue<string>(), out var v) ? v : null)
                .FirstOrDefault(v => v != null);
        }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException or JsonException or InvalidOperationException or FormatException)
        {
            return null;
        }
    }

    /// <summary>True when <paramref name="root"/> holds a <c>Microsoft.NETCore.App</c> of the same major, at least <paramref name="runtime"/>.</summary>
    public static bool Holds(string root, Version runtime)
    {
        var shared = Path.Combine(root, "shared", RuntimeFramework);
        try
        {
            return Directory.Exists(shared) && Directory.GetDirectories(shared)
                .Select(Path.GetFileName)
                .Select(name => Version.TryParse(name?.Split('-')[0], out var v) ? v : null)
                .Any(v => v != null && v.Major == runtime.Major && v >= runtime);
        }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException)
        {
            return false;
        }
    }

    // Variable names are case-insensitive on Windows only (as ProcessStartInfo.Environment is).
    private static StringComparer NameComparer => OperatingSystem.IsWindows() ? StringComparer.OrdinalIgnoreCase : StringComparer.Ordinal;

    private static string? Value(IDictionary<string, string?> environment, string name) =>
        environment.FirstOrDefault(e => NameComparer.Equals(e.Key, name)).Value;
}
