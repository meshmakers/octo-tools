using FluentAssertions;
using Meshmakers.Octo.DevStack.Builds;
using Meshmakers.Octo.DevStack.Configuration;

namespace Meshmakers.Octo.DevStack.Tests;

/// <summary>
///     Which test projects run in WSL (tests.wsl, lane_test/base_test testHost): the -wslDistro / -wslProject arguments of
///     Invoke-OctoTestRun, decided without a machine (pure; the platform and the octo-tools capability are parameters).
/// </summary>
public sealed class TestRunWslTests
{
    private const string Tools = "/x/octo-tools";

    private static DevStackConfig Config(bool enabled, Dictionary<string, List<string>>? repos = null, string distro = "Ubuntu-24.04") => new()
    {
        Tests = new TestsConfig { Wsl = new WslTestsConfig { Enabled = enabled, Distro = distro, Repos = repos } }
    };

    private static readonly Dictionary<string, List<string>> MongoDocker = new() { ["octo-construction-kit-engine-mongodb"] = ["docker"] };

    [Fact]
    public void Auto_runs_the_listed_projects_in_wsl_on_a_windows_workstation_with_tests_wsl_enabled()
    {
        var (arguments, note) = BuildPlanner.WslArguments(Config(true, MongoDocker), "octo-construction-kit-engine-mongodb", "construction-kit-engine-mongodb", null, true, true, Tools);

        arguments.Should().Equal("-wslDistro 'Ubuntu-24.04'", "-wslProject 'docker'");
        note.Should().StartWith("The projects that start containers of octo-construction-kit-engine-mongodb run in WSL Ubuntu-24.04")
            .And.Contain("clean work tree").And.Contain("testHost windows");
    }

    [Theory]
    [InlineData(false, true, "tests.wsl off")]
    [InlineData(true, false, "not Windows")]
    public void Auto_leaves_everything_on_windows_when_wsl_is_off_or_absent(bool enabled, bool windows, string why)
    {
        var (arguments, note) = BuildPlanner.WslArguments(Config(enabled, MongoDocker), "octo-construction-kit-engine-mongodb", "x", "auto", windows, true, Tools);

        arguments.Should().BeEmpty(why);
        note.Should().BeNull(why);
    }

    [Fact]
    public void A_repository_without_configuration_runs_as_before()
    {
        BuildPlanner.WslArguments(Config(true, MongoDocker), "octo-asset-repo-services", "asset-repo-services", null, true, true, Tools).Arguments.Should().BeEmpty();
    }

    [Fact]
    public void Testhost_windows_runs_every_project_on_windows()
    {
        var (arguments, note) = BuildPlanner.WslArguments(Config(true, MongoDocker), "octo-construction-kit-engine-mongodb", "x", "windows", true, true, Tools);

        arguments.Should().BeEmpty();
        note.Should().BeNull();
    }

    [Fact]
    public void Testhost_wsl_runs_the_listed_projects_in_wsl_also_while_tests_wsl_is_off()
    {
        BuildPlanner.WslArguments(Config(false, MongoDocker), "octo-construction-kit-engine-mongodb", "x", "WSL", true, true, Tools).Arguments
            .Should().Equal("-wslDistro 'Ubuntu-24.04'", "-wslProject 'docker'");
    }

    [Fact]
    public void Testhost_wsl_is_refused_where_it_cannot_run_with_the_way_out()
    {
        var notListed = () => BuildPlanner.WslArguments(Config(true, MongoDocker), "octo-a", "octo-a", "wsl", true, true, Tools);
        notListed.Should().Throw<InvalidOperationException>().WithMessage("*tests.wsl.repos*lists no project of octo-a*");

        var linux = () => BuildPlanner.WslArguments(Config(true, MongoDocker), "octo-construction-kit-engine-mongodb", "x", "wsl", false, true, Tools);
        linux.Should().Throw<InvalidOperationException>().WithMessage("*only on Windows*");

        var old = () => BuildPlanner.WslArguments(Config(true, MongoDocker), "octo-construction-kit-engine-mongodb", "x", "wsl", true, false, Tools);
        old.Should().Throw<InvalidOperationException>().WithMessage("*/x/octo-tools has no -wslDistro*testHost windows*");

        var unknown = () => BuildPlanner.WslArguments(Config(true, MongoDocker), "octo-a", "octo-a", "linux", true, true, Tools);
        unknown.Should().Throw<ArgumentException>().WithMessage("*none of auto, windows, wsl*");
    }

    [Fact]
    public void An_octo_tools_without_wsl_runs_lets_auto_run_on_windows_with_a_note()
    {
        var (arguments, note) = BuildPlanner.WslArguments(Config(true, MongoDocker), "octo-construction-kit-engine-mongodb", "x", null, true, false, Tools);

        arguments.Should().BeEmpty();
        note.Should().Contain("has no -wslDistro").And.Contain("every project runs on Windows");
    }

    [Fact]
    public void Projects_are_named_quoted_and_the_repository_matches_without_the_octo_prefix()
    {
        var repos = new Dictionary<string, List<string>> { ["asset-repo-services"] = ["AssetRepo.IntegrationTests", "It's.Tests"] };
        var (arguments, note) = BuildPlanner.WslArguments(Config(true, repos, "Debian"), "octo-asset-repo-services", "octo-asset-repo-services", null, true, true, Tools);

        arguments.Should().Equal("-wslDistro 'Debian'", "-wslProject 'AssetRepo.IntegrationTests','It''s.Tests'");
        note.Should().StartWith("The projects AssetRepo.IntegrationTests, It's.Tests of octo-asset-repo-services run in WSL Debian");
    }

    [Fact]
    public void Without_repos_in_the_file_the_built_in_list_applies()
    {
        BuildPlanner.WslArguments(Config(true), "octo-construction-kit-engine-mongodb", "construction-kit-engine-mongodb", null, true, true, Tools).Arguments
            .Should().Equal("-wslDistro 'Ubuntu-24.04'", "-wslProject 'docker'");
        BuildPlanner.WslArguments(Config(true, new Dictionary<string, List<string>>()), "octo-construction-kit-engine-mongodb", "construction-kit-engine-mongodb", null, true, true, Tools).Arguments
            .Should().BeEmpty("an empty list in the file is the developer's choice, also for a repository of the built-in list");
    }

    [Fact]
    public void Tests_wsl_reads_from_devstack_yaml()
    {
        var config = ConfigStore.Parse("""
                                       tests:
                                         wsl:
                                           enabled: true
                                           distro: Ubuntu-22.04
                                           repos:
                                             octo-x: [docker]
                                             octo-y: [Y.IntegrationTests, Y.Other.Tests]
                                       """);

        config.Tests.Wsl.Enabled.Should().BeTrue();
        config.Tests.Wsl.Distro.Should().Be("Ubuntu-22.04");
        config.Tests.Wsl.Repos.Should().ContainKey("octo-y").WhoseValue.Should().Equal("Y.IntegrationTests", "Y.Other.Tests");
        ConfigStore.Parse("configuration: DebugL").Tests.Wsl.Repos.Should().BeNull("a file without tests keeps the built-in list");
    }

    [Fact]
    public void The_wsl_block_and_the_host_of_each_project_are_read_from_the_cmdlet_result()
    {
        var data = System.Text.Json.Nodes.JsonNode.Parse("""
                                                         {"wsl":{"distro":"Ubuntu-24.04","projects":["A.IntegrationTests"],"head":"0123456789abcdef0123456789abcdef01234567",
                                                          "workPath":"/home/dev/.octo-devstack/wsl/lane-1/octo-a","laneKey":"lane-1","snapshotSeconds":1.26,"sdk":"10"}}
                                                         """)!.AsObject();

        var wsl = BuildQueue.WslOf(data);

        wsl.Should().BeEquivalentTo(new BuildTestWsl("Ubuntu-24.04", ["A.IntegrationTests"], "0123456789abcdef0123456789abcdef01234567",
            "/home/dev/.octo-devstack/wsl/lane-1/octo-a", 1.3));
        BuildQueue.WslOf(System.Text.Json.Nodes.JsonNode.Parse("""{"wsl":null}""")!.AsObject()).Should().BeNull();
        BuildQueue.WslOf(null).Should().BeNull();
        BuildQueue.WslOf(System.Text.Json.Nodes.JsonNode.Parse("""{"wsl":{"distro":"Ubuntu-24.04","projects":[],"head":null}}""")!.AsObject())
            .Should().BeNull("a run in which no project went to WSL is a Windows run");
    }

    [Fact]
    public void A_test_run_that_ran_a_project_in_WSL_and_left_no_result_document_is_never_a_success()
    {
        // The step's events without the -Json document (wrapper killed, no exit marker): tests.wsl would be missing.
        static string Line(string name, string fields) =>
            $$"""{"schemaVersion":1,"ts":"2026-12-03T10:00:00Z","command":"Invoke-OctoTestRun","event":"{{name}}",{{fields}}}""";
        var plan = Line("plan", "\"repo\":\"octo-a\",\"projects\":[{\"project\":\"A.Tests\",\"runner\":\"vstest\",\"host\":\"windows\"}," +
                                "{\"project\":\"A.IntegrationTests\",\"runner\":\"vstest\",\"host\":\"wsl:Ubuntu-24.04\",\"docker\":true}],\"count\":2");
        var windowsDone = Line("testProjectDone", "\"project\":\"A.Tests\",\"success\":true,\"state\":\"passed\",\"total\":2,\"passed\":2,\"failed\":0,\"skipped\":0");
        var wslDone = Line("testProjectDone", "\"project\":\"A.IntegrationTests\",\"success\":true,\"state\":\"passed\",\"total\":3,\"passed\":3,\"failed\":0,\"skipped\":0");
        var done = Line("done", "\"success\":true,\"failedRepo\":null,\"failedStep\":null,\"elapsedSeconds\":13");

        var ranInWsl = BuildEventReader.Parse(string.Join('\n', plan, windowsDone, wslDone, done), []);
        BuildQueue.WslRunWithoutDocument(BuildKind.Test, null, ranInWsl).Should().BeTrue();
        BuildQueue.WslRunWithoutDocument(BuildKind.Test, new System.Text.Json.Nodes.JsonObject(), ranInWsl)
            .Should().BeFalse("with its document the run is judged by it, and WslOf reads tests.wsl from there");

        var wslSkipped = BuildEventReader.Parse(string.Join('\n', plan, windowsDone, done), []);
        BuildQueue.WslRunWithoutDocument(BuildKind.Test, null, wslSkipped).Should().BeFalse("the WSL project never started: nothing ran in WSL");

        var windowsOnly = BuildEventReader.Parse(string.Join('\n', Line("plan", "\"repo\":\"octo-a\",\"projects\":[{\"project\":\"A.Tests\",\"runner\":\"vstest\",\"host\":\"windows\"}],\"count\":1"),
            windowsDone, done), []);
        BuildQueue.WslRunWithoutDocument(BuildKind.Test, null, windowsOnly).Should().BeFalse();
        BuildQueue.WslRunWithoutDocument(BuildKind.Env, null, ranInWsl).Should().BeFalse("only test runs have a WSL part");
    }
}
