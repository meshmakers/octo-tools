using System.Text.Json;
using FluentAssertions;
using Meshmakers.Octo.DevStack.Common;
using Meshmakers.Octo.DevStack.Configuration;
using Meshmakers.Octo.DevStack.Leasing;
using Meshmakers.Octo.DevStack.Runtime;
using Microsoft.Extensions.Logging.Abstractions;

namespace Meshmakers.Octo.DevStack.Tests;

/// <summary>
///     Agent incident (2026-11-30): a development daemon with its own state folder, the real rootPath and the shared kind
///     infrastructure handed out slot prefix s2, which a running lane stack of the shared daemon held, and its lane_remove
///     dropped that lane stack's MongoDB databases. These tests hold the invariant of <see cref="SlotOwnership"/>, one per abuse
///     case: a daemon drops, starts or hands out a slot prefix only when it provably is its own; a development daemon keeps away
///     from every slot the shared daemon lists and fails closed when it cannot read them. Nothing real is touched: the shared
///     daemon's state, the claims and the data stores (<see cref="FakeSlotData"/>) are temp files and fakes.
///     The lane_remove cases are in EnvironmentTests.DevelopmentDaemon.cs.
/// </summary>
public sealed class SlotOwnershipTests : IDisposable
{
    private readonly TestCheckout _checkout = new();
    private readonly FakeSlotData _data = new();

    public SlotOwnershipTests()
    {
        SharedState = Path.Combine(_checkout.Root, "shared-state");
        Claims = Path.Combine(_checkout.Root, "claims");
        Directory.CreateDirectory(SharedState);
    }

    private string SharedState { get; }
    private string Claims { get; }

    public void Dispose() => _checkout.Dispose();

    private static CancellationToken Ct => TestContext.Current.CancellationToken;

    private const string Services = """
                                      alpha:
                                        repo: octo-a
                                        workingDirectory: .
                                        command: pwsh
                                        args: ["-NoProfile", "-NonInteractive", "-Command", "Start-Sleep 30"]
                                    """;

    /// <summary>The shared daemon's state.json as it writes it: created slots, retired ones, stacks.</summary>
    internal static void WriteSharedState(string folder, Dictionary<string, int>? slots = null, Dictionary<int, RetiredSlot>? retired = null)
    {
        var state = new PersistedState { SlotIndices = slots, RetiredSlots = retired };
        File.WriteAllText(Path.Combine(folder, "state.json"), JsonSerializer.Serialize(state));
    }

    /// <summary>The shared daemon's devstack.yaml (no configured slots unless <paramref name="slotsYaml"/>).</summary>
    internal static string WriteSharedConfig(string root, string slotsYaml = "slots: {}\n")
    {
        var path = Path.Combine(root, "shared-devstack.yaml");
        File.WriteAllText(path, slotsYaml);
        return path;
    }

    private SlotOwnership Development(string? sharedConfig = null) =>
        new(_checkout.StateDirectory, true, Claims, SharedState, sharedConfig ?? WriteSharedConfig(_checkout.Root));

    private (StackSupervisor Supervisor, SlotDataCleanup Cleanup, StateStore State) Create(SlotOwnership ownership, string extra = "")
    {
        _checkout.Repo("octo-a");
        var store = _checkout.WriteConfig(Services, extra);
        var state = new StateStore(new DevStackPaths(_checkout.StateDirectory));
        state.Load();
        var supervisor = new StackSupervisor(store, new LeaseManager(), state, NullLogger<StackSupervisor>.Instance, external: new ExternalDetector(store),
            ownership: ownership);
        return (supervisor, new SlotDataCleanup(store, supervisor, _data.Stores), state);
    }

    private void SeedData(string prefix)
    {
        _data.Mongo.Databases.AddRange([$"octosystem_{prefix}", $"{prefix}_meshtest"]);
        _data.Mongo.Owners[$"{prefix}_meshtest"] = $"octosystem_{prefix}";
    }

    [Fact]
    public void Dev_slots_take_d_prefixes_and_skip_every_index_offset_and_prefix_the_shared_daemon_lists()
    {
        WriteSharedState(SharedState, new Dictionary<string, int> { ["lane-a"] = 1, ["lane-b"] = 2 },
            new Dictionary<int, RetiredSlot> { [3] = new() { Name = "old", Prefix = "s3", PortOffset = 300 } });
        var sharedConfig = WriteSharedConfig(_checkout.Root, "slots:\n  second: { index: 5 }\n");
        var ownership = Development(sharedConfig);
        var (supervisor, _, _) = Create(ownership);

        var first = supervisor.Registry.Resolve("dev-one", create: true);
        var second = supervisor.Registry.Resolve("dev-two", create: true);
        var more = Enumerable.Range(1, 6).Select(i => supervisor.Registry.Resolve($"dev-more-{i}", create: true)).ToList();

        first.Should().Be(new SlotInfo("dev-one", 4, 400, "d4"), "indices 1, 2 and 3 (retired) are the shared state's");
        second.Should().Be(new SlotInfo("dev-two", 6, 600, "d6"), "index 5 is a configured slot of the shared devstack.yaml");
        var shared = ownership.SharedSlots();
        foreach (var slot in more.Append(first).Append(second))
        {
            slot.Prefix.Should().StartWith("d");
            shared.Should().NotContain(s => s.Index == slot.Index || s.PortOffset == slot.PortOffset || s.Prefix == slot.Prefix);
            ownership.ClaimOf(slot.Prefix)!.StateDirectory.Should().Be(ownership.StateDirectory, "a created slot is claimed machine-wide");
        }

        // The shared daemon (s-prefixes) never takes an index a development daemon claims either.
        var sharedDaemon = new SlotOwnership(Path.Combine(_checkout.Root, "other-shared-state"), false, Claims);
        sharedDaemon.IsFree(SlotRules.Created("x", 4), [], sharedDaemon.Claims()).Should().BeFalse();
        sharedDaemon.IsFree(SlotRules.Created("x", 7), [], sharedDaemon.Claims()).Should().BeFalse("dev-more-1 claimed 7");
    }

    [Fact]
    public async Task Dev_admin_slot_drop_data_on_a_prefix_the_shared_state_lists_is_refused_and_drops_nothing()
    {
        // A development state from before the guard: its retired slot used s2, which the shared daemon's running lane holds.
        WriteSharedState(SharedState, new Dictionary<string, int> { ["shared-lane"] = 2 });
        var (supervisor, cleanup, state) = Create(Development());
        state.RetireSlot("scratch", 2, new RetiredSlot { Name = "scratch", Prefix = "s2", PortOffset = 200, RetiredAt = DateTimeOffset.Now });
        SeedData("s2");

        var drop = () => cleanup.DropRetiredAsync("agent", 2, null, Ct);

        (await drop.Should().ThrowAsync<SlotOwnershipException>()).Which.Message.Should().Contain("shared-lane").And.Contain("Nothing was dropped");
        _data.Mongo.Dropped.Should().BeEmpty();
        _data.Rabbit.Deleted.Should().BeEmpty();
        _data.Crate.Dropped.Should().BeEmpty();
        supervisor.State.RetiredSlots().Should().ContainKey(2, "the index stays retired");
    }

    [Theory]
    [InlineData("{ this is not json")]
    [InlineData(null)]
    public async Task Dev_daemon_with_an_unreadable_shared_state_refuses_drops_and_slot_creation_and_leaves_the_file_untouched(string? content)
    {
        var stateFile = Path.Combine(SharedState, "state.json");
        if (content != null)
        {
            File.WriteAllText(stateFile, content);
        }

        var ownership = Development();
        var (supervisor, cleanup, state) = Create(ownership);
        // An own, claimed slot of the development daemon: even that is not dropped while the shared state cannot be read.
        var own = new SlotInfo("own", 9, 900, "d9");
        ownership.Claim(own);
        state.RetireSlot("own", 9, new RetiredSlot { Name = "own", Prefix = "d9", PortOffset = 900, RetiredAt = DateTimeOffset.Now });
        SeedData("d9");

        var create = () => supervisor.Registry.Resolve("new-lane", create: true);
        var drop = () => cleanup.DropRetiredAsync("agent", 9, null, Ct);

        create.Should().Throw<SlotOwnershipException>().WithMessage("*cannot be read*");
        (await drop.Should().ThrowAsync<SlotOwnershipException>()).Which.Message.Should().Contain("cannot be read");
        _data.Mongo.Dropped.Should().BeEmpty();
        state.SlotIndices().Should().NotContainKey("new-lane");
        if (content != null)
        {
            File.ReadAllText(stateFile).Should().Be(content, "the shared state is only read, never repaired");
            File.Exists(stateFile + ".corrupt").Should().BeFalse("unlike the daemon's own state, the shared one is never moved aside");
        }
        else
        {
            File.Exists(stateFile).Should().BeFalse();
        }
    }

    [Fact]
    public async Task A_prefix_another_daemon_claims_is_never_dropped_also_by_the_shared_daemon()
    {
        var ownership = new SlotOwnership(_checkout.StateDirectory, false, Claims);
        var (supervisor, cleanup, _) = Create(ownership);
        var slot = supervisor.Slot("lane-one", create: true).Slot;
        slot.Prefix.Should().Be("s1");
        // Another daemon's claim of the same prefix (written by hand: the allocation itself would have skipped it).
        var foreign = Path.Combine(_checkout.Root, "another-daemon-state");
        File.WriteAllText(Path.Combine(Claims, "s1.json"),
            JsonSerializer.Serialize(new SlotPrefixClaim { StateDirectory = foreign, Name = "theirs", Index = 1, PortOffset = 100, Prefix = "s1" }));
        supervisor.ForgetSlot("lane-one");
        SeedData("s1");

        var drop = () => cleanup.DropRetiredAsync("agent", 1, null, Ct);

        (await drop.Should().ThrowAsync<SlotOwnershipException>()).Which.Message.Should().Contain(foreign).And.Contain("theirs");
        _data.Mongo.Dropped.Should().BeEmpty();
        File.Exists(Path.Combine(Claims, "s1.json")).Should().BeTrue("another daemon's claim is never released");
    }

    [Fact]
    public async Task Dev_drop_of_a_prefix_without_its_own_claim_is_refused()
    {
        var ownership = Development();
        WriteSharedState(SharedState);
        var (supervisor, cleanup, _) = Create(ownership);
        var slot = supervisor.Slot("dev-lane", create: true).Slot;
        File.Delete(Path.Combine(Claims, slot.Prefix + ".json"));
        supervisor.ForgetSlot("dev-lane");
        SeedData(slot.Prefix);

        var drop = () => cleanup.DropRetiredAsync("agent", slot.Index, null, Ct);

        (await drop.Should().ThrowAsync<SlotOwnershipException>()).Which.Message.Should().Contain("holds no claim");
        _data.Mongo.Dropped.Should().BeEmpty();
    }

    [Fact]
    public async Task Dev_drop_of_its_own_claimed_slot_drops_it_and_releases_the_claim()
    {
        // The guard does not over-block: a development daemon still cleans up what it created.
        var ownership = Development();
        WriteSharedState(SharedState, new Dictionary<string, int> { ["shared-lane"] = 1 });
        var (supervisor, cleanup, _) = Create(ownership);
        var slot = supervisor.Slot("dev-lane", create: true).Slot;
        slot.Prefix.Should().Be("d2");
        supervisor.ForgetSlot("dev-lane");
        SeedData("d2");
        SeedData("s1");

        var drop = await cleanup.DropRetiredAsync("agent", slot.Index, null, Ct);

        drop.Complete.Should().BeTrue();
        _data.Mongo.Dropped.Should().BeEquivalentTo("d2_meshtest", "octosystem_d2");
        _data.Mongo.Databases.Should().Contain(["octosystem_s1", "s1_meshtest"]);
        ownership.ClaimOf("d2").Should().BeNull("the claim goes with the data");
    }

    [Fact]
    public void A_development_daemon_refuses_the_shared_state_folder_and_names_a_shared_rootPath()
    {
        var onShared = () => new SlotOwnership(SharedState, true, Claims, SharedState + Path.DirectorySeparatorChar);
        onShared.Should().Throw<SlotOwnershipException>().WithMessage("*must not use the shared daemon's state folder*");
        SlotOwnership.IsSharedStateFolder(SharedState + Path.DirectorySeparatorChar, SharedState).Should().BeTrue();

        var root = Path.Combine(_checkout.Root, "root");
        SlotOwnership.SharedRootPathWarning(true, root, root + Path.DirectorySeparatorChar).Should().Contain("shared daemon's rootPath").And.Contain("d<index>");
        SlotOwnership.SharedRootPathWarning(true, root, Path.Combine(_checkout.Root, "other-root")).Should().BeNull();
        SlotOwnership.SharedRootPathWarning(false, root, root).Should().BeNull("the shared daemon is the rootPath's owner");
    }

    [Fact]
    public async Task Dev_stack_start_of_a_configured_slot_the_shared_state_lists_is_refused()
    {
        WriteSharedState(SharedState, new Dictionary<string, int> { ["shared-lane"] = 2 });
        var (supervisor, _, _) = Create(Development(), "slots:\n  second: { index: 2, prefix: s2 }");

        var start = () => supervisor.StartStackAsync("agent", new StartSpec { Slot = "second" }, null, false, false, TimeSpan.FromSeconds(1), CancellationToken.None);

        (await start.Should().ThrowAsync<SlotOwnershipException>()).Which.Message.Should().Contain("shared-lane").And.Contain("not started");
        supervisor.Slot("second").Active.Should().BeFalse();
        File.Exists(Path.Combine(Claims, "s2.json")).Should().BeFalse("a refused start claims nothing");
    }

    [Fact]
    public async Task Dev_daemon_neither_starts_nor_drops_a_slot_without_a_d_prefix()
    {
        // A prefix the shared daemon does not list, but not a development prefix: it may hold another daemon's data.
        WriteSharedState(SharedState);
        var ownership = Development();
        var (supervisor, cleanup, state) = Create(ownership, "slots:\n  legacy: { index: 4, prefix: s4 }");

        var start = () => supervisor.StartStackAsync("agent", new StartSpec { Slot = "legacy" }, null, false, false, TimeSpan.FromSeconds(1), CancellationToken.None);

        (await start.Should().ThrowAsync<SlotOwnershipException>()).Which.Message.Should().Contain("not started").And.Contain("d-prefixes");
        File.Exists(Path.Combine(Claims, "s4.json")).Should().BeFalse("a refused start claims nothing");

        var old = new SlotInfo("old", 6, 600, "s6");
        ownership.Claim(old);
        state.RetireSlot("old", 6, new RetiredSlot { Name = "old", Prefix = "s6", PortOffset = 600, RetiredAt = DateTimeOffset.Now });
        SeedData("s6");

        var drop = () => cleanup.DropRetiredAsync("agent", 6, null, Ct);

        (await drop.Should().ThrowAsync<SlotOwnershipException>()).Which.Message.Should().Contain("not a development prefix");
        _data.Mongo.Dropped.Should().BeEmpty();
    }

    [Fact]
    public async Task Dev_drop_of_a_slot_whose_name_the_shared_daemon_lists_is_refused()
    {
        // Different prefix and index, same name: the octo-cli installation local-<name> and its contexts are machine-wide.
        WriteSharedState(SharedState, new Dictionary<string, int> { ["foo"] = 1 });
        var ownership = Development();
        var (_, cleanup, state) = Create(ownership);
        var own = new SlotInfo("foo", 5, 500, "d5");
        ownership.Claim(own);
        state.RetireSlot("foo", 5, new RetiredSlot { Name = "foo", Prefix = "d5", PortOffset = 500, RetiredAt = DateTimeOffset.Now });
        SeedData("d5");
        _data.OctoCli.Installations.Add("local-foo");

        var drop = () => cleanup.DropRetiredAsync("agent", 5, null, Ct);

        (await drop.Should().ThrowAsync<SlotOwnershipException>()).Which.Message.Should().Contain("same name");
        _data.Mongo.Dropped.Should().BeEmpty();
        _data.OctoCli.Removed.Should().BeEmpty();
    }

    [Fact]
    public void Dev_daemon_without_the_shared_devstack_yaml_refuses_slot_creation()
    {
        WriteSharedState(SharedState);
        var missing = Path.Combine(_checkout.Root, "no-such-devstack.yaml");
        var (withMissingFile, _, _) = Create(new SlotOwnership(_checkout.StateDirectory, true, Claims, SharedState, missing));
        var unknown = new SlotOwnership(_checkout.StateDirectory, true, Claims, SharedState);

        var create = () => withMissingFile.Registry.Resolve("new-lane", create: true);

        create.Should().Throw<SlotOwnershipException>().WithMessage("*no-such-devstack.yaml*cannot be read*");
        unknown.Invoking(o => o.SharedSlots()).Should().Throw<SlotOwnershipException>().WithMessage("*devstack.yaml is unknown*");
    }

    [Fact]
    public void A_corrupt_claim_is_named_and_refuses_slot_creation()
    {
        var ownership = new SlotOwnership(_checkout.StateDirectory, false, Claims);
        var (supervisor, _, _) = Create(ownership);
        Directory.CreateDirectory(Claims);
        var corrupt = Path.Combine(Claims, "s7.json");
        File.WriteAllText(corrupt, "");

        var create = () => supervisor.Registry.Resolve("lane-one", create: true);

        create.Should().Throw<SlotOwnershipException>().WithMessage($"*{corrupt}*delete the file*");
        Directory.GetFiles(Claims).Should().Equal([corrupt], "no claim was added, no temporary file is left");
    }

    [Fact]
    public void A_claim_is_taken_only_once_and_leaves_no_temporary_file()
    {
        var mine = new SlotOwnership(_checkout.StateDirectory, false, Claims);
        var theirs = new SlotOwnership(Path.Combine(_checkout.Root, "another-daemon-state"), true, Claims, SharedState, WriteSharedConfig(_checkout.Root));
        var slot = new SlotInfo("lane-one", 3, 300, "s3");

        mine.Claim(slot);
        mine.Claim(slot);
        var second = () => theirs.Claim(slot with { Name = "theirs" });

        second.Should().Throw<SlotOwnershipException>().WithMessage($"*{mine.StateDirectory}*");
        Directory.GetFiles(Claims).Should().Equal([Path.Combine(Claims, "s3.json")], "no temporary file stays");
        mine.ClaimOf("s3")!.Name.Should().Be("lane-one");
    }

    [Fact]
    public void A_second_daemon_outside_the_service_manager_and_the_shared_state_folder_is_guarded_as_a_development_daemon()
    {
        var canonical = SlotOwnership.CanonicalSharedStateDirectory();
        canonical.Should().EndWith(Path.Combine(".local", "state", "octo-devstack"), "fixed, never taken from OCTO_DEVSTACK_STATE");

        SlotOwnership.GuardsAsDevelopment(false, null, canonical).Should().BeFalse("the shared daemon started by hand on its folder");
        SlotOwnership.GuardsAsDevelopment(false, "launchd", Path.Combine(_checkout.Root, "custom")).Should().BeFalse("the shared daemon of the service manager");
        SlotOwnership.GuardsAsDevelopment(false, null, Path.Combine(_checkout.Root, "second")).Should().BeTrue("a second daemon with a state folder of its own");
        SlotOwnership.GuardsAsDevelopment(true, "launchd", canonical).Should().BeTrue("--dev always");
    }

    [Fact]
    public void Dev_backfill_claims_only_its_d_prefixes()
    {
        WriteSharedState(SharedState);
        var ownership = Development();

        var problems = ownership.Backfill([new SlotInfo("legacy", 2, 200, "s2"), new SlotInfo("current", 4, 400, "d4")]);

        problems.Should().ContainSingle().Which.Should().Contain("legacy").And.Contain("only d-prefixes");
        ownership.ClaimOf("s2").Should().BeNull("a slot from before the guard stays unclaimed: never dropped, never started");
        ownership.ClaimOf("d4")!.StateDirectory.Should().Be(ownership.StateDirectory);
    }
}
