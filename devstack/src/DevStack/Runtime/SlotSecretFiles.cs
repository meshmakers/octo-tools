using System.Security.Cryptography;
using Meshmakers.Octo.DevStack.Configuration;

namespace Meshmakers.Octo.DevStack.Runtime;

/// <summary>
///     The secret files of a non-default slot (<see cref="SlotDerivationRow.SecretFile"/>): a service gets the path of a file
///     in the slot's folder, never the secret. Before the service starts the file is created once with a random secret,
///     readable by the owner only (mode 600; on Windows a new file of the current user), and every later start reuses it - so
///     a client the service registers with that secret stays the same across restarts. The content is never read back,
///     logged or returned: the result names paths only.
/// </summary>
public static class SlotSecretFiles
{
    /// <summary>
    ///     Makes sure every secret file the plan of <paramref name="service"/> points to exists. A key of a secretFile row that
    ///     the plan sets to a path outside <paramref name="slotDirectory"/> (an override of the developer) is left alone.
    ///     Returns the files it created. Throws <see cref="InvalidOperationException"/> naming the path when an existing file
    ///     can be read by others or is empty - the service is then not started with it.
    /// </summary>
    public static List<string> Ensure(IReadOnlyList<SlotDerivedRow> rows, string slotDirectory, string service,
        IReadOnlyDictionary<string, string?> planEnv)
    {
        var created = new List<string>();
        foreach (var row in rows.Where(r => r.SecretFile && (r.Services == null || r.Services.Contains(service))))
        {
            foreach (var key in row.Keys)
            {
                if (planEnv.GetValueOrDefault(key) is not { Length: > 0 } path || !SlotDeriver.InsideSlotDirectory(path, slotDirectory))
                {
                    continue;
                }

                if (EnsureFile(path))
                {
                    created.Add(path);
                }
            }
        }

        return created;
    }

    /// <summary>Creates <paramref name="path"/> with a new secret unless it exists; true when it was created.</summary>
    internal static bool EnsureFile(string path)
    {
        if (File.Exists(path))
        {
            Check(path);
            return false;
        }

        Directory.CreateDirectory(Path.GetDirectoryName(path)!);
        try
        {
            SlotOperations.WriteOwnerOnly(path, NewSecret());
            return true;
        }
        catch (IOException) when (File.Exists(path))
        {
            // Another start created it at the same moment (CreateNew): use that one.
            Check(path);
            return false;
        }
    }

    /// <summary>A new secret: 32 bytes from a CSPRNG, base64url without padding (43 characters).</summary>
    internal static string NewSecret() =>
        Convert.ToBase64String(RandomNumberGenerator.GetBytes(32)).TrimEnd('=').Replace('+', '-').Replace('/', '_');

    private static void Check(string path)
    {
        if (SlotOperations.OwnerOnlyProblem(path) is { } problem)
        {
            throw new InvalidOperationException($"The secret file {path} {problem}; delete it and start again to get a new one.");
        }

        if (new FileInfo(path).Length == 0)
        {
            throw new InvalidOperationException($"The secret file {path} is empty; delete it and start again to get a new one.");
        }
    }
}
