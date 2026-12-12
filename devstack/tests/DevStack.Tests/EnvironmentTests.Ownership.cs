using FluentAssertions;
using Meshmakers.Octo.DevStack.Builds;
using Meshmakers.Octo.DevStack.Configuration;
using Meshmakers.Octo.DevStack.Discovery;
using Meshmakers.Octo.DevStack.Leasing;
using Meshmakers.Octo.DevStack.Runtime;
using Meshmakers.Octo.DevStack.Tools;
using Microsoft.Extensions.Logging;
using ModelContextProtocol;

namespace Meshmakers.Octo.DevStack.Tests;

/// <summary>
///     AB#10934 - who may change a lane and the shared stack. Invariant: a changing call on a lane passes only for the lane's
///     recorded owner (its branch; the session grants nothing), or after an explicit, logged lane_takeover; a changing call on the shared stack
///     passes only for the holder of a lease taken with lease_acquire. Read-only calls stay open. One test per abuse case.
/// </summary>
public sealed partial class EnvironmentTests
{
    /// <summary>The owner <see cref="Env"/> writes into the manifest (New-OctoEnvironment -owner).</summary>
    private const string LaneOwner = "reimar/AB#1234_x";

    private const string Foreign = "gerald/AB#9999_other-feature";

    private ConfigStore? _guardedStore;

    private (StackSupervisor Supervisor, BuildQueue Queue, StackTools Tools, EnvironmentManager Manager) Guarded()
    {
        var (queue, supervisor, store) = CreateQueue();
        _guardedStore = store;
        supervisor.LaneOwners.Enforce = true; // as the daemon runs it (Program.cs)
        supervisor.Leases.Default.ExplicitAcquire = true;
        return (supervisor, queue, new StackTools(supervisor, store), Manager(queue, supervisor, store));
    }

    [Fact]
    public async Task A_foreign_owner_is_refused_on_every_changing_call_of_a_lane()
    {
        var (supervisor, queue, tools, manager) = Guarded();
        Env("ab1-one", ["octo-a"]);
        const string session = "meshmakers-99";
        const string expected = "*lane 'ab1-one' belongs to owner 'reimar/AB#1234_x'*not to owner 'gerald/AB#9999_other-feature' (session meshmakers-99)*lane_takeover*";

        await FluentActions.Awaiting(() => tools.Start(Foreign, lane: "ab1-one", services: ["alpha"], waitForHealthy: false, timeoutSeconds: 1, session: session,
            cancellationToken: Ct)).Should().ThrowAsync<McpException>().WithMessage("stack_start refused: " + expected);
        await FluentActions.Awaiting(() => tools.Stop(Foreign, lane: "ab1-one", session: session, cancellationToken: Ct))
            .Should().ThrowAsync<McpException>().WithMessage("stack_stop refused: " + expected);
        await FluentActions.Awaiting(() => tools.ServiceStart(Foreign, ["alpha"], lane: "ab1-one", waitForHealthy: false, timeoutSeconds: 1, session: session,
            cancellationToken: Ct)).Should().ThrowAsync<McpException>().WithMessage("service_start refused: " + expected);
        await FluentActions.Awaiting(() => tools.ServiceStop(Foreign, ["alpha"], lane: "ab1-one", session: session, cancellationToken: Ct))
            .Should().ThrowAsync<McpException>().WithMessage("service_stop refused: " + expected);
        await FluentActions.Awaiting(() => tools.ServiceRestart(Foreign, ["alpha"], lane: "ab1-one", waitForHealthy: false, timeoutSeconds: 1, session: session,
            cancellationToken: Ct)).Should().ThrowAsync<McpException>().WithMessage("service_restart refused: " + expected);

        using (StackTools.Caller(session, Foreign, "ab1-one"))
        {
            await FluentActions.Awaiting(() => manager.SyncAsync(Foreign, "ab1-one", Ct)).Should().ThrowAsync<LaneOwnedException>().WithMessage("lane_sync refused: " + expected);
            await FluentActions.Awaiting(() => queue.EnqueueAsync(new BuildRequest { Owner = Foreign, Kind = BuildKind.Env, Environment = "ab1-one", SyncMain = true }, Ct))
                .Should().ThrowAsync<LaneOwnedException>().WithMessage("lane_build refused: " + expected);
        }

        supervisor.Slot("ab1-one", create: true).Pids().Should().BeEmpty("nothing was started in the foreign lane");
        _fake.BuildCalls.Should().BeEmpty("no cmdlet ran for the foreign lane (no sync, no build)");
        supervisor.Leases.Find("ab1-one")?.Current().Should().BeNull("the refusal came before the lane's lease was taken");
    }

    [Fact]
    public async Task Another_branch_name_as_owner_is_refused_also_through_the_lanes_slot()
    {
        var (_, _, tools, _) = Guarded();
        Env("ab1-one", ["octo-a"]);

        // A near miss of the lane's branch is another owner; the slot parameter is no way around the lane's check.
        await FluentActions.Awaiting(() => tools.Start("reimar/AB#1234_y", lane: "ab1-one", services: ["alpha"], waitForHealthy: false, timeoutSeconds: 1,
            cancellationToken: Ct)).Should().ThrowAsync<McpException>().WithMessage("*belongs to owner 'reimar/AB#1234_x'*");
        await FluentActions.Awaiting(() => tools.Start(Foreign, slot: "ab1-one", services: ["alpha"], waitForHealthy: false, timeoutSeconds: 1, cancellationToken: Ct))
            .Should().ThrowAsync<McpException>().WithMessage("stack_start refused: lane 'ab1-one' belongs to owner 'reimar/AB#1234_x'*");
        await FluentActions.Awaiting(() => tools.Stop(Foreign, slot: "ab1-one", cancellationToken: Ct))
            .Should().ThrowAsync<McpException>().WithMessage("stack_stop refused: lane 'ab1-one'*");
    }

    [Fact]
    public async Task Only_lane_takeover_hands_a_lane_to_another_owner_and_it_is_logged()
    {
        var (supervisor, _, _, manager) = Guarded();
        var log = new RecordingLogger();
        var owners = new LaneOwners(() => supervisor.StateDirectory, log) { Enforce = true };
        Env("ab1-one", ["octo-a"]);
        var lane = EnvironmentDiscovery.Find(_guardedStore!.Load(), "ab1-one");

        FluentActions.Invoking(() => owners.TakeOver(lane, Foreign, "meshmakers-99", " ")).Should().Throw<ArgumentException>().WithMessage("reason is required*");
        FluentActions.Invoking(() => owners.Require(lane, Foreign, "meshmakers-99", "stack_start")).Should().Throw<LaneOwnedException>();

        var (before, after) = owners.TakeOver(lane, Foreign, "meshmakers-99", "meshmakers-07 gone; Odin hands the lane over");

        before!.Owner.Should().Be(LaneOwner);
        after.Should().Match<LaneOwnerRecord>(r => r.Owner == Foreign && r.Session == "meshmakers-99");
        after.Takeovers.Should().ContainSingle().Which.Should().Match<LaneTakeover>(t =>
            t.FromOwner == LaneOwner && t.ToOwner == Foreign && t.Reason == "meshmakers-07 gone; Odin hands the lane over");
        log.Lines.Should().ContainSingle(l => l.Level == LogLevel.Warning && l.Message.Contains("lane_takeover") && l.Message.Contains(Foreign) &&
                                              l.Message.Contains(LaneOwner) && l.Message.Contains("Odin hands the lane over"));
        File.ReadAllText(Path.Combine(supervisor.StateDirectory, LaneOwners.FileName)).Should().Contain("Odin hands the lane over", "the takeover is kept");

        // The new owner acts; the former owner is the foreign one now. The supervisor reads the same record.
        owners.Require(lane, Foreign, null, "stack_start");
        FluentActions.Invoking(() => owners.Require(lane, LaneOwner, null, "stack_start")).Should().Throw<LaneOwnedException>()
            .WithMessage($"*belongs to owner '{Foreign}' (session meshmakers-99)*");
        using (StackTools.Caller("meshmakers-99", Foreign, "ab1-one"))
        {
            (await manager.SyncAsync(Foreign, "ab1-one", Ct)).Success.Should().BeTrue();
        }

        // Through the tool: the reason is required there too.
        var tool = new LaneTools(manager);
        await FluentActions.Awaiting(() => tool.TakeOver(LaneOwner, "ab1-one", "")).Should().ThrowAsync<McpException>().WithMessage("*reason is required*");
        var back = (LaneTakeoverResult)await tool.TakeOver(LaneOwner, "ab1-one", "handed back after the test", session: "meshmakers-07");
        back.After.Takeovers.Should().HaveCount(2);
    }

    [Fact]
    public async Task A_shared_stack_write_without_a_held_lease_is_refused_and_takes_no_lease()
    {
        var (supervisor, _, tools, _) = Guarded();

        await FluentActions.Awaiting(() => tools.Start("agent-1", services: ["alpha"], waitForHealthy: false, timeoutSeconds: 1, session: "meshmakers-07",
            cancellationToken: Ct)).Should().ThrowAsync<McpException>().WithMessage("*not leased to 'agent-1'*lease_acquire(owner, session, waitSeconds)*");
        await FluentActions.Awaiting(() => tools.ServiceStop("agent-1", ["alpha"], cancellationToken: Ct)).Should().ThrowAsync<McpException>().WithMessage("*lease_acquire*");
        supervisor.Leases.Default.Current().Should().BeNull("no changing call takes a free lease by itself");
        supervisor.Slot(SlotInfo.DefaultName).Pids().Should().BeEmpty();

        // With the lease taken explicitly the same call passes.
        (await supervisor.Leases.Default.AcquireAsync("agent-1", "test", LeaseManager.DefaultTtl, TimeSpan.Zero, Ct, "meshmakers-07")).Should().NotBeNull();
        await tools.Start("agent-1", services: ["alpha"], waitForHealthy: false, timeoutSeconds: 1, session: "meshmakers-07", cancellationToken: Ct);
        supervisor.Slot(SlotInfo.DefaultName).Pids().Should().NotBeEmpty();
        await tools.Stop("agent-1", cancellationToken: Ct);
    }

    [Fact]
    public async Task A_shared_stack_lease_held_by_another_session_is_still_refused()
    {
        var (supervisor, _, tools, _) = Guarded();
        (await supervisor.Leases.Default.AcquireAsync("agent-1", "test", LeaseManager.DefaultTtl, TimeSpan.Zero, Ct, "meshmakers-07")).Should().NotBeNull();

        await FluentActions.Awaiting(() => tools.Start("agent-2", services: ["alpha"], waitForHealthy: false, timeoutSeconds: 1, session: "meshmakers-08",
            cancellationToken: Ct)).Should().ThrowAsync<McpException>().WithMessage("*held by 'agent-1' (session meshmakers-07)*");
        supervisor.Leases.Default.Current()!.Owner.Should().Be("agent-1");
    }

    [Fact]
    public async Task Read_only_calls_on_a_foreign_lane_and_the_shared_stack_stay_open()
    {
        var (supervisor, queue, tools, manager) = Guarded();
        Env("ab1-one", ["octo-a"]);

        (await tools.Status(includeLogTail: false)).Slot.Should().Be(SlotInfo.DefaultName);
        (await manager.ListAsync("ab1-one", Ct)).Should().ContainSingle(r => r.Name == "ab1-one");
        (await queue.PlanAsync(new BuildRequest { Owner = Foreign, Kind = BuildKind.Env, Environment = "ab1-one" }, Ct)).Should().NotBeNull("build_plan reads");
        supervisor.Leases.Default.Current().Should().BeNull();
    }

    [Fact]
    public async Task The_lanes_own_owner_keeps_working_from_any_session()
    {
        var (supervisor, _, _, manager) = Guarded();
        Env("ab1-one", ["octo-a"]);
        var lane = EnvironmentDiscovery.Find(_guardedStore!.Load(), "ab1-one");

        using (StackTools.Caller("meshmakers-07", LaneOwner, "ab1-one"))
        {
            (await manager.SyncAsync(LaneOwner, "ab1-one", Ct)).Success.Should().BeTrue("the manifest's owner is the lane's owner");
        }

        supervisor.LaneOwners.Of(lane)!.Session.Should().Be("meshmakers-07", "the owner's first session is recorded");

        // Another agent of the lane passes the lane's branch as owner, whatever its session is called.
        using (StackTools.Caller("Daidalos", LaneOwner, "ab1-one"))
        {
            (await manager.SyncAsync(LaneOwner, "ab1-one", Ct)).Success.Should().BeTrue();
        }

        // A lane without any recorded owner refuses until someone takes it explicitly.
        Env("ab2-two", ["octo-a"]);
        var unowned = EnvironmentDiscovery.Find(_guardedStore!.Load(), "ab2-two") is var two && two.Manifest is { } m
            ? two with { Manifest = m with { Owner = null } }
            : throw new InvalidOperationException("no manifest");
        FluentActions.Invoking(() => supervisor.LaneOwners.Require(unowned, LaneOwner, null, "lane_build")).Should().Throw<LaneOwnedException>()
            .WithMessage("*records no owner*lane_takeover*");
    }

    [Fact]
    public async Task The_lanes_session_name_alone_is_refused_for_another_owner()
    {
        // Session names are role names ('Daidalos', 'argos') and repeat across sessions: another session's agent with the same
        // name and another branch must not reach the lane (Ariadne's F1 on PR 109).
        var (supervisor, _, tools, manager) = Guarded();
        Env("ab1-one", ["octo-a"]);
        var lane = EnvironmentDiscovery.Find(_guardedStore!.Load(), "ab1-one");
        using (StackTools.Caller("Daidalos", LaneOwner, "ab1-one"))
        {
            (await manager.SyncAsync(LaneOwner, "ab1-one", Ct)).Success.Should().BeTrue();
        }

        supervisor.LaneOwners.Of(lane)!.Session.Should().Be("Daidalos", "the session is recorded for audit and messages");
        var calls = _fake.BuildCalls.Count;

        using (StackTools.Caller("Daidalos", Foreign, "ab1-one"))
        {
            await FluentActions.Awaiting(() => manager.SyncAsync(Foreign, "ab1-one", Ct)).Should().ThrowAsync<LaneOwnedException>()
                .WithMessage("lane_sync refused: lane 'ab1-one' belongs to owner 'reimar/AB#1234_x' (session Daidalos)*pass the lane's branch as owner*");
        }

        await FluentActions.Awaiting(() => tools.Start(Foreign, lane: "ab1-one", services: ["alpha"], waitForHealthy: false, timeoutSeconds: 1, session: "Daidalos",
            cancellationToken: Ct)).Should().ThrowAsync<McpException>().WithMessage("stack_start refused:*session alone does not count*");
        _fake.BuildCalls.Should().HaveCount(calls, "the same session name with another owner ran nothing");
        supervisor.Slot("ab1-one", create: true).Pids().Should().BeEmpty();
    }

    private sealed class RecordingLogger : ILogger
    {
        public List<(LogLevel Level, string Message)> Lines { get; } = [];

        public IDisposable? BeginScope<TState>(TState state) where TState : notnull => null;

        public bool IsEnabled(LogLevel logLevel) => true;

        public void Log<TState>(LogLevel logLevel, EventId eventId, TState state, Exception? exception, Func<TState, Exception?, string> formatter) =>
            Lines.Add((logLevel, formatter(state, exception)));
    }
}
