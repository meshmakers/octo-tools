using System.Text.Json;
using FluentAssertions;
using Meshmakers.Octo.DevStack.Builds;
using Meshmakers.Octo.DevStack.Common;
using Meshmakers.Octo.DevStack.Configuration;
using Meshmakers.Octo.DevStack.Discovery;
using Meshmakers.Octo.DevStack.Leasing;
using Meshmakers.Octo.DevStack.Runtime;
using Meshmakers.Octo.DevStack.Tools;

namespace Meshmakers.Octo.DevStack.Tests;

/// <summary>
///     AB#9580 - a lane with its own .NET SDK (lane_dotnet). Invariant: only a lane whose owner set a dotnet root builds, tests and
///     runs its own repos' services with it; every other lane, the base lane and the shared stack keep the daemon's SDK and
///     targetFramework exactly as before (no PATH, DOTNET_ROOT or tfm change). Abuse cases: a foreign owner sets another lane's
///     SDK; a relative or fake root; a tampered setting file falls back silently to the daemon's SDK.
/// </summary>
public sealed partial class EnvironmentTests
{
    private static readonly string[] Pinned = LaneDotnet.PinnedVariables;

    /// <summary>A folder that looks like a dotnet root: the host and sdk/&lt;version&gt;.</summary>
    private string FakeDotnetRoot(string version = "11.0.101")
    {
        var root = Path.Combine(_checkout.Root, "dotnet-" + version);
        Directory.CreateDirectory(Path.Combine(root, "sdk", version));
        File.WriteAllText(Path.Combine(root, OperatingSystem.IsWindows() ? "dotnet.exe" : "dotnet"), "");
        return root;
    }

    private void EnvBuildPlan(string env, string repo) =>
        _fake.EnvPlan = $$"""{"dryRun":true,"repositories":[{"repo":"{{repo}}","mode":"dotnet","path":{{JsonSerializer.Serialize(Path.Combine(env, repo))}}}]}""";

    private PwshRunOptions BuildCallOptions(string lane) =>
        _fake.Calls.Last(c => FakePwsh.Strip(c.Body).StartsWith($"Invoke-BuildEnvironment -env '{lane}'", StringComparison.Ordinal) && !c.Body.Contains("-DryRun")).Options;

    [Fact]
    public async Task A_lane_with_its_own_dotnet_builds_with_it_and_another_lane_keeps_the_daemons()
    {
        var (_, queue, _, manager) = Guarded();
        var sdk11 = FakeDotnetRoot();
        var net11 = Env("ab1-net11", ["octo-a"]);
        var net10 = Env("ab1-net10", ["octo-b"]);
        manager.SetDotnet(LaneOwner, "ab1-net11", sdk11, "net11.0", clear: false);

        EnvBuildPlan(net11, "octo-a");
        var first = await queue.EnqueueAsync(new BuildRequest { Owner = LaneOwner, Kind = BuildKind.Env, Environment = "ab1-net11" }, Ct);
        (await WaitAsync(queue, first.Id)).State.Should().Be("succeeded");
        var own = BuildCallOptions("ab1-net11").Environment!;

        EnvBuildPlan(net10, "octo-b");
        var second = await queue.EnqueueAsync(new BuildRequest { Owner = LaneOwner, Kind = BuildKind.Env, Environment = "ab1-net10" }, Ct);
        (await WaitAsync(queue, second.Id)).State.Should().Be("succeeded");
        var other = BuildCallOptions("ab1-net10").Environment!;

        own["PATH"].Should().StartWith(sdk11 + Path.PathSeparator, "the lane's dotnet is found first on PATH");
        own["DOTNET_ROOT"].Should().Be(sdk11);
        foreach (var name in Pinned)
        {
            own.Should().ContainKey(name).WhoseValue.Should().BeNull($"{name} would pin MSBuild to the daemon's SDK");
        }

        other.Should().NotContainKey("PATH", "a lane without a setting inherits the daemon's PATH unchanged");
        other.Should().NotContainKey("DOTNET_ROOT");
        other.Keys.Should().NotIntersectWith(Pinned);
    }

    [Fact]
    public async Task A_lane_test_run_uses_the_lanes_dotnet()
    {
        _fake.Capabilities = FakePwsh.TestParams;
        var (_, queue, _, manager) = Guarded();
        var sdk11 = FakeDotnetRoot();
        Env("ab1-net11", ["octo-a"]);
        manager.SetDotnet(LaneOwner, "ab1-net11", sdk11, null, clear: false);
        _fake.Build = (_, _, _) => Task.FromResult(FakePwsh.Ok("Invoke-OctoTestRun",
            """{"success":true,"exitCode":0,"projects":[{"project":"A.Tests","state":"passed","success":true,"total":1,"passed":1,"failed":0,"skipped":0,"durationSeconds":1,"failedTests":[]}]}"""));

        var job = await queue.EnqueueAsync(new BuildRequest { Owner = LaneOwner, Kind = BuildKind.Test, Repo = "octo-a", Environment = "ab1-net11" }, Ct);
        (await WaitAsync(queue, job.Id)).State.Should().Be("succeeded");

        var env = _fake.Calls.Last(c => FakePwsh.Strip(c.Body).StartsWith("Invoke-OctoTestRun", StringComparison.Ordinal)).Options.Environment!;
        env["PATH"].Should().StartWith(sdk11 + Path.PathSeparator);
        env["DOTNET_ROOT"].Should().Be(sdk11);
        env["OCTO_DEVSTACK_JOB"].Should().Be(job.Id, "the test run's own variables stay");
    }

    [Fact]
    public async Task A_tampered_setting_fails_the_build_instead_of_using_the_daemons_sdk()
    {
        var (_, queue, _, _) = Guarded();
        var lane = Env("ab1-net11", ["octo-a"]);
        File.WriteAllText(LaneDotnet.PathOf(lane), """{"dotnetRoot":"relative/dotnet","targetFramework":"net11.0"}""");
        EnvBuildPlan(lane, "octo-a");

        var job = await queue.EnqueueAsync(new BuildRequest { Owner = LaneOwner, Kind = BuildKind.Env, Environment = "ab1-net11" }, Ct);
        var done = await WaitAsync(queue, job.Id);

        done.State.Should().Be("failed");
        _fake.BuildCalls.Should().NotContain(c => c.StartsWith("Invoke-BuildEnvironment -env 'ab1-net11'", StringComparison.Ordinal) && !c.Contains("-DryRun"),
            "no build ran with the daemon's SDK");
    }

    [Fact]
    public void Lane_dotnet_is_refused_for_a_foreign_owner_and_for_unusable_values()
    {
        var (_, _, _, manager) = Guarded();
        var sdk11 = FakeDotnetRoot();
        var lane = Env("ab1-net11", ["octo-a"]);
        var noSdk = Path.Combine(_checkout.Root, "no-sdk");
        Directory.CreateDirectory(noSdk);
        File.WriteAllText(Path.Combine(noSdk, OperatingSystem.IsWindows() ? "dotnet.exe" : "dotnet"), "");

        FluentActions.Invoking(() => manager.SetDotnet(Foreign, "ab1-net11", sdk11, "net11.0", clear: false))
            .Should().Throw<LaneOwnedException>().WithMessage("lane_dotnet refused: *belongs to owner 'reimar/AB#1234_x'*");
        FluentActions.Invoking(() => manager.SetDotnet(LaneOwner, "ab1-net11", "relative/dotnet", null, clear: false))
            .Should().Throw<ArgumentException>().WithMessage("*not an absolute path*");
        FluentActions.Invoking(() => manager.SetDotnet(LaneOwner, "ab1-net11", Path.Combine(_checkout.Root, "missing"), null, clear: false))
            .Should().Throw<ArgumentException>().WithMessage("*does not exist*");
        FluentActions.Invoking(() => manager.SetDotnet(LaneOwner, "ab1-net11", _checkout.Root, null, clear: false))
            .Should().Throw<ArgumentException>().WithMessage("*holds no dotnet host*");
        FluentActions.Invoking(() => manager.SetDotnet(LaneOwner, "ab1-net11", noSdk, null, clear: false))
            .Should().Throw<ArgumentException>().WithMessage("*holds no SDK*");
        FluentActions.Invoking(() => manager.SetDotnet(LaneOwner, "ab1-net11", null, "net11.0; rm -rf /", clear: false))
            .Should().Throw<ArgumentException>().WithMessage("*no target framework*");
        FluentActions.Invoking(() => manager.SetDotnet(LaneOwner, "ab1-net11", null, null, clear: false))
            .Should().Throw<ArgumentException>();
        FluentActions.Invoking(() => manager.SetDotnet(LaneOwner, "ab1-net11", sdk11, null, clear: true))
            .Should().Throw<ArgumentException>();

        File.Exists(LaneDotnet.PathOf(lane)).Should().BeFalse("no refused call wrote a setting");
    }

    [Fact]
    public void Lane_dotnet_keeps_a_value_left_out_and_clear_goes_back_to_the_daemons()
    {
        var (_, _, _, manager) = Guarded();
        var sdk11 = FakeDotnetRoot();
        var lane = Env("ab1-net11", ["octo-a"]);

        manager.SetDotnet(LaneOwner, "ab1-net11", sdk11, null, clear: false).After.Should().Be(new LaneDotnet(sdk11, null));
        var both = manager.SetDotnet(LaneOwner, "ab1-net11", null, "net11.0", clear: false);
        both.After.Should().Be(new LaneDotnet(sdk11, "net11.0"), "the root set before is kept");
        both.Notes.Should().Contain(n => n.Contains("11.0.101"), "the answer names the SDKs of the root");
        LaneDotnet.Read(lane).Should().Be(new LaneDotnet(sdk11, "net11.0"));

        var cleared = manager.SetDotnet(LaneOwner, "ab1-net11", null, null, clear: true);
        cleared.Before.Should().Be(new LaneDotnet(sdk11, "net11.0"));
        cleared.After.Should().BeNull();
        File.Exists(LaneDotnet.PathOf(lane)).Should().BeFalse();
        LaneDotnet.Read(lane).Should().BeNull();
    }

    [Fact]
    public void A_lane_stack_runs_its_own_repos_with_the_lanes_dotnet_and_the_base_lanes_with_the_daemons()
    {
        _checkout.Repo("octo-a");
        _checkout.Repo("octo-b");
        var store = _checkout.WriteConfig("""
                                            alpha:
                                              repo: octo-a
                                              workingDirectory: bin/${configuration}/${tfm}
                                              command: dotnet
                                              args: ["A.dll"]
                                            beta:
                                              repo: octo-b
                                              workingDirectory: bin/${configuration}/${tfm}
                                              command: dotnet
                                              args: ["B.dll"]
                                          """);
        var sdk11 = FakeDotnetRoot();
        var env = Env("ab1-net11", ["octo-a"]);
        LaneDotnet.Write(env, new LaneDotnet(sdk11, "net11.0"));
        var config = store.Load();
        var context = ServicePlanner.CreateContext(config, "wt-ab1-net11", "DebugL");

        var alpha = ServicePlanner.Plan(config, context, "alpha", null, new Dictionary<string, string?>());
        var beta = ServicePlanner.Plan(config, context, "beta", null, new Dictionary<string, string?>());

        alpha.WorkingDirectory.Should().Be(Path.Combine(env, "octo-a", "bin", "DebugL", "net11.0"));
        alpha.Env["PATH"].Should().StartWith(sdk11 + Path.PathSeparator);
        alpha.Env["DOTNET_ROOT"].Should().Be(sdk11);
        beta.WorkingDirectory.Should().Be(Path.Combine(_checkout.Lane, "octo-b", "bin", "DebugL", config.TargetFramework), "octo-b runs from the base lane");
        beta.Env.Should().NotContainKey("PATH").And.NotContainKey("DOTNET_ROOT");
    }

    [Fact]
    public void The_shared_stack_runs_a_lanes_build_with_the_lanes_dotnet_and_its_own_services_unchanged()
    {
        _checkout.Repo("octo-a");
        _checkout.Repo("octo-b");
        var store = _checkout.WriteConfig("""
                                            alpha:
                                              repo: octo-a
                                              workingDirectory: bin/${tfm}
                                              command: dotnet
                                            beta:
                                              repo: octo-b
                                              workingDirectory: bin/${tfm}
                                              command: dotnet
                                          """);
        var sdk11 = FakeDotnetRoot();
        var env = Env("ab1-net11", ["octo-a"]);
        LaneDotnet.Write(env, new LaneDotnet(sdk11, "net11.0"));
        var config = store.Load();
        var context = ServicePlanner.CreateContext(config, null, null);

        var alpha = ServicePlanner.Plan(config, context, "alpha", new ServiceOverride { Source = "lane:ab1-net11" }, new Dictionary<string, string?>());
        var alphaOwn = ServicePlanner.Plan(config, context, "alpha", null, new Dictionary<string, string?>());
        var beta = ServicePlanner.Plan(config, context, "beta", null, new Dictionary<string, string?>());

        alpha.WorkingDirectory.Should().Be(Path.Combine(env, "octo-a", "bin", "net11.0"), "UC-A: the lane's build of alpha");
        alpha.Env["DOTNET_ROOT"].Should().Be(sdk11);
        alphaOwn.WorkingDirectory.Should().EndWith(Path.Combine("bin", config.TargetFramework));
        alphaOwn.Env.Should().NotContainKey("DOTNET_ROOT", "without the override alpha is the base lane's");
        beta.Env.Should().NotContainKey("PATH");
    }

    [Fact]
    public void Setup_check_names_each_lane_with_its_own_sdk_and_fails_an_unusable_one()
    {
        _checkout.Repo("octo-a");
        var store = _checkout.WriteConfig(Services);
        var sdk11 = FakeDotnetRoot();
        LaneDotnet.Write(Env("ab1-net11", ["octo-a"]), new LaneDotnet(sdk11, "net11.0"));
        Env("ab1-net10", ["octo-a"]);
        var broken = Env("ab1-broken", ["octo-a"]);
        File.WriteAllText(LaneDotnet.PathOf(broken), """{"dotnetRoot":"/does/not/exist"}""");

        var items = SetupCheck.LaneDotnetItems(EnvironmentDiscovery.Discover(store.Load())).ToList();

        items.Select(i => (i.Name, i.State)).Should().Equal((".NET SDK of lane ab1-broken", "fail"), (".NET SDK of lane ab1-net11", "ok"));
        items[1].Detail.Should().Contain(sdk11).And.Contain("11.0.101").And.Contain("net11.0");
        items[0].Fix.Should().Contain("lane_dotnet");
    }

    [Fact]
    public async Task Lane_list_shows_the_setting_and_names_an_unusable_one()
    {
        var (_, _, _, manager) = Guarded();
        var sdk11 = FakeDotnetRoot();
        var lane = Env("ab1-net11", ["octo-a"]);
        Env("ab1-net10", ["octo-b"]);
        manager.SetDotnet(LaneOwner, "ab1-net11", sdk11, "net11.0", clear: false);

        var rows = await manager.ListAsync(null, Ct);
        rows.Single(r => r.Name == "ab1-net11").Dotnet.Should().Be(new LaneDotnet(sdk11, "net11.0"));
        rows.Single(r => r.Name == "ab1-net10").Dotnet.Should().BeNull();

        File.WriteAllText(LaneDotnet.PathOf(lane), "{ not json");
        var broken = (await manager.ListAsync("ab1-net11", Ct)).Single();
        broken.Dotnet.Should().BeNull();
        broken.DotnetProblem.Should().Contain("cannot be read");
    }
}
