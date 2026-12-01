using FluentAssertions;
using Meshmakers.Octo.DevStack.Common;
using Meshmakers.Octo.DevStack.Runtime;

namespace Meshmakers.Octo.DevStack.Tests;

/// <summary>
///     stack_setup outlasting the MCP client's call: the login script is never killed with the caller's call, stack_status shows
///     the setup running and then its outcome, and a cancelled login says so instead of "no output".
/// </summary>
public sealed partial class SlotSetupTests
{
    /// <summary>Like <see cref="Answer" />, but the login script waits for <paramref name="release" />; a cancelled token kills it as PwshRunner does.</summary>
    private void AnswerSlowLogin(TaskCompletionSource loginStarted, TaskCompletionSource release)
    {
        Answer();
        var answer = _fake.Build;
        _fake.Build = async (body, options, token) =>
        {
            if (body.Contains("LogInClientCredentials", StringComparison.Ordinal))
            {
                loginStarted.TrySetResult();
                try
                {
                    await release.Task.WaitAsync(token);
                }
                catch (OperationCanceledException)
                {
                    return new PwshResult(-1, "", false, true);
                }
            }

            return await answer(body, options, token);
        };
    }

    [Fact]
    public async Task Stack_setup_goes_on_when_its_caller_cancels_and_stack_status_shows_it_running_then_done()
    {
        var setup = Create();
        var loginStarted = new TaskCompletionSource();
        var release = new TaskCompletionSource();
        AnswerSlowLogin(loginStarted, release);
        var operations = new LongOperations(CancellationToken.None, answerWithin: TimeSpan.FromSeconds(1));
        var tools = new Tools.SlotOpsTools(setup.Ops, operations);
        using var caller = CancellationTokenSource.CreateLinkedTokenSource(Ct);

        var call = tools.Setup("agent-1", lane: Lane, cancellationToken: caller.Token);
        await loginStarted.Task.WaitAsync(Ct);
        await caller.CancelAsync(); // the MCP client gave up while the login script ran
        var running = (await call).Should().BeOfType<OperationStatus>().Subject;

        running.State.Should().Be(OperationStatus.Running);
        var during = (await setup.Supervisor.StatusAsync(slot: Lane)).Setup!;
        during.State.Should().Be(SlotSetupResult.Running);
        during.Steps.Select(s => s.Status).Should().AllBe("pending");
        var retry = (OperationStatus)await tools.Setup("agent-1", lane: Lane, cancellationToken: Ct);
        retry.Id.Should().Be(running.Id, "a repeat while it runs starts no second setup");

        release.SetResult();
        var done = await operations.WaitAsync(running.Id, TimeSpan.FromSeconds(30), Ct);

        done!.State.Should().Be(OperationStatus.Succeeded);
        var result = done.Result.Should().BeOfType<SlotSetupResult>().Subject;
        result.Success.Should().BeTrue("the login script ran to its end");
        result.Steps.Select(s => (s.Step, s.Status)).Should().Equal(("admin", "done"), ("octoCli", "done"), ("login", "done"), ("overlay", "done"));
        var after = (await setup.Supervisor.StatusAsync(slot: Lane)).Setup!;
        after.State.Should().BeNull();
        after.Success.Should().BeTrue();
        Scripts().Count(s => s.Contains("LogInClientCredentials", StringComparison.Ordinal)).Should().Be(1);
    }

    [Fact]
    public async Task A_cancelled_login_script_is_reported_as_cancelled_not_as_no_output()
    {
        var setup = Create();
        var loginStarted = new TaskCompletionSource();
        AnswerSlowLogin(loginStarted, new TaskCompletionSource());
        using var cancel = CancellationTokenSource.CreateLinkedTokenSource(Ct);

        var call = setup.Ops.SetupAsync("agent-1", Lane, null, null, [], false, cancel.Token);
        await loginStarted.Task.WaitAsync(Ct);
        await cancel.CancelAsync();
        var result = await call;

        var login = result.Steps.Single(s => s.Step == SlotSetupSteps.Login);
        login.Status.Should().Be("failed");
        login.Summary.Should().Contain("was cancelled before it gave a result").And.NotContain("no output");
        result.Warnings.Should().Contain(w => w.Contains("stack_setup(owner, lane=\"ab1-one\", steps=[\"login\"])"));
    }

    [Fact]
    public async Task A_setup_that_ends_with_an_error_is_not_left_running_and_names_the_error()
    {
        var setup = Create();
        Answer();
        var answer = _fake.Build;
        _fake.Build = (body, options, token) => body.Contains("LogInClientCredentials", StringComparison.Ordinal)
            ? throw new NotSupportedException("the fake cannot log in")
            : answer(body, options, token);

        var run = () => setup.Ops.SetupAsync("agent-1", Lane, null, null, [], false, Ct);

        await run.Should().ThrowAsync<NotSupportedException>();
        var after = (await setup.Supervisor.StatusAsync(slot: Lane)).Setup!;
        after.State.Should().Be(SlotSetupResult.Interrupted);
        after.Warnings.Should().ContainSingle().Which.Should().Contain("it ended with an error: the fake cannot log in").And.NotContain("daemon stopped");
    }

    [Fact]
    public void A_setup_left_running_by_a_stopped_daemon_reads_as_interrupted()
    {
        var setup = Create();
        var info = setup.Supervisor.Registry.Resolve(Lane, create: true);
        var folder = Configuration.SlotDeriver.SlotDirectory(setup.Supervisor.StateDirectory, info);
        Directory.CreateDirectory(folder);
        var stale = new SlotSetupResult(info.Name, info.Index, Lane, "stack_setup", DateTimeOffset.Now - TimeSpan.FromHours(1), false,
            [new SlotSetupStep("login", "pending", "Not run yet.")], [], State: SlotSetupResult.Running);
        File.WriteAllText(Path.Combine(folder, SlotOperations.SetupFileName),
            System.Text.Json.JsonSerializer.Serialize(stale, new System.Text.Json.JsonSerializerOptions(System.Text.Json.JsonSerializerDefaults.Web)));

        var read = SlotOperations.LastSetup(setup.Supervisor.StateDirectory, info)!;

        read.State.Should().Be(SlotSetupResult.Interrupted);
        read.Warnings.Should().ContainSingle().Which.Should().Contain("did not finish").And.Contain("stack_setup(owner, lane=\"ab1-one\")");
    }
}
