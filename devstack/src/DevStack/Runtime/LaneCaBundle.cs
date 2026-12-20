using System.Net.Security;
using System.Net.Sockets;
using System.Security.Cryptography.X509Certificates;
using System.Text;
using System.Text.RegularExpressions;
using Meshmakers.Octo.DevStack.Configuration;

namespace Meshmakers.Octo.DevStack.Runtime;

/// <summary>What <see cref="LaneCaBundle.Ensure"/> did: the bundle's path, whether it was (re)written, and why not when it could not be.</summary>
public sealed record LaneCaBundleResult(string? Path, bool Rebuilt, string? Problem);

/// <summary>
///     AB#11458: one CA bundle per lane stack - the system roots plus the development certificate the lane's services serve -
///     so that Python (SSL_CERT_FILE), Node (NODE_EXTRA_CA_CERTS) and hooks reach a lane stack over HTTPS without a hand-built
///     bundle. The file is &lt;state&gt;/slots/&lt;lane&gt;/ca-bundle.pem: owner-only (file 600 in a folder 700), deleted with the
///     slot folder by lane_remove. It holds certificates only: every input is reduced to its CERTIFICATE blocks, and the
///     development certificate comes from a TLS handshake (a server never sends its private key), so no key can reach it.
///     It is rewritten only when its content changes (another development certificate, other system roots).
/// </summary>
public static partial class LaneCaBundle
{
    public const string FileName = "ca-bundle.pem";

    /// <summary>The owner-only folder below the slot folder that holds the bundle (the slot folder itself is readable by others).</summary>
    public const string FolderName = "ca";

    /// <summary>Where the system roots are read from, first existing non-empty file wins (macOS, Debian/Ubuntu/WSL, Fedora/RHEL, Alpine/SUSE).</summary>
    public static readonly IReadOnlyList<string> SystemRootFiles =
    [
        "/etc/ssl/cert.pem", "/etc/ssl/certs/ca-certificates.crt", "/etc/pki/tls/certs/ca-bundle.crt", "/etc/ssl/ca-bundle.pem"
    ];

    public static string FolderOf(string slotDirectory) => System.IO.Path.Combine(slotDirectory, FolderName);

    public static string PathOf(string slotDirectory) => System.IO.Path.Combine(FolderOf(slotDirectory), FileName);

    /// <summary>The bundle's path when it exists, else null.</summary>
    public static string? Existing(string slotDirectory) => File.Exists(PathOf(slotDirectory)) ? PathOf(slotDirectory) : null;

    [GeneratedRegex(@"-----BEGIN CERTIFICATE-----\s*[A-Za-z0-9+/=\s]+?-----END CERTIFICATE-----")]
    private static partial Regex CertificateBlock();

    /// <summary>The CERTIFICATE blocks of a PEM text, one per line group; everything else (keys, comments, trusted-certificate blocks) is dropped.</summary>
    public static IReadOnlyList<string> CertificatesOnly(string pem) =>
        CertificateBlock().Matches(pem).Select(m => m.Value.Replace("\r\n", "\n", StringComparison.Ordinal).Trim()).ToList();

    /// <summary>
    ///     The system roots as PEM certificates: the first of <paramref name="files"/> (default <see cref="SystemRootFiles"/>)
    ///     that exists and holds a certificate, otherwise the root store of the machine (Windows). Empty when none is found.
    /// </summary>
    public static IReadOnlyList<string> SystemRoots(IEnumerable<string>? files = null)
    {
        foreach (var file in files ?? SystemRootFiles)
        {
            try
            {
                if (File.Exists(file) && CertificatesOnly(File.ReadAllText(file)) is { Count: > 0 } found)
                {
                    return found;
                }
            }
            catch (Exception e) when (e is IOException or UnauthorizedAccessException)
            {
                // next candidate
            }
        }

        if (files != null || !OperatingSystem.IsWindows())
        {
            return [];
        }

        using var store = new X509Store(StoreName.Root, StoreLocation.LocalMachine);
        store.Open(OpenFlags.ReadOnly | OpenFlags.OpenExistingOnly);
        return store.Certificates.Select(c => c.ExportCertificatePem().Trim()).ToList();
    }

    /// <summary>
    ///     The certificate the service on https://localhost:<paramref name="port"/> presents (TLS handshake, not validated: the
    ///     ASP.NET development certificate). Null when nothing answers within <paramref name="timeout"/>.
    /// </summary>
    public static async Task<string?> ServerCertificateAsync(int port, TimeSpan timeout, CancellationToken cancellationToken)
    {
        using var cts = CancellationTokenSource.CreateLinkedTokenSource(cancellationToken);
        cts.CancelAfter(timeout);
        try
        {
            using var client = new TcpClient();
            await client.ConnectAsync("localhost", port, cts.Token);
            X509Certificate2? presented = null;
            await using var ssl = new SslStream(client.GetStream(), false, (_, certificate, _, _) =>
            {
                // Local dev only: the certificate is captured, not trusted - this is how the bundle learns it.
                presented = certificate == null ? null : new X509Certificate2(certificate);
                return true;
            });
            await ssl.AuthenticateAsClientAsync(new SslClientAuthenticationOptions { TargetHost = "localhost" }, cts.Token);
            using (presented)
            {
                return presented?.ExportCertificatePem().Trim();
            }
        }
        catch (Exception e) when (e is SocketException or IOException or OperationCanceledException or System.Security.Authentication.AuthenticationException)
        {
            return null;
        }
    }

    /// <summary>The bundle text: the system roots, then the development certificate, each a CERTIFICATE block only, duplicates once.</summary>
    public static string Compose(IEnumerable<string> systemRoots, string developmentCertificate)
    {
        var blocks = new List<string>();
        foreach (var block in systemRoots.SelectMany(CertificatesOnly).Concat(CertificatesOnly(developmentCertificate)))
        {
            if (!blocks.Contains(block, StringComparer.Ordinal))
            {
                blocks.Add(block);
            }
        }

        var text = new StringBuilder("# octo-devstack lane CA bundle (AB#11458): system roots + the lane stack's development certificate. Generated, do not edit.\n");
        foreach (var block in blocks)
        {
            text.Append(block).Append('\n');
        }

        return text.ToString();
    }

    /// <summary>
    ///     Writes the bundle of <paramref name="developmentCertificate"/> and <paramref name="systemRoots"/> into
    ///     <paramref name="slotDirectory"/> when its content differs from the file there (or the file is missing), owner-only;
    ///     an unchanged bundle is left alone. A development certificate without a CERTIFICATE block is refused.
    /// </summary>
    public static LaneCaBundleResult Ensure(string slotDirectory, string developmentCertificate, IReadOnlyList<string> systemRoots)
    {
        if (CertificatesOnly(developmentCertificate).Count == 0)
        {
            return new LaneCaBundleResult(Existing(slotDirectory), false, "the lane stack presented no certificate");
        }

        var path = PathOf(slotDirectory);
        var content = Compose(systemRoots, developmentCertificate);
        try
        {
            OwnerOnlyDirectory(FolderOf(slotDirectory));
            if (File.Exists(path) && File.ReadAllText(path) == content && SlotOperations.OwnerOnlyProblem(path) == null)
            {
                return new LaneCaBundleResult(path, false, null);
            }

            // A new owner-only file next to it, then moved over the old one: a reader never sees half a bundle.
            var temp = path + "." + Guid.NewGuid().ToString("N")[..8] + ".tmp";
            SlotOperations.WriteOwnerOnly(temp, content);
            File.Move(temp, path, overwrite: true);
            return new LaneCaBundleResult(path, true, null);
        }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException)
        {
            return new LaneCaBundleResult(Existing(slotDirectory), false, $"the CA bundle {path} could not be written: {e.Message}");
        }
    }

    /// <summary>
    ///     Refreshes the bundle from the service on <paramref name="identityHttpsPort"/> (the lane's identity) and the system
    ///     roots. When the service does not answer, the existing bundle (if any) is returned unchanged.
    /// </summary>
    public static async Task<LaneCaBundleResult> RefreshAsync(string slotDirectory, int identityHttpsPort, CancellationToken cancellationToken,
        TimeSpan? timeout = null, IEnumerable<string>? systemRootFiles = null)
    {
        var certificate = await ServerCertificateAsync(identityHttpsPort, timeout ?? TimeSpan.FromSeconds(3), cancellationToken);
        if (certificate == null)
        {
            return new LaneCaBundleResult(Existing(slotDirectory), false, $"nothing answered on https://localhost:{identityHttpsPort}");
        }

        var roots = SystemRoots(systemRootFiles);
        return roots.Count == 0
            ? new LaneCaBundleResult(Existing(slotDirectory), false, "no system root certificates were found (" + string.Join(", ", systemRootFiles ?? SystemRootFiles) + ")")
            : Ensure(slotDirectory, certificate, roots);
    }

    /// <summary>
    ///     The bundle of a lane's slot for lane_list and service_env: refreshed from the lane's identity when
    ///     <paramref name="running"/> (so a new development certificate or new system roots reach it), otherwise the existing
    ///     file. Null for the shared stack (default slot) and when no bundle could be made yet (the lane stack never ran).
    /// </summary>
    public static async Task<string?> ForSlotAsync(DevStackConfig config, SlotInfo slot, string stateDirectory, bool running,
        CancellationToken cancellationToken)
    {
        if (slot.IsDefault)
        {
            return null;
        }

        var slotDirectory = SlotDeriver.SlotDirectory(stateDirectory, slot);
        if (!running)
        {
            return Existing(slotDirectory);
        }

        try
        {
            var shifted = SlotDeriver.Apply(ProfileResolver.Materialize(config, null, null), slot, slotDirectory).Config;
            var port = SlotDeriver.Port(shifted, SlotArtifacts.IdentityService, "https");
            return (await RefreshAsync(slotDirectory, port, cancellationToken)).Path;
        }
        catch (InvalidOperationException)
        {
            // No identity service or no https port configured: whatever exists.
            return Existing(slotDirectory);
        }
    }

    /// <summary>Creates the folder owner-only (700), or narrows an existing one to 700; a link there is refused.</summary>
    internal static void OwnerOnlyDirectory(string directory)
    {
        if (OperatingSystem.IsWindows())
        {
            Directory.CreateDirectory(directory);
            return;
        }

        const UnixFileMode ownerOnly = UnixFileMode.UserRead | UnixFileMode.UserWrite | UnixFileMode.UserExecute;
        var info = new DirectoryInfo(directory);
        if (info.Exists && info.LinkTarget != null)
        {
            throw new IOException($"{directory} is a link; the CA bundle is not written through it");
        }

        if (!info.Exists)
        {
            Directory.CreateDirectory(directory, ownerOnly);
        }

        if (File.GetUnixFileMode(directory) != ownerOnly)
        {
            File.SetUnixFileMode(directory, ownerOnly);
        }
    }
}
