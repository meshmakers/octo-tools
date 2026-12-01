using FluentAssertions;
using Meshmakers.Octo.DevStack.Builds;
using Meshmakers.Octo.DevStack.Common;
using Meshmakers.Octo.DevStack.Configuration;
using Meshmakers.Octo.DevStack.Runtime;
using Meshmakers.Octo.DevStack.Tools;
using Meshmakers.Octo.DevStack.Ui;

namespace Meshmakers.Octo.DevStack.Tests;

/// <summary>
///     lane_create, lane_add_repo and lane_build refuse below diskSpace.minFreeGb before they write anything and warn
///     below diskSpace.warnFreeGb; lane_list shows each lane's size and the volume's free space; stack_attention lists the disk.
///     Free space and folder sizes come from fakes - no test reads or fills the real disk.
/// </summary>
public sealed partial class EnvironmentTests
{
    private static readonly double GiB = 1024d * 1024d * 1024d;

    private static DiskSpace FakeDisk(ConfigStore store, double freeGb, Dictionary<string, double>? sizes = null) =>
        new(store, _ => (long)(freeGb * GiB),
            folder => ((long)((sizes ?? []).GetValueOrDefault(Path.GetFileName(folder).Replace("wt-", "", StringComparison.Ordinal), 1) * GiB),
                new DateTimeOffset(2026, 11, 30, 13, 0, 0, TimeSpan.Zero)));

    private EnvironmentManager Manager(BuildQueue queue, StackSupervisor supervisor, ConfigStore store, DiskSpace disk) =>
        new(store, supervisor, queue, _fake, new SlotDataCleanup(store, supervisor, _data.Stores), inventory: _ => _inventory, disk: disk);

    [Theory]
    [InlineData(29.9, "refuse")]
    [InlineData(30, "warn")]
    [InlineData(59.9, "warn")]
    [InlineData(60, "ok")]
    public void The_verdict_refuses_below_the_hard_and_warns_below_the_soft_threshold(double freeGb, string verdict) =>
        DiskSpace.Verdict(freeGb, 30, 60).Should().Be(verdict);

    [Fact]
    public void An_unknown_free_space_blocks_nothing() => DiskSpace.Verdict(null, 30, 60).Should().Be("ok");

    [Fact]
    public async Task Lane_create_refuses_below_the_hard_threshold_before_anything_is_written_and_names_the_largest_lanes()
    {
        var (queue, supervisor, store) = CreateQueue();
        Env("ab1-big", ["octo-a"]);
        Env("ab2-small", ["octo-b"]);
        var manager = Manager(queue, supervisor, store, FakeDisk(store, 12.5, new() { ["ab1-big"] = 21.4, ["ab2-small"] = 3 }));

        var create = () => manager.CreateAsync("agent-1", "ab3-new", ["octo-a"], null, null, false, Ct);

        var refused = (await create.Should().ThrowAsync<InvalidOperationException>()).Which.Message;
        refused.Should().StartWith("lane_create refused: 12.5 GiB free").And.Contain("below diskSpace.minFreeGb 30")
            .And.Contain("ab1-big 21.4 GiB").And.Contain("ab2-small 3 GiB").And.Contain("lane_remove(owner, lane)");
        refused.IndexOf("ab1-big", StringComparison.Ordinal).Should().BeLessThan(refused.IndexOf("ab2-small", StringComparison.Ordinal), "largest first");
        _fake.BuildCalls.Should().BeEmpty("nothing ran");
        Directory.Exists(Path.Combine(_checkout.Root, "wt-ab3-new")).Should().BeFalse();
    }

    [Theory]
    [InlineData(true)]
    [InlineData(false)]
    public void A_cloned_package_cache_does_not_count_as_space_lane_remove_frees_and_ranks_the_lanes_by_that(bool clonesShared)
    {
        var (_, _, store) = CreateQueue();
        Env("ab1-cloned", ["octo-a"]);
        Env("ab2-built", ["octo-b"]);
        Directory.CreateDirectory(Path.Combine(_checkout.Root, "wt-ab1-cloned", ".nuget-packages"));
        // ab1: 18 GiB apparent, 17.5 GiB of it the cloned package cache; ab2: 6 GiB of its own build output, no cache.
        var sizes = new Dictionary<string, double> { ["wt-ab1-cloned"] = 18, [".nuget-packages"] = 17.5, ["wt-ab2-built"] = 6 };
        var disk = new DiskSpace(store, _ => (long)(40 * GiB), folder => ((long)(sizes[Path.GetFileName(folder)] * GiB), null)) { ClonedCacheShared = clonesShared };

        var check = disk.Check();

        var cloned = check.LargestLanes.Single(l => l.Lane == "ab1-cloned");
        cloned.SizeGb.Should().Be(18, "sizeGb stays the apparent size");
        cloned.PackageCacheGb.Should().Be(17.5);
        cloned.FreesGb.Should().Be(clonesShared ? 0.5 : 18);
        check.LargestLanes.Select(l => l.Lane).Should().Equal(clonesShared ? ["ab2-built", "ab1-cloned"] : ["ab1-cloned", "ab2-built"]);
        check.Message.Should().Contain("Largest lanes (by the space lane_remove frees)");
        if (clonesShared)
        {
            check.Message.Should().Contain("ab1-cloned 0.5 GiB to free (18 GiB apparent, 17.5 GiB of it the package cache cloned from the base lane)")
                .And.Contain("ab2-built 6 GiB");
        }
    }

    [Fact]
    public void A_refusal_right_after_a_restart_waits_for_the_first_measurements_and_names_the_largest_lanes_with_size()
    {
        var (_, _, store) = CreateQueue();
        Env("ab1-big", ["octo-a"]);
        Env("ab2-small", ["octo-b"]);
        var sizes = new Dictionary<string, double> { ["ab1-big"] = 21.4, ["ab2-small"] = 3 };
        var disk = new DiskSpace(store, _ => (long)(12.5 * GiB), folder =>
        {
            Thread.Sleep(200); // a measurement that is not done when the guard first looks
            return ((long)(sizes[Path.GetFileName(folder).Replace("wt-", "", StringComparison.Ordinal)] * GiB), null);
        }) { MeasureInBackground = true };

        var refused = ((Action)(() => disk.Guard("lane_create"))).Should().Throw<InvalidOperationException>().Which.Message;

        refused.Should().Contain("ab1-big 21.4 GiB").And.Contain("ab2-small 3 GiB").And.NotContain("size not measured yet");
        refused.IndexOf("ab1-big", StringComparison.Ordinal).Should().BeLessThan(refused.IndexOf("ab2-small", StringComparison.Ordinal), "largest first");
    }

    [Fact]
    public async Task Lane_create_runs_between_the_thresholds_and_its_answer_warns()
    {
        var (queue, supervisor, store) = CreateQueue();
        _fake.Build = (_, _, _) =>
        {
            Env("ab1-new", ["octo-a"]);
            return Task.FromResult(FakePwsh.Ok("New-OctoEnvironment", """{"success":true,"name":"ab1-new"}"""));
        };

        var result = await Manager(queue, supervisor, store, FakeDisk(store, 45)).CreateAsync("agent-1", "ab1-new", ["octo-a"], null, null, false, Ct);

        result.Success.Should().BeTrue();
        result.Notes.Should().Contain(n => n.StartsWith("disk: 45 GiB free", StringComparison.Ordinal) && n.Contains("below diskSpace.warnFreeGb 60"));
    }

    [Fact]
    public async Task Lane_create_passes_without_a_note_above_the_soft_threshold()
    {
        var (queue, supervisor, store) = CreateQueue();
        _fake.Build = (_, _, _) =>
        {
            Env("ab1-new", ["octo-a"]);
            return Task.FromResult(FakePwsh.Ok("New-OctoEnvironment", """{"success":true,"name":"ab1-new"}"""));
        };

        var result = await Manager(queue, supervisor, store, FakeDisk(store, 200)).CreateAsync("agent-1", "ab1-new", ["octo-a"], null, null, false, Ct);

        result.Success.Should().BeTrue();
        result.Notes.Should().NotContain(n => n.StartsWith("disk:", StringComparison.Ordinal));
    }

    [Fact]
    public async Task Lane_add_repo_refuses_below_the_hard_threshold_and_adds_nothing()
    {
        var (queue, supervisor, store) = CreateQueue();
        Env("ab1-one", ["octo-a"]);

        var add = () => Manager(queue, supervisor, store, FakeDisk(store, 5)).AddRepoAsync("agent-1", "ab1-one", "octo-b", null, null, false, false, Ct);

        (await add.Should().ThrowAsync<InvalidOperationException>()).Which.Message.Should().StartWith("lane_add_repo refused: 5 GiB free");
        _fake.BuildCalls.Should().NotContain(c => c.StartsWith("Add-OctoEnvironmentRepo", StringComparison.Ordinal));
    }

    [Fact]
    public async Task Lane_build_refuses_below_the_hard_threshold_and_warns_below_the_soft_one()
    {
        var (supervisor, store, state) = CreateSupervisor();
        Env("ab1-one", ["octo-a"]);
        var free = 10.0;
        var disk = new DiskSpace(store, _ => (long)(free * GiB), _ => (GiBytes(2), null));
        var queue = new BuildQueue(store, supervisor, supervisor.Leases.Default, new DevStackPaths(_checkout.StateDirectory), Microsoft.Extensions.Logging.Abstractions.NullLogger<BuildQueue>.Instance,
            _fake, state, null, new BuildQueueOptions { PollInterval = TimeSpan.FromMilliseconds(50), Disk = disk }, () => Task.FromResult(ExternalSnapshot.Empty));

        var refused = () => queue.EnqueueAsync(new BuildRequest { Owner = "agent-1", Kind = BuildKind.Env, Environment = "ab1-one" }, Ct);
        (await refused.Should().ThrowAsync<InvalidOperationException>()).Which.Message.Should().StartWith("lane_build refused: 10 GiB free");
        queue.List().Should().BeEmpty("nothing was queued");

        free = 40;
        var job = await queue.EnqueueAsync(new BuildRequest { Owner = "agent-1", Kind = BuildKind.Env, Environment = "ab1-one" }, Ct);
        job.Notes.Should().Contain(n => n.StartsWith("disk: 40 GiB free", StringComparison.Ordinal));
        await WaitAsync(queue, job.Id);
    }

    [Fact]
    public async Task Lane_list_shows_each_lanes_size_with_its_age_and_the_free_space_of_the_volume()
    {
        var (queue, supervisor, store) = CreateQueue();
        Env("ab1-one", ["octo-a"]);
        var manager = Manager(queue, supervisor, store, FakeDisk(store, 120, new() { ["ab1-one"] = 19.6 }));

        var row = (await manager.ListAsync(null, Ct)).Single();

        row.VolumeFreeGb.Should().Be(120);
        row.Disk!.SizeGb.Should().Be(19.6);
        row.Disk.AgeMinutes.Should().Be(0);
        row.Disk.LastActivity.Should().NotBeNull();
    }

    [Fact]
    public async Task Stack_attention_lists_a_low_disk_and_a_refusing_one_as_stop()
    {
        var (queue, supervisor, store) = CreateQueue();
        Env("ab1-one", ["octo-a"]);

        var warn = await Overview.BuildAsync(supervisor, queue, store, Manager(queue, supervisor, store, FakeDisk(store, 50)));
        warn.Attention.Should().Contain(a => a.Kind == "disk" && a.Level == "caution" && a.Text.Contains("50 GiB free"));

        var refuse = await Overview.BuildAsync(supervisor, queue, store, Manager(queue, supervisor, store, FakeDisk(store, 20)));
        refuse.Attention.Should().Contain(a => a.Kind == "disk" && a.Level == "stop" && a.Text.StartsWith("lane_create, lane_add_repo and lane_build are refused"));

        var fine = await Overview.BuildAsync(supervisor, queue, store, Manager(queue, supervisor, store, FakeDisk(store, 500)));
        fine.Attention.Should().NotContain(a => a.Kind == "disk");
    }

    [Fact]
    public async Task Stack_attention_says_when_docker_is_down_and_when_its_disk_runs_low()
    {
        var (queue, supervisor, store) = CreateQueue();
        var down = new DiskSpace(store, _ => (long)(500 * GiB), _ => (0, null), new DockerVm(store, _ => (1, "Cannot connect to the Docker daemon")));
        var downItems = (await Overview.BuildAsync(supervisor, queue, store, Manager(queue, supervisor, store, down))).Attention;
        downItems.Should().Contain(a => a.Kind == "infra" && a.Level == "stop" && a.Text.StartsWith("Docker engine not reachable"));

        var df = "Filesystem 1024-blocks Used Available Capacity Mounted on\n/dev/vda1 263174212 250000000 10485760 96% /var\n";
        var low = new DiskSpace(store, _ => (long)(500 * GiB), _ => (0, null), new DockerVm(store, args => args switch
        {
            _ when args.StartsWith("info", StringComparison.Ordinal) => (0, """{"NCPU":8,"MemTotal":16745033728}"""),
            _ when args.StartsWith("ps", StringComparison.Ordinal) => (0, "kindest/node:v1.33.1\n"),
            _ => (0, df)
        }));
        var lowItems = (await Overview.BuildAsync(supervisor, queue, store, Manager(queue, supervisor, store, low))).Attention;
        lowItems.Should().Contain(a => a.Kind == "disk" && a.Text.StartsWith("The Docker VM has 10 GiB disk free"));
    }

    [Fact]
    public void The_thresholds_come_from_the_configuration()
    {
        var (_, store, _) = CreateSupervisor();
        store.Load().DiskSpace.Should().BeEquivalentTo(new { MinFreeGb = 30.0, WarnFreeGb = 60.0 });
        ConfigTools.ViewOf(store.ConfigPath, store.Load()).DiskSpace.Should().BeEquivalentTo(new { MinFreeGb = 30.0, WarnFreeGb = 60.0 }, "config_get shows them");
        store.Update(c =>
        {
            c.DiskSpace.MinFreeGb = 100;
            c.DiskSpace.WarnFreeGb = 200;
        });

        new DiskSpace(store, _ => (long)(150 * GiB), _ => (0, null)).Check().Should().BeEquivalentTo(new { Verdict = "warn", MinFreeGb = 100.0, WarnFreeGb = 200.0 });
    }

    [Fact]
    public void A_real_folder_is_measured_without_following_symbolic_links()
    {
        var folder = Path.Combine(_checkout.Root, "measure");
        Directory.CreateDirectory(Path.Combine(folder, "sub"));
        File.WriteAllBytes(Path.Combine(folder, "a.bin"), new byte[1000]);
        File.WriteAllBytes(Path.Combine(folder, "sub", "b.bin"), new byte[500]);
        if (!OperatingSystem.IsWindows())
        {
            Directory.CreateSymbolicLink(Path.Combine(folder, "loop"), _checkout.Root);
        }

        var (bytes, last) = DiskSpace.Measure(folder);

        bytes.Should().Be(1500);
        last.Should().NotBeNull();
    }

    private static long GiBytes(double gb) => (long)(gb * GiB);
}
