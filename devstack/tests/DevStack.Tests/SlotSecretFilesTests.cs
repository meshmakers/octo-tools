using FluentAssertions;
using Meshmakers.Octo.DevStack.Configuration;
using Meshmakers.Octo.DevStack.Runtime;

namespace Meshmakers.Octo.DevStack.Tests;

/// <summary>AB#11159: the secret files of a slot (secretFile rows) - created once, owner-only, never shown.</summary>
public sealed class SlotSecretFilesTests : IDisposable
{
    private readonly string _slotDir = Path.Combine(Path.GetTempPath(), "devstack-tests", "secret-files-" + Guid.NewGuid().ToString("N"));

    public void Dispose()
    {
        if (Directory.Exists(_slotDir))
        {
            Directory.Delete(_slotDir, recursive: true);
        }
    }

    private string FileOf(string service) => Path.Combine(_slotDir, "services", service, "client-secret");

    private SlotDerivedRow Row(params string[] services) =>
        new("aiSecret", ["OCTO_AIMCPAUTH__CLIENTSECRETFILE"], FileOf("aiServices"), services.Length == 0 ? null : services, true, SecretFile: true);

    private Dictionary<string, string?> Env(string? path) => new() { ["OCTO_AIMCPAUTH__CLIENTSECRETFILE"] = path };

    [Fact]
    public void The_first_start_creates_an_owner_only_secret_and_every_later_start_reuses_it()
    {
        var file = FileOf("aiServices");

        var first = SlotSecretFiles.Ensure([Row("aiServices")], _slotDir, "aiServices", Env(file));
        var secret = File.ReadAllText(file);
        var second = SlotSecretFiles.Ensure([Row("aiServices")], _slotDir, "aiServices", Env(file));

        first.Should().Equal(file);
        second.Should().BeEmpty("the file exists: a restart keeps the secret and so the client the service registered");
        File.ReadAllText(file).Should().Be(secret);
        secret.Should().MatchRegex("^[A-Za-z0-9_-]{43}$", "32 random bytes, base64url without padding");
        if (OperatingSystem.IsWindows())
        {
            SlotOperations.OwnerOnlyProblem(file).Should().BeNull("a new file of the current user");
        }
        else
        {
            File.GetUnixFileMode(file).Should().Be(UnixFileMode.UserRead | UnixFileMode.UserWrite, "mode 600");
        }

        first.Concat(second).Should().NotContain(p => p.Contains(secret), "the result names paths only");
    }

    [Fact]
    public void Every_slot_and_every_new_file_gets_its_own_secret()
    {
        SlotSecretFiles.NewSecret().Should().NotBe(SlotSecretFiles.NewSecret());
    }

    [Fact]
    public void A_service_outside_the_rows_scope_and_a_path_outside_the_slots_folder_are_left_alone()
    {
        var outside = Path.Combine(Path.GetTempPath(), "devstack-tests", "outside-" + Guid.NewGuid().ToString("N"), "secret");

        SlotSecretFiles.Ensure([Row("aiServices")], _slotDir, "mcpServices", Env(FileOf("aiServices"))).Should().BeEmpty();
        SlotSecretFiles.Ensure([Row("aiServices")], _slotDir, "aiServices", Env(outside)).Should().BeEmpty("the developer's own value");
        SlotSecretFiles.Ensure([Row("aiServices")], _slotDir, "aiServices", Env(null)).Should().BeEmpty();
        SlotSecretFiles.Ensure([Row("aiServices") with { SecretFile = false }], _slotDir, "aiServices", Env(FileOf("aiServices"))).Should().BeEmpty();

        File.Exists(FileOf("aiServices")).Should().BeFalse();
        File.Exists(outside).Should().BeFalse();
    }

    [Fact]
    public void A_stack_wide_secret_file_row_reaches_every_service()
    {
        SlotSecretFiles.Ensure([Row()], _slotDir, "anyService", Env(FileOf("aiServices"))).Should().Equal(FileOf("aiServices"));
    }

    [Fact]
    public void An_empty_secret_file_stops_the_start_naming_the_path_only()
    {
        var file = FileOf("aiServices");
        Directory.CreateDirectory(Path.GetDirectoryName(file)!);
        SlotOperations.WriteOwnerOnly(file, "");

        var ensure = () => SlotSecretFiles.Ensure([Row("aiServices")], _slotDir, "aiServices", Env(file));

        ensure.Should().Throw<InvalidOperationException>().WithMessage($"*{file}*empty*delete it*");
    }

    [Fact]
    public void A_secret_file_others_can_read_stops_the_start()
    {
        var file = FileOf("aiServices");
        Directory.CreateDirectory(Path.GetDirectoryName(file)!);
        const string content = "known-secret-value";
        File.WriteAllText(file, content);
        if (OperatingSystem.IsWindows())
        {
            // Windows: a file of the current user is owner-only by the daemon's rule (no ACL); the check passes.
            SlotSecretFiles.Ensure([Row("aiServices")], _slotDir, "aiServices", Env(file)).Should().BeEmpty();
            return;
        }

        File.SetUnixFileMode(file, UnixFileMode.UserRead | UnixFileMode.UserWrite | UnixFileMode.GroupRead | UnixFileMode.OtherRead);

        var ensure = () => SlotSecretFiles.Ensure([Row("aiServices")], _slotDir, "aiServices", Env(file));

        ensure.Should().Throw<InvalidOperationException>().WithMessage($"*{file}*not owner-only*")
            .Which.Message.Should().NotContain(content, "a refusal names the path, never the content");
    }
}
