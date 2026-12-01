using FluentAssertions;
using Meshmakers.Octo.DevStack.Runtime;

namespace Meshmakers.Octo.DevStack.Tests;

/// <summary>
///     Agent incident (2026-11-30), the lane_remove side: a development daemon on the shared rootPath removed its scratch lane
///     and dropped the data of a slot prefix a running lane stack of the shared daemon held. lane_remove of a development daemon
///     now refuses, before anything is touched, a lane the shared daemon lists and a lane whose slot overlaps one the shared
///     daemon lists (<see cref="SlotOwnership"/>; the other abuse cases are in <see cref="SlotOwnershipTests"/>).
/// </summary>
public sealed partial class EnvironmentTests
{
    private SlotOwnership DevelopmentOwnership(Dictionary<string, int> sharedSlots)
    {
        var shared = Path.Combine(_checkout.Root, "shared-state");
        Directory.CreateDirectory(shared);
        SlotOwnershipTests.WriteSharedState(shared, sharedSlots);
        return new SlotOwnership(_checkout.StateDirectory, true, Path.Combine(_checkout.Root, "claims"), shared, SlotOwnershipTests.WriteSharedConfig(_checkout.Root));
    }

    [Fact]
    public async Task Dev_lane_remove_of_its_lane_whose_slot_overlaps_a_shared_lane_stack_is_refused_and_drops_nothing()
    {
        // The incident: the development state holds the lane's slot at index 2, the shared daemon's running lane stack holds index 2 (s2).
        var (queue, supervisor, store) = CreateQueue(DevelopmentOwnership(new Dictionary<string, int> { ["shared-lane"] = 2 }));
        supervisor.State.SaveSlotIndex("ab1-one", 2);
        var folder = Env("ab1-one", ["octo-a"]);
        _data.Mongo.Databases.AddRange(["octosystem_s2", "s2_meshtest", "octosystem_d2"]);

        var remove = () => Manager(queue, supervisor, store).RemoveAsync("agent-2", "ab1-one", false, Ct);

        (await remove.Should().ThrowAsync<SlotOwnershipException>()).Which.Message.Should().Contain("shared-lane").And.Contain("Nothing was dropped");
        _fake.BuildCalls.Should().NotContain(c => c.StartsWith("Remove-OctoEnvironment", StringComparison.Ordinal), "refused before the worktrees are touched");
        Directory.Exists(folder).Should().BeTrue();
        _data.Mongo.Dropped.Should().BeEmpty();
        supervisor.Registry.Known().Should().Contain(k => k.Slot.Name == "ab1-one", "the slot is not retired either");
    }

    [Fact]
    public async Task Dev_lane_remove_of_a_lane_the_shared_daemon_lists_is_refused_before_anything_is_touched()
    {
        // A lane of the shared daemon in the same rootPath: the development daemon discovers its folder too.
        var (queue, supervisor, store) = CreateQueue(DevelopmentOwnership(new Dictionary<string, int> { ["ab1-one"] = 3 }));
        var folder = Env("ab1-one", ["octo-a"]);

        var remove = () => Manager(queue, supervisor, store).RemoveAsync("agent-2", "ab1-one", false, Ct);

        (await remove.Should().ThrowAsync<SlotOwnershipException>()).Which.Message.Should().Contain("is the shared daemon's");
        _fake.BuildCalls.Should().NotContain(c => c.StartsWith("Remove-OctoEnvironment", StringComparison.Ordinal));
        Directory.Exists(folder).Should().BeTrue();
        _data.Mongo.Dropped.Should().BeEmpty();
    }

    [Fact]
    public async Task Dev_lane_remove_of_its_own_lane_drops_only_its_own_d_prefix()
    {
        var (queue, supervisor, store) = CreateQueue(DevelopmentOwnership(new Dictionary<string, int> { ["shared-lane"] = 1 }));
        var slot = supervisor.Slot("ab1-one", create: true).Slot;
        slot.Prefix.Should().Be("d2", "index 1 is the shared daemon's");
        var folder = Env("ab1-one", ["octo-a"]);
        RemoveLikeOctoTools(folder);
        _data.Mongo.Databases.AddRange(["octosystem_s1", "s1_meshtest", "octosystem_d2"]);

        var result = await Manager(queue, supervisor, store).RemoveAsync("agent-2", "ab1-one", false, Ct);

        result.Success.Should().BeTrue();
        _data.Mongo.Dropped.Should().Equal("octosystem_d2");
        _data.Mongo.Databases.Should().Contain(["octosystem_s1", "s1_meshtest"]);
    }
}
