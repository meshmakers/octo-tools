using System.Diagnostics;
using System.Text.Json;
using FluentAssertions;
using Meshmakers.Octo.DevStack.Builds;
using Meshmakers.Octo.DevStack.Common;

namespace Meshmakers.Octo.DevStack.Tests;

/// <summary>Events, log polling, error parsing, capabilities, history and path rules - files in temp folders, no pwsh, no build.</summary>
public sealed class BuildParsingTests : IDisposable
{
    private readonly TestCheckout _checkout = new();

    public void Dispose() => _checkout.Dispose();

    // ---------- capabilities ----------

    [Fact]
    public void Capabilities_of_the_main_checkout_lack_the_new_parameters()
    {
        var caps = BuildCapabilities.Parse("noise\n" + PwshRunner.Marker + FakePwsh.MainParams + "\n");

        caps.Probed.Should().BeTrue();
        caps.BuildEvents.Should().BeFalse();
        caps.RangeFeedPath.Should().BeFalse();
        caps.RangeRepoPaths.Should().BeFalse();
        caps.AllSkipKill.Should().BeFalse();
        caps.KillDotnetLaneScoped.Should().BeFalse("a single parameter arrives as a string, not as an array");
        caps.RangeMsbuildProperties.Should().BeTrue();
        caps.AllDryRun.Should().BeTrue();
        caps.Missing().Should().Contain(m => m.Contains("-EventsFile")).And.Contain(m => m.Contains("packages=private"));
    }

    [Fact]
    public void Capabilities_of_the_worktree_have_all_parameters()
    {
        var caps = BuildCapabilities.Parse(PwshRunner.Marker + FakePwsh.EnvironmentParams);

        caps.Should().Be(new BuildCapabilities(true, true, true, true, true, true, true, true, true, true, true)
        {
            Environments = new EnvironmentCapabilities(true, true, true, true, true, true, false, "env", "repos", true, true, true, true, "env")
            {
                AddRepo = true, AddRepoPath = true, AddRepoInPlace = true, AddRepoRole = true, AddRepoAddAffected = true, Sync = true, Affected = true,
                AffectedTarget = true, Get = true
            }
        });
        caps.Missing().Should().BeEmpty();
    }

    [Fact]
    public void Capabilities_without_the_environment_cmdlets_name_them_as_missing()
    {
        var caps = BuildCapabilities.Parse(PwshRunner.Marker + FakePwsh.WorktreeParams);

        caps.Environments.Should().Be(EnvironmentCapabilities.None);
        caps.Environments.Build.Should().BeFalse();
        caps.Environments.Create.Should().BeFalse();
        caps.Missing().Should().HaveCount(2).And.Contain(m => m.Contains("Invoke-BuildEnvironment")).And.Contain(m => m.Contains("lane_create"));
    }

    [Fact]
    public void Environment_cmdlets_that_name_their_parameters_differently_are_mapped()
    {
        var caps = BuildCapabilities.Parse(PwshRunner.Marker +
                                           """{"Invoke-BuildEnvironment":"env","New-OctoEnvironment":["name","repo","Json"],"Remove-OctoEnvironment":["name","Json"]}""");

        caps.Environments.Build.Should().BeTrue("a single parameter arrives as a string");
        caps.Environments.BuildEvents.Should().BeFalse();
        caps.Environments.CreateNameParameter.Should().Be("name");
        caps.Environments.CreateReposParameter.Should().Be("repo");
        caps.Environments.RemoveNameParameter.Should().Be("name");
        caps.Environments.CreateBranchName.Should().BeFalse();
        caps.Missing().Should().Contain(m => m.Contains("Invoke-BuildEnvironment -EventsFile"));
    }

    [Fact]
    public void A_probe_without_result_is_reported_not_thrown()
    {
        var caps = BuildCapabilities.Parse("pwsh: command not found\n");

        caps.Probed.Should().BeFalse();
        caps.Error.Should().Contain("no result");
        BuildCapabilities.ProbeBody().Should().Contain("Get-Command").And.Contain(PwshRunner.Marker);
    }

    [Fact]
    public async Task The_capability_probe_is_cached_per_octo_tools_path()
    {
        var fake = new FakePwsh();
        var cache = new BuildCapabilityCache(fake);

        await cache.GetAsync("/a", CancellationToken.None);
        await cache.GetAsync("/a", CancellationToken.None);
        await cache.GetAsync("/b", CancellationToken.None);

        fake.Calls.Should().HaveCount(2);
    }

    // ---------- events ----------

    [Fact]
    public void Events_give_repo_states_durations_and_the_result_and_tolerate_a_partial_line()
    {
        var text = """
                   {"schemaVersion":1,"ts":"2026-11-09T09:00:00Z","command":"Invoke-BuildRange","event":"plan","repos":[{"repo":"octo-a","mode":"dotnet"},{"repo":"octo-b","mode":"dotnet"},{"repo":"octo-c","mode":"none"}],"count":3}
                   {"schemaVersion":1,"ts":"2026-11-09T09:00:01Z","command":"Invoke-BuildRange","event":"repoStart","repo":"octo-a","index":1,"count":3}
                   {"schemaVersion":1,"ts":"2026-11-09T09:00:02Z","command":"Invoke-BuildRange","event":"phase","repo":"octo-a","phase":"packages"}
                   {"schemaVersion":1,"ts":"2026-11-09T09:01:00Z","command":"Invoke-BuildRange","event":"repoDone","repo":"octo-a","index":1,"count":3,"success":true,"seconds":59.5,"buildSeconds":50,"testSeconds":0,"packageSeconds":9.5,"copied":3,"purged":2,"logFile":"/x/octo-a/Invoke-Build.log"}
                   {"schemaVersion":1,"ts":"2026-11-09T09:01:01Z","command":"Invoke-BuildRange","event":"repoStart","repo":"octo-b","index":2,"count":3}
                   {"schemaVersion":1,"ts":"2026-11-09T09:01:02Z","command":"Invoke-BuildRange","event":"phase","repo":"octo-b","phase":"tests"}
                   {"schemaVersion":1,"ts":"2026-11-09T09:01:0
                   """;

        var events = BuildEventReader.Parse(text, [new PlanRepo("octo-a", "dotnet", "/x/octo-a")]);

        events.Repos.Select(r => r.Repo).Should().Equal("octo-a", "octo-b", "octo-c");
        var a = events.Repos[0];
        a.State.Should().Be("done");
        a.Seconds.Should().Be(59.5);
        a.Copied.Should().Be(3);
        a.Purged.Should().Be(2);
        events.Repos[1].State.Should().Be("building");
        events.Repos[1].Phase.Should().Be("tests");
        events.Repos[2].State.Should().Be("pending");
        events.Done.Should().BeNull();
        events.Lines.Should().Be(6);
    }

    [Fact]
    public void Done_and_null_counts_of_Invoke_BuildAll_are_read()
    {
        var text = """
                   {"schemaVersion":1,"ts":"2026-11-09T09:00:01Z","command":"Invoke-BuildAll","event":"repoDone","repo":"mm-x","index":1,"count":1,"success":false,"seconds":3,"buildSeconds":3,"testSeconds":0,"packageSeconds":0,"copied":null,"purged":null,"logFile":null}
                   {"schemaVersion":1,"ts":"2026-11-09T09:00:02Z","command":"Invoke-BuildAll","event":"done","success":false,"failedRepo":"mm-x","failedStep":"build","elapsedSeconds":4.2}
                   """;

        var events = BuildEventReader.Parse(text, []);

        events.Repos.Single().State.Should().Be("failed");
        events.Repos.Single().Copied.Should().BeNull();
        events.Done.Should().Be(new StepDone(false, "mm-x", "build", 4.2));
    }

    [Fact]
    public void Without_events_the_logs_of_the_plan_repos_tell_the_progress()
    {
        var a = _checkout.Repo("octo-a");
        var b = _checkout.Repo("octo-b");
        var c = _checkout.Repo("octo-c");
        var start = DateTimeOffset.Now.AddMinutes(-5);
        File.WriteAllText(Path.Combine(a, "Invoke-Build.log"), "a");
        File.SetCreationTime(Path.Combine(a, "Invoke-Build.log"), start.AddMinutes(1).LocalDateTime);
        File.SetLastWriteTime(Path.Combine(a, "Invoke-Build.log"), start.AddMinutes(3).LocalDateTime);
        File.WriteAllText(Path.Combine(b, "Invoke-Build.log"), "b");
        File.WriteAllText(Path.Combine(c, "Invoke-Build.log"), "old");
        File.SetLastWriteTime(Path.Combine(c, "Invoke-Build.log"), start.AddDays(-1).LocalDateTime);
        PlanRepo[] plan = [new("octo-a", "dotnet", a), new("octo-b", "dotnet", b), new("octo-c", "dotnet", c)];

        var running = BuildLogPoller.Poll(plan, start, stepFinished: false);

        running.Repos[0].State.Should().Be("done");
        // With a creation time the build took 2 min; file systems without one (often Linux) count from the step start.
        var creationKept = Math.Abs((File.GetCreationTime(Path.Combine(a, "Invoke-Build.log")) - start.AddMinutes(1).LocalDateTime).TotalSeconds) < 2;
        running.Repos[0].Seconds.Should().BeApproximately(creationKept ? 120 : 180, 2);
        running.Repos[1].State.Should().Be("building");
        running.Repos[2].State.Should().Be("pending", "its log is from an earlier build");

        BuildLogPoller.Poll(plan, start, stepFinished: true).Repos[1].State.Should().Be("done");
    }

    // ---------- error parser ----------

    private const string FailedBuildLog = """
                                          Determining projects to restore...
                                          /lane/octo-a/src/A/Foo.cs(12,17): error CS0103: The name 'bar' does not exist in the current context [/lane/octo-a/src/A/A.csproj]
                                          /lane/octo-a/src/A/Foo.cs(20,5): warning CS8618: Non-nullable property 'X' must contain a non-null value. [/lane/octo-a/src/A/A.csproj]
                                          /lane/octo-a/src/B/B.csproj : error NU1101: Unable to find package Meshmakers.Octo.Sdk. No packages exist with this id in source(s): nuget [/lane/octo-a/octo-a.sln]

                                          Build FAILED.

                                          /lane/octo-a/src/A/Foo.cs(20,5): warning CS8618: Non-nullable property 'X' must contain a non-null value. [/lane/octo-a/src/A/A.csproj]
                                          /lane/octo-a/src/A/Foo.cs(12,17): error CS0103: The name 'bar' does not exist in the current context [/lane/octo-a/src/A/A.csproj]
                                          /lane/octo-a/src/B/B.csproj : error NU1101: Unable to find package Meshmakers.Octo.Sdk. No packages exist with this id in source(s): nuget [/lane/octo-a/octo-a.sln]
                                              1 Warning(s)
                                              2 Error(s)

                                          Time Elapsed 00:00:07.12
                                          """;

    [Fact]
    public void Compiler_and_NuGet_errors_are_parsed_once_with_the_summary_counts()
    {
        var parsed = BuildLogParser.Parse(FailedBuildLog, "octo-a");

        parsed.ErrorCount.Should().Be(2);
        parsed.WarningCount.Should().Be(1);
        parsed.Errors.Should().HaveCount(2);
        parsed.Errors[0].Should().Be(new BuildError("octo-a", "/lane/octo-a/src/A/Foo.cs", 12, 17, "CS0103",
            "The name 'bar' does not exist in the current context", "/lane/octo-a/src/A/A.csproj"));
        parsed.Errors[1].File.Should().Be("/lane/octo-a/src/B/B.csproj");
        parsed.Errors[1].Line.Should().BeNull();
        parsed.Errors[1].Code.Should().Be("NU1101");
        parsed.Errors[1].Project.Should().Be("/lane/octo-a/octo-a.sln");
    }

    [Fact]
    public void MSBuild_errors_without_a_file_and_the_modern_summary_are_parsed()
    {
        var log = """
                  MSBUILD : error MSB1009: Project file does not exist.
                  error MSB4236: The SDK 'Microsoft.NET.Sdk' specified could not be found.
                  Build failed with 2 error(s) and 3 warning(s) in 1.2s
                  """;

        var parsed = BuildLogParser.Parse(log, "r");

        parsed.Errors.Select(e => e.Code).Should().Equal("MSB1009", "MSB4236");
        parsed.Errors[0].File.Should().Be("MSBUILD");
        parsed.Errors[1].File.Should().BeNull();
        parsed.ErrorCount.Should().Be(2);
        parsed.WarningCount.Should().Be(3);
    }

    [Fact]
    public void Errors_are_capped_per_repo_but_counted()
    {
        var log = string.Join('\n', Enumerable.Range(1, 130).Select(i => $"/f.cs({i},1): error CS1002: ; expected [/p.csproj]"));

        var parsed = BuildLogParser.Parse(log, "r");

        parsed.Errors.Should().HaveCount(BuildLogParser.MaxStoredPerRepo);
        parsed.ErrorCount.Should().Be(130);
    }

    [Fact]
    public void The_errors_of_a_script_build_are_its_lines_that_name_an_error_without_colours_and_frames()
    {
        const string output = "Building octo-frontend-libraries\n" +
                              "\u001b[31m║  ERROR: TELERIK_LICENSE environment variable is not set!   ║\u001b[0m\n" +
                              "✘ [ERROR] Could not resolve \"@meshmakers/octo-ui\"\n" +
                              "Error: Command failed: npm run build\n" +
                              "Error: Command failed: npm run build\n" +
                              "npm ERR! code ELIFECYCLE\n" +
                              "Error: Expected 0 errors, received 1\n" +
                              "    0 Error(s)\n" +
                              "Build succeeded with 0 error(s)\n" +
                              "Build at: 2026-11-19 - 0 errors in other projects\n" +
                              "Write-Output 'mirror'\n" +
                              """{"schemaVersion":1,"command":"octo-devstack-repo-build","data":{"success":false,"detail":"error in build.ps1"}}""";

        var parsed = BuildLogParser.ParseScriptOutput(output, "octo-frontend-refinery-studio", "script");

        parsed.Errors.Select(e => e.Message).Should().Equal("ERROR: TELERIK_LICENSE environment variable is not set!",
            "✘ [ERROR] Could not resolve \"@meshmakers/octo-ui\"", "Error: Command failed: npm run build", "npm ERR! code ELIFECYCLE",
            "Error: Expected 0 errors, received 1");
        parsed.ErrorCount.Should().Be(5, "each line once; 'errors', a dotnet build summary and the -Json document are no error lines");
        parsed.Errors.Should().OnlyContain(e => e.Code == "script" && e.File == null);

        // A build.ps1 that ran dotnet: its diagnostics, as for Invoke-Build.
        BuildLogParser.ParseScriptOutput("/x/a.cs(3,9): error CS0246: Foo [/x/a.csproj]\nError: build failed", "r", "script")
            .Errors.Should().ContainSingle().Which.Code.Should().Be("CS0246");
        // A dotnet summary without diagnostics: no error line, but its count stays.
        var summaryOnly = BuildLogParser.ParseScriptOutput("Build failed with 2 error(s) in 3.1s\n", "r", "script");
        summaryOnly.Errors.Should().BeEmpty("a summary names no error");
        summaryOnly.ErrorCount.Should().Be(2);

        // ... without the colour codes a script put around them.
        BuildLogParser.ParseScriptOutput("MSBUILD : error MSB1009: \u001b[31mProject file does not exist.\u001b[0m", "r", "script")
            .Errors.Should().ContainSingle().Which.Should().Match<BuildError>(e => e.Code == "MSB1009" && !e.Message.Contains('\u001b'));
    }

    // ---------- eslint findings of ng lint ----------

    // Fixtures/eslint-stylish-*.txt: the output of @angular-eslint/builder 22.8 (lint.impl.js: console.info for "Linting ...",
    // the formatted results and "All files pass linting.", console.error for "Lint errors found ...") with ESLint 10.15's
    // stylish formatter, inside the lines Studio's build.ps1 prints around it.
    private static string Fixture(string name) => File.ReadAllText(Path.Combine(AppContext.BaseDirectory, "Fixtures", name));

    private const string StudioWorkspace = "/Users/dev/meshmakers/wt-lane/octo-frontend-refinery-studio/src/octo-mesh-refinery-studio";

    [Fact]
    public void The_eslint_findings_of_a_failed_ng_lint_are_errors_with_file_line_col_rule_message_and_project()
    {
        var output = Fixture("eslint-stylish-failing.txt");

        // ParseScriptOutput: the output of a kind=repo build.ps1 step; Parse: the log a lane/range build names as LogFile.
        foreach (var parsed in new[]
                 {
                     BuildLogParser.ParseScriptOutput(output, "octo-frontend-refinery-studio", "script"),
                     BuildLogParser.Parse(output, "octo-frontend-refinery-studio")
                 })
        {
            parsed.ErrorCount.Should().Be(4, "four error rows; the warning is only counted");
            parsed.WarningCount.Should().Be(1);
            parsed.Errors.Select(e => $"{Path.GetFileName(e.File)}:{e.Line}:{e.Col} {e.Code}").Should().Equal(
                "ai-workspace.component.ts:12:10 @typescript-eslint/no-unused-vars",
                "ai-workspace.component.ts:48:15 @angular-eslint/prefer-inject",
                "ai-workspace.component.html:3:3 @angular-eslint/template/prefer-control-flow",
                "broken.ts:5:1 eslint");
            parsed.Errors[0].Should().Be(new BuildError("octo-frontend-refinery-studio",
                StudioWorkspace + "/src/app/ai-workspace/ai-workspace.component.ts", 12, 10, "@typescript-eslint/no-unused-vars",
                "'TenantService' is defined but never used", "octo-mesh-refinery-studio"));
            parsed.Errors[1].Message.Should().StartWith("Prefer using the inject() function").And.EndWith("ng generate @angular/core:inject");
            parsed.Errors[3].Message.Should().Be("Parsing error: ',' expected", "a fatal error has no rule: code 'eslint'");
            parsed.Errors.Should().OnlyContain(e => e.Project == "octo-mesh-refinery-studio");
        }
    }

    [Fact]
    public void A_passing_ng_lint_yields_no_error_and_no_warning()
    {
        var output = Fixture("eslint-stylish-passing.txt");

        BuildLogParser.Parse(output, "octo-frontend-refinery-studio").Should()
            .BeEquivalentTo(new { Errors = Array.Empty<BuildError>(), ErrorCount = 0, WarningCount = 0 });
        var script = BuildLogParser.ParseScriptOutput(output, "octo-frontend-refinery-studio", "script");
        script.Errors.Should().BeEmpty();
        script.ErrorCount.Should().Be(0);
        BuildLogParser.ParseEslint(output, "r").Should()
            .BeEquivalentTo(new { Errors = Array.Empty<BuildError>(), ErrorCount = 0, WarningCount = 0 });
    }

    [Fact]
    public void Eslint_rows_count_per_project_without_colours_on_windows_paths_and_only_below_a_file_header()
    {
        const string output = "\r\nLinting \"shared-ui\"...\r\n\r\n" +
                              "\u001b[4mC:\\meshmakers\\wt-lane\\octo-frontend-libraries\\src\\a.ts\u001b[24m\r\n" +
                              "  \u001b[2m1:2\u001b[22m  \u001b[31merror\u001b[39m  Missing return type  \u001b[2m@typescript-eslint/explicit-function-return-type\u001b[22m\r\n" +
                              "\r\nLinting \"octo-ui\"...\r\n\r\n" +
                              "/l/octo-frontend-libraries/src/b.ts\n" +
                              "  7:1  error  Missing return type  @typescript-eslint/explicit-function-return-type\n" +
                              "  7:1  error  Missing return type  @typescript-eslint/explicit-function-return-type\n" +
                              "\n✖ 3 problems (3 errors, 0 warnings)\n" +
                              "  1 error and 0 warnings potentially fixable with the `--fix` option.\n" +
                              // A row without a file header above it (another tool's output) is no finding.
                              "Some other step\n  4:4  error  not a lint finding  some-rule\n";

        var parsed = BuildLogParser.ParseEslint(output, "octo-frontend-libraries");

        parsed.ErrorCount.Should().Be(2, "a row printed twice counts once");
        parsed.Errors.Select(e => $"{e.Project}|{e.File}|{e.Line}:{e.Col}|{e.Code}|{e.Message}").Should().Equal(
            "shared-ui|C:\\meshmakers\\wt-lane\\octo-frontend-libraries\\src\\a.ts|1:2|@typescript-eslint/explicit-function-return-type|Missing return type",
            "octo-ui|/l/octo-frontend-libraries/src/b.ts|7:1|@typescript-eslint/explicit-function-return-type|Missing return type");
        BuildLogParser.ParseEslint(output, "r", max: 1).Errors.Should().ContainSingle("max caps the listed errors, not the count");
    }

    [Fact]
    public void A_dotnet_log_keeps_its_diagnostics_and_counts_and_eslint_rows_follow_them()
    {
        const string log = "/x/a.cs(3,9): error CS0246: Foo [/x/a.csproj]\n    1 Warning(s)\n    1 Error(s)\n";

        BuildLogParser.Parse(log, "r").Should().BeEquivalentTo(new { ErrorCount = 1, WarningCount = 1 });
        var mixed = BuildLogParser.Parse(log + Fixture("eslint-stylish-failing.txt"), "r");
        mixed.Errors.Select(e => e.Code).Should().StartWith("CS0246").And.HaveCount(5);
        mixed.ErrorCount.Should().Be(5);
        mixed.WarningCount.Should().Be(2);
    }

    // ---------- history ----------

    [Fact]
    public void History_keeps_five_durations_and_estimates_unknown_repos_with_the_median()
    {
        var paths = new DevStackPaths(_checkout.StateDirectory);
        var history = new BuildHistory(paths);
        foreach (var s in new[] { 100.0, 100, 100, 100, 100, 400 })
        {
            history.Record(_checkout.Lane, "octo-a", "DebugL", s);
        }

        history.Record(_checkout.Lane, "octo-b", "DebugL", 50);

        var reloaded = new BuildHistory(paths);
        reloaded.Estimate(_checkout.Lane, "octo-a", "DebugL").Should().Be(160, "the oldest of six values is dropped");
        reloaded.Estimate(_checkout.Lane, "octo-a", "Release").Should().BeNull();
        // pending: octo-b (50) and unknown octo-x (median of 50,160 -> 160); current octo-a at 60 s of 160.
        reloaded.Eta("DebugL", [(_checkout.Lane, "octo-b"), (_checkout.Lane, "octo-x")], (_checkout.Lane, "octo-a"), 60).Should().Be(50 + 160 + 100);
        reloaded.Eta("DebugL", [(_checkout.Lane, "octo-y")], null, 0).Should().BeNull("nothing known for Release/unknown");
    }

    [Fact]
    public void Durations_are_kept_per_repo_across_lanes_and_a_new_lane_estimates_with_their_median()
    {
        var paths = new DevStackPaths(_checkout.StateDirectory);
        var history = new BuildHistory(paths);
        var other = Path.Combine(_checkout.Root, "wt-ab1");
        foreach (var s in new[] { 100.0, 120, 300 })
        {
            history.Record(other, "octo-a", "DebugL", s);
        }

        history.Estimate(_checkout.Lane, "octo-a", "DebugL").Should().Be(120, "a lane without own durations takes the median of every lane");
        history.Record(_checkout.Lane, "octo-a", "DebugL", 50);
        history.Estimate(_checkout.Lane, "octo-a", "DebugL").Should().Be(50, "the lane's own durations come first");

        for (var i = 0; i < BuildHistory.Keep + 5; i++)
        {
            history.Record(other, "octo-b", "DebugL", 10 + i);
        }

        new BuildHistory(paths).Typical(DurationKind.Build, "octo-b", null, "DebugL")!.Samples.Should().Be(BuildHistory.Keep);
    }

    [Fact]
    public void Statistics_give_median_p90_and_the_overdue_limit_from_three_samples_on()
    {
        var paths = new DevStackPaths(_checkout.StateDirectory);
        var history = new BuildHistory(paths);
        var at = new DateTimeOffset(2026, 11, 25, 9, 0, 0, TimeSpan.FromHours(1));
        history.RecordTest(_checkout.Lane, "octo-a", "A.Tests", null, "DebugL", 300, at);
        history.RecordTest(_checkout.Lane, "octo-a", "A.Tests", null, "DebugL", 280, at);
        history.Typical(DurationKind.Test, "octo-a", "A.Tests", "DebugL")!.LimitSeconds.Should().BeNull("two durations say too little");

        foreach (var s in new[] { 320.0, 310, 290, 330, 305, 295, 315, 600 })
        {
            history.RecordTest(_checkout.Lane, "octo-a", "A.Tests", null, "DebugL", s, at.AddMinutes(1));
        }

        history.Record(_checkout.Lane, "octo-a", "DebugL", 20);
        history.Record(_checkout.Lane, "octo-a", "DebugL", 25);
        history.Record(_checkout.Lane, "octo-a", "DebugL", 30);

        var stats = new BuildHistory(paths).Stats();
        stats.Select(s => (s.Kind, s.Project)).Should().Equal([(DurationKind.Test, "A.Tests"), (DurationKind.Build, (string?)null)], "slowest first");
        stats[0].Should().BeEquivalentTo(new
        {
            Repo = "octo-a", Configuration = "DebugL", Samples = 10, MedianSeconds = 305.0, P90Seconds = 330.0, MinSeconds = 280.0, MaxSeconds = 600.0,
            LastSeconds = 600.0, LastAt = (DateTimeOffset?)at.AddMinutes(1), LimitSeconds = (double?)660
        }, "one slow run moves neither the median nor p90 much; the limit is twice p90");
        stats[1].LimitSeconds.Should().Be(145, "a short build gets at least two minutes more than its median");
        history.Typical(DurationKind.Test, "octo-a", "B.Tests", "DebugL").Should().BeNull();
        history.Typical(DurationKind.Build, "OCTO-A", null, "DebugL").Should().NotBeNull("repo names are compared without case");
    }

    [Fact]
    public void A_test_project_that_compiles_first_is_never_compared_with_its_runs_on_the_last_build()
    {
        var paths = new DevStackPaths(_checkout.StateDirectory);
        var history = new BuildHistory(paths);
        foreach (var s in new[] { 20.0, 21, 22 })
        {
            history.RecordTest(_checkout.Lane, "octo-a", "A.Tests", false, "DebugL", s);
        }

        history.RecordTest(_checkout.Lane, "octo-a", "A.Tests", true, "DebugL", 180);

        var reloaded = new BuildHistory(paths);
        reloaded.Typical(DurationKind.Test, "octo-a", "A.Tests", "DebugL", compilesFirst: false)
            .Should().BeEquivalentTo(new { Samples = 3, MedianSeconds = 21.0, LimitSeconds = (double?)141, CompilesFirst = (bool?)false });
        reloaded.Typical(DurationKind.Test, "octo-a", "A.Tests", "DebugL", compilesFirst: true)
            .Should().BeEquivalentTo(new { Samples = 1, MedianSeconds = 180.0, LimitSeconds = (double?)null, CompilesFirst = (bool?)true },
                "a run that compiles first has its own durations, so a 3 min compile run is not overdue against 20 s runs");
        reloaded.Typical(DurationKind.Test, "octo-a", "A.Tests", "DebugL").Should().BeNull("unknown is a third kind");
        reloaded.Stats().Select(s => s.CompilesFirst).Should().BeEquivalentTo(new bool?[] { true, false });
    }

    [Fact]
    public void A_damaged_history_file_starts_an_empty_history_instead_of_failing()
    {
        Directory.CreateDirectory(_checkout.StateDirectory);
        var file = Path.Combine(_checkout.StateDirectory, "duration-history.json");
        File.WriteAllText(file,
            """{"SchemaVersion":1,"Series":[null,{"Kind":"build","Repo":"octo-a","Configuration":"DebugL","Samples":[null,{"Seconds":12,"Lane":"/x"}]},{"Kind":"build","Repo":"octo-b","Configuration":"DebugL","Samples":null}]}""");

        var history = new BuildHistory(new DevStackPaths(_checkout.StateDirectory));

        history.Stats().Should().ContainSingle().Which.Should().BeEquivalentTo(new { Repo = "octo-a", Samples = 1 }, "null entries are dropped");

        File.WriteAllText(file, "{ not json");
        new BuildHistory(new DevStackPaths(_checkout.StateDirectory)).Stats().Should().BeEmpty();
        File.Delete(file);
        File.WriteAllText(Path.Combine(_checkout.StateDirectory, "build-history.json"), """{"x|octo-a|DebugL":null}""");
        new BuildHistory(new DevStackPaths(_checkout.StateDirectory)).Stats().Should().BeEmpty();
    }

    [Fact]
    public void The_build_history_of_an_earlier_daemon_is_taken_over()
    {
        var lane = _checkout.Lane;
        Directory.CreateDirectory(_checkout.StateDirectory);
        File.WriteAllText(Path.Combine(_checkout.StateDirectory, "build-history.json"),
            JsonSerializer.Serialize(new Dictionary<string, List<double>> { [$"{lane}|octo-a|DebugL"] = [40, 60, 50], ["broken"] = [1] }));

        var history = new BuildHistory(new DevStackPaths(_checkout.StateDirectory));

        history.Estimate(lane, "octo-a", "DebugL").Should().Be(50);
        history.Typical(DurationKind.Build, "octo-a", null, "DebugL").Should().BeEquivalentTo(new { Samples = 3, MedianSeconds = 50.0, LastAt = (DateTimeOffset?)null });
        history.Stats().Should().ContainSingle();
    }

    // ---------- paths ----------

    [Fact]
    public void Nested_worktrees_are_not_part_of_the_lane_repo()
    {
        var repo = _checkout.Repo("octo-mesh-adapter");
        Directory.CreateDirectory(Path.Combine(repo, ".git"));
        var claudeWorktree = Path.Combine(repo, ".claude", "worktrees", "agent-1");
        Directory.CreateDirectory(claudeWorktree);
        var nested = Path.Combine(repo, "wt-nested");
        Directory.CreateDirectory(nested);
        File.WriteAllText(Path.Combine(nested, ".git"), "gitdir: /x");

        PathScope.IsInRepo(repo, repo).Should().BeTrue();
        PathScope.IsInRepo(Path.Combine(repo, "src", "Service"), repo).Should().BeTrue();
        PathScope.IsInRepo(claudeWorktree, repo).Should().BeFalse();
        PathScope.IsInRepo(nested, repo).Should().BeFalse();
        PathScope.IsInRepo(_checkout.Repo("octo-mesh-adapter-2"), repo).Should().BeFalse("a sibling with the same prefix is another repo");
        PathScope.LaneOf(Path.Combine(repo, "src")).Should().Be(_checkout.Lane);
        PathScope.IsWorktree(nested).Should().BeTrue();
    }

    // ---------- process runner ----------

    [Fact]
    public async Task The_idle_timeout_terminates_a_silent_process()
    {
        // The process sleeps 30 s, far below the total limit (no wall-clock budget): only the idle watchdog can
        // end it early, and the result says which limit ended it.
        var psi = TestProcess.SleepStartInfo(30);
        var pid = 0;

        var result = await PwshRunner.RunProcessAsync(psi, new PwshRunOptions
        {
            Timeout = TimeSpan.FromMinutes(10),
            IdleTimeout = TimeSpan.FromMilliseconds(400),
            OnStarted = p => pid = p
        }, CancellationToken.None);

        result.IdleTimedOut.Should().BeTrue("a silent process is ended by the idle watchdog, not by running out");
        result.TimedOut.Should().BeFalse();
        ProcessTree.IsAlive(pid).Should().BeFalse();
    }

    [Fact]
    public async Task A_long_idle_timeout_does_not_delay_the_result_of_a_finished_process()
    {
        // Both limits are far beyond the test (no wall-clock budget): a result held back by the idle timer would come after
        // an hour, so the run loses the race against the backstop and the test fails instead of passing slowly.
        var run = PwshRunner.RunProcessAsync(TestProcess.SleepStartInfo(0),
            new PwshRunOptions { Timeout = TimeSpan.FromHours(2), IdleTimeout = TimeSpan.FromHours(1) }, CancellationToken.None);

        (await Task.WhenAny(run, Task.Delay(TimeSpan.FromMinutes(5), TestContext.Current.CancellationToken)))
            .Should().BeSameAs(run, "the result of a finished process does not wait for the idle timer");
        var result = await run;
        result.ExitCode.Should().Be(0);
        result.TimedOut.Should().BeFalse();
        result.IdleTimedOut.Should().BeFalse();
    }

    [Fact]
    public async Task Activity_outside_stdout_keeps_a_process_alive_and_the_environment_reaches_it()
    {
        var psi = TestProcess.Script("Start-Sleep 1; Write-Output \"value=$env:DEVSTACK_TEST\"");

        var result = await PwshRunner.RunProcessAsync(psi, new PwshRunOptions
        {
            Timeout = TimeSpan.FromMinutes(10), // far beyond the test: only the idle watchdog can end it early
            IdleTimeout = TimeSpan.FromMilliseconds(400),
            LastActivity = _ => DateTimeOffset.Now,
            Environment = new Dictionary<string, string?> { ["DEVSTACK_TEST"] = "42" }
        }, CancellationToken.None);

        result.IdleTimedOut.Should().BeFalse();
        result.ExitCode.Should().Be(0);
        result.Output.Should().Contain("value=42");
    }

    [Fact]
    public async Task A_cached_activity_that_would_end_a_process_is_read_again_before_the_idle_watchdog_terminates_it()
    {
        // The cached value is old; only a fresh read (argument true, AB#9417) sees the current activity.
        var started = DateTimeOffset.Now;
        var fresh = 0;
        var psi = TestProcess.Script("Start-Sleep 1");

        var result = await PwshRunner.RunProcessAsync(psi, new PwshRunOptions
        {
            Timeout = TimeSpan.FromMinutes(10), // far beyond the test: only the idle watchdog can end it early
            IdleTimeout = TimeSpan.FromMilliseconds(400),
            LastActivity = force =>
            {
                if (!force)
                {
                    return started;
                }

                Interlocked.Increment(ref fresh);
                return DateTimeOffset.Now;
            }
        }, CancellationToken.None);

        result.IdleTimedOut.Should().BeFalse("the fresh read shows activity");
        result.ExitCode.Should().Be(0);
        fresh.Should().BePositive("the watchdog reads again only when the cached value would terminate the process");
    }

    [Fact]
    public async Task Output_that_arrives_while_the_fresh_activity_read_runs_keeps_the_process_alive()
    {
        // Handshake instead of timing (AB#9417): the process stays silent until the first fresh read opens the gate, and
        // that read returns nothing only after the process's line is in the log (OnLine updates the output time before it
        // writes the log line). Only the output read after the fresh read can keep the process alive then.
        var gate = Path.Combine(_checkout.Root, "output-gate");
        var log = Path.Combine(_checkout.Root, "output.log");
        var psi = TestProcess.Script(
            "$i = 0; while (-not (Test-Path $env:DEVSTACK_GATE) -and $i -lt 6000) { Start-Sleep -Milliseconds 50; $i++ }; Write-Output line; Start-Sleep -Milliseconds 300");
        var freshReads = 0;
        var released = false;

        var result = await PwshRunner.RunProcessAsync(psi, new PwshRunOptions
        {
            Timeout = TimeSpan.FromMinutes(10), // far beyond the test: only the idle watchdog can end it early
            IdleTimeout = TimeSpan.FromMilliseconds(400),
            LogFile = log,
            Environment = new Dictionary<string, string?> { ["DEVSTACK_GATE"] = gate },
            LastActivity = force =>
            {
                if (Volatile.Read(ref released))
                {
                    return DateTimeOffset.Now; // after the handshake: the process is active until it ends by itself
                }

                if (!force)
                {
                    return null;
                }

                Interlocked.Increment(ref freshReads);
                File.WriteAllText(gate, "");
                var deadline = DateTime.UtcNow.AddMinutes(5); // a generous bound: the line in the log decides
                while (!(File.Exists(log) && TestProcess.ReadLog(log).Contains("line", StringComparison.Ordinal)) && DateTime.UtcNow < deadline)
                {
                    Thread.Sleep(10);
                }

                Volatile.Write(ref released, true);
                return null;
            }
        }, CancellationToken.None);

        freshReads.Should().Be(1, "the first fresh read is the handshake");
        result.IdleTimedOut.Should().BeFalse("the process printed while the fresh read ran");
        result.Output.Should().Contain("line");
    }
}
