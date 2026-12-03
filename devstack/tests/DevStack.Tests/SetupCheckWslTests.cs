using System.Text.Json.Nodes;
using FluentAssertions;
using Meshmakers.Octo.DevStack.Configuration;
using Meshmakers.Octo.DevStack.Runtime;

namespace Meshmakers.Octo.DevStack.Tests;

/// <summary>
///     setup_check's WSL section: one line per prerequisite of octo-tools' Test-OctoWslTestHost (canned reports, no wsl.exe,
///     no pwsh), failing only while tests.wsl is enabled, "not available" without WSL.
/// </summary>
public sealed class SetupCheckWslTests : IDisposable
{
    private readonly TestCheckout _checkout = new();
    private readonly List<string> _askedDistros = [];
    private IReadOnlyList<string> _askedPaths = [];

    public void Dispose() => _checkout.Dispose();

    private const string Ready = """
                                 {"available":true,"ok":true,"distro":"Ubuntu-24.04","reason":null,"items":[
                                   {"name":"distro","state":"ok","detail":"Ubuntu-24.04 is installed and running","fix":null},
                                   {"name":"dotnet","state":"ok","detail":".NET SDK 10.0.404 (needs 10)","fix":null},
                                   {"name":"docker","state":"ok","detail":"docker info in Ubuntu-24.04 answers: 29.10.1 Docker Desktop","fix":null},
                                   {"name":"mongodump","state":"ok","detail":"mongodump version: 100.20.1","fix":null},
                                   {"name":"rsync","state":"ok","detail":"rsync copies the repository snapshot","fix":null}]}
                                 """;

    private const string MongodumpMissing = """
                                            {"available":true,"ok":false,"distro":"Ubuntu-24.04","reason":"missing: mongodump","items":[
                                              {"name":"distro","state":"ok","detail":"Ubuntu-24.04 is installed and running","fix":null},
                                              {"name":"dotnet","state":"ok","detail":".NET SDK 10.0.404 (needs 10)","fix":null},
                                              {"name":"docker","state":"ok","detail":"docker info answers","fix":null},
                                              {"name":"mongodump","state":"missing","detail":"mongodump is not on the login PATH","fix":"in WSL: download mongodb-database-tools 100.20.1"},
                                              {"name":"rsync","state":"ok","detail":"rsync copies the repository snapshot","fix":null}]}
                                            """;

    private const string NoWsl = """{"available":false,"ok":false,"distro":"Ubuntu-24.04","reason":"wsl.exe is not installed","items":[{"name":"wsl","state":"notAvailable","detail":"not available: wsl.exe is not installed","fix":"install WSL 2"}]}""";

    private SetupProbes Probes(string platform, string? report) => new(
        (_, args) => args.StartsWith("--list-sdks", StringComparison.Ordinal) ? (0, "10.0.100 [/sdk]\n") : (0, ""),
        program => program is "lsof" or "pwsh",
        path => path.EndsWith("contexts.json", StringComparison.Ordinal) || path.EndsWith("installations.json", StringComparison.Ordinal),
        () => Task.FromResult(new List<string>()),
        () => new DockerVmInfo(true, 15.6, 16, "Docker Desktop", true, 12, 6, null, DateTimeOffset.Now),
        platform,
        Path.Combine(_checkout.Root, "home"),
        (_, _) => Task.FromResult<BuildVariablesSeen?>(null),
        _ => "/opt/octo-cli/octo-cli",
        _ => true,
        (_, distro, paths) =>
        {
            _askedDistros.Add(distro);
            _askedPaths = paths;
            return Task.FromResult(report == null ? null : JsonNode.Parse(report));
        });

    private ConfigStore Store(string tests = "")
    {
        var store = _checkout.WriteConfig("""
                                            sleeper:
                                              repo: octo-x
                                              workingDirectory: .
                                              command: pwsh
                                              args: ["-NoProfile", "-NonInteractive", "-Command", "Start-Sleep 30"]
                                          """, tests);
        store.WorkspaceInfo = new WorkspaceInfo("octo-tools", _checkout.Root, Path.Combine(_checkout.Root, "octo-tools"), "lanes",
            "branches/main", _checkout.Lane, "lanes", Path.Combine(_checkout.Root, "cfg"), true, []);
        return store;
    }

    private const string Enabled = "tests:\n  wsl:\n    enabled: true\n    distro: Ubuntu-24.04";

    private static SetupItem Item(SetupReport report, string name) => report.Items.Single(i => i.Name == name);

    [Fact]
    public async Task A_ready_workstation_lists_each_prerequisite_as_ok()
    {
        var report = await new SetupCheck(Store(Enabled), Probes("windows", Ready)).RunAsync();

        report.Ok.Should().BeTrue();
        foreach (var name in new[] { "WSL distro", "WSL dotnet", "WSL docker", "WSL mongodump", "WSL rsync" })
        {
            Item(report, name).State.Should().Be("ok", name);
            Item(report, name).Fix.Should().BeNull(name);
        }

        Item(report, SetupCheck.WslItem).Detail.Should().Contain("tests.wsl enabled, distro Ubuntu-24.04");
        Item(report, "WSL mongodump").Detail.Should().Contain("100.20.1");
    }

    [Fact]
    public async Task A_missing_prerequisite_fails_with_its_fix_while_wsl_tests_are_enabled()
    {
        var report = await new SetupCheck(Store(Enabled), Probes("windows", MongodumpMissing)).RunAsync();

        report.Ok.Should().BeFalse("lane_test would fail the WSL run");
        Item(report, "WSL mongodump").State.Should().Be("fail");
        Item(report, "WSL mongodump").Fix.Should().Contain("mongodb-database-tools 100.20.1");
        Item(report, "WSL dotnet").State.Should().Be("ok");
        report.Items.Where(i => i.State == "fail").Select(i => i.Name).Should().Equal("WSL mongodump");
    }

    [Fact]
    public async Task A_missing_prerequisite_only_warns_while_wsl_tests_are_off()
    {
        var report = await new SetupCheck(Store(), Probes("windows", MongodumpMissing)).RunAsync();

        report.Ok.Should().BeTrue("the integration projects run on Windows");
        Item(report, "WSL mongodump").State.Should().Be("warn");
        Item(report, "WSL mongodump").Fix.Should().NotBeNullOrEmpty();
        Item(report, SetupCheck.WslItem).Detail.Should().Contain("tests.wsl off").And.Contain("run on Windows until you enable it");
    }

    [Fact]
    public async Task The_configured_distro_is_the_one_checked()
    {
        await new SetupCheck(Store("tests:\n  wsl:\n    enabled: true\n    distro: Debian-Test"), Probes("windows", Ready)).RunAsync();
        _askedDistros.Should().Equal("Debian-Test");

        _askedDistros.Clear();
        await new SetupCheck(Store(), Probes("windows", Ready)).RunAsync();
        _askedDistros.Should().Equal(WslTestsConfig.DefaultDistro);
    }

    [Fact]
    public async Task Without_wsl_the_section_says_not_available_and_fails_nothing_else()
    {
        var report = await new SetupCheck(Store(), Probes("windows", NoWsl)).RunAsync();

        report.Ok.Should().BeTrue();
        report.Items.Where(i => i.Name.StartsWith("WSL", StringComparison.Ordinal)).Should().ContainSingle();
        Item(report, SetupCheck.WslItem).State.Should().Be("info");
        Item(report, SetupCheck.WslItem).Detail.Should().Contain("not available").And.Contain("wsl.exe is not installed");
        Item(report, ".NET SDK").State.Should().Be("ok", "the rest of setup_check runs as before");
    }

    [Fact]
    public async Task Without_wsl_but_enabled_the_section_fails_with_the_way_out()
    {
        var report = await new SetupCheck(Store(Enabled), Probes("windows", NoWsl)).RunAsync();

        Item(report, SetupCheck.WslItem).State.Should().Be("fail");
        Item(report, SetupCheck.WslItem).Fix.Should().Contain("tests.wsl.enabled: false");
    }

    [Theory]
    [InlineData("linux")]
    [InlineData("macos")]
    public async Task Outside_windows_nothing_is_asked(string platform)
    {
        var report = await new SetupCheck(Store(Enabled), Probes(platform, Ready)).RunAsync();

        _askedDistros.Should().BeEmpty();
        Item(report, SetupCheck.WslItem).State.Should().Be("info");
        Item(report, SetupCheck.WslItem).Detail.Should().Contain("only on Windows");
    }

    [Fact]
    public async Task An_unanswered_check_and_an_old_octo_tools_are_named()
    {
        var silent = await new SetupCheck(Store(), Probes("windows", null)).RunAsync();
        Item(silent, SetupCheck.WslItem).State.Should().Be("info");
        Item(silent, SetupCheck.WslItem).Detail.Should().Contain("did not answer");

        var old = await new SetupCheck(Store(Enabled), Probes("windows", """{"missingCmdlet":true}""")).RunAsync();
        Item(old, SetupCheck.WslItem).State.Should().Be("fail");
        Item(old, SetupCheck.WslItem).Detail.Should().Contain("no Test-OctoWslTestHost");
    }

    [Fact]
    public void The_check_body_quotes_the_distro_and_asks_octo_tools()
    {
        var body = SetupCheck.WslTestHostBody("Ubu'ntu");
        body.Should().Contain("Test-OctoWslTestHost -distro 'Ubu''ntu' @__args -PassThru");
        body.Should().Contain("{\"missingCmdlet\":true}");
        body.Should().Contain("@(@() | ForEach-Object", "without repositories the default major is checked");
    }

    [Fact]
    public void The_check_body_takes_the_sdk_of_the_listed_repositories_global_json()
    {
        var body = SetupCheck.WslTestHostBody("Ubuntu-24.04", ["D:/src/branches/main/octo-construction-kit-engine-mongodb", "D:/it's/repo"]);
        body.Should().Contain("@(@('D:/src/branches/main/octo-construction-kit-engine-mongodb', 'D:/it''s/repo') | ForEach-Object { Get-OctoWslSdkRequirement -repositoryPath $_ }");
        body.Should().Contain("$__args.sdkVersion = $__sdk[0].Version; $__args.sdkRollForward = [string]$__sdk[0].RollForward");
    }

    [Fact]
    public async Task The_check_gets_the_base_lane_folders_of_the_wsl_repositories()
    {
        var repo = Path.Combine(_checkout.Lane, "octo-construction-kit-engine-mongodb");
        Directory.CreateDirectory(repo);
        await new SetupCheck(Store(Enabled), Probes("windows", Ready)).RunAsync();
        _askedPaths.Should().Contain(repo, "the built-in tests.wsl list names the repository, and setup_check checks its global.json");
    }

    [Fact]
    public void The_repositories_of_the_wsl_list_are_found_in_the_base_lane()
    {
        var lane = Path.Combine(_checkout.Root, "branches", "main");
        Directory.CreateDirectory(Path.Combine(lane, "octo-construction-kit-engine-mongodb"));
        Directory.CreateDirectory(Path.Combine(lane, "octo-asset-repo-services"));
        var config = new DevStackConfig { DefaultCheckout = lane };
        config.Tests.Wsl.Repos = new Dictionary<string, List<string>> { ["construction-kit-engine-mongodb"] = ["docker"], ["octo-asset-repo-services"] = [], ["absent"] = ["docker"] };

        SetupCheck.WslRepositoryPaths(config).Should().Equal(Path.Combine(lane, "octo-construction-kit-engine-mongodb"));
    }

    [Fact]
    public void The_built_in_configuration_lists_the_integration_repositories_and_is_off()
    {
        var wsl = ConfigStore.BuiltIn.Tests.Wsl;
        wsl.Enabled.Should().BeFalse("WSL needs the one-time setup first");
        wsl.Distro.Should().Be(WslTestsConfig.DefaultDistro);
        wsl.Repos.Should().ContainKeys("octo-construction-kit-engine-mongodb", "octo-asset-repo-services");
        wsl.Repos.Should().NotContainKey("octo-construction-kit-engine", "the engine has no test project that starts containers");
    }
}
