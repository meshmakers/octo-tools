using System.Text.RegularExpressions;

namespace Meshmakers.Octo.DevStack.Runtime;

/// <summary>
///     The System.Identity CK model version of the identity service a slot runs: read from the
///     ckModel.yaml of the repository the service runs from. The login step of a slot's setup creates its client with
///     System.Identity/Client.CreateClient-1, which System.Identity offers from <see cref="MinimumForLogin"/> on; an older
///     identity service (a stale base lane) fails that step after the start with a message from octo-cli that names no way
///     out. The check names one before the step runs.
/// </summary>
public static partial class IdentityModelVersion
{
    /// <summary>The first System.Identity version with the password methods (Client.CreateClient-1) the login step needs.</summary>
    public static readonly Version MinimumForLogin = new(3, 8, 0);

    /// <summary>Where octo-identity-services keeps its CK model (relative to the repository).</summary>
    public static readonly string ModelFile = Path.Combine("src", "Persistence.IdentityCkModel", "ConstructionKit", "ckModel.yaml");

    [GeneratedRegex(@"^\s*modelId:\s*[""']?System\.Identity-(\d+\.\d+\.\d+)", RegexOptions.Multiline)]
    private static partial Regex ModelIdLine();

    /// <summary>The System.Identity version in the repository's ckModel.yaml, or null when the file or the line is missing.</summary>
    public static Version? Read(string repoPath)
    {
        var file = Path.Combine(repoPath, ModelFile);
        try
        {
            if (!File.Exists(file))
            {
                return null;
            }

            var match = ModelIdLine().Match(File.ReadAllText(file));
            return match.Success && Version.TryParse(match.Groups[1].Value, out var version) ? version : null;
        }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException)
        {
            return null;
        }
    }

    /// <summary>
    ///     Why the login step cannot create its client with the identity service that runs from <paramref name="repoPath"/>,
    ///     with the way out; null when the version is new enough or cannot be read (then the step runs and octo-cli decides).
    /// </summary>
    public static string? LoginBlocker(string? repoPath, string? lane)
    {
        if (string.IsNullOrEmpty(repoPath) || Read(repoPath) is not { } version || version >= MinimumForLogin)
        {
            return null;
        }

        var way = lane != null
            ? $"stop it (service_stop(owner, lane=\"{lane}\", services=[\"identityServices\"]); lane_add_repo refuses a repo whose service runs), " +
              $"add the repository to the lane at origin/main: lane_add_repo(owner, lane=\"{lane}\", repo=\"octo-identity-services\", role=\"consumer\"), " +
              $"lane_build(owner, lane=\"{lane}\"), then service_start(owner, lane=\"{lane}\", services=[\"identityServices\"]) and " +
              $"stack_setup(owner, lane=\"{lane}\", steps=[\"login\"])"
            : "update that checkout to origin/main and build it, restart identityServices and run stack_setup(owner, slot, steps=[\"login\"]) again";
        return $"The identity service runs from {repoPath} with System.Identity {version}; the login step creates its client with " +
               $"System.Identity/Client.CreateClient-1, which needs System.Identity {MinimumForLogin} or newer (a stale base lane). Way out: {way}.";
    }
}
