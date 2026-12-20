using System.Net;
using System.Net.Security;
using System.Net.Sockets;
using System.Security.Cryptography;
using System.Security.Cryptography.X509Certificates;
using FluentAssertions;
using Meshmakers.Octo.DevStack.Configuration;
using Meshmakers.Octo.DevStack.Runtime;

namespace Meshmakers.Octo.DevStack.Tests;

/// <summary>AB#11458: the lane CA bundle - system roots plus the lane's development certificate, owner-only, certificates only.</summary>
public sealed class LaneCaBundleTests : IDisposable
{
    private static CancellationToken Ct => TestContext.Current.CancellationToken;

    private readonly string _root = Path.Combine(Path.GetTempPath(), "devstack-tests", "ca-bundle-" + Guid.NewGuid().ToString("N"));

    private string SlotDir => Path.Combine(_root, "slots", "ab1-lane");

    public void Dispose()
    {
        if (Directory.Exists(_root))
        {
            Directory.Delete(_root, recursive: true);
        }
    }

    /// <summary>A new self-signed certificate (with a private key) as PEM - public part only.</summary>
    internal static string SelfSignedPem(string subject) => SelfSigned(subject).ExportCertificatePem();

    private static X509Certificate2 SelfSigned(string subject)
    {
        using var key = RSA.Create(2048);
        var request = new CertificateRequest($"CN={subject}", key, HashAlgorithmName.SHA256, RSASignaturePadding.Pkcs1);
        var san = new SubjectAlternativeNameBuilder();
        san.AddDnsName("localhost");
        request.CertificateExtensions.Add(san.Build());
        using var created = request.CreateSelfSigned(DateTimeOffset.UtcNow.AddDays(-1), DateTimeOffset.UtcNow.AddDays(30));
        // A persisted key: SslStream on macOS refuses an ephemeral one.
        return X509CertificateLoader.LoadPkcs12(created.Export(X509ContentType.Pfx, "t"), "t", X509KeyStorageFlags.Exportable);
    }

    private static string PrivateKeyPem()
    {
        using var key = RSA.Create(2048);
        return key.ExportPkcs8PrivateKeyPem();
    }

    private static void ShouldBeOwnerOnly(string file)
    {
        if (OperatingSystem.IsWindows())
        {
            return;
        }

        File.GetUnixFileMode(file).Should().Be(UnixFileMode.UserRead | UnixFileMode.UserWrite, "the bundle is the owner's (600)");
        File.GetUnixFileMode(Path.GetDirectoryName(file)!).Should().Be(UnixFileMode.UserRead | UnixFileMode.UserWrite | UnixFileMode.UserExecute,
            "in an owner-only folder (700)");
    }

    [Fact]
    public void The_bundle_holds_the_system_roots_and_the_lane_certificate_owner_only_in_the_slot_folder()
    {
        var roots = new[] { SelfSignedPem("root-1"), SelfSignedPem("root-2") };
        var lane = SelfSignedPem("localhost");

        var result = LaneCaBundle.Ensure(SlotDir, lane, roots);

        result.Problem.Should().BeNull();
        result.Rebuilt.Should().BeTrue();
        result.Path.Should().Be(Path.Combine(SlotDir, "ca", "ca-bundle.pem"));
        var text = File.ReadAllText(result.Path!);
        LaneCaBundle.CertificatesOnly(text).Should().Equal(roots.Select(r => r.Trim()).Append(lane.Trim()), "the system roots first, then the lane's certificate");
        ShouldBeOwnerOnly(result.Path!);
        LaneCaBundle.Existing(SlotDir).Should().Be(result.Path);
    }

    [Fact]
    public void No_private_key_ever_reaches_the_bundle_even_when_an_input_holds_one()
    {
        var key = PrivateKeyPem();
        var lane = SelfSignedPem("localhost");

        var result = LaneCaBundle.Ensure(SlotDir, lane + "\n" + key, [SelfSignedPem("root") + "\n" + key, key]);

        var text = File.ReadAllText(result.Path!);
        text.Should().NotContain("PRIVATE KEY").And.NotContain(key.Split('\n')[1], "only CERTIFICATE blocks are copied");
        LaneCaBundle.CertificatesOnly(text).Should().HaveCount(2);
    }

    [Fact]
    public void The_bundle_is_rebuilt_when_the_lane_certificate_or_the_system_roots_change_and_left_alone_otherwise()
    {
        var roots = new[] { SelfSignedPem("root") };
        var lane = SelfSignedPem("localhost");
        LaneCaBundle.Ensure(SlotDir, lane, roots).Rebuilt.Should().BeTrue();

        LaneCaBundle.Ensure(SlotDir, lane, roots).Rebuilt.Should().BeFalse("nothing changed");

        var newLane = SelfSignedPem("localhost");
        var rebuilt = LaneCaBundle.Ensure(SlotDir, newLane, roots);
        rebuilt.Rebuilt.Should().BeTrue("a new development certificate (dotnet dev-certs https --clean/--trust)");
        File.ReadAllText(rebuilt.Path!).Should().Contain(newLane.Trim()).And.NotContain(lane.Trim());

        var newRoots = roots.Append(SelfSignedPem("root-new")).ToArray();
        var again = LaneCaBundle.Ensure(SlotDir, newLane, newRoots);
        again.Rebuilt.Should().BeTrue("the system roots changed");
        LaneCaBundle.CertificatesOnly(File.ReadAllText(again.Path!)).Should().HaveCount(3);
        ShouldBeOwnerOnly(again.Path!);
        Directory.GetFiles(Path.Combine(SlotDir, "ca")).Should().ContainSingle("no temporary file stays behind");
    }

    [Fact]
    public void An_existing_bundle_folder_open_to_others_is_narrowed_and_a_file_open_to_others_is_rewritten()
    {
        if (OperatingSystem.IsWindows())
        {
            return;
        }

        var folder = Path.Combine(SlotDir, "ca");
        Directory.CreateDirectory(folder);
        File.SetUnixFileMode(folder, (UnixFileMode)Convert.ToInt32("755", 8));
        var roots = new[] { SelfSignedPem("root") };
        var lane = SelfSignedPem("localhost");
        var path = LaneCaBundle.Ensure(SlotDir, lane, roots).Path!;
        File.SetUnixFileMode(path, (UnixFileMode)Convert.ToInt32("644", 8));

        LaneCaBundle.Ensure(SlotDir, lane, roots).Rebuilt.Should().BeTrue("a bundle readable by others is replaced");

        ShouldBeOwnerOnly(path);
    }

    [Fact]
    public void A_lane_certificate_without_a_certificate_block_is_refused()
    {
        var result = LaneCaBundle.Ensure(SlotDir, "not a certificate", [SelfSignedPem("root")]);

        result.Path.Should().BeNull();
        result.Problem.Should().Contain("no certificate");
        Directory.Exists(SlotDir).Should().BeFalse("nothing is written");
    }

    [Fact]
    public void The_system_roots_come_from_the_first_file_that_holds_certificates()
    {
        Directory.CreateDirectory(_root);
        var empty = Path.Combine(_root, "empty.pem");
        File.WriteAllText(empty, "# nothing\n");
        var real = Path.Combine(_root, "cert.pem");
        var root = SelfSignedPem("root");
        File.WriteAllText(real, root + PrivateKeyPem());

        LaneCaBundle.SystemRoots([Path.Combine(_root, "missing.pem"), empty, real]).Should().Equal(root.Trim());
        LaneCaBundle.SystemRoots([Path.Combine(_root, "missing.pem")]).Should().BeEmpty();
    }

    [Fact]
    public async Task Refresh_takes_the_certificate_the_lane_identity_serves_and_keeps_the_bundle_when_nothing_answers()
    {
        using var server = SelfSigned("localhost");
        var listener = new TcpListener(IPAddress.Loopback, 0);
        listener.Start();
        var port = ((IPEndPoint)listener.LocalEndpoint).Port;
        var serving = Task.Run(async () =>
        {
            using var client = await listener.AcceptTcpClientAsync(Ct);
            await using var ssl = new SslStream(client.GetStream());
            await ssl.AuthenticateAsServerAsync(new SslServerAuthenticationOptions { ServerCertificate = server }, Ct);
        }, Ct);
        Directory.CreateDirectory(_root);
        var rootsFile = Path.Combine(_root, "cert.pem");
        File.WriteAllText(rootsFile, SelfSignedPem("root"));

        var result = await LaneCaBundle.RefreshAsync(SlotDir, port, Ct, TimeSpan.FromSeconds(10), [rootsFile]);
        await serving;
        listener.Stop();

        result.Problem.Should().BeNull();
        var text = File.ReadAllText(result.Path!);
        text.Should().Contain(server.ExportCertificatePem().Trim(), "the certificate the lane's identity presents").And.NotContain("PRIVATE KEY");
        ShouldBeOwnerOnly(result.Path!);

        var gone = await LaneCaBundle.RefreshAsync(SlotDir, port, Ct, TimeSpan.FromSeconds(2), [rootsFile]);
        gone.Path.Should().Be(result.Path, "the stack stopped: the bundle made before is still returned");
        gone.Rebuilt.Should().BeFalse();
        gone.Problem.Should().Contain($"https://localhost:{port}");
    }

    [Fact]
    public async Task The_shared_stack_gets_no_bundle_and_a_stopped_lane_returns_only_an_existing_one()
    {
        var config = new DevStackConfig();
        var stateDir = Path.Combine(_root, "state");

        (await LaneCaBundle.ForSlotAsync(config, SlotInfo.Default, stateDir, true, Ct)).Should().BeNull("the shared stack (default slot) has no lane bundle");

        var slot = new SlotInfo("ab1-lane", 1, 100, "s1");
        (await LaneCaBundle.ForSlotAsync(config, slot, stateDir, false, Ct)).Should().BeNull("the lane stack never ran");
        var made = LaneCaBundle.Ensure(SlotDeriver.SlotDirectory(stateDir, slot), SelfSignedPem("localhost"), [SelfSignedPem("root")]).Path;
        (await LaneCaBundle.ForSlotAsync(config, slot, stateDir, false, Ct)).Should().Be(made);
        (await LaneCaBundle.ForSlotAsync(config, slot, stateDir, true, Ct)).Should().Be(made, "no identity configured: the existing bundle");
    }
}
