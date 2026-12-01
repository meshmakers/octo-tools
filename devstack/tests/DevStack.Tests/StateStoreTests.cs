using FluentAssertions;
using Meshmakers.Octo.DevStack.Common;
using Meshmakers.Octo.DevStack.Runtime;

namespace Meshmakers.Octo.DevStack.Tests;

/// <summary>
///     Two StateStore objects on one state folder (the restart tests build a second BuildQueue on the same folder) write
///     the same state file. Each write has a temporary file of its own, so neither moves the other's away, and the last
///     replace wins.
/// </summary>
public class StateStoreTests
{
    [Fact]
    public void A_write_of_another_store_between_temp_file_and_replace_does_not_take_the_temp_file_away()
    {
        using var checkout = new TestCheckout();
        var paths = new DevStackPaths(checkout.StateDirectory);
        var other = new StateStore(paths);
        string? interrupted = null;
        var first = new StateStore(paths)
        {
            // The other store writes the whole file exactly while this write's temporary file waits for its replace.
            BeforeReplace = temp =>
            {
                interrupted = temp;
                other.SaveSlotIndex("other", 2);
            }
        };

        var write = () => first.SaveSlotIndex("first", 1);

        write.Should().NotThrow("the other store's write must not move this write's temporary file away");
        interrupted.Should().NotBeNull("the other store wrote in the middle of this write");
        new StateStore(paths).Load().SlotIndices.Should().BeEquivalentTo(new Dictionary<string, int> { ["first"] = 1 },
            "the last replace wins: this write came in after the other store's");
        Directory.GetFiles(paths.StateDirectory, "*.tmp").Should().BeEmpty("no write leaves a temporary file behind");
    }

    [Fact]
    public async Task Two_stores_on_one_state_folder_write_in_parallel_without_a_failure_and_the_file_stays_whole()
    {
        using var checkout = new TestCheckout();
        var paths = new DevStackPaths(checkout.StateDirectory);
        var stores = new[] { new StateStore(paths), new StateStore(paths) };
        const int writes = 300;
        using var start = new Barrier(stores.Length);

        var writers = stores.Select((store, n) => Task.Run(() =>
        {
            start.SignalAndWait(TestContext.Current.CancellationToken);
            for (var i = 1; i <= writes; i++)
            {
                store.SaveSlotIndex($"store{n}", i);
            }
        }, TestContext.Current.CancellationToken)).ToArray();

        await Task.WhenAll(writers);

        // Each store writes its whole state, so the file holds the last write of one of them - never a broken file.
        var indices = new StateStore(paths).Load().SlotIndices;
        indices.Should().ContainSingle().Which.Value.Should().Be(writes);
        File.Exists(paths.StateFile + ".corrupt").Should().BeFalse();
        Directory.GetFiles(paths.StateDirectory, "*.tmp").Should().BeEmpty();
    }

    [Fact]
    public void A_failed_write_leaves_no_temporary_file_and_keeps_the_last_good_file()
    {
        using var checkout = new TestCheckout();
        var file = Path.Combine(checkout.Root, "job.json");
        SharedFile.WriteAllText(file, "good");

        var failing = () => SharedFile.Write(file, temp =>
        {
            File.WriteAllText(temp, "half");
            throw new IOException("disk full");
        });

        failing.Should().Throw<IOException>();
        SharedFile.ReadAllText(file).Should().Be("good");
        Directory.GetFiles(checkout.Root, "*.tmp").Should().BeEmpty();
        SharedFile.TempFor(file).Should().NotBe(SharedFile.TempFor(file), "every write has a temporary name of its own");
    }

    [Fact]
    public void A_temporary_file_that_cannot_be_deleted_does_not_hide_the_error_of_the_write()
    {
        using var checkout = new TestCheckout();
        var file = Path.Combine(checkout.Root, "job.json");
        SharedFile.WriteAllText(file, "good");
        string? left = null;

        // A directory in place of the temporary file: File.Delete refuses it on every platform, as Windows refuses a
        // temporary file the failed write still holds open.
        var failing = () => SharedFile.Write(file, temp =>
        {
            left = temp;
            Directory.CreateDirectory(temp);
            throw new InvalidOperationException("the write failed");
        });

        failing.Should().Throw<InvalidOperationException>().WithMessage("the write failed");
        SharedFile.ReadAllText(file).Should().Be("good");
        Directory.Exists(left).Should().BeTrue("what cannot be deleted stays for the start's clean-up");
        Directory.Delete(left!);
    }

    [Fact]
    public void The_start_removes_only_old_temporary_files_of_a_crashed_writer()
    {
        using var checkout = new TestCheckout();
        var paths = new DevStackPaths(checkout.StateDirectory);
        var old = DateTime.UtcNow - StateStore.StaleTempAge - TimeSpan.FromMinutes(1);

        string Temp(string file, bool stale)
        {
            var temp = SharedFile.TempFor(file);
            File.WriteAllText(temp, "{}");
            if (stale)
            {
                File.SetLastWriteTimeUtc(temp, old);
            }

            return temp;
        }

        var crashedState = Temp(paths.StateFile, stale: true);
        var crashedJob = Temp(Path.Combine(paths.BuildLogDirectory, "b1-120000.job.json"), stale: true);
        var liveWrite = Temp(paths.StateFile, stale: false);
        var foreign = Path.Combine(paths.StateDirectory, "notes.tmp");
        var foreignDotted = Path.Combine(paths.StateDirectory, "state.json.backup.tmp");
        foreach (var file in new[] { foreign, foreignDotted })
        {
            File.WriteAllText(file, "x");
            File.SetLastWriteTimeUtc(file, old);
        }

        new StateStore(paths).RemoveStaleTemps().Should().Be(2);

        File.Exists(crashedState).Should().BeFalse();
        File.Exists(crashedJob).Should().BeFalse();
        File.Exists(liveWrite).Should().BeTrue("a temporary file younger than the limit may belong to a live writer");
        File.Exists(foreign).Should().BeTrue("only the names of SharedFile writes are removed");
        File.Exists(foreignDotted).Should().BeTrue();
    }
}
