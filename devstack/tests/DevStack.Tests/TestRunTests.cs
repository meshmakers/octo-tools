using System.Text.Json;
using System.Text.Json.Nodes;
using FluentAssertions;
using Meshmakers.Octo.DevStack.Builds;
using Meshmakers.Octo.DevStack.Common;
using Meshmakers.Octo.DevStack.Configuration;
using Meshmakers.Octo.DevStack.Discovery;
using Meshmakers.Octo.DevStack.Leasing;
using Meshmakers.Octo.DevStack.Runtime;
using Meshmakers.Octo.DevStack.Tools;
using Microsoft.Extensions.Logging.Abstractions;
using ModelContextProtocol;

namespace Meshmakers.Octo.DevStack.Tests;

/// <summary>
///     Test runs (test_run, kind test) as jobs of the build queue: the cmdlet call, its events and result, the queue
///     class, the docker test lock, and what survives a daemon restart. <see cref="FakePwsh"/> stands in for
///     Invoke-OctoTestRun; no dotnet test, no container, no real lane.
/// </summary>
public sealed class TestRunTests : IDisposable
{
    private readonly TestCheckout _checkout = new();
    private readonly FakePwsh _fake = new() { Capabilities = FakePwsh.TestParams };
    private readonly List<StackSupervisor> _supervisors = [];

    private static CancellationToken Ct => TestContext.Current.CancellationToken;

    public void Dispose()
    {
        foreach (var pid in _supervisors.SelectMany(s => s.Runs).SelectMany(r => r.Pids()).Where(ProcessTree.IsAlive))
        {
            ProcessTree.TerminateAsync(pid, TimeSpan.FromSeconds(2), CancellationToken.None).GetAwaiter().GetResult();
        }

        _checkout.Dispose();
    }

    [Fact]
    public void The_tested_folder_is_found_by_its_exact_name_or_octo_name_only_never_by_a_guessed_part()
    {
        var a = _checkout.Repo("octo-asset-repo-services");
        _checkout.Repo("logFiles");
        var lane = _checkout.Lane;

        BuildPlanner.TestFolderOf(null, lane, "octo-asset-repo-services").Should().Be(a);
        BuildPlanner.TestFolderOf(null, lane, "asset-repo-services").Should().Be(a, "the name without 'octo-'");
        BuildPlanner.TestFolderOf(null, lane, "asset-repo").Should().BeNull("a part could name another folder than the one the cmdlet tests");
        BuildPlanner.TestFolderOf(null, lane, "log").Should().BeNull();
        BuildPlanner.TestFolderOf(new Dictionary<string, string> { ["octo-asset-repo-services"] = a }, lane, "asset").Should().BeNull();
    }

    [Fact]
    public void An_adopted_checkout_keeps_the_repository_name_of_the_manifest_for_the_wsl_selection()
    {
        const string adopted = @"C:\worktrees\asset-fix";
        var manifest = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase) { ["octo-construction-kit-engine-mongodb"] = adopted };

        var checkout = BuildPlanner.TestCheckoutOf(manifest, _checkout.Lane, "construction-kit-engine-mongodb");

        checkout.Should().Be(("octo-construction-kit-engine-mongodb", adopted), "the folder name asset-fix is no repository name");
        BuildPlanner.WslArguments(new DevStackConfig { Tests = new TestsConfig { Wsl = new WslTestsConfig { Enabled = true } } }, checkout!.Value.Name,
                "construction-kit-engine-mongodb", null, true, true, "octo-tools").Arguments
            .Should().Equal("-wslDistro 'Ubuntu-24.04'", "-wslProject 'docker'");
    }

    [Fact]
    public async Task A_test_run_whose_repo_is_only_a_part_of_a_name_warns_that_it_stops_nothing()
    {
        var queue = Create();

        var plan = await queue.Plan(Tests("oct"));

        plan.Warnings.Should().Contain(w => w.StartsWith("'oct' names no repository folder exactly", StringComparison.Ordinal) && w.Contains("stops no service"));
        (await queue.Plan(Tests("octo-a"))).Warnings.Should().NotContain(w => w.Contains("names no repository folder"));
    }

    /// <summary>The supervisor of the last <see cref="Create"/> (alpha runs from octo-a, beta from octo-b, sleeper from nothing that exists).</summary>
    private StackSupervisor Supervisor => _supervisors[^1];

    private BuildQueue Create(FakePwsh? fake = null, Func<ConfigStore, DockerVm>? docker = null, TimeSpan? probeRetry = null,
        IBuildLauncher? launcher = null, TimeSpan? idleTimeout = null, TimeSpan? testLogScanInterval = null, TimeSpan? busyCpu = null,
        TimeSpan? cpuSampleInterval = null, Func<string, string, TimeSpan?>? wslCpu = null, TimeSpan? testTimeout = null)
    {
        _checkout.Repo("octo-a");
        _checkout.Repo("octo-b");
        var store = _checkout.WriteConfig("""
                                            sleeper:
                                              repo: octo-x
                                              workingDirectory: .
                                              command: pwsh
                                              args: ["-NoProfile", "-NonInteractive", "-Command", "Start-Sleep 30"]
                                            alpha:
                                              repo: octo-a
                                              workingDirectory: .
                                              command: pwsh
                                              args: ["-NoProfile", "-NonInteractive", "-Command", "Start-Sleep 30"]
                                            beta:
                                              repo: octo-b
                                              workingDirectory: .
                                              command: pwsh
                                              args: ["-NoProfile", "-NonInteractive", "-Command", "Start-Sleep 30"]
                                          """);
        var paths = new DevStackPaths(_checkout.StateDirectory);
        var state = new StateStore(paths);
        state.Load();
        var supervisor = new StackSupervisor(store, new LeaseManager(), state, NullLogger<StackSupervisor>.Instance, external: new ExternalDetector(store));
        _supervisors.Add(supervisor);
        return new BuildQueue(store, supervisor, supervisor.Leases.Default, paths, NullLogger<BuildQueue>.Instance, fake ?? _fake, state, null,
            new BuildQueueOptions
            {
                PollInterval = TimeSpan.FromMilliseconds(30), Docker = docker?.Invoke(store), EarlyRecheck = TimeSpan.FromMilliseconds(40),
                EarlyProbeRetry = probeRetry ?? TimeSpan.FromSeconds(60), IdleTimeout = idleTimeout ?? TimeSpan.FromMinutes(20),
                TestLogScanInterval = testLogScanInterval ?? TimeSpan.FromMilliseconds(50),
                BusyCpu = busyCpu ?? TimeSpan.FromSeconds(2), CpuSampleInterval = cpuSampleInterval ?? TimeSpan.FromSeconds(30),
                WslCpu = wslCpu ?? ((_, _) => null), TestTimeout = testTimeout ?? TimeSpan.FromHours(3)
            }, () => Task.FromResult(ExternalSnapshot.Empty), launcher: launcher);
    }

    /// <summary>An environment folder with a manifest, as New-OctoEnvironment leaves it.</summary>
    private void Env(string name, params string[] repos)
    {
        var folder = Path.Combine(_checkout.Root, "wt-" + name);
        Directory.CreateDirectory(Path.Combine(folder, ".octo"));
        File.WriteAllText(Path.Combine(folder, "Octo.User.props"), "<Project />");
        foreach (var repo in repos)
        {
            Directory.CreateDirectory(Path.Combine(folder, repo));
        }

        var manifest = new
        {
            schemaVersion = 1, name, workItem = "AB#1234", @base = "branches/main", created = "2026-11-09T09:00:00+01:00", owner = "reimar/AB#1234_x",
            repos = repos.Select(r => new { name = r, role = "feature", path = Path.Combine(folder, r), branch = "reimar/AB#1234_x", baseCommit = "abc123" }),
            slot = (string?)null
        };
        File.WriteAllText(EnvironmentDiscovery.ManifestPath(folder), JsonSerializer.Serialize(manifest, JsonSerializerOptions.Web));
    }

    private static async Task<BuildStatus> WaitAsync(BuildQueue queue, string id, Func<BuildStatus, bool>? until = null)
    {
        // A generous bound: the condition decides; a loaded machine only makes a job (a real pwsh process) take longer.
        var deadline = DateTime.UtcNow.AddMinutes(5);
        while (true)
        {
            var status = queue.Get(id);
            if (until?.Invoke(status) ?? status.Times.FinishedAt != null)
            {
                return status;
            }

            if (DateTime.UtcNow > deadline)
            {
                throw new TimeoutException($"job {id} stays {status.State}: {status.Outcome?.Summary} | {string.Join("; ", status.Notes)}");
            }

            await Task.Delay(20, Ct);
        }
    }

    private static BuildRequest Tests(string repo, string? env = null, string owner = "s1") => new() { Owner = owner, Kind = BuildKind.Test, Repo = repo, Environment = env };

    private static void Event(string body, string name, string fields) => FakePwsh.Event(FakePwsh.EventsFile(body)!, "Invoke-OctoTestRun", name, fields);

    private const string Passed =
        """{"success":true,"exitCode":0,"repo":"octo-a","totals":{"total":3,"passed":3,"failed":0,"skipped":0},"projects":[{"project":"A.Tests","state":"passed","success":true,"total":3,"passed":3,"failed":0,"skipped":0,"durationSeconds":4.2,"failedTests":[]}]}""";

    /// <summary>Blocks the fake's test runs until released; the bodies of the calls that started are recorded.</summary>
    private (TaskCompletionSource Release, List<string> Started) Block(FakePwsh? fake = null)
    {
        var release = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var started = new List<string>();
        (fake ?? _fake).Build = async (body, _, _) =>
        {
            lock (started)
            {
                started.Add(body);
            }

            await release.Task;
            return FakePwsh.Ok(FakePwsh.Command(body), body.StartsWith("Invoke-OctoTestRun", StringComparison.Ordinal) ? Passed : """{"success":true,"exitCode":0,"repositories":[]}""");
        };
        return (release, started);
    }

    // ---------- the call and its result ----------

    [Fact]
    public async Task A_test_run_calls_the_cmdlet_and_reports_the_failed_tests_by_name()
    {
        var failures = string.Join(",", Enumerable.Range(1, 25).Select(i =>
            $$"""{"name":"B.Tests.Orders.Test{{i}}","displayName":"Test{{i}}(x: 1)","outcome":"Failed","message":"Expected {{i}} but found 0 at https://user:pw@feed.example/x","stackFrame":"at B.Tests.Orders.Test{{i}}() in Orders.cs:line {{i}}","durationSeconds":0.1}"""));
        var logB = Path.Combine(_checkout.Root, "dotnet-test-b.log");
        _fake.Build = (body, _, _) =>
        {
            File.WriteAllText(logB, "  Failed Test1 [12 ms]\n  Error Message:\n   Expected 1 but found 0\n");
            Event(body, "plan", """ "repo":"octo-a","environment":null,"projects":[{"project":"A.Tests","docker":false,"noBuild":true,"buildReason":null,"skip":false},{"project":"B.Tests","docker":true,"noBuild":false,"buildReason":"source changed after the last build (src/B/Orders.cs)","skip":false}],"count":2 """.Trim());
            Event(body, "testProjectStart", "\"repo\":\"octo-a\",\"project\":\"A.Tests\",\"index\":1,\"count\":2,\"docker\":false,\"noBuild\":true");
            Event(body, "testProjectDone", "\"repo\":\"octo-a\",\"project\":\"A.Tests\",\"index\":1,\"count\":2,\"success\":true,\"state\":\"passed\",\"total\":40,\"passed\":39,\"failed\":0,\"skipped\":1,\"seconds\":6.5,\"trx\":[],\"logFile\":null");
            Event(body, "testProjectStart", "\"repo\":\"octo-a\",\"project\":\"B.Tests\",\"index\":2,\"count\":2,\"docker\":true,\"noBuild\":false");
            Event(body, "testProjectDone", $"\"repo\":\"octo-a\",\"project\":\"B.Tests\",\"index\":2,\"count\":2,\"success\":false,\"state\":\"failed\",\"total\":30,\"passed\":5,\"failed\":25,\"skipped\":0,\"seconds\":12,\"trx\":[],\"logFile\":{JsonSerializer.Serialize(logB)}");
            Event(body, "done", "\"success\":false,\"failedRepo\":\"octo-a\",\"failedProject\":\"B.Tests\",\"failedStep\":\"tests\",\"elapsedSeconds\":19,\"total\":70,\"passed\":44,\"failed\":25,\"skipped\":1");
            return Task.FromResult(FakePwsh.Ok("Invoke-OctoTestRun",
                $$"""{"success":false,"exitCode":1,"failedStep":"tests","failedProject":"B.Tests","repo":"octo-a","totals":{"total":70,"passed":44,"failed":25,"skipped":1},"projects":[{"project":"A.Tests","state":"passed","success":true,"docker":false,"total":40,"passed":39,"failed":0,"skipped":1,"durationSeconds":6.5,"failedTests":[]},{"project":"B.Tests","state":"failed","success":false,"docker":true,"buildReason":"source changed after the last build (src/B/Orders.cs)","total":30,"passed":5,"failed":25,"skipped":0,"durationSeconds":12,"failedTests":[{{failures}}],"truncated":false,"logFile":"{{logB.Replace("\\", "\\\\")}}"}]}""",
                exitCode: 1));
        };
        var queue = Create();

        var job = await queue.EnqueueAsync(new BuildRequest
        {
            Owner = "s1", Kind = BuildKind.Test, Repo = "octo-a", Projects = ["A.Tests", "B.Tests"], Filter = "Category!=Slow"
        }, Ct);
        var done = await WaitAsync(queue, job.Id);

        _fake.BuildCalls.Single().Should().StartWith(
            "Invoke-OctoTestRun -branch 'branches/main' -repo 'octo-a' -project 'A.Tests','B.Tests' -filter 'Category!=Slow' -Json -EventsFile ");
        done.Kind.Should().Be("test");
        done.Target.Should().Be("branches/main: tests of octo-a");
        done.State.Should().Be("failed");
        done.Outcome.Should().BeEquivalentTo(new { FailedRepo = "B.Tests", FailedStep = "tests", Summary = "25 of 70 test(s) failed in B.Tests" });
        done.Outcome!.Hint.Should().Contain("rerunFailed=true");
        done.Tests.Should().BeEquivalentTo(new { Total = 70, Passed = 44, Failed = 25, Skipped = 1, LockWait = (string?)null });
        done.Tests!.Projects.Select(p => p.Project).Should().Equal(["B.Tests", "A.Tests"], "failed projects first");
        var failed = done.Tests.Projects[0];
        failed.Should().BeEquivalentTo(new { State = "failed", Total = 30, Failed = 25, Seconds = 12.0, Docker = true, MoreFailed = 5, BuildReason = "source changed after the last build (src/B/Orders.cs)" });
        failed.FailedTests.Should().HaveCount(20, "the compact status lists 20 failed tests per project");
        failed.FailedTests[0].Should().Be(new BuildFailedTest("B.Tests.Orders.Test1", "Expected 1 but found 0 at https://***@feed.example/x", "at B.Tests.Orders.Test1() in Orders.cs:line 1"));
        done.Progress!.Projects!.Select(r => (r.Project, r.State)).Should().Equal(("A.Tests", "done"), ("B.Tests", "failed"));
        done.Progress.Repos.Should().BeNull("a test run's rows are test projects");
        var progressJson = JsonSerializer.SerializeToNode(done.Progress, ModelContextProtocol.McpJsonUtilities.DefaultOptions)!.AsObject();
        progressJson["projectCount"]!.GetValue<int>().Should().Be(2);
        var firstRow = progressJson["projects"]![0]!.AsObject();
        firstRow.First().Key.Should().Be("project", "the row is named first");
        firstRow["project"]!.GetValue<string>().Should().Be("A.Tests");
        firstRow.ContainsKey("repo").Should().BeFalse();
        progressJson.ContainsKey("repoCount").Should().BeFalse();
        progressJson.ContainsKey("repos").Should().BeFalse();

        queue.Get(job.Id, "B.Tests").Tests!.Projects.Single().FailedTests.Should().HaveCount(25, "project=X lists all of them");
        // The project's dotnet-test.log is kept like a repo's build log.
        queue.Output(job.Id, "B.Tests").Log.Should().BeEquivalentTo(new { Selected = "B.Tests", Source = "kept" });
    }

    [Fact]
    public async Task A_passed_run_of_an_environment_names_the_environment_and_counts_the_tests()
    {
        Env("ab1-one", "octo-a");
        _fake.Build = (_, _, _) => Task.FromResult(FakePwsh.Ok("Invoke-OctoTestRun", Passed));
        var queue = Create();

        var done = await WaitAsync(queue, (await queue.EnqueueAsync(Tests("octo-a", "ab1-one"), Ct)).Id);

        _fake.BuildCalls.Single().Should().StartWith("Invoke-OctoTestRun -env 'ab1-one' -repo 'octo-a' -Json");
        done.State.Should().Be("succeeded");
        done.Env.Should().Be("ab1-one");
        done.Outcome!.Summary.Should().Be("3 test(s) passed in 1 project(s)");
        done.Tests!.Projects.Single().Should().BeEquivalentTo(new { Project = "A.Tests", State = "passed", Total = 3, Seconds = 4.2 });
    }

    [Fact]
    public async Task A_run_with_wsl_projects_names_each_projects_host_and_the_commit_wsl_tested()
    {
        _fake.Build = (body, _, _) =>
        {
            Event(body, "plan", "\"repo\":\"octo-a\",\"environment\":null,\"projects\":[{\"project\":\"A.Tests\",\"runner\":\"vstest\",\"host\":\"windows\",\"docker\":false,\"noBuild\":true,\"skip\":false}," +
                                "{\"project\":\"A.IntegrationTests\",\"runner\":\"vstest\",\"host\":\"wsl:Ubuntu-24.04\",\"docker\":true,\"noBuild\":false,\"skip\":false}],\"count\":2");
            return Task.FromResult(FakePwsh.Ok("Invoke-OctoTestRun",
                """{"success":true,"exitCode":0,"repo":"octo-a","totals":{"total":5,"passed":5,"failed":0,"skipped":0}""" +
                ""","wsl":{"distro":"Ubuntu-24.04","projects":["A.IntegrationTests"],"head":"0123456789abcdef0123456789abcdef01234567","workPath":"/home/dev/.octo-devstack/wsl/main-1/octo-a","snapshotSeconds":2.04}""" +
                ""","projects":[{"project":"A.Tests","state":"passed","success":true,"runner":"vstest","host":"windows","total":2,"passed":2,"failed":0,"skipped":0,"failedTests":[]},""" +
                """{"project":"A.IntegrationTests","state":"passed","success":true,"runner":"vstest","host":"wsl:Ubuntu-24.04","docker":true,"total":3,"passed":3,"failed":0,"skipped":0,"failedTests":[]}]}"""));
        };
        var queue = Create();

        var done = await WaitAsync(queue, (await queue.EnqueueAsync(Tests("octo-a"), Ct)).Id);

        done.State.Should().Be("succeeded");
        done.Tests!.Projects.Single(p => p.Project == "A.Tests").Host.Should().Be("windows");
        done.Tests.Projects.Single(p => p.Project == "A.IntegrationTests").Host.Should().Be("wsl:Ubuntu-24.04");
        done.Tests.Wsl.Should().BeEquivalentTo(new BuildTestWsl("Ubuntu-24.04", ["A.IntegrationTests"], "0123456789abcdef0123456789abcdef01234567",
            "/home/dev/.octo-devstack/wsl/main-1/octo-a", 2.0));
    }

    [Fact]
    public async Task A_run_the_wsl_host_refused_fails_with_the_reason()
    {
        _fake.Build = (_, _, _) => Task.FromResult(FakePwsh.Ok("Invoke-OctoTestRun",
            """{"success":false,"exitCode":1,"error":"The WSL test host Ubuntu-24.04 is not ready for A.IntegrationTests: mongodump: mongodump is not on the login PATH - fix: install it","failedStep":"wsl","repo":"octo-a","totals":{"total":0,"passed":0,"failed":0,"skipped":0},"wsl":{"distro":"Ubuntu-24.04","projects":["A.IntegrationTests"]},"projects":[]}""",
            exitCode: 1));
        var queue = Create();

        var done = await WaitAsync(queue, (await queue.EnqueueAsync(Tests("octo-a"), Ct)).Id);

        done.State.Should().Be("failed");
        done.Outcome!.FailedStep.Should().Be("wsl");
        done.Outcome.Summary.Should().Contain("mongodump is not on the login PATH");
    }

    [Fact]
    public async Task The_test_host_reaches_the_cmdlet_only_on_request_and_is_part_of_the_run()
    {
        var queue = Create();

        await WaitAsync(queue, (await queue.EnqueueAsync(Tests("octo-a") with { TestHost = "windows" }, Ct)).Id);

        _fake.BuildCalls.Last().Should().StartWith("Invoke-OctoTestRun -branch 'branches/main' -repo 'octo-a' -Json", "windows adds nothing");
        var refused = () => queue.EnqueueAsync(Tests("octo-a") with { TestHost = "mars" }, Ct);
        (await refused.Should().ThrowAsync<ArgumentException>()).WithMessage("*none of auto, windows, wsl*");
    }

    // ---------- usual durations ----------

    /// <summary>A run of octo-a whose projects end passed (A, 6.5 s), failed (B, 12 s) and noTests (C).</summary>
    private void ThreeProjects() =>
        _fake.Build = (body, _, _) =>
        {
            Event(body, "testProjectStart", "\"repo\":\"octo-a\",\"project\":\"A.Tests\",\"index\":1,\"count\":3,\"noBuild\":false");
            Event(body, "testProjectDone", "\"repo\":\"octo-a\",\"project\":\"A.Tests\",\"index\":1,\"count\":3,\"success\":true,\"state\":\"passed\",\"total\":4,\"passed\":4,\"failed\":0,\"skipped\":0,\"seconds\":6.5");
            Event(body, "testProjectDone", "\"repo\":\"octo-a\",\"project\":\"B.Tests\",\"index\":2,\"count\":3,\"success\":false,\"state\":\"failed\",\"total\":2,\"passed\":1,\"failed\":1,\"skipped\":0,\"seconds\":12");
            Event(body, "testProjectDone", "\"repo\":\"octo-a\",\"project\":\"C.Tests\",\"index\":3,\"count\":3,\"success\":false,\"state\":\"noTests\",\"total\":0,\"passed\":0,\"failed\":0,\"skipped\":0,\"seconds\":1");
            return Task.FromResult(FakePwsh.Ok("Invoke-OctoTestRun",
                """{"success":false,"exitCode":1,"repo":"octo-a","totals":{"total":6,"passed":5,"failed":1,"skipped":0},"projects":[{"project":"A.Tests","state":"passed","success":true,"total":4,"passed":4,"failed":0,"skipped":0,"durationSeconds":6.5,"failedTests":[]},{"project":"B.Tests","state":"failed","success":false,"total":2,"passed":1,"failed":1,"skipped":0,"durationSeconds":12,"failedTests":[]},{"project":"C.Tests","state":"noTests","success":false,"total":0,"passed":0,"failed":0,"skipped":0,"durationSeconds":1,"failedTests":[]}]}""",
                exitCode: 1));
        };

    [Fact]
    public async Task A_whole_test_run_records_what_its_projects_took_and_a_filtered_run_records_nothing()
    {
        ThreeProjects();
        var queue = Create();

        await WaitAsync(queue, (await queue.EnqueueAsync(Tests("octo-a"), Ct)).Id);
        await WaitAsync(queue, (await queue.EnqueueAsync(new BuildRequest { Owner = "s1", Kind = BuildKind.Test, Repo = "octo-a", Filter = "Name~X" }, Ct)).Id);
        await WaitAsync(queue, (await queue.EnqueueAsync(new BuildRequest { Owner = "s1", Kind = BuildKind.Test, Repo = "octo-a", RerunFailed = true }, Ct)).Id);

        var stats = queue.DurationStats("a");
        stats.Select(s => (s.Kind, s.Repo, s.Project, s.CompilesFirst, s.Samples, s.LastSeconds)).Should().BeEquivalentTo(
            [(DurationKind.Test, "octo-a", "B.Tests", (bool?)null, 1, 12.0), (DurationKind.Test, "octo-a", "A.Tests", (bool?)true, 1, 6.5)],
            "passed and failed projects count, a project without tests does not, and neither does a run of a filter or of the failed tests");
        queue.DurationStats("octo-b").Should().BeEmpty();
    }

    [Fact]
    public async Task A_test_run_without_project_events_records_the_durations_of_its_result()
    {
        // Only the cmdlet's result document: A.Tests passed in 4.2 s (Passed), no testProject* events.
        _fake.Build = (_, _, _) => Task.FromResult(FakePwsh.Ok("Invoke-OctoTestRun", Passed));
        var queue = Create();

        await WaitAsync(queue, (await queue.EnqueueAsync(Tests("octo-a"), Ct)).Id);

        queue.DurationStats("octo-a").Should().ContainSingle().Which.Should()
            .BeEquivalentTo(new { Project = "A.Tests", LastSeconds = 4.2, CompilesFirst = (bool?)null }, "the result's project state counts like an event's");
    }

    [Fact]
    public async Task A_test_run_of_a_worktree_records_under_the_repository_the_cmdlet_reports()
    {
        var queue = Create();
        _checkout.Repo("wt-8625-octo-a");
        _fake.Build = (body, _, _) =>
        {
            Event(body, "plan", "\"repo\":\"octo-a\",\"environment\":null,\"projects\":[{\"project\":\"A.Tests\",\"docker\":false,\"noBuild\":true,\"skip\":false}],\"count\":1");
            Event(body, "testProjectStart", "\"repo\":\"octo-a\",\"project\":\"A.Tests\",\"index\":1,\"count\":1,\"noBuild\":true");
            Event(body, "testProjectDone", "\"repo\":\"octo-a\",\"project\":\"A.Tests\",\"index\":1,\"count\":1,\"success\":true,\"state\":\"passed\",\"total\":3,\"passed\":3,\"failed\":0,\"skipped\":0,\"seconds\":4.2");
            return Task.FromResult(FakePwsh.Ok("Invoke-OctoTestRun", Passed));
        };

        await WaitAsync(queue, (await queue.EnqueueAsync(Tests("wt-8625-octo-a"), Ct)).Id);

        queue.DurationStats("octo-a").Should().ContainSingle().Which.Should().BeEquivalentTo(new { Repo = "octo-a", Project = "A.Tests", CompilesFirst = (bool?)false },
            "a worktree's test run belongs to the repository it tests, not to its folder's name");
        queue.DurationStats().Should().NotContain(s => s.Repo == "wt-8625-octo-a");
    }

    [Fact]
    public async Task A_test_project_that_runs_far_longer_than_usual_is_overdue()
    {
        var history = new BuildHistory(new DevStackPaths(_checkout.StateDirectory));
        foreach (var s in new[] { 10.0, 11, 12 })
        {
            history.RecordTest(_checkout.Lane, "octo-a", "A.Tests", false, "DebugL", s);
            history.RecordTest(_checkout.Lane, "octo-a", "A.Tests", true, "DebugL", s * 100);
        }

        var release = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        _fake.Build = async (body, _, _) =>
        {
            // A.Tests started ten minutes ago on its last build; such runs usually take 11 s, their limit is 131 s.
            var ts = DateTimeOffset.UtcNow.AddMinutes(-10).ToString("O");
            File.AppendAllText(FakePwsh.EventsFile(body)!,
                $$"""{"schemaVersion":1,"ts":"{{ts}}","command":"Invoke-OctoTestRun","event":"testProjectStart","repo":"octo-a","project":"A.Tests","index":1,"count":2,"noBuild":true}""" + "\n");
            await release.Task;
            return FakePwsh.Ok("Invoke-OctoTestRun", Passed);
        };
        var queue = Create();
        var job = await queue.EnqueueAsync(Tests("octo-a"), Ct);

        var running = await WaitAsync(queue, job.Id, s => s.Progress?.Current != null);
        running.Progress!.Current.Should().BeEquivalentTo(new { Project = "A.Tests", TypicalSeconds = (double?)11, LimitSeconds = (double?)131, Overdue = (bool?)true });
        var json = JsonSerializer.SerializeToNode(running.Progress.Current, McpJsonUtilities.DefaultOptions)!.AsObject();
        json["overdue"]!.GetValue<bool>().Should().BeTrue();
        json["typicalSeconds"]!.GetValue<double>().Should().Be(11);

        release.SetResult();
        var done = await WaitAsync(queue, job.Id);
        done.Progress!.Current.Should().BeNull("a finished run has no current project");
    }

    // octo-tools AB#8832: runner per project, noMatch, noTests as a failure, the names of passed tests.
    private static readonly string GapsParams = FakePwsh.TestParams.Replace("\"rerunFailed\",", "\"rerunFailed\",\"includePassed\",\"maxPassed\",");

    [Fact]
    public async Task A_filter_that_matches_in_one_project_only_succeeds_and_names_runner_and_passed_tests_on_request()
    {
        GapsParams.Should().Contain("includePassed");
        _fake.Capabilities = GapsParams;
        _fake.Build = (body, _, _) =>
        {
            Event(body, "plan", "\"repo\":\"octo-a\",\"environment\":null,\"projects\":[{\"project\":\"A.Tests\",\"docker\":false,\"noBuild\":true,\"skip\":false},{\"project\":\"B.Tests\",\"docker\":false,\"noBuild\":true,\"skip\":false}],\"count\":2");
            Event(body, "testProjectDone", "\"repo\":\"octo-a\",\"project\":\"B.Tests\",\"index\":2,\"count\":2,\"success\":true,\"state\":\"noMatch\",\"total\":0,\"passed\":0,\"failed\":0,\"skipped\":0,\"seconds\":1");
            return Task.FromResult(FakePwsh.Ok("Invoke-OctoTestRun",
                """{"success":true,"exitCode":0,"repo":"octo-a","totals":{"total":2,"passed":2,"failed":0,"skipped":0},"projects":[{"project":"A.Tests","state":"passed","success":true,"runner":"vstest","total":2,"passed":2,"failed":0,"skipped":0,"durationSeconds":1.5,"failedTests":[],"passedTests":["A.X.One","A.X.Two"],"passedTruncated":true},{"project":"B.Tests","state":"noMatch","success":true,"runner":"mtp","note":"no test matched the filter","total":0,"passed":0,"failed":0,"skipped":0,"failedTests":[],"passedTests":[],"passedTruncated":false}]}"""));
        };
        var queue = Create();

        var job = await queue.EnqueueAsync(Tests("octo-a") with { Filter = "FullyQualifiedName~X", IncludePassed = true, MaxPassed = 50 }, Ct);
        var done = await WaitAsync(queue, job.Id);

        _fake.BuildCalls.Single().Should().StartWith("Invoke-OctoTestRun -branch 'branches/main' -repo 'octo-a' -filter 'FullyQualifiedName~X' -includePassed -maxPassed 50 -Json");
        done.State.Should().Be("succeeded");
        done.Outcome!.Summary.Should().Be("2 test(s) passed in 1 project(s); the filter matched nothing in 1 project(s)");
        done.Tests!.Projects.Should().BeEquivalentTo(new object[]
        {
            new { Project = "A.Tests", State = "passed", Runner = "vstest", PassedListed = 2, PassedTruncated = true, PassedTests = (IReadOnlyList<string>?)null },
            new { Project = "B.Tests", State = "noMatch", Runner = "mtp", Note = "no test matched the filter", PassedListed = (int?)null }
        });
        done.Progress!.Projects.Should().OnlyContain(r => r.State == "done", "noMatch is a success");
        queue.Get(job.Id, includePassed: true).Tests!.Projects[0].PassedTests.Should().Equal("A.X.One", "A.X.Two");
    }

    [Fact]
    public async Task A_rebuild_because_octo_tools_missed_the_build_output_in_the_repositorys_bin_folder_is_explained()
    {
        // The repository builds into <repo>/bin/DebugL; octo-tools looks below <project>/bin/DebugL only.
        var output = Directory.CreateDirectory(Path.Combine(_checkout.Lane, "octo-a", "bin", "DebugL", "A.Tests", "net10.0")).FullName;
        File.WriteAllText(Path.Combine(output, "A.Tests.dll"), "");
        _fake.Build = (body, _, _) => Task.FromResult(FakePwsh.Ok("Invoke-OctoTestRun",
            """{"success":true,"exitCode":0,"repo":"octo-a","totals":{"total":2,"passed":2,"failed":0,"skipped":0},"projects":[""" +
            """{"project":"A.Tests","state":"passed","success":true,"buildReason":"no DebugL build output of A.Tests","total":1,"passed":1,"failed":0,"skipped":0,"failedTests":[]},""" +
            """{"project":"B.Tests","state":"passed","success":true,"buildReason":"no DebugL build output of B.Tests","total":1,"passed":1,"failed":0,"skipped":0,"failedTests":[]}]}"""));
        var queue = Create();

        var done = await WaitAsync(queue, (await queue.EnqueueAsync(Tests("octo-a"), Ct)).Id);

        var a = done.Tests!.Projects.Single(p => p.Project == "A.Tests").BuildReason;
        a.Should().StartWith("no DebugL build output of A.Tests - the assembly exists in <repo>/bin/DebugL (this repository builds there), but octo-tools looks " +
                             "only below <project>/bin/DebugL, so a test run compiles the test projects itself (harmless", "read after the run: no claim about an earlier build");
        done.Tests.Projects.Single(p => p.Project == "B.Tests").BuildReason.Should().Be("no DebugL build output of B.Tests", "B.Tests.dll is nowhere: really not built");

        BuildQueue.ExplainBuildReasons([new BuildTestProject("A.Tests", "passed", 1, 1, 0, 0, 1, [], BuildReason: "source changed after the last build (x.cs)")],
                Path.Combine(_checkout.Lane, "octo-a"), "DebugL")
            .Single().BuildReason.Should().Be("source changed after the last build (x.cs)", "only a missing build output is explained");
    }

    [Fact]
    public async Task A_project_that_runs_no_test_without_a_filter_fails_the_run()
    {
        _fake.Capabilities = GapsParams;
        _fake.Build = (body, _, _) =>
        {
            Event(body, "plan", "\"repo\":\"octo-a\",\"environment\":null,\"projects\":[{\"project\":\"C.Tests\",\"docker\":false,\"noBuild\":true,\"skip\":false}],\"count\":1");
            Event(body, "testProjectDone", "\"repo\":\"octo-a\",\"project\":\"C.Tests\",\"index\":1,\"count\":1,\"success\":false,\"state\":\"noTests\",\"total\":0,\"passed\":0,\"failed\":0,\"skipped\":0,\"seconds\":1");
            return Task.FromResult(FakePwsh.Ok("Invoke-OctoTestRun",
                """{"success":false,"exitCode":1,"failedStep":"tests","failedProject":"C.Tests","repo":"octo-a","totals":{"total":0,"passed":0,"failed":0,"skipped":0},"projects":[{"project":"C.Tests","state":"noTests","success":false,"runner":"mtp","note":"the project ran no test","total":0,"passed":0,"failed":0,"skipped":0,"failedTests":[]}]}""", exitCode: 1));
        };
        var queue = Create();

        var done = await WaitAsync(queue, (await queue.EnqueueAsync(Tests("octo-a"), Ct)).Id);

        done.State.Should().Be("failed");
        done.Outcome.Should().BeEquivalentTo(new { FailedStep = "tests", FailedRepo = "C.Tests", Summary = "no test ran in C.Tests" });
        done.Tests!.Projects.Single().Should().BeEquivalentTo(new { Project = "C.Tests", State = "noTests", Runner = "mtp", Note = "the project ran no test" });
        done.Progress!.Projects!.Single().State.Should().Be("failed");
    }

    [Fact]
    public async Task The_names_of_passed_tests_need_an_octo_tools_that_has_them()
    {
        var queue = Create();

        var run = () => queue.EnqueueAsync(Tests("octo-a") with { IncludePassed = true }, Ct);

        (await run.Should().ThrowAsync<InvalidOperationException>()).WithMessage("*has no -includePassed*AB#8832*");
        // Without the parameter the older cmdlet is called as before.
        _fake.Build = (_, _, _) => Task.FromResult(FakePwsh.Ok("Invoke-OctoTestRun", Passed));
        (await WaitAsync(queue, (await queue.EnqueueAsync(Tests("octo-a"), Ct)).Id)).Tests!.Projects.Single().Runner.Should().BeNull();
    }

    // octo-tools AB#9829: a plain run leaves the slow categories out; includeSlow runs them too.
    private static readonly string SlowParams = FakePwsh.TestParams.Replace("\"rerunFailed\",", "\"rerunFailed\",\"includeSlow\",\"slowCategories\",");

    [Fact]
    public async Task IncludeSlow_runs_the_slow_categories_too_and_such_a_run_is_no_sample_of_the_usual_duration()
    {
        SlowParams.Should().Contain("includeSlow");
        _fake.Capabilities = SlowParams;
        ThreeProjects();
        var queue = Create();

        await WaitAsync(queue, (await queue.EnqueueAsync(Tests("octo-a") with { IncludeSlow = true }, Ct)).Id);

        _fake.BuildCalls.Single().Should().StartWith("Invoke-OctoTestRun -branch 'branches/main' -repo 'octo-a' -includeSlow -Json");
        queue.DurationStats("octo-a").Should().BeEmpty("a run with the slow categories takes far longer than the default run it would be compared with");

        await WaitAsync(queue, (await queue.EnqueueAsync(Tests("octo-a"), Ct)).Id);
        _fake.BuildCalls.Last().Should().NotContain("-includeSlow", "the default run leaves the slow categories out in the cmdlet");
        queue.DurationStats("octo-a").Should().NotBeEmpty();
    }

    [Fact]
    public async Task A_green_default_run_says_per_project_which_slow_categories_it_left_out()
    {
        _fake.Capabilities = SlowParams;
        _fake.Build = (_, _, _) => Task.FromResult(FakePwsh.Ok("Invoke-OctoTestRun",
            """{"success":true,"exitCode":0,"repo":"octo-a","excludedCategories":["Performance","Stress"],"totals":{"total":3,"passed":3,"failed":0,"skipped":0},"projects":[""" +
            """{"project":"A.Tests","state":"passed","success":true,"runner":"vstest","excludedCategories":["Performance","Stress"],"total":2,"passed":2,"failed":0,"skipped":0,"failedTests":[]},""" +
            """{"project":"B.Tests","state":"passed","success":true,"runner":"mtp","note":"TUnit: the categories Performance, Stress are not left out, every test runs","excludedCategories":[],"total":1,"passed":1,"failed":0,"skipped":0,"failedTests":[]}]}"""));
        var queue = Create();

        var done = await WaitAsync(queue, (await queue.EnqueueAsync(Tests("octo-a"), Ct)).Id);

        done.State.Should().Be("succeeded");
        done.Tests!.Projects.Single(p => p.Project == "A.Tests").ExcludedCategories.Should().Equal("Performance", "Stress");
        done.Tests.Projects.Single(p => p.Project == "B.Tests").ExcludedCategories.Should().BeNull("an empty list is left out of the answer");
    }

    [Fact]
    public async Task IncludeSlow_needs_an_octo_tools_that_has_it()
    {
        var queue = Create();

        var run = () => queue.EnqueueAsync(Tests("octo-a") with { IncludeSlow = true }, Ct);

        (await run.Should().ThrowAsync<InvalidOperationException>()).WithMessage("*has no -includeSlow*AB#9829*runs every test anyway*");
    }

    // octo-tools AB#8835: the Docker check and the container limits of Invoke-OctoTestRun.
    private static readonly string DockerParams = GapsParams.Replace("\"rerunFailed\",", "\"rerunFailed\",\"dockerCheck\",\"minDockerFreeMemoryGiB\",\"dockerCpus\",\"dockerMemory\",");

    [Fact]
    public async Task A_run_the_docker_check_refused_says_how_much_is_free_and_what_uses_it()
    {
        _fake.Capabilities = DockerParams;
        var release = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        _fake.Build = async (body, _, _) =>
        {
            Event(body, "plan", "\"repo\":\"octo-a\",\"environment\":null,\"projects\":[{\"project\":\"A.Tests\",\"docker\":true,\"runner\":\"mtp\",\"noBuild\":true,\"skip\":false}],\"count\":1");
            await release.Task;
            return FakePwsh.Ok("Invoke-OctoTestRun",
                """{"success":false,"exitCode":1,"failedStep":"docker","failedProject":null,"repo":"octo-a","totals":{"total":0,"passed":0,"failed":0,"skipped":0},"docker":{"required":true,"checked":true,"check":"refused","available":true,"memoryGiB":15.6,"cpus":16,"usedGiB":14.41,"freeGiB":1.19,"minFreeGiB":3,"containers":[{"name":"kind-control-plane","memoryGiB":6.12},{"name":"big-db","memoryGiB":5.5},{"name":"c3","memoryGiB":1},{"name":"c4","memoryGiB":0.5}],"message":"The Docker engine has 1.2 GiB free.","limits":{"cpus":2,"memory":"2g"},"limited":[]},"projects":[{"project":"A.Tests","state":"notRun","success":false,"runner":"mtp","docker":true,"failedTests":[]}]}""", exitCode: 1);
        };
        var queue = Create();

        var job = await queue.EnqueueAsync(Tests("octo-a") with { DockerCheck = "Refuse", MinDockerFreeMemoryGiB = 3, DockerCpus = 2, DockerMemory = "2g" }, Ct);
        var running = await WaitAsync(queue, job.Id, s => s.Tests?.Projects.Count > 0);
        running.Tests!.Projects.Single().Runner.Should().Be("mtp", "the plan event names the runner while the run goes on");
        running.Tests.Docker.Should().BeNull("the cmdlet reports its check with the result");
        release.SetResult();
        var done = await WaitAsync(queue, job.Id);

        _fake.BuildCalls.Single().Should().StartWith("Invoke-OctoTestRun -branch 'branches/main' -repo 'octo-a' -dockerCheck Refuse -minDockerFreeMemoryGiB 3 -dockerCpus 2 -dockerMemory '2g' -Json");
        done.State.Should().Be("failed");
        done.Outcome!.FailedStep.Should().Be("docker");
        done.Outcome.Summary.Should().Be("not started: Docker has 1.2 GiB free, needs 3; biggest containers: kind-control-plane (6.1 GiB), big-db (5.5 GiB), c3 (1 GiB); " +
                                         "stop what is not needed, give Docker more memory, or pass dockerCheck=warn");
        done.Tests!.Docker.Should().BeEquivalentTo(new
        {
            Check = "refused", FreeGiB = 1.2, MinFreeGiB = 3.0, MemoryGiB = 15.6, UsedGiB = 14.4, Limits = "2 CPUs, 2g memory per test container", Limited = (int?)null
        });
        done.Tests.Projects.Single().State.Should().Be("notRun");
        done.Tests.DockerWarning.Should().BeNull();
    }

    [Fact]
    public async Task The_docker_parameters_need_an_octo_tools_that_has_them_and_are_checked()
    {
        var old = Create();
        var refused = () => old.EnqueueAsync(Tests("octo-a") with { DockerCheck = "warn" }, Ct);
        (await refused.Should().ThrowAsync<InvalidOperationException>()).WithMessage("*no Docker check or container limits*AB#8835*");

        var queue = Create(new FakePwsh { Capabilities = DockerParams });
        var check = () => queue.EnqueueAsync(Tests("octo-a") with { DockerCheck = "maybe" }, Ct);
        await check.Should().ThrowAsync<ArgumentException>().WithMessage("dockerCheck is refuse, warn or off.");
        var memory = () => queue.EnqueueAsync(Tests("octo-a") with { DockerMemory = "4g; rm" }, Ct);
        await memory.Should().ThrowAsync<ArgumentException>().WithMessage("dockerMemory is a size*");
        BuildQueue.DockerOf(JsonNode.Parse("""{"docker":{"required":false,"check":"off"}}""") as JsonObject).Should().BeNull("a run without Docker projects shows no block");
        BuildQueue.DockerOf(JsonNode.Parse("""{"docker":{"required":true,"check":"ok","freeGiB":8.04,"minFreeGiB":3,"limits":{"cpus":4,"memory":"4g"},"limited":[{"id":"a","success":true},{"id":"b","success":false,"error":"x"}]}}""") as JsonObject)
            .Should().BeEquivalentTo(new { Check = "ok", FreeGiB = 8.0, Limits = "4 CPUs, 4g memory per test container", Limited = 2, LimitFailed = 1 });
    }

    [Fact]
    public async Task A_preflight_error_of_the_cmdlet_is_the_outcome()
    {
        _fake.Build = (_, _, _) => Task.FromResult(FakePwsh.Ok("Invoke-OctoTestRun",
            """{"success":false,"exitCode":1,"error":"Repository 'nope' is not in branches/main.","failedStep":"preflight","repo":"nope","totals":{"total":0,"passed":0,"failed":0,"skipped":0},"projects":[]}""", exitCode: 1));
        var queue = Create();

        var done = await WaitAsync(queue, (await queue.EnqueueAsync(Tests("nope"), Ct)).Id);

        done.State.Should().Be("failed");
        done.Outcome.Should().BeEquivalentTo(new { FailedStep = "preflight", Summary = "Repository 'nope' is not in branches/main." });
    }

    [Fact]
    public async Task Without_the_cmdlet_a_test_run_is_refused_with_where_it_comes_from()
    {
        var queue = Create(new FakePwsh { Capabilities = FakePwsh.EnvironmentParams });

        var run = () => queue.EnqueueAsync(Tests("octo-a"), Ct);
        (await run.Should().ThrowAsync<InvalidOperationException>()).WithMessage("*has no Invoke-OctoTestRun*AB#8813*PR #39*");
        var noRepo = () => queue.EnqueueAsync(Tests(" "), Ct);
        await noRepo.Should().ThrowAsync<ArgumentException>().WithMessage("repo is required*");
        var tool = () => new TestTools(queue).Lock(Ct);
        (await tool.Should().ThrowAsync<McpException>()).WithMessage("*has no Get-OctoTestLock*");
        var viaBuild = () => new BuildTools(queue).BaseBuild("s1", kind: "test", cancellationToken: Ct);
        (await viaBuild.Should().ThrowAsync<McpException>()).WithMessage("*base_test*lane_test*");
    }

    // ---------- lanes without repositories, runs of removed places (AB#8915) ----------

    /// <summary>A second lane below rootPath (not the default one), with the given folders.</summary>
    private string Lane(string relative, params string[] folders)
    {
        var lane = Path.Combine(_checkout.Root, relative);
        Directory.CreateDirectory(lane);
        foreach (var folder in folders)
        {
            Directory.CreateDirectory(Path.Combine(lane, folder));
        }

        return lane;
    }

    [Fact]
    public async Task A_test_run_in_a_lane_without_repositories_is_refused_and_creates_no_job()
    {
        // The incident: a worktree of a single repo (src, tests - no octo-* folder) passed as the checkout.
        var lane = Lane(Path.Combine("branches", "worktrees", "octo-sdk-TDBINT"), "src", "tests");
        var queue = Create();

        var act = () => queue.EnqueueAsync(Tests("octo-sdk") with { Checkout = "branches/worktrees/octo-sdk-TDBINT" }, Ct);

        var error = (await act.Should().ThrowAsync<ArgumentException>()).Which.Message;
        error.Should().Contain(lane).And.Contain("holds no repository").And.Contain("lane_test").And.Contain("baseLane=branches/main").And.Contain("no job was created");
        queue.List().Should().BeEmpty();
        _fake.BuildCalls.Should().BeEmpty();
    }

    [Fact]
    public async Task A_test_run_of_a_consumer_app_named_exactly_is_accepted_in_a_lane_without_octo_folders()
    {
        // Invoke-OctoTestRun takes a git repository named exactly (energy-community, voest-app) in a lane too.
        Lane(Path.Combine("branches", "apps"), Path.Combine("energy-community", ".git"));
        _fake.Build = (_, _, _) => Task.FromResult(FakePwsh.Ok("Invoke-OctoTestRun", Passed));
        var queue = Create();

        var done = await WaitAsync(queue, (await queue.EnqueueAsync(Tests("energy-community") with { Checkout = "branches/apps" }, Ct)).Id);

        done.State.Should().Be("succeeded");
        done.Gone.Should().BeNull();
    }

    [Fact]
    public async Task A_finished_run_whose_checkout_was_removed_is_marked_gone_and_comes_back_when_it_exists_again()
    {
        var lane = Lane(Path.Combine("branches", "feature"), "octo-a");
        _fake.Build = (_, _, _) => Task.FromResult(FakePwsh.Ok("Invoke-OctoTestRun",
            """{"success":false,"exitCode":1,"failedStep":"tests","failedProject":"A.Tests","projects":[{"project":"A.Tests","state":"failed","success":false,"total":1,"passed":0,"failed":1,"skipped":0,"durationSeconds":1,"failedTests":[]}]}""",
            exitCode: 1));
        var first = Create();
        var done = await WaitAsync(first, (await first.EnqueueAsync(Tests("octo-a") with { Checkout = "branches/feature" }, Ct)).Id);
        done.State.Should().Be("failed");
        done.Gone.Should().BeNull("the checkout still exists");

        Directory.Delete(lane, recursive: true);

        first.List().Single().Gone.Should().Be($"base lane {lane} no longer exists");
        first.Abandon();
        // Computed from the disk, not stored: the next daemon run says the same.
        var second = Create();
        second.Get(done.Id).Gone.Should().Be($"base lane {lane} no longer exists");
        Lane(Path.Combine("branches", "feature"));
        second.Get(done.Id).Gone.Should().Be($"base lane {lane} holds no repository any more");
        Lane(Path.Combine("branches", "feature"), "octo-a");
        second.Get(done.Id).Gone.Should().BeNull();
    }

    [Fact]
    public async Task A_lane_that_holds_only_developer_tools_is_no_lane_and_its_finished_runs_are_gone()
    {
        // The old flat root after the move to the lanes layout: the repositories went to branches/main, the developer tools
        // (octo-tools, octo-devstack, octo-claude-pm) and other folders stayed. Its old failed runs are history.
        var lane = Lane("flat", "octo-a", "octo-tools", "octo-devstack", "octo-claude-pm", "docs", Path.Combine("octo-devstack", ".git"));
        _fake.Build = (_, _, _) => Task.FromResult(FakePwsh.Ok("Invoke-OctoTestRun",
            """{"success":false,"exitCode":1,"failedStep":"tests","failedProject":"A.Tests","projects":[{"project":"A.Tests","state":"failed","success":false,"total":1,"passed":0,"failed":1,"skipped":0,"durationSeconds":1,"failedTests":[]}]}""",
            exitCode: 1));
        var queue = Create();
        var done = await WaitAsync(queue, (await queue.EnqueueAsync(Tests("octo-a") with { Checkout = "flat" }, Ct)).Id);
        done.Gone.Should().BeNull("octo-a is still there");

        Directory.Delete(Path.Combine(lane, "octo-a"));

        queue.Get(done.Id).Gone.Should().Be($"base lane {lane} holds no repository any more");
        LaneRepositories.Holds(lane).Should().BeFalse("developer tools are no repositories of a lane");
        LaneRepositories.Holds(lane, "octo-devstack").Should().BeFalse("not even named exactly, as a consumer app would be");
        LaneRepositories.GoneReason(null, null, lane, "all", "flat: all").Should().Be($"base lane {lane} holds no repository any more");
        var refused = async () => await queue.EnqueueAsync(Tests("octo-tools") with { Checkout = "flat" }, Ct);
        (await refused.Should().ThrowAsync<ArgumentException>()).Which.Message.Should().Contain("holds no repository")
            .And.Contain("octo-claude-pm, octo-devstack, octo-tools");

        Lane("flat", "mm-common");
        queue.Get(done.Id).Gone.Should().BeNull("an mm-* folder is a repository");
    }

    [Fact]
    public async Task A_run_with_checkout_set_to_an_environment_folder_is_judged_by_the_environment_not_the_lane_rule()
    {
        // AB#8915: the environment's only repo is adopted outside its folder, so the folder holds no octo-* folder. The job
        // records the environment the checkout resolved to; a lane check would hide this real run as gone.
        Env("ab1-one");
        var folder = Path.Combine(_checkout.Root, "wt-ab1-one");
        var adopted = Path.Combine(_checkout.Root, "wt-main-octo-a");
        Directory.CreateDirectory(adopted);
        var manifest = new
        {
            schemaVersion = 1, name = "ab1-one", workItem = "AB#1234", @base = "branches/main", created = "2026-11-09T09:00:00+01:00", owner = "reimar/AB#1234_x",
            repos = new[] { new { name = "octo-a", role = "feature", path = adopted, branch = "reimar/AB#1234_x", baseCommit = "abc123" } },
            slot = (string?)null
        };
        File.WriteAllText(EnvironmentDiscovery.ManifestPath(folder), JsonSerializer.Serialize(manifest, JsonSerializerOptions.Web));
        _fake.Build = (_, _, _) => Task.FromResult(FakePwsh.Ok("Invoke-OctoTestRun", Passed));
        var first = Create();

        var done = await WaitAsync(first, (await first.EnqueueAsync(Tests("octo-a") with { Checkout = "wt-ab1-one" }, Ct)).Id);

        done.State.Should().Be("succeeded");
        done.Gone.Should().BeNull("the environment exists, although its folder holds no octo-* folder");
        first.Abandon();
        var second = Create();
        second.Get(done.Id).Gone.Should().BeNull("the detected environment is kept in the job file");
        File.Delete(EnvironmentDiscovery.ManifestPath(folder));
        second.Get(done.Id).Gone.Should().Be($"lane ab1-one no longer exists ({folder})");
    }

    [Fact]
    public async Task A_finished_run_of_a_removed_environment_is_marked_gone_but_a_running_one_never()
    {
        Env("ab1-one", "octo-a");
        var (release, _) = Block();
        var queue = Create();
        var job = await queue.EnqueueAsync(Tests("octo-a", "ab1-one"), Ct);
        await WaitAsync(queue, job.Id, s => s.State == "running");
        var folder = Path.Combine(_checkout.Root, "wt-ab1-one");
        File.Delete(EnvironmentDiscovery.ManifestPath(folder));

        queue.Get(job.Id).Gone.Should().BeNull("a job that still runs is never history");
        release.SetResult();
        var done = await WaitAsync(queue, job.Id);

        done.Gone.Should().Be($"lane ab1-one no longer exists ({folder})");
        JsonSerializer.Serialize(done, JsonSerializerOptions.Web).Should().Contain("\"gone\":");
    }

    // ---------- the docker test lock ----------

    [Fact]
    public async Task A_run_that_waits_for_the_docker_test_lock_says_who_holds_it()
    {
        // The holder the event names still holds the lock file (AB#9841 reads the file).
        var lockFile = Path.Combine(Directory.CreateDirectory(Path.Combine(_checkout.StateDirectory, "locks-a")).FullName, "docker-tests.lock");
        File.WriteAllText(lockFile, """{"schemaVersion":1,"pid":4711,"since":"2026-11-11T09:48:00Z","command":"Invoke-OctoTestRun","lane":"/x/wt-ab8797","environment":"ab8797","repo":"octo-b","projects":["B.Tests"]}""");
        var release = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        _fake.Build = async (body, _, _) =>
        {
            Event(body, "plan", "\"repo\":\"octo-a\",\"environment\":null,\"projects\":[{\"project\":\"A.Tests\",\"docker\":true,\"noBuild\":true,\"skip\":false}],\"count\":1");
            Event(body, "lockWait",
                "\"path\":" + JsonSerializer.Serialize(lockFile) + ",\"timeoutSeconds\":1800,\"owner\":{\"pid\":4711,\"since\":\"2026-11-11T09:48:00Z\",\"heldSeconds\":120,\"command\":\"Invoke-OctoTestRun\",\"lane\":\"/x/wt-ab8797\",\"environment\":\"ab8797\",\"repo\":\"octo-b\",\"projects\":[\"B.Tests\"]}");
            await release.Task;
            Event(body, "lockAcquired", "\"path\":\"/state/docker-tests.lock\",\"waitedSeconds\":3");
            return FakePwsh.Ok("Invoke-OctoTestRun", Passed);
        };
        var queue = Create();

        var job = await queue.EnqueueAsync(Tests("octo-a"), Ct);
        var waiting = await WaitAsync(queue, job.Id, s => s.Tests?.LockWait != null);

        waiting.State.Should().Be("running");
        waiting.Progress!.Phase.Should().Be("lock");
        waiting.Tests!.LockWait.Should().StartWith("waiting for the docker test lock held by Invoke-OctoTestRun of ab8797 octo-b (pid 4711, since ");
        waiting.Tests.Projects.Single().Should().BeEquivalentTo(new { Project = "A.Tests", State = "pending", Docker = true });

        release.SetResult();
        var done = await WaitAsync(queue, job.Id);
        done.State.Should().Be("succeeded");
        done.Tests!.LockWait.Should().BeNull();
    }

    [Fact]
    public async Task A_waiting_run_names_the_current_holder_of_the_lock_file_not_the_one_at_the_start_of_the_wait()
    {
        // AB#9841: the cmdlet sends lockWait once; the holder changes while the run waits.
        var lockFile = Path.Combine(Directory.CreateDirectory(Path.Combine(_checkout.StateDirectory, "locks")).FullName, "docker-tests.lock");
        File.WriteAllText(lockFile, """{"schemaVersion":1,"pid":5150,"since":"2026-11-25T15:48:00Z","command":"Invoke-OctoTestRun","environment":"ab9776","repo":"octo-c","projects":["C.Tests"]}""");
        var release = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        _fake.Build = async (body, _, _) =>
        {
            Event(body, "plan", "\"repo\":\"octo-a\",\"environment\":null,\"projects\":[{\"project\":\"A.Tests\",\"docker\":true,\"noBuild\":true,\"skip\":false}],\"count\":1");
            Event(body, "lockWait",
                "\"path\":" + JsonSerializer.Serialize(lockFile) + ",\"timeoutSeconds\":1800,\"owner\":{\"pid\":4711,\"since\":\"2026-11-25T15:08:00Z\",\"command\":\"Invoke-OctoTestRun\",\"environment\":\"ab8673\",\"repo\":\"octo-b\"}");
            await release.Task;
            Event(body, "lockAcquired", "\"path\":" + JsonSerializer.Serialize(lockFile) + ",\"waitedSeconds\":3");
            return FakePwsh.Ok("Invoke-OctoTestRun", Passed);
        };
        var queue = Create();

        var job = await queue.EnqueueAsync(Tests("octo-a"), Ct);
        var waiting = await WaitAsync(queue, job.Id, s => s.Tests?.LockWait != null);

        waiting.Tests!.LockWait.Should().StartWith("waiting for the docker test lock held by Invoke-OctoTestRun of ab9776 octo-c (pid 5150, since ",
            "the lock file names who holds it now");

        // An unreadable or empty lock file keeps the holder the event named.
        File.WriteAllText(lockFile, "");
        queue.Get(job.Id).Tests!.LockWait.Should().StartWith("waiting for the docker test lock held by Invoke-OctoTestRun of ab8673 octo-b (pid 4711, since ");

        // No lock file: the lock is free, never the holder that already released it.
        File.Delete(lockFile);
        queue.Get(job.Id).Tests!.LockWait.Should().Be("the docker test lock is free; the run takes it now");

        // The file names this run's own lane: it has just taken the lock (lockAcquired follows).
        File.WriteAllText(lockFile, JsonSerializer.Serialize(new { schemaVersion = 1, pid = 6000, since = "2026-11-25T16:00:00Z", command = "Invoke-OctoTestRun", lane = _checkout.Lane, repo = "octo-a" }));
        queue.Get(job.Id).Tests!.LockWait.Should().Be("the run takes the docker test lock now");

        release.SetResult();
        (await WaitAsync(queue, job.Id)).Tests!.LockWait.Should().BeNull();
    }

    // octo-tools whose Invoke-OctoTestRun queues for the lock (-lockMaxHoldSeconds came with the queue).
    private static readonly string QueueParams = FakePwsh.TestParams.Replace("\"lockTimeoutSeconds\",", "\"lockTimeoutSeconds\",\"lockMaxHoldSeconds\",");

    [Fact]
    public async Task A_waiting_run_shows_its_place_in_the_lock_queue_as_it_moves_up()
    {
        // Acceptance: the queue position is visible in job_status.
        var lockFile = Path.Combine(Directory.CreateDirectory(Path.Combine(_checkout.StateDirectory, "locks-q")).FullName, "docker-tests.lock");
        var since = DateTimeOffset.UtcNow.AddMinutes(-5).ToString("o");
        File.WriteAllText(lockFile, JsonSerializer.Serialize(new { schemaVersion = 1, pid = 5150, since, maxHoldSeconds = 10800, command = "Invoke-OctoTestRun", environment = "ab9776", repo = "octo-c" }));
        var moved = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var release = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        _fake.Build = async (body, _, _) =>
        {
            Event(body, "plan", "\"repo\":\"octo-a\",\"environment\":null,\"projects\":[{\"project\":\"A.Tests\",\"docker\":true,\"noBuild\":true,\"skip\":false}],\"count\":1");
            Event(body, "lockWait", "\"path\":" + JsonSerializer.Serialize(lockFile) + ",\"timeoutSeconds\":-1,\"position\":3,\"queueLength\":3,\"ahead\":2,\"owner\":null");
            await moved.Task;
            Event(body, "lockQueue", "\"path\":" + JsonSerializer.Serialize(lockFile) + ",\"position\":2,\"queueLength\":2,\"ahead\":1");
            await release.Task;
            Event(body, "lockAcquired", "\"path\":" + JsonSerializer.Serialize(lockFile) + ",\"waitedSeconds\":3");
            return FakePwsh.Ok("Invoke-OctoTestRun", Passed);
        };
        var queue = Create();

        var job = await queue.EnqueueAsync(Tests("octo-a"), Ct);
        var waiting = await WaitAsync(queue, job.Id, s => s.Tests?.LockWait != null);
        waiting.Progress!.Phase.Should().Be("lock");
        waiting.Tests!.LockWait.Should().StartWith("waiting for the docker test lock held by Invoke-OctoTestRun of ab9776 octo-c (pid 5150, since ")
            .And.EndWith("; position 3 of 3 in the queue").And.NotContain("OVERDUE");

        moved.SetResult();
        (await WaitAsync(queue, job.Id, s => s.Tests?.LockWait?.Contains("position 2") == true)).Tests!.LockWait.Should().EndWith("; position 2 of 2 in the queue");

        // The lock is free, but a run in front of this one takes it first - never "the run takes it now".
        File.Delete(lockFile);
        queue.Get(job.Id).Tests!.LockWait.Should().Be("the docker test lock is free; the runs in front of this one take it first; position 2 of 2 in the queue");

        release.SetResult();
        (await WaitAsync(queue, job.Id)).Tests!.LockWait.Should().BeNull();
    }

    [Fact]
    public async Task A_waiting_run_flags_an_overdue_holder_with_who_ends_it_and_how()
    {
        // Acceptance: a holder past its max hold time is named with its lane, job, owner, session and the end command.
        var lockFile = Path.Combine(Directory.CreateDirectory(Path.Combine(_checkout.StateDirectory, "locks-o")).FullName, "docker-tests.lock");
        var since = DateTimeOffset.UtcNow.AddMinutes(-95).ToString("o");
        File.WriteAllText(lockFile, JsonSerializer.Serialize(new
        {
            schemaVersion = 1, pid = 5150, since, maxHoldSeconds = 3600, command = "Invoke-OctoTestRun", environment = "ab1-identity", repo = "octo-identity-services",
            job = "b2770-202800", devstackOwner = "dev/feature-x", session = "session-03"
        }));
        var release = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        _fake.Build = async (body, _, _) =>
        {
            Event(body, "plan", "\"repo\":\"octo-a\",\"environment\":null,\"projects\":[{\"project\":\"A.Tests\",\"docker\":true,\"noBuild\":true,\"skip\":false}],\"count\":1");
            Event(body, "lockWait", "\"path\":" + JsonSerializer.Serialize(lockFile) + ",\"timeoutSeconds\":-1,\"position\":1,\"queueLength\":1,\"ahead\":0,\"owner\":null");
            await release.Task;
            return FakePwsh.Ok("Invoke-OctoTestRun", Passed);
        };
        var queue = Create();

        var job = await queue.EnqueueAsync(Tests("octo-a"), Ct);
        var waiting = await WaitAsync(queue, job.Id, s => s.Tests?.LockWait != null);
        waiting.Tests!.LockWait.Should().Contain("of ab1-identity octo-identity-services (pid 5150, since ")
            .And.Contain("job b2770-202800, owner dev/feature-x, session session-03)")
            .And.Contain("; OVERDUE: held 95 min, more than its max hold time of 60 min")
            .And.EndWith("its owner ends it with job_cancel(id=\"b2770-202800\") - by owner dev/feature-x, session session-03");

        // Without a job (a suite started by hand) the end command is Stop-Process in the session that started it.
        File.WriteAllText(lockFile, JsonSerializer.Serialize(new { schemaVersion = 1, pid = 5150, since = DateTimeOffset.UtcNow.AddHours(-4).ToString("o"), user = "dev", host = "host-1", command = "Invoke-OctoTestRun", environment = "ab1", repo = "octo-c" }));
        queue.Get(job.Id).Tests!.LockWait.Should().Contain("more than its max hold time of 180 min").And
            .EndWith("its owner ends it with Stop-Process -Id 5150 - by user dev on host-1, in the session that started it");

        release.SetResult();
        await WaitAsync(queue, job.Id);
    }

    [Fact]
    public void Time_spent_waiting_for_the_docker_test_lock_is_counted_apart_from_the_run()
    {
        // a run queued behind a full integration run keeps its own 3 h for its tests.
        var start = DateTimeOffset.Parse("2026-12-12T20:00:00+01:00", System.Globalization.CultureInfo.InvariantCulture);
        var events = new StepEvents();
        BuildEventReader.LockWaited(events, start).Should().Be(TimeSpan.Zero);

        events.LockWait = "waiting for the docker test lock held by a test run";
        events.LockWaitSince = start;
        BuildEventReader.LockWaited(events, start.AddMinutes(93)).Should().Be(TimeSpan.FromMinutes(93), "the wait in progress counts");

        events.LockWait = null;
        events.LockWaitSince = null;
        events.LockWaitedSeconds = 5580;
        BuildEventReader.LockWaited(events, start.AddHours(4)).Should().Be(TimeSpan.FromSeconds(5580), "a finished wait counts with the cmdlet's waitedSeconds");
    }

    [Fact]
    public void StepPollEvents_reads_a_test_steps_events_once_per_poll_never_for_other_steps_and_caps_the_lock_wait()
    {
        // the lock-wait exemption of the overall timeout adds no events-file read of its own: the idle watchdog's read of
        // the same poll serves both. The exemption is capped, so a step that hangs in its lock wait still ends.
        var start = DateTimeOffset.Parse("2026-12-12T20:00:00+01:00", System.Globalization.CultureInfo.InvariantCulture);
        var ceiling = TimeSpan.FromHours(3);
        var reads = 0;
        var current = new StepEvents { LockWait = "waiting for the docker test lock held by a test run", LockWaitSince = start };
        var test = new StepPollEvents(() =>
        {
            reads++;
            return current;
        }, countsLockWait: true);

        test.LockWaited(start.AddMinutes(10), ceiling).Should().Be(TimeSpan.Zero, "nothing was polled yet");
        reads.Should().Be(0);

        test.Poll()!.LockWait.Should().NotBeNull();
        test.LockWaited(start.AddMinutes(10), ceiling).Should().Be(TimeSpan.FromMinutes(10));
        test.LockWaited(start.AddMinutes(11), ceiling).Should().Be(TimeSpan.FromMinutes(11));
        test.LockWaited(start.AddHours(9), ceiling).Should().Be(ceiling, "a wait that never ends counts at most the ceiling");
        reads.Should().Be(1, "the timeout check uses the poll's read");

        current = new StepEvents { LockWaitedSeconds = 1800 };
        test.Poll()!.LockWait.Should().BeNull("the step holds the lock now");
        test.LockWaited(start.AddHours(2), ceiling).Should().Be(TimeSpan.FromSeconds(1800));
        test.LockWaited(start.AddHours(3), ceiling).Should().Be(TimeSpan.FromSeconds(1800), "a finished wait no longer grows");
        reads.Should().Be(2, "one read per poll, also while the step holds the lock");

        var build = new StepPollEvents(null, countsLockWait: true);
        build.Poll().Should().BeNull("a step that is not a test run is not read");
        build.LockWaited(start.AddHours(5), ceiling).Should().Be(TimeSpan.Zero);

        var noEvents = new StepPollEvents(() =>
        {
            reads++;
            return current;
        }, countsLockWait: false);
        noEvents.Poll();
        reads.Should().Be(3, "a test step without lock events is still read once per poll, for the idle watchdog");
        noEvents.LockWaited(start.AddHours(5), ceiling).Should().Be(TimeSpan.Zero, "a step without events reports no lock wait");
    }

    [Fact]
    public void Lock_events_record_the_queue_place_and_the_time_waited()
    {
        var text = string.Join('\n',
            """{"schemaVersion":1,"ts":"2026-12-12T19:00:00Z","command":"Invoke-OctoTestRun","event":"lockWait","path":"/l","position":2,"queueLength":4,"owner":null}""",
            """{"schemaVersion":1,"ts":"2026-12-12T19:10:00Z","command":"Invoke-OctoTestRun","event":"lockQueue","path":"/l","position":1,"queueLength":3}""");
        var waiting = BuildEventReader.Parse(text, []);
        waiting.LockWait.Should().NotBeNull();
        waiting.LockPosition.Should().Be(1);
        waiting.LockQueueLength.Should().Be(3);
        waiting.LockWaitSince.Should().Be(DateTimeOffset.Parse("2026-12-12T19:00:00Z", System.Globalization.CultureInfo.InvariantCulture));

        var acquired = BuildEventReader.Parse(text + "\n" + """{"schemaVersion":1,"ts":"2026-12-12T19:30:00Z","command":"Invoke-OctoTestRun","event":"lockAcquired","path":"/l","waitedSeconds":1800}""", []);
        acquired.LockWait.Should().BeNull();
        acquired.LockPosition.Should().BeNull();
        acquired.LockWaitedSeconds.Should().Be(1800);
    }

    [Fact]
    public async Task Lane_test_passes_the_lock_timeout_and_the_job_owner_and_session_to_the_cmdlet()
    {
        _fake.Capabilities = QueueParams;
        Env("ab1-one", "octo-a");
        PwshRunOptions? options = null;
        _fake.Build = (_, o, _) =>
        {
            options = o;
            return Task.FromResult(FakePwsh.Ok("Invoke-OctoTestRun", Passed));
        };
        var queue = Create();

        var job = await queue.EnqueueAsync(Tests("octo-a", "ab1-one") with { LockTimeoutSeconds = -1, Session = "session-07" }, Ct);
        await WaitAsync(queue, job.Id);

        _fake.BuildCalls.Single().Should().Contain("-lockTimeoutSeconds -1");
        options!.Environment!["OCTO_DEVSTACK_JOB"].Should().Be(job.Id);
        options.Environment["OCTO_DEVSTACK_OWNER"].Should().Be("s1");
        options.Environment["OCTO_DEVSTACK_SESSION"].Should().Be("session-07");
    }

    [Fact]
    public async Task A_lock_timeout_is_refused_by_an_octo_tools_without_the_lock_queue()
    {
        var queue = Create();
        var act = () => queue.EnqueueAsync(Tests("octo-a") with { LockTimeoutSeconds = -1 }, Ct);
        (await act.Should().ThrowAsync<InvalidOperationException>()).WithMessage("*has no queue for the docker test lock*");
        _fake.BuildCalls.Should().BeEmpty();
    }

    [Fact]
    public async Task The_test_lock_tool_shows_the_queue_in_lane_words()
    {
        _fake.TestLock = """{"locked":true,"stale":false,"ownerAlive":true,"overdue":false,"maxHoldSeconds":10800,"path":"/state/docker-tests.lock","queuePath":"/state/docker-tests.lock.queue","owner":{"pid":4711,"lane":"/root/wt-ab8797","environment":"ab8797","repo":"octo-b","overdue":false,"endCommand":"job_cancel(id=\"b1\")"},"queue":[{"position":1,"alive":true,"pid":5150,"lane":"/root/wt-ab2-other","environment":"ab2-other","repo":"octo-c"},{"position":0,"alive":false,"pid":6000,"lane":"/root/branches/main","environment":null,"repo":"octo-d"}]}""";
        var queue = Create();

        var lockState = await new TestTools(queue).Lock(Ct);

        lockState["overdue"]!.GetValue<bool>().Should().BeFalse();
        lockState["owner"]!["endCommand"]!.GetValue<string>().Should().Be("job_cancel(id=\"b1\")");
        var waiting = lockState["queue"]!.AsArray();
        waiting.Should().HaveCount(2);
        waiting[0]!["lane"]!.GetValue<string>().Should().Be("ab2-other");
        waiting[0]!["baseLane"]!.GetValue<string>().Should().Be("/root/wt-ab2-other");
        waiting[0]!["position"]!.GetValue<int>().Should().Be(1);
        waiting[1]!["alive"]!.GetValue<bool>().Should().BeFalse();
    }

    [Fact]
    public void The_selection_of_a_test_run_says_what_it_runs()
    {
        BuildQueue.Selection(new BuildRequest { Owner = "s", Kind = BuildKind.Test, Repo = "octo-a" })
            .Should().Be("every test project: every test; .NET test projects without the slow categories Performance, Stress and LoadSensitive (includeSlow=true runs them)");
        BuildQueue.Selection(new BuildRequest { Owner = "s", Kind = BuildKind.Test, Repo = "octo-a", IncludeSlow = true })
            .Should().Be("every test project: every test, including the slow categories (includeSlow)");
        // an octo-tools from before AB#9829 leaves nothing out
        BuildQueue.Selection(new BuildRequest { Owner = "s", Kind = BuildKind.Test, Repo = "octo-a" }, slowLeftOut: false)
            .Should().Be("every test project: every test");
        BuildQueue.Selection(new BuildRequest { Owner = "s", Kind = BuildKind.Test, Repo = "octo-a", Projects = ["A.IntegrationTests"], Filter = " FullyQualifiedName~X|FullyQualifiedName~Y " })
            .Should().Be("projects A.IntegrationTests: filter FullyQualifiedName~X|FullyQualifiedName~Y");
        BuildQueue.Selection(new BuildRequest { Owner = "s", Kind = BuildKind.Test, Repo = "octo-a", RerunFailed = true })
            .Should().Be("every test project: only the tests that failed in the last run");
    }

    [Fact]
    public async Task A_test_run_carries_its_selection_in_the_status()
    {
        _fake.Build = (_, _, _) => Task.FromResult(FakePwsh.Ok("Invoke-OctoTestRun", Passed));
        var queue = Create();

        var done = await WaitAsync(queue, (await queue.EnqueueAsync(Tests("octo-a") with { Filter = "FullyQualifiedName~X" }, Ct)).Id);

        done.Tests!.Selection.Should().Be("every test project: filter FullyQualifiedName~X");
    }

    [Fact]
    public async Task A_run_with_container_tests_on_a_small_docker_vm_next_to_kind_carries_a_warning()
    {
        var release = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        _fake.Build = async (body, _, _) =>
        {
            Event(body, "plan",
                "\"repo\":\"octo-a\",\"environment\":null,\"projects\":[{\"project\":\"A.Tests\",\"docker\":true,\"noBuild\":true,\"skip\":false}],\"count\":1");
            await release.Task;
            return FakePwsh.Ok("Invoke-OctoTestRun", Passed);
        };
        var queue = Create(docker: store => new DockerVm(store, arguments => arguments.StartsWith("info", StringComparison.Ordinal)
            ? (0, """{"NCPU":4,"MemTotal":8327528448,"OperatingSystem":"Docker Desktop"}""")
            : (0, "kindest/node:v1.33.1\n")));

        var job = await queue.EnqueueAsync(Tests("octo-a"), Ct);

        job.Notes.Should().Contain(n => n.StartsWith("If this run includes test projects that start containers: The Docker VM has 7.8 GiB memory (below 12) and 4 CPUs (below 6)"));
        var running = await WaitAsync(queue, job.Id, s => s.Tests?.Projects.Count > 0);
        running.Tests!.DockerWarning.Should().Contain("kind cluster runs in it");

        release.SetResult();
        (await WaitAsync(queue, job.Id)).Tests!.DockerWarning.Should().BeNull("the run is over");
    }

    [Fact]
    public async Task A_running_test_project_shows_its_test_log()
    {
        var release = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        _fake.Build = async (body, _, _) =>
        {
            Event(body, "plan", "\"repo\":\"octo-a\",\"environment\":null,\"projects\":[{\"project\":\"A.Tests\",\"docker\":false,\"noBuild\":true,\"skip\":false}],\"count\":1");
            Event(body, "testProjectStart", "\"repo\":\"octo-a\",\"project\":\"A.Tests\",\"index\":1,\"count\":1,\"docker\":false,\"noBuild\":true");
            // The cmdlet names the log only in testProjectDone; it lies in the project's newest run folder.
            var run = Path.Combine(_checkout.Lane, "logFiles", "test-results", "octo-a", "A.Tests", "20261111-120000-000-1");
            Directory.CreateDirectory(run);
            File.WriteAllText(Path.Combine(run, "dotnet-test.log"), "Starting test execution\n  Passed A.Tests.X.One [3 ms]\n  Failed A.Tests.X.Two [5 ms]\n");
            await release.Task;
            return FakePwsh.Ok("Invoke-OctoTestRun", Passed);
        };
        var queue = Create();

        var job = await queue.EnqueueAsync(Tests("octo-a"), Ct);
        await WaitAsync(queue, job.Id, s => s.Progress?.Current != null);

        var live = queue.Get(job.Id, live: 2).Live!;
        live.Should().BeEquivalentTo(new { Selected = "A.Tests", Source = "live" });
        live.Lines.Should().Equal("  Passed A.Tests.X.One [3 ms]", "  Failed A.Tests.X.Two [5 ms]");
        queue.Output(job.Id).Log.Selected.Should().Be("A.Tests");
        queue.Get(job.Id).Progress!.Projects!.Single().Tests.Should().BeNull("a test run has no 'tests compiled' flag");
        queue.Get(job.Id).Progress!.Current!.Project.Should().Be("A.Tests", "the test project that runs now");

        release.SetResult();
        await WaitAsync(queue, job.Id);
    }

    // ---------- idle watchdog (AB#9417) ----------

    /// <summary>
    ///     A detached test step as a pwsh script (every OS, through its real launcher): writes the plan event, stays silent for
    ///     <paramref name="seconds"/>, prints nothing to the job log until the end, then prints the cmdlet's -Json document
    ///     (literals, one per line) and exits 0. With <paramref name="writeTestLog"/> the test itself appends a line to the
    ///     project's dotnet-test.log every 0.2 s from the moment the step is launched until its process ended - not the pwsh
    ///     script: on a loaded machine pwsh may take longer to start than the idle limit, and that start is not what these
    ///     tests are about.
    /// </summary>
    private sealed class QuietTestLauncher(string lane, double seconds, bool writeTestLog, bool busy = false, string? host = null, bool rootBusy = false,
        bool lockWait = false, bool printResult = true)
        : IBuildLauncher
    {
        public List<int> Pids { get; } = [];

        /// <summary>The loop that writes the test log while the step's process lives (writeTestLog).</summary>
        public Task Writer { get; private set; } = Task.CompletedTask;

        public LaunchedBuild Start(BuildLaunch launch)
        {
            var events = FakePwsh.EventsFile(launch.Body) ?? throw new InvalidOperationException("the step has no -EventsFile");
            var run = Path.Combine(lane, "logFiles", "test-results", "octo-a", "A.Tests", "20261119-140000-000-1");
            var hostField = host == null ? "" : $",\"host\":\"{host}\"";
            var plan = $$"""{"schemaVersion":1,"ts":"{{DateTimeOffset.UtcNow:O}}","command":"Invoke-OctoTestRun","event":"plan","repo":"octo-a","environment":null,"projects":[{"project":"A.Tests","docker":false,"noBuild":true,"skip":false{{hostField}}}],"count":1}""";
            // With a host the run also says which project runs (and for WSL where its snapshot is), as Invoke-OctoTestRun does.
            var started = new List<string>();
            if (host != null)
            {
                if (host.StartsWith("wsl:", StringComparison.Ordinal))
                {
                    started.Add($$"""{"schemaVersion":1,"ts":"{{DateTimeOffset.UtcNow:O}}","event":"wslSnapshot","repo":"octo-a","distro":"Ubuntu-24.04","workPath":"/home/u/.octo-devstack/wsl/x/octo-a","seconds":1}""");
                }

                started.Add($$"""{"schemaVersion":1,"ts":"{{DateTimeOffset.UtcNow:O}}","event":"testProjectStart","project":"A.Tests","docker":false,"noBuild":true}""");
            }

            // lockWait: the run waits for the docker test lock from its launch and writes nothing more (a hung waiter). The
            // plan and lockWait events are written here, before the process starts, not by the pwsh script: on a loaded
            // machine pwsh may start later than a test's short step timeout, and that start is not what these tests are about.
            if (lockWait)
            {
                var waiting = $$"""{"schemaVersion":1,"ts":"{{DateTimeOffset.UtcNow:O}}","command":"Invoke-OctoTestRun","event":"lockWait","path":"/l","position":1,"queueLength":1,"owner":null}""";
                File.AppendAllText(events, plan + "\n" + waiting + "\n");
            }

            var json = FakePwsh.Ok("Invoke-OctoTestRun", Passed).Output.Trim();
            var steps = (int)Math.Ceiling(seconds / 0.2);
            // busy: silent, but a child process (as the test host is) works until the time is up (AB#9812). rootBusy: the pwsh
            // of the step itself (the level of the cmdlet's pwsh with its docker limiter) burns processor time the whole time
            // and starts no child - work far above any busy threshold, but at a level the watchdog must leave out.
            var secondsText = seconds.ToString(System.Globalization.CultureInfo.InvariantCulture);
            var burn = $"$end = [DateTime]::UtcNow.AddSeconds({secondsText}); $n = 0; while ([DateTime]::UtcNow -lt $end) {{ $n++ }}";
            var wait = busy
                ? $"& ([Diagnostics.Process]::GetCurrentProcess().MainModule.FileName) -NoProfile -NonInteractive -Command {TestProcess.PwshLiteral(burn)}"
                : rootBusy
                    ? burn
                    : $"for ($i = 0; $i -lt {steps}; $i++) {{ Start-Sleep -Milliseconds 200 }}";
            var script = string.Join("; ", [
                ..(lockWait ? Array.Empty<string>() : [$"[IO.File]::AppendAllText({TestProcess.PwshLiteral(events)}, {TestProcess.PwshLiteral(plan)} + [char]10)"]),
                ..started.Select(e => $"[IO.File]::AppendAllText({TestProcess.PwshLiteral(events)}, {TestProcess.PwshLiteral(e)} + [char]10)"),
                $"[void][IO.Directory]::CreateDirectory({TestProcess.PwshLiteral(run)})",
                wait,
                ..(printResult ? json.Split('\n', StringSplitOptions.RemoveEmptyEntries).Select(l => $"[Console]::Out.WriteLine({TestProcess.PwshLiteral(l.TrimEnd('\r'))})") : []),
                printResult ? "exit 0" : "exit 3"
            ]);
            var launcher = new DetachedBuildLauncher(_ => TestProcess.PwshCommand(script));
            var launched = launcher.Start(launch);
            Pids.Add(launched.Pid);
            if (writeTestLog)
            {
                Writer = Task.Run(async () =>
                {
                    Directory.CreateDirectory(run);
                    var log = Path.Combine(run, "dotnet-test.log");
                    for (var i = 0; ProcessTree.IsAlive(launched.Pid); i++)
                    {
                        await File.AppendAllTextAsync(log, $"  Passed A.Tests.X.T{i}\n");
                        await Task.Delay(200);
                    }
                });
            }

            return launched;
        }
    }

    [Fact]
    public async Task A_quiet_test_run_that_writes_its_test_log_outlives_the_idle_timeout()
    {
        // 3 s of quiet are allowed, the run lasts 6 s: room for a slow pwsh start before its first write (the plan event).
        var launcher = new QuietTestLauncher(_checkout.Lane, 6, writeTestLog: true);
        var queue = Create(launcher: launcher, idleTimeout: TimeSpan.FromSeconds(3));

        var job = await queue.EnqueueAsync(Tests("octo-a"), Ct);
        var done = await WaitAsync(queue, job.Id);

        done.State.Should().Be("succeeded", "dotnet test writes only into the project's test log, and that counts as activity ({0})",
            done.Outcome?.Summary);
    }

    [Fact]
    public async Task A_test_log_write_after_the_cached_scan_keeps_the_run_alive()
    {
        // The throttled scan is never due again during the run: after the first scan every value is cached, so only the
        // forced scan before the idle decision sees the later writes (AB#9417).
        var launcher = new QuietTestLauncher(_checkout.Lane, 6, writeTestLog: true);
        var queue = Create(launcher: launcher, idleTimeout: TimeSpan.FromSeconds(3), testLogScanInterval: TimeSpan.FromHours(1));

        var job = await queue.EnqueueAsync(Tests("octo-a"), Ct);
        var done = await WaitAsync(queue, job.Id);

        done.State.Should().Be("succeeded", "the test log was written after the cached scan ({0})", done.Outcome?.Summary);
    }

    [Fact]
    public void The_test_log_scan_is_throttled_unless_forced()
    {
        var folder = Path.Combine(_checkout.Lane, "logFiles", "test-results", "octo-a");
        var activity = new BuildQueue.TestLogActivity(() => folder, DateTimeOffset.Now, TimeSpan.FromHours(1));

        activity.Last().Should().BeNull("nothing was written yet");

        var run = Path.Combine(folder, "A.Tests", "20261119-140000-000-1");
        Directory.CreateDirectory(run);
        File.WriteAllText(Path.Combine(run, "dotnet-test.log"), "  Passed A.Tests.X.One [3 ms]\n");

        activity.Last().Should().BeNull("the scan interval has not passed: the cached value counts");
        var forced = activity.Last(force: true);
        forced.Should().NotBeNull("a forced scan reads the folder now");
        activity.Last().Should().Be(forced, "the forced scan is the new cached value");
    }

    [Fact]
    public async Task A_test_step_that_hangs_while_it_waits_for_the_lock_still_ends_at_its_timeout_plus_the_capped_lock_wait()
    {
        // The cmdlet writes lockWait and then nothing for 60 s (a hung waiter). The idle watchdog rests while a run waits for
        // the lock and lock wait does not count against the timeout - but only up to the timeout again, so the step ends
        // after about 2 x 3 s instead of running until the process gives up, and it is reported as a lock timeout.
        var launcher = new QuietTestLauncher(_checkout.Lane, 60, writeTestLog: false, lockWait: true);
        var timeout = TimeSpan.FromSeconds(3);
        var queue = Create(launcher: launcher, testTimeout: timeout);
        var clock = System.Diagnostics.Stopwatch.StartNew();

        var job = await queue.EnqueueAsync(Tests("octo-a"), Ct);
        var done = await WaitAsync(queue, job.Id);

        done.State.Should().Be("failed", "a step stuck in its lock wait is bounded ({0})", done.Outcome?.Summary);
        done.Outcome!.FailedStep.Should().Be("lock", "the run still waited for the lock: a lock timeout, not a test failure");
        done.Outcome.Summary.Should().StartWith("still waiting for the docker test lock held by another test run (position 1 of 1 in the queue)");
        clock.Elapsed.Should().BeGreaterThan(timeout * 1.5, "the lock wait (its ts is the launch) is left out of the timeout, up to the cap");
        clock.Elapsed.Should().BeLessThan(TimeSpan.FromSeconds(45), "the step does not wait for its 60 s process");
    }

    [Fact]
    public void A_lock_timeout_names_the_holder_the_wait_and_the_whole_run()
    {
        var start = DateTimeOffset.Parse("2026-12-12T20:00:00+01:00", System.Globalization.CultureInfo.InvariantCulture);
        var events = new StepEvents
        {
            LockWait = "Invoke-OctoTestRun of ab10903 octo-identity-services (since 20:28)", LockWaitSince = start.AddMinutes(5),
            LockPosition = 2, LockQueueLength = 4
        };

        BuildQueue.LockTimeoutSummary(TimeSpan.FromHours(3), start, events, events.LockWait, start.AddHours(6)).Should().Be(
            "still waiting for the docker test lock held by Invoke-OctoTestRun of ab10903 octo-identity-services (since 20:28) " +
            "(position 2 of 4 in the queue) after 355 min of waiting and 360 min in all; the test step leaves out at most 180 min " +
            "of lock wait from its 180 min timeout - the run was terminated while it waited");
    }

    [Fact]
    public async Task A_test_step_whose_process_dies_while_it_waits_for_the_lock_ends_at_once()
    {
        // The run waits for the lock and its process exits without a result: the step ends with the process, not at the
        // (here 1 h) timeout.
        var launcher = new QuietTestLauncher(_checkout.Lane, 1, writeTestLog: false, lockWait: true, printResult: false);
        var queue = Create(launcher: launcher, testTimeout: TimeSpan.FromHours(1));
        var clock = System.Diagnostics.Stopwatch.StartNew();

        var job = await queue.EnqueueAsync(Tests("octo-a"), Ct);
        var done = await WaitAsync(queue, job.Id);

        done.State.Should().Be("failed", "a run without a result failed ({0})", done.Outcome?.Summary);
        done.Outcome!.FailedStep.Should().NotBe("timeout", "the dead process ended the step, no timeout");
        clock.Elapsed.Should().BeLessThan(TimeSpan.FromMinutes(2));
    }

    [Fact]
    public async Task A_really_silent_test_run_is_terminated_and_the_outcome_names_what_was_watched()
    {
        var launcher = new QuietTestLauncher(_checkout.Lane, 10, writeTestLog: false);
        var queue = Create(launcher: launcher, idleTimeout: TimeSpan.FromSeconds(1));

        var job = await queue.EnqueueAsync(Tests("octo-a"), Ct);
        var done = await WaitAsync(queue, job.Id);

        done.State.Should().Be("failed");
        done.Outcome!.FailedStep.Should().Be("timeout");
        done.Outcome.Summary.Should().Be(
            $"no output, no test event, no write to the test logs under {Path.Combine(_checkout.Lane, "logFiles", "test-results", "octo-a")} " +
            "and no processor time of the test processes for 0 min (idleTimeoutMinutes of lane_test/base_test or tests.idleTimeoutMinutes " +
            "raises the limit); the test run was terminated", "the idle limit of this test is 1 s, printed in whole minutes");
    }

    // ---------- idle watchdog: busy but silent runs (AB#9812) ----------

    [Fact]
    public async Task A_silent_test_run_whose_process_keeps_working_outlives_the_idle_timeout()
    {
        // Nothing is printed and no test log is written for 8 s; 2 s of quiet are allowed - but the process works all the time.
        var launcher = new QuietTestLauncher(_checkout.Lane, 8, writeTestLog: false, busy: true);
        var queue = Create(launcher: launcher, idleTimeout: TimeSpan.FromSeconds(2), busyCpu: TimeSpan.FromMilliseconds(100),
            cpuSampleInterval: TimeSpan.FromMilliseconds(250));

        var job = await queue.EnqueueAsync(Tests("octo-a"), Ct);
        var done = await WaitAsync(queue, job.Id);

        done.State.Should().Be("succeeded", "a silent run whose processes use processor time is alive ({0})", done.Outcome?.Summary);
    }

    [Fact]
    public async Task A_silent_test_run_that_uses_no_processor_time_is_still_terminated_and_names_the_running_project()
    {
        // The same watchdog settings, but the process sleeps: a hang. The outcome names the project that ran.
        var launcher = new QuietTestLauncher(_checkout.Lane, 20, writeTestLog: false, host: "windows");
        var queue = Create(launcher: launcher, idleTimeout: TimeSpan.FromSeconds(3), busyCpu: TimeSpan.FromMilliseconds(500),
            cpuSampleInterval: TimeSpan.FromMilliseconds(250));

        var job = await queue.EnqueueAsync(Tests("octo-a"), Ct);
        var done = await WaitAsync(queue, job.Id);

        done.State.Should().Be("failed", "a sleeping process is no work: the watchdog still ends a hung run");
        done.Outcome!.FailedStep.Should().Be("timeout");
        done.Outcome.Summary.Should().Contain("no processor time of the test processes").And.EndWith("the test run was terminated (A.Tests terminated while it ran)",
            "the outcome names the test project that ran when the watchdog fired");
    }

    [Fact]
    public async Task A_hung_run_whose_cmdlet_pwsh_burns_processor_time_is_still_terminated()
    {
        // The pwsh of Invoke-OctoTestRun runs the docker limiter every second also while the test host hangs: its processor
        // time is no sign of a working test (Kassandra, AB#9812). Here that pwsh burns far more than busyCpu per sample, so
        // the run stays alive if the watchdog counted the first level below the launcher's wrapper (skipLevels < 2).
        var launcher = new QuietTestLauncher(_checkout.Lane, 20, writeTestLog: false, rootBusy: true);
        var queue = Create(launcher: launcher, idleTimeout: TimeSpan.FromSeconds(3), busyCpu: TimeSpan.FromMilliseconds(100),
            cpuSampleInterval: TimeSpan.FromMilliseconds(250));

        var job = await queue.EnqueueAsync(Tests("octo-a"), Ct);
        var done = await WaitAsync(queue, job.Id);

        done.State.Should().Be("failed", "the cmdlet pwsh's own work does not keep a hung run alive ({0})", done.Outcome?.Summary);
        done.Outcome!.FailedStep.Should().Be("timeout");
    }

    [Fact]
    public void The_watchdog_counts_test_processes_from_the_second_level_without_docker_and_conhost()
    {
        // The tree of a test step: the launcher's wrapper (1), the cmdlet's pwsh (2), below it dotnet test (3) with its test
        // host (4), a docker call of the limiter (5) with a child of its own (6), and a console host (7) (Kassandra, AB#9812).
        (int Pid, int ParentPid)[] links = [(2, 1), (3, 2), (4, 3), (5, 2), (6, 5), (7, 2)];
        var names = new Dictionary<int, string> { [1] = "cmd", [2] = "pwsh", [3] = "dotnet", [4] = "testhost", [5] = "docker", [6] = "com.docker.cli", [7] = "Conhost" };

        var counted = ProcessTree.CountedProcesses(1, links, BuildQueue.TestSkipLevels, pid => names.GetValueOrDefault(pid), BuildQueue.NoTestWork);

        counted.Should().BeEquivalentTo([3, 4, 6],
            "the wrapper and the cmdlet's pwsh are left out by level, docker and conhost by name (case-insensitive) - only the processes themselves");
        ProcessTree.CountedProcesses(1, links, 0, pid => names.GetValueOrDefault(pid), null).Should().BeEquivalentTo([1, 2, 3, 4, 5, 6, 7]);
        ProcessTree.CountedProcesses(1, links, 2, _ => null, BuildQueue.NoTestWork).Should().BeEquivalentTo([3, 4, 5, 6, 7],
            "a process whose name cannot be read is counted");
    }

    [Fact]
    public async Task A_silent_wsl_project_counts_the_processor_time_of_its_snapshot_processes()
    {
        // The Windows side of a WSL run (pwsh, wsl.exe) sleeps; the processes in the distro work: their processor time grows.
        var calls = new List<(string Distro, string WorkPath)>();
        var cpu = TimeSpan.Zero;
        TimeSpan? Wsl(string distro, string workPath)
        {
            lock (calls)
            {
                calls.Add((distro, workPath));
                cpu += TimeSpan.FromSeconds(1);
                return cpu;
            }
        }

        var launcher = new QuietTestLauncher(_checkout.Lane, 8, writeTestLog: false, host: "wsl:Ubuntu-24.04");
        var queue = Create(launcher: launcher, idleTimeout: TimeSpan.FromSeconds(2), busyCpu: TimeSpan.FromMilliseconds(500),
            cpuSampleInterval: TimeSpan.FromMilliseconds(250), wslCpu: Wsl);

        var job = await queue.EnqueueAsync(Tests("octo-a"), Ct);
        var done = await WaitAsync(queue, job.Id);

        done.State.Should().Be("succeeded", "the WSL processes of the run worked ({0})", done.Outcome?.Summary);
        lock (calls)
        {
            calls.Should().NotBeEmpty().And.OnlyContain(c => c.Distro == "Ubuntu-24.04" && c.WorkPath == "/home/u/.octo-devstack/wsl/x/octo-a",
                "the distro and work folder come from the run's wslSnapshot event");
        }
    }

    [Fact]
    public void Busy_activity_counts_only_processor_time_used_within_one_sample_interval()
    {
        var values = new Queue<TimeSpan?>([
            TimeSpan.FromSeconds(10), TimeSpan.FromSeconds(11.5), TimeSpan.FromSeconds(13), TimeSpan.FromSeconds(15.5), null,
            TimeSpan.FromSeconds(20), TimeSpan.FromSeconds(1), TimeSpan.FromSeconds(4), TimeSpan.FromSeconds(9)
        ]);
        var busy = new BusyActivity(() => values.Dequeue(), TimeSpan.FromSeconds(2), TimeSpan.FromSeconds(30));
        var t0 = new DateTimeOffset(2026, 12, 3, 20, 0, 0, TimeSpan.Zero);

        busy.LastBusy(t0).Should().BeNull("the first sample is the mark");
        busy.LastBusy(t0.AddSeconds(10)).Should().BeNull("within the sample interval nothing is read");
        busy.LastBusy(t0.AddSeconds(30)).Should().BeNull("1.5 s in one interval is below the threshold");
        busy.LastBusy(t0.AddSeconds(60)).Should().BeNull("again 1.5 s: light work never adds up over intervals (3 s since the first mark)");
        busy.LastBusy(t0.AddSeconds(90)).Should().Be(t0.AddSeconds(90), "2.5 s within one interval: busy");
        busy.LastBusy(t0.AddSeconds(120)).Should().Be(t0.AddSeconds(90), "an unreadable sample keeps the last value");
        busy.LastBusy(t0.AddSeconds(150)).Should().Be(t0.AddSeconds(90),
            "after an unreadable sample the next one is a new mark: 4.5 s over two intervals is not one busy interval (CodeRabbit, PR #105)");
        busy.LastBusy(t0.AddSeconds(180)).Should().Be(t0.AddSeconds(90), "less than the mark (a busy child ended) is the new mark, no activity");
        busy.LastBusy(t0.AddSeconds(330)).Should().Be(t0.AddSeconds(90), "a mark older than two intervals is a new start, not activity");
        busy.LastBusy(t0.AddSeconds(360)).Should().Be(t0.AddSeconds(360), "5 s within one interval: busy");
    }

    [Fact]
    public void Busy_activity_takes_a_sample_of_other_sources_as_a_new_mark()
    {
        // A hung WSL project (AB#9812 reviews): the probe's first value adds the snapshot processes' whole processor time so
        // far to the sum - that jump is no work within the interval. A constant WSL value afterwards is no activity either.
        var values = new Queue<CpuSample?>([
            new CpuSample(TimeSpan.FromSeconds(10), "tree"), new CpuSample(TimeSpan.FromSeconds(310), "tree+wsl"),
            new CpuSample(TimeSpan.FromSeconds(310.5), "tree+wsl"), new CpuSample(TimeSpan.FromSeconds(311), "tree"),
            new CpuSample(TimeSpan.FromSeconds(14), "tree")
        ]);
        var busy = new BusyActivity(() => values.Dequeue(), TimeSpan.FromSeconds(2), TimeSpan.FromSeconds(30));
        var t0 = new DateTimeOffset(2026, 12, 3, 20, 0, 0, TimeSpan.Zero);

        busy.LastBusy(t0).Should().BeNull("the first sample is the mark");
        busy.LastBusy(t0.AddSeconds(30)).Should().BeNull("the WSL processes joined the sum: a new mark, not 300 s of work");
        busy.LastBusy(t0.AddSeconds(60)).Should().BeNull("0.5 s within one interval, same sources: below the threshold");
        busy.LastBusy(t0.AddSeconds(90)).Should().BeNull("the WSL processes left the sum: a new mark");
        busy.LastBusy(t0.AddSeconds(120)).Should().BeNull("a smaller value than the mark is a new mark");
        busy.Mark.Should().Be(TimeSpan.FromSeconds(14));
    }

    [Fact]
    public async Task A_background_probe_answers_at_once_with_the_last_finished_value()
    {
        using var gate = new SemaphoreSlim(0);
        var calls = 0;
        var probe = new BackgroundProbe(() =>
        {
            gate.Wait(TimeSpan.FromSeconds(10));
            return TimeSpan.FromSeconds(++calls);
        });

        probe.Value().Should().BeNull("the first probe still runs: no value yet, and the caller does not wait for it");
        probe.Value().Should().BeNull("no second probe starts while one runs");
        gate.Release();
        await probe.Settled;
        probe.Value().Should().Be(TimeSpan.FromSeconds(1), "the finished probe's value; a new probe starts");
        gate.Release();
        await probe.Settled;
        probe.Value().Should().Be(TimeSpan.FromSeconds(2));
        gate.Release();
        await probe.Settled;
        calls.Should().Be(3);
    }

    [Theory]
    [InlineData("1234 100\n", 12.34)]
    [InlineData("0 100", 0.0)]
    [InlineData("", null)]
    [InlineData("sh: 1: getconf: not found", null)]
    [InlineData("12 0", null)]
    public void The_wsl_cpu_answer_is_read_as_processor_time(string output, double? seconds) =>
        WslCpu.Parse(output).Should().Be(seconds is { } s ? TimeSpan.FromSeconds(s) : null);

    [Fact]
    public void The_wsl_cpu_script_sums_the_processor_time_of_the_processes_below_the_work_folder()
    {
        if (!OperatingSystem.IsLinux())
        {
            return; // /proc is read only on Linux (in WSL on a Windows workstation, by the daemon)
        }

        var folder = Directory.CreateTempSubdirectory("wslcpu").FullName;
        try
        {
            using var worker = System.Diagnostics.Process.Start(new System.Diagnostics.ProcessStartInfo("sh", ["-c",
                    // mostly shell arithmetic, rarely a date process: the processor time stays with the shell itself
                    "end=$(($(date +%s) + 3)); while :; do i=0; while [ $i -lt 20000 ]; do i=$((i + 1)); done; [ $(date +%s) -ge $end ] && break; done"])
                { WorkingDirectory = folder })!;
            Thread.Sleep(1500);
            // env stands where wsl.exe -d <distro> -e stands in production: Read appends "sh -s -- <workPath>" itself.
            var below = WslCpu.Read("env", [], folder, TimeSpan.FromSeconds(10));
            var elsewhere = WslCpu.Read("env", [], folder + "-none", TimeSpan.FromSeconds(10));
            worker.WaitForExit();

            below.Should().BeGreaterThan(TimeSpan.FromMilliseconds(500), "the busy shell works in the folder");
            elsewhere.Should().Be(TimeSpan.Zero, "no process works in a folder that does not exist");
        }
        finally
        {
            Directory.Delete(folder, true);
        }
    }

    [Fact]
    public void The_depth_of_each_process_below_a_root_is_known()
    {
        var links = new List<(int Pid, int ParentPid)> { (2, 1), (3, 2), (4, 3), (5, 2), (9, 8), (1, 2) };

        ProcessTree.DescendantsWithDepth(1, links).Should().Equal([(1, 0), (2, 1), (3, 2), (5, 2), (4, 3)],
            "the wrapper (0), the cmdlet's pwsh (1), what runs below it (2+); a cycle and an unrelated process are left out");
    }

    [Fact]
    public void The_cpu_time_of_a_process_tree_includes_its_own_process()
    {
        ProcessTree.CpuTime(Environment.ProcessId).Should().BeGreaterThan(TimeSpan.Zero, "this test process has worked");
        ProcessTree.CpuTime(int.MaxValue - 7).Should().BeNull("a process that does not exist has no processor time");
    }

    [Fact]
    public async Task An_in_process_test_run_counts_its_test_log_writes_as_activity()
    {
        DateTimeOffset? activity = null;
        _fake.Build = (body, options, _) =>
        {
            Event(body, "plan", "\"repo\":\"octo-a\",\"environment\":null,\"projects\":[{\"project\":\"A.Tests\",\"docker\":false,\"noBuild\":true,\"skip\":false}],\"count\":1");
            var run = Path.Combine(_checkout.Lane, "logFiles", "test-results", "octo-a", "A.Tests", "20261119-140000-000-1");
            Directory.CreateDirectory(run);
            var log = Path.Combine(run, "dotnet-test.log");
            File.WriteAllText(log, "  Passed A.Tests.X.One [3 ms]\n");
            // Older than the events file: only the test log can make this the newest activity.
            File.SetLastWriteTime(FakePwsh.EventsFile(body)!, DateTime.Now.AddMinutes(-5));
            activity = options.LastActivity!(false);
            return Task.FromResult(FakePwsh.Ok("Invoke-OctoTestRun", Passed));
        };
        var queue = Create();

        var job = await queue.EnqueueAsync(Tests("octo-a"), Ct);
        await WaitAsync(queue, job.Id);

        activity.Should().NotBeNull().And.BeCloseTo(DateTimeOffset.Now, TimeSpan.FromSeconds(30));
    }

    [Fact]
    public void Test_log_writes_are_read_from_the_run_folders_since_the_step_started_only()
    {
        var folder = Path.Combine(_checkout.Lane, "logFiles", "test-results", "octo-a");
        var since = DateTimeOffset.Now;

        BuildQueue.LastTestLogWrite(folder, since).Should().BeNull("there is no folder yet");

        var old = Path.Combine(folder, "A.Tests", "20261118-090000-000-1");
        Directory.CreateDirectory(old);
        File.WriteAllText(Path.Combine(old, "dotnet-test.log"), "x");
        File.SetLastWriteTime(Path.Combine(old, "dotnet-test.log"), DateTime.Now.AddHours(-1));
        Directory.SetLastWriteTime(old, DateTime.Now.AddHours(-1));
        Directory.SetCreationTime(old, DateTime.Now.AddHours(-1));
        BuildQueue.LastTestLogWrite(folder, since).Should().BeNull("a run folder of an earlier run does not count");

        var current = Path.Combine(folder, "B.Tests", "20261119-140000-000-1");
        Directory.CreateDirectory(current);
        File.WriteAllText(Path.Combine(current, "ng-test.log"), "y");
        BuildQueue.LastTestLogWrite(folder, since).Should().NotBeNull().And.BeOnOrAfter(since.AddSeconds(-2));
    }

    [Fact]
    public async Task The_test_lock_tool_returns_what_the_cmdlet_reports()
    {
        _fake.TestLock = """{"locked":true,"stale":false,"ownerAlive":true,"path":"/state/docker-tests.lock","owner":{"pid":4711,"lane":"/root/branches/main","environment":"ab8797","repo":"octo-b","heldSeconds":120}}""";
        var queue = Create();

        var lockState = await new TestTools(queue).Lock(Ct);

        lockState["locked"]!.GetValue<bool>().Should().BeTrue();
        lockState["owner"]!["lane"]!.GetValue<string>().Should().Be("ab8797", "octo-tools' environment is the lane");
        lockState["owner"]!["baseLane"]!.GetValue<string>().Should().Be("/root/branches/main", "octo-tools' lane is the base lane");
        lockState["owner"]!.AsObject().Select(p => p.Key).Should().Equal("pid", "baseLane", "lane", "repo", "heldSeconds");
        _fake.BuildCalls.Should().BeEmpty("reading the lock is no job");
    }

    // ---------- queue class ----------

    [Fact]
    public async Task A_test_run_shares_the_class_of_its_environment_and_is_not_counted_against_the_build_limit()
    {
        Env("ab1-one", "octo-a");
        Env("ab2-two", "octo-a");
        Env("ab3-three", "octo-a");
        var (release, started) = Block();
        var queue = Create();
        BuildRequest Build(string env) => new() { Owner = "b", Kind = BuildKind.Env, Environment = env };

        var buildOne = await queue.EnqueueAsync(Build("ab1-one"), Ct);
        var buildTwo = await queue.EnqueueAsync(Build("ab2-two"), Ct);
        await WaitAsync(queue, buildTwo.Id, s => s.State == "running");
        // Two environment builds run (the limit). A test run of a third environment starts next to them ...
        var testThree = await queue.EnqueueAsync(Tests("octo-a", "ab3-three"), Ct);
        await WaitAsync(queue, testThree.Id, s => s.State == "running");
        // ... a build of that environment waits for the limit, and a test run of a building environment waits for its build.
        var buildThree = await queue.EnqueueAsync(Build("ab3-three"), Ct);
        var testOne = await queue.EnqueueAsync(Tests("octo-a", "ab1-one"), Ct);
        await Task.Delay(150, Ct);

        queue.Get(buildThree.Id).State.Should().Be("queued");
        var waiting = queue.Get(testOne.Id);
        waiting.State.Should().Be("queued");
        waiting.Queue!.WaitingFor.Should().Contain("one build or test run per lane").And.Contain(buildOne.Id);
        queue.ActiveFor("ab1-one").Select(b => b.Id).Should().Equal(buildOne.Id, testOne.Id);
        lock (started)
        {
            started.Count(b => b.StartsWith("Invoke-OctoTestRun", StringComparison.Ordinal)).Should().Be(1);
        }

        release.SetResult();
        foreach (var id in new[] { buildOne.Id, buildTwo.Id, testThree.Id, buildThree.Id, testOne.Id })
        {
            (await WaitAsync(queue, id)).State.Should().Be("succeeded");
        }
    }

    /// <summary>An environment build of octo-a then octo-b (which depends on octo-a) that writes its events as the test lets it.</summary>
    private (TaskCompletionSource ADone, TaskCompletionSource Release, List<string> TestCalls) SteppedBuild()
    {
        var aDone = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var release = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var tests = new List<string>();
        _fake.Build = async (body, _, _) =>
        {
            if (body.StartsWith("Invoke-OctoTestRun", StringComparison.Ordinal))
            {
                lock (tests)
                {
                    tests.Add(body);
                }

                return FakePwsh.Ok("Invoke-OctoTestRun", Passed);
            }

            void Build(string name, string fields) => FakePwsh.Event(FakePwsh.EventsFile(body)!, "Invoke-BuildEnvironment", name, fields);
            Build("plan", "\"repos\":[{\"repo\":\"octo-a\",\"mode\":\"dotnet\",\"dependsOn\":[]},{\"repo\":\"octo-b\",\"mode\":\"dotnet\",\"dependsOn\":[\"octo-a\"]}],\"count\":2");
            Build("repoSkipped", "\"repo\":\"octo-b\",\"index\":2,\"count\":2,\"reason\":\"unchanged\"");
            Build("repoStart", "\"repo\":\"octo-a\",\"index\":1,\"count\":2");
            await aDone.Task;
            Build("repoDone", "\"repo\":\"octo-a\",\"index\":1,\"count\":2,\"success\":true,\"seconds\":1");
            await release.Task;
            return FakePwsh.Ok("Invoke-BuildEnvironment", """{"success":true,"exitCode":0,"repositories":[]}""");
        };
        return (aDone, release, tests);
    }

    [Fact]
    public async Task A_test_of_a_repository_the_environment_build_is_through_with_starts_next_to_it_without_building()
    {
        Env("ab1-one", "octo-a", "octo-b");
        var (aDone, release, tests) = SteppedBuild();
        var queue = Create();
        var build = await queue.EnqueueAsync(new BuildRequest { Owner = "b", Kind = BuildKind.Env, Environment = "ab1-one" }, Ct);
        await WaitAsync(queue, build.Id, s => s.Progress?.Repos?.Any(r => r.State == "building") == true);

        // octo-b was skipped, but the build still works on octo-a, which octo-b depends on: its test waits.
        var test = await queue.EnqueueAsync(Tests("octo-b", "ab1-one"), Ct);
        await Task.Delay(200, Ct);
        var waiting = queue.Get(test.Id);
        waiting.State.Should().Be("queued");
        waiting.Queue!.WaitingFor.Should().Contain("one build or test run per lane").And.Contain(build.Id).And.NotContain("cannot start next to");
        _fake.Calls.Should().NotContain(c => c.Body.Contains("Invoke-OctoTestRun") && c.Body.Contains("-WhatIf"), "the cmdlet is asked only once the build is through with the repository");

        // octo-a is done: the test starts while the build goes on, and builds nothing.
        aDone.SetResult();
        var done = await WaitAsync(queue, test.Id);

        done.State.Should().Be("succeeded");
        queue.Get(build.Id).State.Should().Be("running");
        done.Notes.Should().Contain(n => n.StartsWith($"Started while build {build.Id} of the lane still runs") && n.Contains("-build Never"));
        lock (tests)
        {
            tests.Single().Should().StartWith("Invoke-OctoTestRun -env 'ab1-one' -repo 'octo-b' -build Never -Json");
        }

        // A second job of the environment waits as before (the build and nothing else may have company).
        release.SetResult();
        (await WaitAsync(queue, build.Id)).State.Should().Be("succeeded");
    }

    [Fact]
    public async Task A_test_that_would_build_waits_for_the_environment_build_and_says_why()
    {
        Env("ab1-one", "octo-a", "octo-b");
        var (aDone, release, tests) = SteppedBuild();
        _fake.TestPlan = """{"whatIf":true,"projects":[{"project":"A.Tests","docker":false,"noBuild":false,"buildReason":"no build output (bin/DebugL/net10.0/A.Tests.dll)","skip":null},{"project":"B.Tests","noBuild":true,"skip":null}]}""";
        var queue = Create(probeRetry: TimeSpan.FromMilliseconds(100));
        var build = await queue.EnqueueAsync(new BuildRequest { Owner = "b", Kind = BuildKind.Env, Environment = "ab1-one" }, Ct);
        await WaitAsync(queue, build.Id, s => s.Progress?.Repos?.Any(r => r.State == "building") == true);
        aDone.SetResult();

        var test = await queue.EnqueueAsync(Tests("octo-a", "ab1-one"), Ct);
        var waiting = await WaitAsync(queue, test.Id, s => s.Queue?.WaitingFor?.Contains("cannot start next to") == true);

        waiting.State.Should().Be("queued");
        waiting.Queue!.WaitingFor.Should().Contain(build.Id)
            .And.Contain("needs a build of A.Tests: no build output (bin/DebugL/net10.0/A.Tests.dll); pass verifyTests=true to lane_build to have test projects compiled");
        lock (tests)
        {
            tests.Should().BeEmpty();
        }

        // Asked again later (the developer compiled the tests meanwhile): now it may start.
        _fake.TestPlan = """{"whatIf":true,"projects":[{"project":"A.Tests","noBuild":true,"skip":null},{"project":"Old.Tests","noBuild":false,"skip":"no test of the filter"},{"project":"M.Tests","runner":"mtp","noBuild":false,"skip":null,"noMatch":"its runner takes a tree filter"}]}""";
        (await WaitAsync(queue, test.Id)).State.Should().Be("succeeded");
        queue.Get(build.Id).State.Should().Be("running");

        release.SetResult();
        (await WaitAsync(queue, build.Id)).State.Should().Be("succeeded");
    }

    [Fact]
    public async Task Test_runs_of_one_lane_run_one_after_the_other_and_a_lane_build_waits_for_them()
    {
        Env("ab1-one", "octo-a");
        var (release, started) = Block();
        var queue = Create();

        var first = await queue.EnqueueAsync(Tests("octo-a"), Ct);
        await WaitAsync(queue, first.Id, s => s.State == "running");
        var second = await queue.EnqueueAsync(Tests("octo-b", owner: "s2"), Ct);
        // Another class: an environment's test run starts next to the lane's.
        var env = await queue.EnqueueAsync(Tests("octo-a", "ab1-one", "s3"), Ct);
        await WaitAsync(queue, env.Id, s => s.State == "running");
        var build = await queue.EnqueueAsync(new BuildRequest { Owner = "s4", Kind = BuildKind.Repo, Path = "octo-b" }, Ct);

        var waiting = queue.Get(second.Id);
        waiting.State.Should().Be("queued");
        waiting.Queue!.WaitingFor.Should().Contain("one test run of branches/main at a time").And.Contain(first.Id);
        queue.Get(build.Id).Queue!.WaitingFor.Should().Contain("a base lane build runs alone");

        release.SetResult();
        foreach (var id in new[] { first.Id, second.Id, env.Id, build.Id })
        {
            (await WaitAsync(queue, id)).State.Should().Be("succeeded");
        }

        lock (started)
        {
            started.Select(FakePwsh.Command).Should().Equal("Invoke-OctoTestRun", "Invoke-OctoTestRun", "Invoke-OctoTestRun", "Invoke-Build");
        }
    }

    [Fact]
    public async Task The_same_test_run_asked_for_again_returns_the_job_that_waits_or_runs()
    {
        var (release, started) = Block();
        var queue = Create();
        BuildRequest Request(string owner = "s1", string? filter = "Orders") => new()
        {
            Owner = owner, Kind = BuildKind.Test, Repo = "octo-a", Projects = ["B.Tests", "A.Tests"], Filter = filter
        };

        var first = await queue.EnqueueAsync(Request(), Ct);
        await WaitAsync(queue, first.Id, s => s.State == "running");
        // The same request, written a little differently.
        var again = await queue.EnqueueAsync(Request() with { Owner = " S1 ", Repo = "Octo-A ", Projects = ["a.tests", "B.Tests"] }, Ct);

        again.Id.Should().Be(first.Id);
        again.Notes.Should().ContainSingle(n => n.Contains($"already running as {first.Id}") && n.Contains("no second run was added"));
        queue.Get(first.Id).Notes.Should().BeEmpty("the note belongs to the answer, not to the job");

        // Another owner or another filter is another run.
        var other = await queue.EnqueueAsync(Request("s2"), Ct);
        var filtered = await queue.EnqueueAsync(Request(filter: "Billing"), Ct);
        new[] { other.Id, filtered.Id }.Should().OnlyHaveUniqueItems().And.NotContain(first.Id);
        // testHost is part of the run: windows is another run than the default (auto); AUTO written out is the default.
        (await queue.EnqueueAsync(Request() with { TestHost = " AUTO " }, Ct)).Id.Should().Be(first.Id);
        var onWindows = await queue.EnqueueAsync(Request() with { TestHost = "windows" }, Ct);
        onWindows.Id.Should().NotBe(first.Id);
        // rerunFailed waits for no run of the repository: the running one decides which tests failed (AB#9808).
        var rerun = () => queue.EnqueueAsync(Request() with { RerunFailed = true }, Ct);
        (await rerun.Should().ThrowAsync<InvalidOperationException>()).Which.Message.Should().Contain($"test run {first.Id} of octo-a is running");
        // A queued one is recognised too.
        (await queue.EnqueueAsync(Request("s2"), Ct)).Id.Should().Be(other.Id);

        release.SetResult();
        foreach (var id in new[] { first.Id, other.Id, filtered.Id, onWindows.Id })
        {
            await WaitAsync(queue, id);
        }

        // Once it ended, the same request is a new run.
        var fresh = await queue.EnqueueAsync(Request(), Ct);
        fresh.Id.Should().NotBe(first.Id);
        await WaitAsync(queue, fresh.Id);
        lock (started)
        {
            started.Should().HaveCount(5, "first, other, filtered, the windows run and the fresh one");
        }
    }

    // ---------- services that run from the tested repository ----------

    private async Task<int> StartAsync(string owner, params string[] services)
    {
        await Supervisor.StartStackAsync(owner, new StartSpec { Services = [..services] }, null, false, false, TimeSpan.FromSeconds(1), CancellationToken.None);
        return (await Supervisor.StatusAsync(false)).Services.Single(s => s.Name == services[0]).Pid;
    }

    private async Task<ServiceStatus> ServiceAsync(string name) => (await Supervisor.StatusAsync(false)).Services.Single(s => s.Name == name);

    private const string FailedRun =
        """{"success":false,"exitCode":1,"failedStep":"tests","failedProject":"A.Tests","projects":[{"project":"A.Tests","state":"failed","success":false,"total":1,"passed":0,"failed":1,"skipped":0,"durationSeconds":1,"failedTests":[{"name":"A.Tests.X","message":"boom"}]}]}""";

    [Fact]
    public async Task A_base_test_stops_the_shared_stacks_services_of_the_tested_repository_and_starts_them_again_after_a_failed_run()
    {
        var queue = Create();
        var alphaPid = await StartAsync("s1", "alpha", "beta");
        var betaPid = (await ServiceAsync("beta")).Pid;
        ServiceStatus? during = null;
        string? guard = null;
        _fake.Build = async (_, _, _) =>
        {
            during = await ServiceAsync("alpha");
            try
            {
                await Supervisor.StartServicesAsync("s1", ["alpha"], null, false, TimeSpan.FromSeconds(1), CancellationToken.None);
            }
            catch (InvalidOperationException e)
            {
                guard = e.Message;
            }

            return FakePwsh.Ok("Invoke-OctoTestRun", FailedRun, exitCode: 1);
        };

        var queued = await queue.EnqueueAsync(Tests("octo-a"), Ct);
        var done = await WaitAsync(queue, queued.Id);

        queued.StoppedServices.Should().Equal(["alpha"], "the answer names what the run is going to stop");
        queued.Notes.Should().Contain(n => n.StartsWith("The run stops alpha of the shared stack first") && n.Contains("MSB3027"));
        during!.State.Should().Be("stopped-for-build", "the tests ran while alpha was stopped");
        guard.Should().Contain("alpha runs out of").And.Contain(queued.Id, "nothing starts from the tested repository while the run goes on")
            .And.Contain($"which job {queued.Id} (a test run of s1:").And.Contain($"job_status(\"{queued.Id}\", waitSeconds=50)").And.NotContain("which build");
        done.State.Should().Be("failed");
        done.StoppedServices.Should().Equal("alpha");
        done.Notes.Should().Contain("restarted alpha", "a test run starts the services again whatever its result");
        var alpha = await ServiceAsync("alpha");
        alpha.Pid.Should().NotBe(alphaPid);
        alpha.State.Should().NotBe("stopped-for-build");
        alpha.RepoPath.Should().Be(Path.Combine(_checkout.Lane, "octo-a"));
        (await ServiceAsync("beta")).Pid.Should().Be(betaPid, "beta runs from another repository");
        Supervisor.Leases.Default.Current()!.Owner.Should().Be("s1");
    }

    [Fact]
    public async Task A_canceled_test_run_starts_the_services_it_stopped_again()
    {
        var queue = Create();
        await StartAsync("s1", "alpha");
        var started = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        _fake.Build = async (_, _, ct) =>
        {
            started.TrySetResult();
            try
            {
                await Task.Delay(Timeout.Infinite, ct);
            }
            catch (OperationCanceledException)
            {
                // The daemon's cancel ends the run.
            }

            return new PwshResult(-1, "", false, true);
        };

        var job = await queue.EnqueueAsync(Tests("octo-a"), Ct);
        await started.Task.WaitAsync(TimeSpan.FromSeconds(20), Ct);
        (await ServiceAsync("alpha")).State.Should().Be("stopped-for-build");
        queue.Cancel(job.Id, "s1");
        var done = await WaitAsync(queue, job.Id);

        done.State.Should().Be("canceled");
        done.Notes.Should().Contain("restarted alpha");
        (await ServiceAsync("alpha")).State.Should().NotBe("stopped-for-build");
    }

    [Fact]
    public async Task A_test_run_that_must_stop_services_of_a_stack_another_session_holds_is_refused_naming_them_and_the_holder()
    {
        var queue = Create();
        await StartAsync("s2", "alpha");
        _fake.Build = (_, _, _) => Task.FromResult(FakePwsh.Ok("Invoke-OctoTestRun", Passed));

        var run = () => queue.EnqueueAsync(Tests("octo-a", owner: "s1"), Ct);

        var refused = await run.Should().ThrowAsync<LeaseHeldException>();
        refused.Which.Message.Should().StartWith("Test run of octo-a refused, nothing was queued: it must stop alpha of the shared stack first")
            .And.Contain("MSB3027").And.Contain("held by 's2'");
        queue.List().Should().BeEmpty();
        _fake.BuildCalls.Should().BeEmpty();
        (await ServiceAsync("alpha")).State.Should().NotBe("stopped-for-build");

        // A repository nothing runs from needs no lease.
        var other = await WaitAsync(queue, (await queue.EnqueueAsync(Tests("octo-b", owner: "s1"), Ct)).Id);
        other.State.Should().Be("succeeded");
        other.StoppedServices.Should().BeEmpty();
        Supervisor.Leases.Default.Current()!.Owner.Should().Be("s2");
    }

    [Fact]
    public async Task A_lane_test_stops_the_lanes_service_in_the_shared_stack_with_the_callers_lease_or_is_refused_with_the_way_out()
    {
        var queue = Create();
        Env("ab1-one", "octo-a");
        var laneRepo = Path.Combine(_checkout.Root, "wt-ab1-one", "octo-a");
        // UC-A: s2 runs the lane's build of alpha in the shared stack.
        using (LeaseSession.Use("meshmakers-08", "s2"))
        {
            await Supervisor.StartStackAsync("s2", new StartSpec
            {
                Services = ["alpha", "beta"], Overrides = new Dictionary<string, ServiceOverride> { ["alpha"] = new() { Source = "lane:ab1-one" } }
            }, null, false, false, TimeSpan.FromSeconds(1), CancellationToken.None);
        }

        (await ServiceAsync("alpha")).RepoPath.Should().Be(laneRepo);
        ServiceStatus? during = null;
        _fake.Build = async (_, _, _) =>
        {
            during = await ServiceAsync("alpha");
            return FakePwsh.Ok("Invoke-OctoTestRun", Passed);
        };

        // Another session holds the shared stack: refused before a job exists, with the services, the holder and the way out.
        var run = () => queue.EnqueueAsync(Tests("octo-a", "ab1-one", owner: "s1"), Ct);
        var refused = await run.Should().ThrowAsync<LeaseHeldException>();
        refused.Which.Message.Should().StartWith("Test run of octo-a refused, nothing was queued: it must stop alpha of the shared stack first")
            .And.Contain("MSB3027").And.Contain("held by 's2' (session meshmakers-08)")
            .And.Contain("service_restart(owner, session, services=[\"alpha\"], overrides={\"alpha\": {}})").And.Contain("lease_acquire(owner, session, waitSeconds)");
        queue.List().Should().BeEmpty();
        _fake.BuildCalls.Should().BeEmpty();
        (await ServiceAsync("alpha")).State.Should().NotBe("stopped-for-build");

        // The shared stack's lease is free: the run takes it for the caller (not for the lane), stops alpha and starts it again from the lane.
        Supervisor.Leases.Default.Release("s2", false);
        var queued = await queue.EnqueueAsync(Tests("octo-a", "ab1-one", owner: "s1"), Ct);
        var done = await WaitAsync(queue, queued.Id);

        queued.Notes.Should().Contain(n => n.StartsWith("The run stops alpha of the shared stack first (with the shared stack's lease of the caller"));
        during!.State.Should().Be("stopped-for-build", "the tests ran while the shared stack's alpha was stopped");
        done.State.Should().Be("succeeded");
        done.StoppedServices.Should().Equal("alpha");
        done.Notes.Should().Contain("restarted alpha");
        var alpha = await ServiceAsync("alpha");
        alpha.State.Should().NotBe("stopped-for-build");
        alpha.RepoPath.Should().Be(laneRepo, "it runs the lane's build again");
        Supervisor.Leases.Default.Current()!.Owner.Should().Be("s1", "the shared stack's lease is the caller's, never the lane's");
        Supervisor.Leases.Get("ab1-one").Current().Should().BeNull("the lane stack was not touched");
    }

    [Fact]
    public async Task A_service_that_started_while_the_test_run_waited_is_stopped_when_it_starts()
    {
        var (release, _) = Block();
        var queue = Create();
        var first = await queue.EnqueueAsync(Tests("octo-b"), Ct);
        await WaitAsync(queue, first.Id, s => s.State == "running");
        var second = await queue.EnqueueAsync(Tests("octo-a"), Ct);
        second.StoppedServices.Should().BeEmpty("nothing ran from octo-a when it was queued");

        await StartAsync("s1", "alpha");
        release.SetResult();
        var done = await WaitAsync(queue, second.Id);

        done.State.Should().Be("succeeded");
        done.StoppedServices.Should().Equal("alpha");
        done.Notes.Should().Contain("restarted alpha");
    }

    // ---------- restart ----------

    [Fact]
    public async Task The_tests_of_a_finished_run_are_still_there_after_a_daemon_restart()
    {
        _fake.Build = (_, _, _) => Task.FromResult(FakePwsh.Ok("Invoke-OctoTestRun",
            """{"success":false,"exitCode":1,"failedStep":"tests","failedProject":"A.Tests","projects":[{"project":"A.Tests","state":"failed","success":false,"total":2,"passed":1,"failed":1,"skipped":0,"durationSeconds":1,"failedTests":[{"name":"A.Tests.X.Y","message":"boom","stackFrame":"at A.Tests.X.Y()"}],"errors":[]}]}""",
            exitCode: 1));
        var first = Create();
        var job = await first.EnqueueAsync(Tests("octo-a"), Ct);
        var before = await WaitAsync(first, job.Id);
        first.Abandon();

        var after = Create().Get(job.Id);

        after.Tests.Should().BeEquivalentTo(before.Tests);
        after.Tests!.Projects.Single().FailedTests.Single().Should().Be(new BuildFailedTest("A.Tests.X.Y", "boom", "at A.Tests.X.Y()"));
        after.Outcome!.Summary.Should().Be("1 of 2 test(s) failed in A.Tests");
        after.Kind.Should().Be("test");
    }

    [Fact]
    public async Task A_frontend_project_named_by_its_dotted_path_is_selected_and_keeps_its_log()
    {
        var log = Path.Combine(_checkout.Root, "ng-test.log");
        _fake.Build = (body, _, _) =>
        {
            File.WriteAllText(log, "Test Files  1 failed\n");
            Event(body, "testProjectDone", $"\"repo\":\"my-app\",\"project\":\"apps.web\",\"index\":1,\"count\":2,\"success\":false,\"state\":\"failed\",\"total\":2,\"passed\":1,\"failed\":1,\"skipped\":0,\"seconds\":3,\"trx\":[],\"logFile\":{JsonSerializer.Serialize(log)}");
            return Task.FromResult(FakePwsh.Ok("Invoke-OctoTestRun",
                """{"success":false,"exitCode":1,"failedStep":"tests","failedProject":"apps.web","projects":[{"project":"apps.web","state":"failed","success":false,"total":2,"passed":1,"failed":1,"skipped":0,"durationSeconds":3,"failedTests":[{"name":"src/app/a.spec.ts :: A > works","message":"expected 1 to be 2","stackFrame":"src/app/a.spec.ts:7:3"}]},{"project":"tools.web","state":"passed","success":true,"total":1,"passed":1,"failed":0,"skipped":0,"durationSeconds":1,"failedTests":[]}]}""",
                exitCode: 1));
        };
        var queue = Create();

        var done = await WaitAsync(queue, (await queue.EnqueueAsync(new BuildRequest { Owner = "s1", Kind = BuildKind.Test, Repo = "octo-a", Projects = ["apps.web"] }, Ct)).Id);

        _fake.BuildCalls.Single().Should().Contain("-project 'apps.web'");
        done.Tests!.Projects.Select(p => p.Project).Should().Equal("apps.web", "tools.web");
        queue.Get(done.Id, "APPS.WEB").Tests!.Projects.Single().FailedTests.Single().Name.Should().Be("src/app/a.spec.ts :: A > works");
        queue.Output(done.Id, "apps.web").Log.Should().BeEquivalentTo(new { Selected = "apps.web", Source = "kept" });
        Path.GetFileName(done.Logs.PerRepo!["apps.web"]).Should().Be($"{done.Id}.apps.web.log");
    }

    // ---------- honest results (AB#9808) ----------

    /// <summary>A run of octo-a in which B.Tests has 2 failed tests and A.Tests passed.</summary>
    private const string BFailed =
        """{"success":false,"exitCode":1,"failedStep":"tests","failedProject":"B.Tests","projects":[{"project":"A.Tests","state":"passed","success":true,"total":3,"passed":3,"failed":0,"skipped":0,"durationSeconds":1,"failedTests":[]},{"project":"B.Tests","state":"failed","success":false,"total":4,"passed":2,"failed":2,"skipped":0,"durationSeconds":1,"failedTests":[{"name":"B.Tests.X"},{"name":"B.Tests.Y"}]}]}""";

    private void Answer(params string[] documents)
    {
        var answers = new Queue<string>(documents);
        _fake.Build = (_, _, _) =>
        {
            var data = answers.Count > 1 ? answers.Dequeue() : answers.Peek();
            return Task.FromResult(FakePwsh.Ok("Invoke-OctoTestRun", data, exitCode: data.Contains("\"success\":false", StringComparison.Ordinal) ? 1 : 0));
        };
    }

    [Fact]
    public async Task RerunFailed_reruns_the_failed_projects_of_the_last_run_and_names_it()
    {
        Answer(BFailed, Passed);
        var queue = Create();
        var failed = await WaitAsync(queue, (await queue.EnqueueAsync(Tests("octo-a"), Ct)).Id);

        var rerun = await queue.EnqueueAsync(Tests("octo-a") with { RerunFailed = true }, Ct);
        await WaitAsync(queue, rerun.Id);

        _fake.BuildCalls.Last().Should().StartWith("Invoke-OctoTestRun -branch 'branches/main' -repo 'octo-a' -project 'B.Tests' -rerunFailed -Json",
            "only the project with failed tests of that run, whose last result is that run's");
        rerun.Notes.Should().Contain($"rerunFailed: runs the 2 failed test(s) of {failed.Id} again, in B.Tests.");
    }

    [Fact]
    public async Task RerunFailed_after_a_later_run_without_failures_is_refused_and_names_both_jobs()
    {
        // b376 failed, b377/b378 ran the same project later and passed: their results are what -rerunFailed reads (b383: 0 tests).
        Answer(BFailed, Passed);
        var queue = Create();
        var failed = await WaitAsync(queue, (await queue.EnqueueAsync(Tests("octo-a"), Ct)).Id);
        var later = await WaitAsync(queue, (await queue.EnqueueAsync(Tests("octo-a") with { Filter = "Name~Z" }, Ct)).Id);

        var rerun = () => queue.EnqueueAsync(Tests("octo-a") with { RerunFailed = true }, Ct);

        var refused = await rerun.Should().ThrowAsync<InvalidOperationException>();
        refused.Which.Message.Should().StartWith($"rerunFailed refused, nothing was queued: the last test run of octo-a in {_checkout.Lane}, {later.Id} (succeeded")
            .And.Contain($"{failed.Id} had failed tests (B.Tests), but {later.Id} ran later");
        _fake.BuildCalls.Should().HaveCount(2, "nothing was started");
    }

    [Fact]
    public async Task RerunFailed_without_an_earlier_run_or_for_a_project_without_failures_is_refused()
    {
        Answer(BFailed);
        var queue = Create();

        var first = () => queue.EnqueueAsync(Tests("octo-a") with { RerunFailed = true }, Ct);
        (await first.Should().ThrowAsync<InvalidOperationException>()).Which.Message.Should()
            .Contain("knows no finished test run of octo-a").And.Contain("Run the tests without rerunFailed first");

        var failed = await WaitAsync(queue, (await queue.EnqueueAsync(Tests("octo-a"), Ct)).Id);
        var passedProject = () => queue.EnqueueAsync(Tests("octo-a") with { RerunFailed = true, Projects = ["A.Tests"] }, Ct);
        (await passedProject.Should().ThrowAsync<InvalidOperationException>()).Which.Message.Should()
            .Be($"rerunFailed refused, nothing was queued: A.Tests had no failed test in {failed.Id}, the last test run of octo-a in {_checkout.Lane} (failed there: B.Tests).");
    }

    [Fact]
    public async Task RerunFailed_leaves_failed_Pester_tests_out_and_says_so_or_refuses_when_only_Pester_failed()
    {
        // Pester runs whole test files: the cmdlet skips it on -rerunFailed, so a rerun must neither promise nor pretend it.
        var documents = new Queue<string>([
            """{"success":false,"exitCode":1,"failedStep":"tests","failedProject":"B.Tests","projects":[{"project":"B.Tests","runner":"vstest","state":"failed","success":false,"total":4,"passed":2,"failed":2,"skipped":0,"durationSeconds":1,"failedTests":[{"name":"B.Tests.X"},{"name":"B.Tests.Y"}]},{"project":"Pester","runner":"pester","state":"failed","success":false,"total":5,"passed":4,"failed":1,"skipped":0,"durationSeconds":1,"failedTests":[{"name":"x.y"}]}]}""",
            Passed,
            """{"success":false,"exitCode":1,"failedStep":"tests","failedProject":"Pester","projects":[{"project":"B.Tests","runner":"vstest","state":"passed","success":true,"total":4,"passed":4,"failed":0,"skipped":0,"durationSeconds":1,"failedTests":[]},{"project":"Pester","runner":"pester","state":"failed","success":false,"total":5,"passed":4,"failed":1,"skipped":0,"durationSeconds":1,"failedTests":[{"name":"x.y"}]}]}"""
        ]);
        _fake.Build = (body, _, _) =>
        {
            Event(body, "plan", "\"repo\":\"octo-a\",\"environment\":null,\"projects\":[{\"project\":\"B.Tests\",\"docker\":false,\"noBuild\":true,\"skip\":false,\"runner\":\"vstest\"},{\"project\":\"Pester\",\"docker\":false,\"noBuild\":true,\"skip\":false,\"runner\":\"pester\"}],\"count\":2");
            var data = documents.Dequeue();
            return Task.FromResult(FakePwsh.Ok("Invoke-OctoTestRun", data, exitCode: data.Contains("\"success\":false", StringComparison.Ordinal) ? 1 : 0));
        };
        var queue = Create();
        var both = await WaitAsync(queue, (await queue.EnqueueAsync(Tests("octo-a"), Ct)).Id);

        var rerun = await queue.EnqueueAsync(Tests("octo-a") with { RerunFailed = true }, Ct);
        await WaitAsync(queue, rerun.Id);
        _fake.BuildCalls.Last().Should().StartWith("Invoke-OctoTestRun -branch 'branches/main' -repo 'octo-a' -project 'B.Tests' -rerunFailed -Json");
        rerun.Notes.Should().Contain(n => n.StartsWith($"rerunFailed: runs the 2 failed test(s) of {both.Id} again, in B.Tests.", StringComparison.Ordinal) &&
                                          n.Contains("Pester failed too but runs whole test files: run it with project=\"Pester\" and without rerunFailed"));

        var onlyPester = await WaitAsync(queue, (await queue.EnqueueAsync(Tests("octo-a"), Ct)).Id);
        var refused = () => queue.EnqueueAsync(Tests("octo-a") with { RerunFailed = true }, Ct);
        (await refused.Should().ThrowAsync<InvalidOperationException>()).Which.Message.Should()
            .StartWith($"rerunFailed refused, nothing was queued: the failed tests of {onlyPester.Id}").And.Contain("are Pester tests")
            .And.Contain("project=\"Pester\" and without rerunFailed");
        _fake.BuildCalls.Should().HaveCount(3, "the refused rerun started nothing");
    }

    [Fact]
    public async Task A_run_in_which_no_test_ran_is_not_a_success()
    {
        Answer("""{"success":true,"exitCode":0,"repo":"octo-a","totals":{"total":0,"passed":0,"failed":0,"skipped":0},"projects":[{"project":"A.Tests","state":"skipped","success":true,"note":"no failed test in the last result","total":0,"passed":0,"failed":0,"skipped":0,"failedTests":[]}]}""");
        var queue = Create();

        var done = await WaitAsync(queue, (await queue.EnqueueAsync(Tests("octo-a"), Ct)).Id);

        done.State.Should().Be("failed", "0 tests ran (b383 was 'succeeded' with '0 test(s) passed in 0 project(s)')");
        done.Outcome.Should().BeEquivalentTo(new { FailedStep = "tests", Summary = "no test ran in A.Tests (skipped: no failed test in the last result)" });
    }

    [Fact]
    public async Task A_canceled_test_run_names_the_canceled_project_and_no_error_next_to_the_passed_ones()
    {
        var started = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        _fake.Build = async (body, _, ct) =>
        {
            Event(body, "testProjectStart", "\"repo\":\"octo-a\",\"project\":\"A.Tests\",\"index\":1,\"count\":2,\"noBuild\":true");
            Event(body, "testProjectDone", "\"repo\":\"octo-a\",\"project\":\"A.Tests\",\"index\":1,\"count\":2,\"success\":true,\"state\":\"passed\",\"total\":24,\"passed\":24,\"failed\":0,\"skipped\":0,\"seconds\":1");
            Event(body, "testProjectStart", "\"repo\":\"octo-a\",\"project\":\"B.Tests\",\"index\":2,\"count\":2,\"noBuild\":true");
            started.TrySetResult();
            try
            {
                await Task.Delay(Timeout.Infinite, ct);
            }
            catch (OperationCanceledException)
            {
                // job_cancel ends the run.
            }

            return new PwshResult(-1, "", false, true);
        };
        var queue = Create();
        var job = await queue.EnqueueAsync(Tests("octo-a"), Ct);
        await started.Task.WaitAsync(TimeSpan.FromSeconds(20), Ct);

        queue.Cancel(job.Id, "s1");
        var done = await WaitAsync(queue, job.Id);

        done.State.Should().Be("canceled");
        done.Outcome!.Summary.Should().Be("canceled while running (B.Tests canceled while it ran); before that 24 test(s) passed in 1 finished project(s)");
        done.Tests!.Projects.Select(p => (p.Project, p.State)).Should().Equal(("B.Tests", "canceled"), ("A.Tests", "passed"));
        done.Progress!.Projects!.Select(p => (p.Project, p.State)).Should().Equal(("A.Tests", "done"), ("B.Tests", "canceled"));
    }

    [Fact]
    public async Task A_test_run_the_watchdog_ends_calls_the_running_project_terminated()
    {
        _fake.Build = (body, _, _) =>
        {
            Event(body, "testProjectStart", "\"repo\":\"octo-a\",\"project\":\"A.Tests\",\"index\":1,\"count\":1,\"noBuild\":true");
            return Task.FromResult(new PwshResult(-1, "", false, false, IdleTimedOut: true));
        };
        var queue = Create(idleTimeout: TimeSpan.FromMinutes(20));

        var done = await WaitAsync(queue, (await queue.EnqueueAsync(Tests("octo-a"), Ct)).Id);

        done.Outcome!.FailedStep.Should().Be("timeout");
        done.Outcome.Summary.Should().EndWith("the test run was terminated (A.Tests terminated while it ran)");
        done.Tests!.Projects.Single().State.Should().Be("terminated", "not 'error': the watchdog stopped it");
    }

    // ---------- finding jobs (AB#9808) ----------

    [Fact]
    public async Task Short_ids_resolve_and_job_list_gives_one_line_per_job_of_a_lane()
    {
        Env("ab1-one", "octo-a");
        Answer(Passed);
        var queue = Create();
        var inLane = await WaitAsync(queue, (await queue.EnqueueAsync(Tests("octo-a", "ab1-one"), Ct)).Id);
        var inBase = await WaitAsync(queue, (await queue.EnqueueAsync(Tests("octo-a"), Ct)).Id);
        var shortId = inLane.Id.Split('-')[0];

        queue.Get(shortId).Id.Should().Be(inLane.Id);
        queue.Get(shortId[1..]).Id.Should().Be(inLane.Id, "the bare sequence works too");
        queue.Output(shortId).Id.Should().Be(inLane.Id);
        queue.Cancel(shortId, "s1").Id.Should().Be(inLane.Id);
        var unknown = () => queue.Get("b999");
        unknown.Should().Throw<InvalidOperationException>().WithMessage("Unknown job 'b999'*");

        var lines = new BuildTools(queue).List(lane: "ab1-one");
        lines.Should().ContainSingle().Which.Should().StartWith($"{inLane.Id} test succeeded lane=ab1-one tests of octo-a | 3 test(s) passed in 1 project(s) | queued ")
            .And.EndWith(", owner s1");
        new BuildTools(queue).List(limit: 1).Should().ContainSingle().Which.Should().StartWith(inBase.Id + " ");
        new BuildTools(queue).List().Should().HaveCount(2);
    }

    [Fact]
    public void A_short_id_names_exactly_one_sequence_and_an_ambiguous_one_is_refused()
    {
        (string, long)[] jobs = [("b351-081503", 351), ("b35-070000", 35), ("b7-090000", 7), ("b7-100000", 7)];

        BuildQueue.ShortIdOf("b351", jobs).Should().Be("b351-081503");
        BuildQueue.ShortIdOf("35", jobs).Should().Be("b35-070000", "never the prefix of b351");
        BuildQueue.ShortIdOf("b36", jobs).Should().BeNull();
        BuildQueue.ShortIdOf("b351-08", jobs).Should().BeNull("not a short id");
        var ambiguous = () => BuildQueue.ShortIdOf("b7", jobs);
        ambiguous.Should().Throw<InvalidOperationException>().WithMessage("Job id 'b7' is ambiguous: b7-090000, b7-100000 - pass the full id.");
    }

    [Fact]
    public async Task Job_status_waits_at_most_the_cap_and_resolves_a_short_id()
    {
        var (release, _) = Block();
        var queue = Create();
        var job = await queue.EnqueueAsync(Tests("octo-a"), Ct);

        BuildTools.MaxWaitSeconds.Should().BeLessThan(60, "an in-process teammate's MCP call times out after about 60 s");
        // No time is asserted: an uncapped wait (900 s) would run into the token and fail the test with a cancellation,
        // the capped one ends after 0.3 s plus a loaded machine's delay.
        using var capEndsTheWait = CancellationTokenSource.CreateLinkedTokenSource(Ct);
        capEndsTheWait.CancelAfter(TimeSpan.FromMinutes(5));
        var waited = await BuildTools.WaitAsync(queue, job.Id.Split('-')[0], 900, () => queue.Get(job.Id), capEndsTheWait.Token,
            TimeSpan.FromMilliseconds(20), maxWait: TimeSpan.FromMilliseconds(300));

        waited.TimedOut.Should().BeTrue("waitSeconds=900 is cut to the cap");
        waited.Notes.Should().ContainSingle(n => n.StartsWith("waitSeconds=900 was capped at", StringComparison.Ordinal) &&
                                                 n.Contains($"call job_status(\"{job.Id}\", waitSeconds=50) again"), "the caller is told to loop");
        (await BuildTools.WaitAsync(queue, job.Id, 1, () => queue.Get(job.Id), Ct, TimeSpan.FromMilliseconds(20), maxWait: TimeSpan.FromSeconds(5)))
            .Notes.Should().NotContain(n => n.Contains("capped"), "a wait within the cap was not capped");
        release.SetResult();
        (await BuildTools.WaitAsync(queue, job.Id, 30, () => queue.Get(job.Id), Ct, TimeSpan.FromMilliseconds(20))).TimedOut.Should().BeFalse();
    }

    [Fact]
    public async Task The_last_build_and_test_run_of_an_existing_lane_outlive_the_fifty_kept_jobs()
    {
        Env("ab1-one", "octo-a");
        Answer(Passed);
        var queue = Create();
        var laneRun = await WaitAsync(queue, (await queue.EnqueueAsync(Tests("octo-a", "ab1-one"), Ct)).Id);
        for (var i = 0; i < 51; i++)
        {
            await WaitAsync(queue, (await queue.EnqueueAsync(Tests("octo-a") with { Filter = $"Name~N{i}" }, Ct)).Id);
        }

        queue.Get(laneRun.Id).State.Should().Be("succeeded", "the last test run of lane ab1-one stays readable");
        queue.List().Should().HaveCount(52, "the 50 newest finished ones when the last run was queued, the lane's last one and that last run");

        Directory.Delete(Path.Combine(_checkout.Root, "wt-ab1-one"), recursive: true);
        await WaitAsync(queue, (await queue.EnqueueAsync(Tests("octo-a") with { Filter = "Name~Last" }, Ct)).Id);
        var gone = () => queue.Get(laneRun.Id);
        gone.Should().Throw<InvalidOperationException>("a removed lane's jobs age out like any other");
    }

    // ---------- frontend lane tests fail fast (AB#9808) ----------

    [Fact]
    public async Task A_frontend_lane_test_without_the_libraries_in_the_lane_is_refused_before_anything_builds()
    {
        Env("ab1-one", "octo-frontend-refinery-studio");
        var queue = Create();

        var run = () => queue.EnqueueAsync(Tests("octo-frontend-refinery-studio", "ab1-one"), Ct);

        (await run.Should().ThrowAsync<InvalidOperationException>()).Which.Message.Should()
            .StartWith("Test run of octo-frontend-refinery-studio refused before it built anything: lane ab1-one does not hold octo-frontend-libraries")
            .And.Contain("lane_add_repo(owner, lane=\"ab1-one\", repo=\"octo-frontend-libraries\")");
        _fake.BuildCalls.Should().BeEmpty();
        queue.List().Should().BeEmpty();
    }

    [Fact]
    public async Task A_frontend_lane_test_whose_libraries_have_no_dist_is_refused_naming_lane_build()
    {
        Env("ab1-one", "octo-frontend-libraries", "octo-frontend-refinery-studio");
        var workspace = Path.Combine(_checkout.Root, "wt-ab1-one", "octo-frontend-libraries", "src", "frontend-libraries");
        Directory.CreateDirectory(workspace);
        File.WriteAllText(Path.Combine(workspace, "angular.json"), "{}");
        File.WriteAllText(Path.Combine(workspace, "package.json"), """{ "scripts": { "build": "ng build" } }""");
        var queue = Create();

        var run = () => queue.EnqueueAsync(Tests("octo-frontend-libraries", "ab1-one"), Ct);

        (await run.Should().ThrowAsync<InvalidOperationException>()).Which.Message.Should()
            .StartWith("Test run of octo-frontend-libraries refused before it built anything: the octo-frontend-libraries of lane ab1-one have no dist yet")
            .And.Contain("lane_build(owner, lane=\"ab1-one\")");
        _fake.BuildCalls.Should().BeEmpty();

        Directory.CreateDirectory(Path.Combine(workspace, "dist", "meshmakers"));
        var second = await Record.ExceptionAsync(() => queue.EnqueueAsync(Tests("octo-frontend-libraries", "ab1-one"), Ct));
        (second?.Message ?? "").Should().NotContain("no dist", "with the dist the run gets past this check");
    }

    [Fact]
    public async Task A_frontend_lane_test_without_the_telerik_license_is_refused_naming_the_variable_but_never_a_value()
    {
        Env("ab1-one", "octo-frontend-libraries", "octo-frontend-refinery-studio");
        var set = new List<string>();
        _fake.Build = (body, _, _) => body.Contains("GetEnvironmentVariable", StringComparison.Ordinal)
            ? Task.FromResult(new PwshResult(0, PwshRunner.Marker + JsonSerializer.Serialize(new { set, profile = "/home/me/private.ps1" }) + "\n", false, false))
            : Task.FromResult(FakePwsh.Ok("Invoke-OctoTestRun", Passed));
        var queue = Create();

        var run = () => queue.EnqueueAsync(Tests("octo-frontend-refinery-studio", "ab1-one"), Ct);

        (await run.Should().ThrowAsync<InvalidOperationException>()).Which.Message.Should()
            .StartWith("Test run of octo-frontend-refinery-studio refused before it built anything: TELERIK_LICENSE is not set for the daemon's builds")
            .And.Contain("$env:TELERIK_LICENSE = '<value>' to /home/me/private.ps1");
        _fake.BuildCalls.Should().NotContain(c => c.StartsWith("Invoke-OctoTestRun", StringComparison.Ordinal));

        set.Add("TELERIK_LICENSE");
        var done = await WaitAsync(queue, (await queue.EnqueueAsync(Tests("octo-frontend-refinery-studio", "ab1-one"), Ct)).Id);
        done.State.Should().Be("succeeded", "with the variable set the run starts");
        var backend = await WaitAsync(queue, (await queue.EnqueueAsync(Tests("octo-a"), Ct)).Id);
        backend.State.Should().Be("succeeded", "a backend repo is not checked");
    }
}
