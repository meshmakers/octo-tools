using FluentAssertions;
using Meshmakers.Octo.DevStack.Runtime;
using Meshmakers.Octo.DevStack.Tools;

namespace Meshmakers.Octo.DevStack.Tests;

/// <summary>
///     Long tool calls run as operations on the daemon's lifetime (<see cref="LongOperations" />): the MCP client cancels a
///     call after about 60 s, and that must neither end the work nor start it twice when the caller asks again.
/// </summary>
public sealed class LongOperationsTests
{
    private static CancellationToken Ct => TestContext.Current.CancellationToken;

    [Fact]
    public async Task A_call_that_finishes_in_time_answers_with_the_work_s_own_result()
    {
        var operations = new LongOperations(CancellationToken.None);

        var answer = await operations.RunAsync("stack_setup", "lane a", "agent-1", _ => Task.FromResult("done"), Ct);

        answer.Should().Be("done");
    }

    [Fact]
    public async Task A_cancelled_caller_ends_only_the_wait_the_work_goes_on_and_its_result_is_readable_afterwards()
    {
        var operations = new LongOperations(CancellationToken.None, answerWithin: TimeSpan.FromSeconds(30));
        var started = new TaskCompletionSource();
        var release = new TaskCompletionSource();
        CancellationToken workToken = default;
        using var caller = CancellationTokenSource.CreateLinkedTokenSource(Ct);

        var call = operations.RunAsync("lane_remove", "lane a", "agent-1", async token =>
        {
            workToken = token;
            started.SetResult();
            await release.Task.WaitAsync(token);
            return "removed";
        }, caller.Token);
        await started.Task.WaitAsync(Ct);
        await caller.CancelAsync(); // the MCP client gave up after about 60 s

        var running = (await call).Should().BeOfType<OperationStatus>().Subject;
        running.State.Should().Be(OperationStatus.Running);
        running.Id.Should().StartWith("op");
        running.Notes.Should().Contain(n => n.Contains($"job_status(\"{running.Id}\", waitSeconds=50)"));
        workToken.IsCancellationRequested.Should().BeFalse("the work runs on the daemon's lifetime, not on the caller's call");

        release.SetResult();
        var done = await operations.WaitAsync(running.Id, TimeSpan.FromSeconds(30), Ct);

        done!.State.Should().Be(OperationStatus.Succeeded);
        done.TimedOut.Should().BeFalse();
        done.Result.Should().Be("removed");
        done.EndedAt.Should().NotBeNull();
        operations.Get(running.Id.Split('-')[0])!.Id.Should().Be(running.Id, "the short id finds it too");
    }

    [Fact]
    public async Task The_same_call_asked_again_while_it_runs_starts_nothing_and_returns_the_running_operation()
    {
        var operations = new LongOperations(CancellationToken.None, answerWithin: TimeSpan.FromSeconds(1));
        var release = new TaskCompletionSource();
        var runs = 0;

        Task<string> Work(CancellationToken token)
        {
            Interlocked.Increment(ref runs);
            return release.Task.ContinueWith(_ => "set up", token, TaskContinuationOptions.None, TaskScheduler.Default);
        }

        var first = (OperationStatus)await operations.RunAsync("stack_setup", "lane a", "agent-1", Work, Ct);
        var retry = (OperationStatus)await operations.RunAsync("stack_setup", "lane a", "agent-1", Work, Ct);
        var other = (OperationStatus)await operations.RunAsync("stack_setup", "lane b", "agent-1", Work, Ct);
        var otherOwner = (OperationStatus)await operations.RunAsync("stack_setup", "lane a", "agent-2", Work, Ct);
        var sameArguments = (OperationStatus)await operations.RunAsync("stack_setup", "lane a", "agent-1", Work, Ct, new { renew = false });
        var otherArguments = (OperationStatus)await operations.RunAsync("stack_setup", "lane a", "agent-1", Work, Ct, new { renew = true });
        var againWithThem = (OperationStatus)await operations.RunAsync("stack_setup", "lane a", "agent-1", Work, Ct, new { renew = true });

        retry.Id.Should().Be(first.Id);
        retry.Notes[0].Should().Contain($"already running as {first.Id}").And.Contain("started nothing");
        other.Id.Should().NotBe(first.Id, "another target is another operation");
        otherOwner.Id.Should().NotBe(first.Id, "another owner never joins (and so never skips the leases and gates) - its call runs as before");
        sameArguments.Id.Should().NotBe(first.Id, "a call with arguments is another call than one without");
        otherArguments.Id.Should().NotBe(sameArguments.Id, "renew=true must not join a plain setup and lose its renew");
        againWithThem.Id.Should().Be(otherArguments.Id, "the identical call joins");
        runs.Should().Be(5);
        operations.Running().Select(o => o.Id).Should().BeEquivalentTo([first.Id, other.Id, otherOwner.Id, sameArguments.Id, otherArguments.Id]);
        DaemonJournal.Check([], [], operations.Running()).Should().Match<RestartCheck>(c => !c.Safe && c.Blockers.Count == 5 &&
            c.Blockers[0].Contains($"operation {first.Id} of agent-1 (stack_setup lane a)") && c.Blockers[0].Contains("cancel it halfway"),
            "a restart would cancel a running operation halfway, and it is not kept");

        release.SetResult();
        (await operations.WaitAsync(first.Id, TimeSpan.FromSeconds(30), Ct))!.Result.Should().Be("set up");
        // Once it ended, the same call runs again.
        (await operations.WaitAsync(otherOwner.Id, TimeSpan.FromSeconds(30), Ct))!.Result.Should().Be("set up");
        foreach (var id in new[] { other.Id, sameArguments.Id, otherArguments.Id })
        {
            await operations.WaitAsync(id, TimeSpan.FromSeconds(30), Ct);
        }

        operations.Running().Should().BeEmpty();
        DaemonJournal.Check([], [], operations.Running()).Safe.Should().BeTrue();
        (await operations.RunAsync("stack_setup", "lane a", "agent-1", Work, Ct)).Should().Be("set up");
        runs.Should().Be(6);
    }

    [Fact]
    public async Task A_refusal_within_the_call_is_thrown_as_before_and_a_later_failure_is_kept_as_the_operation_s_error()
    {
        var refused = () => new LongOperations(CancellationToken.None, answerWithin: TimeSpan.FromSeconds(30)).RunAsync<string>("lane_remove", "lane a", "agent-1",
            _ => throw new InvalidOperationException("Unknown lane 'a' (lane_list)."), Ct);
        await refused.Should().ThrowAsync<InvalidOperationException>().WithMessage("Unknown lane 'a'*");

        var operations = new LongOperations(CancellationToken.None, answerWithin: TimeSpan.FromMilliseconds(50));

        var release = new TaskCompletionSource();
        var running = (OperationStatus)await operations.RunAsync<string>("lane_remove", "lane b", "agent-1", async _ =>
        {
            await release.Task;
            throw new InvalidOperationException("Remove-OctoEnvironment refused a dirty worktree.");
        }, Ct);
        release.SetResult();

        var failed = await operations.WaitAsync(running.Id, TimeSpan.FromSeconds(30), Ct);
        failed!.State.Should().Be(OperationStatus.Failed);
        failed.Error.Should().Be("Remove-OctoEnvironment refused a dirty worktree.");
        failed.Result.Should().BeNull();
    }

    [Fact]
    public async Task A_daemon_shutdown_cancels_the_work_and_the_operation_says_so()
    {
        using var lifetime = new CancellationTokenSource();
        var operations = new LongOperations(lifetime.Token, answerWithin: TimeSpan.FromMilliseconds(50));

        var running = (OperationStatus)await operations.RunAsync("stack_start", "lane a", "agent-1", async token =>
        {
            await Task.Delay(Timeout.Infinite, token);
            return "started";
        }, Ct);
        await lifetime.CancelAsync();

        var canceled = await operations.WaitAsync(running.Id, TimeSpan.FromSeconds(30), Ct);
        canceled!.State.Should().Be(OperationStatus.Canceled);
        canceled.Notes.Should().ContainSingle().Which.Should().Contain("daemon stopped");
    }

    [Fact]
    public async Task Job_status_shows_an_operation_and_refuses_an_unknown_one()
    {
        var operations = new LongOperations(CancellationToken.None, answerWithin: TimeSpan.FromMilliseconds(50));
        var release = new TaskCompletionSource();
        var running = (OperationStatus)await operations.RunAsync("lane_build", "lane a", "agent-1", async _ =>
        {
            await release.Task;
            return "b12-101010";
        }, Ct);

        var waited = (OperationStatus)await BuildTools.OperationAsync(operations, running.Id, 1, Ct);
        waited.TimedOut.Should().BeTrue();
        waited.State.Should().Be(OperationStatus.Running);

        release.SetResult();
        var done = (OperationStatus)await BuildTools.OperationAsync(operations, running.Id, 30, Ct);
        done.State.Should().Be(OperationStatus.Succeeded);
        done.Result.Should().Be("b12-101010");

        var unknown = () => BuildTools.OperationAsync(operations, "op999", 0, Ct);
        await unknown.Should().ThrowAsync<ArgumentException>().WithMessage("Unknown operation 'op999'*");
        LongOperations.IsOperationId("op12-093015").Should().BeTrue();
        LongOperations.IsOperationId("b351-081503").Should().BeFalse();
    }

    [Fact]
    public void Every_tool_that_can_outlast_the_client_s_call_runs_as_an_operation()
    {
        // The audit: these calls start processes, wait for health or run cmdlets that take minutes on a busy machine.
        string[] longCalls =
        [
            "stack_start", "stack_stop", "service_start", "service_stop", "service_restart", "stack_setup", "lane_create", "lane_add_repo",
            "lane_remove_repo", "lane_remove", "lane_sync", "admin_lane_seed_cache", "lane_build", "lane_publish", "base_build", "lane_test", "base_test",
            "admin_slot_drop_data"
        ];
        var described = typeof(StackTools).Assembly.GetTypes().SelectMany(t => t.GetMethods())
            .Select(m => (Tool: m.GetCustomAttributes(typeof(ModelContextProtocol.Server.McpServerToolAttribute), false)
                    .OfType<ModelContextProtocol.Server.McpServerToolAttribute>().FirstOrDefault()?.Name,
                Description: m.GetCustomAttributes(typeof(System.ComponentModel.DescriptionAttribute), false)
                    .OfType<System.ComponentModel.DescriptionAttribute>().FirstOrDefault()?.Description, Returns: m.ReturnType))
            .Where(t => t.Tool != null).ToDictionary(t => t.Tool!);

        foreach (var name in longCalls)
        {
            described[name].Description.Should().EndWith(ToolGuard.LongCallNote, $"{name} says that it answers with a running operation");
            described[name].Returns.Should().Be<Task<object>>($"{name} answers with its result or the running operation");
        }

        described.Where(t => !longCalls.Contains(t.Key)).Should().NotContain(t => t.Value.Description!.Contains(ToolGuard.LongCallNote),
            "only the calls that run as operations say so");
    }
}
