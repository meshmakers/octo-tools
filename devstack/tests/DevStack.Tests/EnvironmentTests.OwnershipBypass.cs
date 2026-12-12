using FluentAssertions;
using Meshmakers.Octo.DevStack.Builds;
using Meshmakers.Octo.DevStack.Configuration;
using Meshmakers.Octo.DevStack.Leasing;
using Meshmakers.Octo.DevStack.Runtime;
using Meshmakers.Octo.DevStack.Tools;
using ModelContextProtocol;

namespace Meshmakers.Octo.DevStack.Tests;

/// <summary>
///     AB#10934, the remaining ways to a foreign lane: every other changing lane call, the lane's lease taken through
///     lease_acquire(slot) and used by slot-less calls, a base build or test run into a lane's folder, and a profile that names
///     a lane's slot. Each is refused before anything ran.
/// </summary>
public sealed partial class EnvironmentTests
{
    [Fact]
    public async Task Every_other_changing_lane_call_of_a_foreign_owner_is_refused_before_a_cmdlet_runs()
    {
        var (supervisor, queue, _, manager) = Guarded();
        Env("ab1-one", ["octo-a", "octo-b"]);

        using (StackTools.Caller("meshmakers-99", Foreign, "ab1-one"))
        {
            await FluentActions.Awaiting(() => manager.RemoveAsync(Foreign, "ab1-one", false, Ct)).Should().ThrowAsync<LaneOwnedException>()
                .WithMessage("lane_remove refused: lane 'ab1-one' belongs to owner 'reimar/AB#1234_x'*");
            await FluentActions.Awaiting(() => manager.AddRepoAsync(Foreign, "ab1-one", "octo-c", null, null, false, false, Ct)).Should()
                .ThrowAsync<LaneOwnedException>().WithMessage("lane_add_repo refused:*");
            await FluentActions.Awaiting(() => manager.RemoveRepoAsync(Foreign, "ab1-one", "octo-b", Ct)).Should().ThrowAsync<LaneOwnedException>()
                .WithMessage("lane_remove_repo refused:*");
            await FluentActions.Awaiting(() => manager.SeedCacheAsync(Foreign, "ab1-one", true, Ct)).Should().ThrowAsync<LaneOwnedException>()
                .WithMessage("admin_lane_seed_cache refused:*");
            await FluentActions.Awaiting(() => queue.EnqueueAsync(new BuildRequest { Owner = Foreign, Kind = BuildKind.Test, Repo = "octo-a", Environment = "ab1-one" }, Ct))
                .Should().ThrowAsync<LaneOwnedException>().WithMessage("lane_test refused:*");
            await FluentActions.Awaiting(() => new SlotOperations(_guardedStore!, supervisor, _fake).SetupAsync(Foreign, "ab1-one", null, null, [], false, Ct))
                .Should().ThrowAsync<LaneOwnedException>().WithMessage("stack_setup refused:*");
        }

        // job_cancel: naming the lane lets the lane's owner or session cancel its jobs - not anyone who knows the name.
        BuildStatus job;
        using (StackTools.Caller("meshmakers-07", LaneOwner, "ab1-one"))
        {
            job = await queue.EnqueueAsync(new BuildRequest { Owner = LaneOwner, Kind = BuildKind.Env, Environment = "ab1-one" }, Ct);
        }

        using (StackTools.Caller("meshmakers-99", Foreign, "ab1-one"))
        {
            FluentActions.Invoking(() => queue.Cancel(job.Id, Foreign, "ab1-one")).Should().Throw<LaneOwnedException>().WithMessage("job_cancel refused:*");
        }

        queue.Get(job.Id).State.Should().NotBe("canceled", "the foreign cancel changed nothing");
        _fake.BuildCalls.Should().NotContain(c => c.StartsWith("Remove-OctoEnvironment") || c.StartsWith("Add-OctoEnvironmentRepo") ||
                                                  c.StartsWith("Remove-OctoEnvironmentRepo"), "no lane cmdlet ran for the foreign owner");
        queue.Cancel(job.Id, LaneOwner, "ab1-one");
        await WaitAsync(queue, job.Id);
    }

    [Fact]
    public async Task A_lanes_lease_cannot_be_taken_with_lease_acquire_and_slot_less_calls_do_not_reach_the_lane()
    {
        var (supervisor, _, tools, _) = Guarded();
        Env("ab1-one", ["octo-a"]);
        var leases = new LeaseTools(supervisor.Leases, _guardedStore!);

        await FluentActions.Awaiting(() => leases.Acquire(Foreign, slot: "ab1-one", cancellationToken: Ct)).Should().ThrowAsync<McpException>()
            .WithMessage("lease_acquire refused: slot 'ab1-one' is the stack of lane 'ab1-one'*lane=\"ab1-one\"*");
        FluentActions.Invoking(() => leases.Release(Foreign, force: true, slot: "ab1-one")).Should().Throw<McpException>().WithMessage("lease_release refused:*");
        supervisor.Leases.Find("ab1-one")?.Current().Should().BeNull();

        // Should a foreign owner hold a lane's lease anyway (an older daemon's state), a slot-less call is still checked.
        supervisor.Leases.Get("ab1-one").Require(Foreign);
        supervisor.Slot("ab1-one", create: true);
        await FluentActions.Awaiting(() => tools.Stop(Foreign, cancellationToken: Ct)).Should().ThrowAsync<McpException>()
            .WithMessage("stack_stop refused: lane 'ab1-one' belongs to owner 'reimar/AB#1234_x'*");
        await FluentActions.Awaiting(() => tools.ServiceStart(Foreign, ["alpha"], waitForHealthy: false, timeoutSeconds: 1, cancellationToken: Ct))
            .Should().ThrowAsync<McpException>().WithMessage("service_start refused:*");
        supervisor.Slot("ab1-one").Pids().Should().BeEmpty();
    }

    [Fact]
    public async Task A_base_build_or_test_into_a_lanes_folder_is_the_lanes_owners()
    {
        var (_, queue, _, _) = Guarded();
        var folder = Env("ab1-one", ["octo-a"]);

        using var caller = StackTools.Caller("meshmakers-99", Foreign, null);
        await FluentActions.Awaiting(() => queue.EnqueueAsync(new BuildRequest { Owner = Foreign, Kind = BuildKind.Repo, Path = Path.Combine(folder, "octo-a") }, Ct))
            .Should().ThrowAsync<LaneOwnedException>().WithMessage("base_build refused: lane 'ab1-one' belongs to owner 'reimar/AB#1234_x'*");
        _fake.BuildCalls.Should().NotContain(c => c.StartsWith("Invoke-Build ") || c.StartsWith("Invoke-Build -"), "nothing was built into the lane");
    }

    [Fact]
    public async Task A_profile_that_names_a_lanes_slot_is_checked_like_the_slot()
    {
        var (supervisor, _, tools, _) = Guarded();
        Env("ab1-one", ["octo-a"]);
        _checkout.WriteConfig(Services, "profiles:\n  in-lane:\n    slot: ab1-one\n    services: [alpha]\n");

        await FluentActions.Awaiting(() => tools.Start(Foreign, profile: "in-lane", waitForHealthy: false, timeoutSeconds: 1, cancellationToken: Ct))
            .Should().ThrowAsync<McpException>().WithMessage("stack_start refused: lane 'ab1-one' belongs to owner 'reimar/AB#1234_x'*");
        supervisor.Leases.Find("ab1-one")?.Current().Should().BeNull("no lane lease was taken");
    }
}
