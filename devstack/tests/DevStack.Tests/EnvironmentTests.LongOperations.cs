using FluentAssertions;
using Meshmakers.Octo.DevStack.Common;
using Meshmakers.Octo.DevStack.Runtime;
using Meshmakers.Octo.DevStack.Tools;

namespace Meshmakers.Octo.DevStack.Tests;

/// <summary>Lane calls that outlast the MCP client's call: lane_remove as an operation, lane_list's details within a time budget.</summary>
public sealed partial class EnvironmentTests
{
    [Fact]
    public async Task Lane_remove_goes_on_when_its_caller_cancels_runs_once_on_a_retry_and_its_result_is_readable_afterwards()
    {
        var (queue, supervisor, store) = CreateQueue();
        var folder = Env("ab1-one", ["octo-a"]);
        RemoveLikeOctoTools(folder);
        var remove = _fake.Build;
        var cmdletStarted = new TaskCompletionSource();
        var release = new TaskCompletionSource();
        var removeRuns = 0;
        _fake.Build = async (body, options, token) =>
        {
            if (FakePwsh.Command(body) == "Remove-OctoEnvironment")
            {
                Interlocked.Increment(ref removeRuns);
                cmdletStarted.TrySetResult();
                try
                {
                    // A large lane: the cmdlet takes longer than the client's call; a cancelled token kills it, as PwshRunner does.
                    await release.Task.WaitAsync(token);
                }
                catch (OperationCanceledException)
                {
                    return new PwshResult(-1, "", false, true);
                }
            }

            return await remove(body, options, token);
        };
        var operations = new LongOperations(CancellationToken.None, answerWithin: TimeSpan.FromSeconds(1));
        var tools = new LaneTools(Manager(queue, supervisor, store), operations);
        using var caller = CancellationTokenSource.CreateLinkedTokenSource(Ct);

        var call = tools.Remove("agent-2", "ab1-one", cancellationToken: caller.Token);
        await cmdletStarted.Task.WaitAsync(Ct);
        await caller.CancelAsync(); // the MCP client gave up while Remove-OctoEnvironment ran
        var running = (await call).Should().BeOfType<OperationStatus>().Subject;
        running.State.Should().Be(OperationStatus.Running);
        running.Kind.Should().Be("lane_remove");

        var retry = (OperationStatus)await tools.Remove("agent-2", "ab1-one", cancellationToken: Ct);
        retry.Id.Should().Be(running.Id, "the caller asked again while the removal ran");

        release.SetResult();
        var done = await operations.WaitAsync(running.Id, TimeSpan.FromSeconds(30), Ct);

        done!.State.Should().Be(OperationStatus.Succeeded);
        done.Result.Should().BeOfType<EnvironmentCommandResult>().Which.Success.Should().BeTrue("the cmdlet was not killed with the caller's call");
        removeRuns.Should().Be(1);
        File.Exists(Discovery.EnvironmentDiscovery.ManifestPath(folder)).Should().BeFalse("the lane is gone");
        supervisor.Removals.Of("ab1-one").Should().BeNull("the removal mark ended with the removal");
    }

    [Fact]
    public async Task Lane_list_of_a_lane_answers_without_details_when_get_octo_environment_outlasts_its_budget()
    {
        var (queue, supervisor, store) = CreateQueue();
        Env("ab1-one", ["octo-a"]);
        _fake.Build = async (body, _, token) =>
        {
            try
            {
                await Task.Delay(Timeout.Infinite, token);
            }
            catch (OperationCanceledException)
            {
                return new PwshResult(-1, "", false, true);
            }

            return FakePwsh.Ok("Get-OctoEnvironment", "{}");
        };
        var manager = new EnvironmentManager(store, supervisor, queue, _fake, new SlotDataCleanup(store, supervisor, _data.Stores), inventory: _ => _inventory)
        {
            DetailsBudget = TimeSpan.FromMilliseconds(200)
        };

        var row = (await manager.ListAsync("ab1-one", Ct)).Single();

        row.Name.Should().Be("ab1-one");
        row.Details.Should().BeNull();
        row.DetailsProblem.Should().Contain("took longer than 0.2 s").And.Contain("call lane_list(lane) again");
    }
}
