using System.Text.Json.Nodes;
using FluentAssertions;
using Meshmakers.Octo.DevStack.Builds;
using Xunit;

namespace Meshmakers.Octo.DevStack.Tests;

/// <summary>
///     AB#11809: a repository without any test project. An unfiltered run that the cmdlet reports with noTestProject true
///     succeeds, tests nothing and carries tests.noTestProject in the job API and the job file; every other run in which no
///     test ran stays a failure (AB#9808, AB#8832). The abuse cases of the work item: a selection that matches nothing never
///     becomes noTestProject, an octo-tools without the field never does, the field is a JSON boolean (never text), and a
///     result that lists projects or counts tests is not taken as one.
/// </summary>
public sealed partial class TestRunTests
{
    private const string NoTestProjectResult =
        """{"success":true,"exitCode":0,"noTestProject":true,"searched":{"root":"/x/octo-a","patterns":["*.csproj test marker","Angular workspace","tests/*.Tests.ps1 (Pester)"]},"repo":"octo-a",""" +
        """ "filter":null,"rerunFailed":false,"totals":{"total":0,"passed":0,"failed":0,"skipped":0},"projects":[]}""";

    [Fact]
    public async Task An_unfiltered_run_of_a_repository_without_test_projects_succeeds_and_says_so_in_a_field()
    {
        _fake.Build = (_, _, _) => Task.FromResult(FakePwsh.Ok("Invoke-OctoTestRun", NoTestProjectResult));
        var queue = Create();

        var done = await WaitAsync(queue, (await queue.EnqueueAsync(Tests("octo-a"), Ct)).Id);

        done.State.Should().Be("succeeded");
        done.Success.Should().BeTrue();
        done.Outcome!.Summary.Should().Be("no test project - build only, nothing tested");
        done.Tests!.NoTestProject.Should().BeTrue();
        done.Tests.Total.Should().Be(0);
        done.Tests.Projects.Should().BeEmpty();
        done.Tests.Searched!.Root.Should().Be("/x/octo-a");
        done.Tests.Searched.Patterns.Should().HaveCount(3);

        // the job file holds the same claim, so octo-claude-pm can compare both
        var file = JsonNode.Parse(File.ReadAllText(Path.Combine(_checkout.StateDirectory, "builds", done.Id + ".job.json")))!.AsObject();
        file["NoTestProject"]!.GetValue<bool>().Should().BeTrue();
        file["NoTestProjectSearched"]!["Root"]!.GetValue<string>().Should().Be("/x/octo-a");

        // and the next daemon restores it from there
        var restarted = Create();
        restarted.Get(done.Id).Tests!.NoTestProject.Should().BeTrue();
    }

    [Fact]
    public async Task A_run_that_tested_something_carries_no_noTestProject_field()
    {
        _fake.Build = (_, _, _) => Task.FromResult(FakePwsh.Ok("Invoke-OctoTestRun", Passed));
        var queue = Create();

        var done = await WaitAsync(queue, (await queue.EnqueueAsync(Tests("octo-a"), Ct)).Id);

        done.State.Should().Be("succeeded");
        done.Tests!.NoTestProject.Should().BeNull();
        done.Tests.Searched.Should().BeNull();
        var file = JsonNode.Parse(File.ReadAllText(Path.Combine(_checkout.StateDirectory, "builds", done.Id + ".job.json")))!.AsObject();
        file.ContainsKey("NoTestProject").Should().BeFalse();
    }

    [Theory]
    [InlineData("filter")]
    [InlineData("projects")]
    public async Task A_selection_that_finds_no_test_project_stays_a_failed_run_even_when_the_cmdlet_claims_noTestProject(string selection)
    {
        // abuse case 2: only a run of the whole repository may find no test project
        _fake.Build = (_, _, _) => Task.FromResult(FakePwsh.Ok("Invoke-OctoTestRun", NoTestProjectResult));
        var queue = Create();
        var request = selection == "filter" ? Tests("octo-a") with { Filter = "FullyQualifiedName~Nothing" } : Tests("octo-a") with { Projects = ["A.Tests"] };

        var done = await WaitAsync(queue, (await queue.EnqueueAsync(request, Ct)).Id);

        done.State.Should().Be("failed");
        done.Outcome!.FailedStep.Should().Be("tests");
        done.Outcome.Summary.Should().Be("no test ran: the run reported no test project");
        done.Tests!.NoTestProject.Should().BeNull();
    }

    [Fact]
    public async Task An_octo_tools_without_the_field_keeps_a_run_without_projects_failed()
    {
        // abuse case 3: an older octo-tools (or one that says it in text only) is never taken for "no test project"
        _fake.Build = (_, _, _) => Task.FromResult(FakePwsh.Ok("Invoke-OctoTestRun",
            """{"success":true,"exitCode":0,"repo":"octo-a","error":"octo-a has no test project","totals":{"total":0,"passed":0,"failed":0,"skipped":0},"projects":[]}"""));
        var queue = Create();

        var done = await WaitAsync(queue, (await queue.EnqueueAsync(Tests("octo-a"), Ct)).Id);

        done.State.Should().Be("failed");
        done.Tests!.NoTestProject.Should().BeNull();
    }

    [Theory]
    [InlineData("""{"noTestProject":"true","projects":[],"totals":{"total":0}}""", "a string is no boolean")]
    [InlineData("""{"noTestProject":false,"projects":[],"totals":{"total":0}}""", "false")]
    [InlineData("""{"projects":[],"totals":{"total":0}}""", "missing")]
    [InlineData("""{"noTestProject":true,"projects":[{"project":"A.Tests"}],"totals":{"total":0}}""", "it lists a project")]
    [InlineData("""{"noTestProject":true,"projects":[],"totals":{"total":3}}""", "it counts tests")]
    [InlineData("""{"noTestProject":true,"projects":[],"totals":{"total":"0"}}""", "the count is no number")]
    public void The_noTestProject_field_counts_only_as_a_boolean_true_with_nothing_run(string json, string why)
    {
        BuildQueue.NoTestProjectOf(JsonNode.Parse(json)!.AsObject(), [], Tests("octo-a")).Should().BeNull(why);
    }

    [Fact]
    public void A_rerun_of_failed_tests_is_never_a_run_without_test_projects()
    {
        var data = JsonNode.Parse(NoTestProjectResult)!.AsObject();

        BuildQueue.NoTestProjectOf(data, [], Tests("octo-a")).Should().NotBeNull("the whole repository");
        BuildQueue.NoTestProjectOf(data, [], Tests("octo-a") with { RerunFailed = true }).Should().BeNull();
        BuildQueue.NoTestProjectOf(data, [], Tests("octo-a") with { Filter = "  " }).Should().NotBeNull("a blank filter is no filter");
        BuildQueue.NoTestProjectOf(data, [new BuildTestProject("A.Tests", "noTests", 0, 0, 0, 0, 1, [])], Tests("octo-a"))
            .Should().BeNull("a reported test project");
        BuildQueue.NoTestProjectOf(null, [], Tests("octo-a")).Should().BeNull("no result document");
    }
}
