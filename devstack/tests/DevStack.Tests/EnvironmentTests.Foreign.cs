using System.Text.Json.Nodes;
using FluentAssertions;
using Meshmakers.Octo.DevStack.Runtime;
using Meshmakers.Octo.DevStack.Ui;

namespace Meshmakers.Octo.DevStack.Tests;

/// <summary>
///     lane_remove passes keepForeign and names the foreign checkouts it kept; lane_list and stack_attention show lane
///     folders without a lane that still hold work no remote has. lane_remove_repo drops a repo from a lane.
/// </summary>
public sealed partial class EnvironmentTests
{
    private static readonly string RemoveRepoParams = FakePwsh.EnvironmentParams
        .Replace("\"Sync-OctoEnvironment\":", "\"Remove-OctoEnvironmentRepo\":[\"env\",\"repo\",\"Json\"],\"Sync-OctoEnvironment\":")
        .Replace("\"Remove-OctoEnvironment\":[\"env\",", "\"Remove-OctoEnvironment\":[\"env\",\"keepForeign\",");

    [Fact]
    public async Task Lane_remove_repo_calls_the_cmdlet_and_says_how_to_add_the_repo_again()
    {
        _fake.Capabilities = RemoveRepoParams;
        var (queue, supervisor, store) = CreateQueue();
        Env("ab1-one", ["octo-a", "octo-b"]);
        _fake.Build = (_, _, _) => Task.FromResult(FakePwsh.Ok("Remove-OctoEnvironmentRepo",
            """{"success":true,"removed":{"name":"octo-b","role":"consumer","path":"/x/octo-b","inPlace":true,"worktreeRemoved":false,"branch":null}}"""));

        var result = await Manager(queue, supervisor, store).RemoveRepoAsync("agent-1", "ab1-one", "b", Ct);

        result.Success.Should().BeTrue();
        _fake.BuildCalls.Single().Should().Be("Remove-OctoEnvironmentRepo -env 'ab1-one' -repo 'octo-b' -Json", "the name without octo- resolves to the manifest's");
        result.Notes.Should().Contain(n => n.Contains("in-place worktree /x/octo-b was not touched"))
            .And.Contain(n => n.Contains("lane_add_repo(owner, lane=\"ab1-one\", repo=\"octo-b\")"));
    }

    [Fact]
    public async Task Lane_remove_repo_refuses_an_unknown_repo_and_an_octo_tools_without_the_cmdlet()
    {
        _fake.Capabilities = RemoveRepoParams;
        var (queue, supervisor, store) = CreateQueue();
        Env("ab1-one", ["octo-a"]);
        var manager = Manager(queue, supervisor, store);

        var unknown = () => manager.RemoveRepoAsync("agent-1", "ab1-one", "octo-zzz", Ct);
        (await unknown.Should().ThrowAsync<InvalidOperationException>()).Which.Message.Should().Contain("octo-zzz is no repository of lane 'ab1-one'");

        _fake.Capabilities = FakePwsh.EnvironmentParams;
        var (oldQueue, oldSupervisor, oldStore) = CreateQueue();
        var old = () => Manager(oldQueue, oldSupervisor, oldStore).RemoveRepoAsync("agent-1", "ab1-one", "octo-a", Ct);
        (await old.Should().ThrowAsync<InvalidOperationException>()).Which.Message.Should().StartWith("lane_remove_repo needs the cmdlet Remove-OctoEnvironmentRepo");
        _fake.BuildCalls.Should().BeEmpty();
    }

    [Fact]
    public async Task Lane_remove_passes_keepForeign_and_names_the_kept_checkouts_with_the_marker()
    {
        _fake.Capabilities = RemoveRepoParams;
        var (queue, supervisor, store) = CreateQueue();
        var folder = Env("ab1-one", ["octo-a"]);
        _fake.Build = (_, _, _) =>
        {
            // As the cmdlet with -keepForeign: the lane's own items go, the foreign checkout and the marker stay.
            Directory.Delete(Path.Combine(folder, "octo-a"), true);
            File.Delete(Meshmakers.Octo.DevStack.Discovery.EnvironmentDiscovery.ManifestPath(folder));
            // Built with JsonObject, not string interpolation: a Windows temp path holds backslashes that are no valid JSON escapes.
            var answer = new JsonObject
            {
                ["success"] = true,
                ["leftOver"] = new JsonArray(),
                ["foreignCheckouts"] = new JsonArray(new JsonObject
                {
                    ["path"] = $"{folder}/octo-x", ["kind"] = "worktree", ["dirty"] = false, ["unpushed"] = 3
                }),
                ["keptUnpushedMarker"] = $"{folder}/.octo/KEPT-UNPUSHED-WORK"
            };
            return Task.FromResult(FakePwsh.Ok("Remove-OctoEnvironment", answer.ToJsonString()));
        };

        var result = await Manager(queue, supervisor, store).RemoveAsync("agent-1", "ab1-one", false, Ct, keepForeign: true);

        result.Success.Should().BeTrue();
        _fake.BuildCalls.Should().Contain(c => c.StartsWith("Remove-OctoEnvironment -env 'ab1-one' -keepForeign -Json", StringComparison.Ordinal));
        result.Notes.Should().Contain(n => n.Contains($"{folder}/octo-x (worktree, 3 unpushed commit(s))") && n.Contains("KEPT-UNPUSHED-WORK names the unpushed work"));
    }

    [Fact]
    public async Task Lane_remove_never_runs_at_the_same_time_as_lane_remove_repo_or_lane_add_repo()
    {
        _fake.Capabilities = RemoveRepoParams;
        var (queue, supervisor, store) = CreateQueue();
        Env("ab1-one", ["octo-a", "octo-b"]);
        var manager = Manager(queue, supervisor, store);

        using (supervisor.Changes.Begin("ab1-one", "lane_remove_repo", "agent-2"))
        {
            var remove = () => manager.RemoveAsync("agent-1", "ab1-one", false, Ct);
            (await remove.Should().ThrowAsync<InvalidOperationException>()).Which.Message.Should().Contain("lane_remove_repo of 'agent-2' runs");
        }

        using (supervisor.Removals.Begin("ab1-one", "agent-2", null))
        {
            var removeRepo = () => manager.RemoveRepoAsync("agent-1", "ab1-one", "octo-b", Ct);
            await removeRepo.Should().ThrowAsync<InvalidOperationException>();

            // lane_add_repo would write the manifest the removal deletes: it is refused the same way.
            var addRepo = () => manager.AddRepoAsync("agent-1", "ab1-one", "octo-c", null, null, false, false, Ct);
            (await addRepo.Should().ThrowAsync<InvalidOperationException>()).Which.Message.Should().Contain("is being removed by 'agent-2'");
        }

        using (supervisor.Changes.Begin("ab1-one", "lane_add_repo", "agent-2"))
        {
            var remove = () => manager.RemoveAsync("agent-1", "ab1-one", false, Ct);
            (await remove.Should().ThrowAsync<InvalidOperationException>()).Which.Message.Should().Contain("lane_add_repo of 'agent-2' runs");
        }

        _fake.BuildCalls.Should().BeEmpty("no cmdlet ran");
    }

    [Fact]
    public async Task Lane_remove_refuses_keepForeign_with_an_octo_tools_without_it()
    {
        var (queue, supervisor, store) = CreateQueue();
        Env("ab1-one", ["octo-a"]);

        var remove = () => Manager(queue, supervisor, store).RemoveAsync("agent-1", "ab1-one", false, Ct, keepForeign: true);

        (await remove.Should().ThrowAsync<InvalidOperationException>()).Which.Message.Should().StartWith("lane_remove keepForeign needs Remove-OctoEnvironment -keepForeign");
    }

    [Fact]
    public void The_foreign_note_is_left_out_when_there_is_nothing_foreign()
    {
        EnvironmentManager.ForeignNote(JsonNode.Parse("""{"foreignCheckouts":[]}"""), "/x").Should().BeNull();
        EnvironmentManager.ForeignNote(JsonNode.Parse("""{"foreignCheckouts":[{"path":"/x/c","kind":"clone","dirty":false,"unpushed":0}]}"""), "/x")
            .Should().Contain("/x/c (clone)").And.Contain("Delete the folder once you no longer need them");
    }

    [Fact]
    public void A_clean_nested_checkout_is_named_as_removed_with_the_lane_worktree_not_as_kept()
    {
        var note = EnvironmentManager.ForeignNote(JsonNode.Parse(
            """{"foreignCheckouts":[{"path":"/x/octo-a/.claude/worktrees/w1","kind":"worktree","dirty":false,"unpushed":0,"nested":true}]}"""), "/x");

        note.Should().StartWith("Removed with the lane's worktrees").And.Contain("/x/octo-a/.claude/worktrees/w1 (worktree)")
            .And.NotContain("Kept in", "git worktree remove of the lane's worktree deletes what lies inside it");

        var mixed = EnvironmentManager.ForeignNote(JsonNode.Parse(
            """{"foreignCheckouts":[{"path":"/x/c","kind":"clone","dirty":false,"unpushed":0},{"path":"/x/octo-a/.claude/worktrees/w1","kind":"worktree","nested":true}]}"""), "/x");
        mixed.Should().Contain("Kept in /x (no repository of the lane, never deleted): /x/c (clone).")
            .And.Contain("Removed with the lane's worktrees (inside them, clean and pushed, nothing lost; their branches stay): /x/octo-a/.claude/worktrees/w1 (worktree).");
    }

    [Fact]
    public async Task Lane_remove_repo_names_a_failed_package_sync_and_never_promises_to_keep_the_branch()
    {
        _fake.Capabilities = RemoveRepoParams;
        var (queue, supervisor, store) = CreateQueue();
        Env("ab1-one", ["octo-a", "octo-b"]);
        _fake.Build = (_, _, _) => Task.FromResult(FakePwsh.Ok("Remove-OctoEnvironmentRepo",
            """{"success":true,"removed":{"name":"octo-b","role":"feature","path":"/x/octo-b","inPlace":false,"worktreeRemoved":true,"branch":"dev/b","syncError":"the base lane's packages could not be copied back (disk full); run Sync-OctoEnvironment -env ab1-one"}}"""));

        var result = await Manager(queue, supervisor, store).RemoveRepoAsync("agent-1", "ab1-one", "octo-b", Ct);

        result.Success.Should().BeTrue();
        result.Notes.Should().Contain("Removed octo-b's worktree from lane 'ab1-one'.")
            .And.Contain(n => n.Contains("could not be copied back (disk full); run Sync-OctoEnvironment -env ab1-one"))
            .And.NotContain(n => n.Contains("is kept"), "whether the branch stays is decided by the branch clean-up and said in its own note");
    }

    [Fact]
    public async Task A_lane_remove_refused_by_a_running_lane_change_leaves_no_removal_mark_behind()
    {
        _fake.Capabilities = RemoveRepoParams;
        var (queue, supervisor, store) = CreateQueue();
        Env("ab1-one", ["octo-a", "octo-b"]);
        var manager = Manager(queue, supervisor, store);

        using (supervisor.Changes.Begin("ab1-one", "lane_remove_repo", "agent-2"))
        {
            var remove = () => manager.RemoveAsync("agent-1", "ab1-one", false, Ct);
            await remove.Should().ThrowAsync<InvalidOperationException>();
        }

        // the refused removal leaves no mark behind: lane_remove_repo runs afterwards.
        _fake.Build = (_, _, _) => Task.FromResult(FakePwsh.Ok("Remove-OctoEnvironmentRepo",
            """{"success":true,"removed":{"name":"octo-b","role":"consumer","path":"/x/octo-b","inPlace":true,"worktreeRemoved":false,"branch":null}}"""));
        (await manager.RemoveRepoAsync("agent-1", "ab1-one", "octo-b", Ct)).Success.Should().BeTrue();
    }

    [Fact]
    public async Task Lane_list_and_stack_attention_show_a_lane_folder_without_a_lane_that_holds_unpushed_work()
    {
        var (queue, supervisor, store) = CreateQueue();
        Env("ab1-one", ["octo-a"]);
        // A removed lane's folder: a clone with a commit no remote has, and a pushed clone that is no concern.
        var orphan = Path.Combine(_checkout.Root, "wt-ab9-gone");
        var unpushed = InitRepo(Path.Combine(orphan, "octo-x"));
        var origin = InitRepo(Path.Combine(_checkout.Root, "origin-y"));
        _checkout.Git(_checkout.Root, "clone", "-q", origin, Path.Combine(orphan, "octo-y"));
        // A flat worktree wt-<lane>-<repo> is a checkout itself, no lane folder.
        InitRepo(Path.Combine(_checkout.Root, "wt-ab8-flat-octo-z"));
        var manager = new EnvironmentManager(store, supervisor, queue, _fake, new SlotDataCleanup(store, supervisor, _data.Stores), inventory: _ => _inventory,
            orphans: new OrphanedLaneFolders());

        var rows = await manager.ListAsync(null, Ct);

        var row = rows.Single(r => r.Orphaned);
        row.Name.Should().Be("ab9-gone");
        row.Path.Should().Be(orphan);
        row.Problem.Should().Contain(unpushed).And.Contain("unpushed commit(s)").And.NotContain("octo-y").And.Contain("Push or move that work");
        rows.Should().Contain(r => r.Name == "ab1-one" && !r.Orphaned);

        var overview = await Overview.BuildAsync(supervisor, queue, store, manager);
        overview.Attention.Should().Contain(a => a.Kind == "lane" && a.Level == "caution" && a.Text.StartsWith($"Lane folder {orphan}"));
        overview.Attention.Should().NotContain(a => a.Level == "stop" && a.Text.Contains("ab9-gone"), "a folder without a lane has no stack row");
    }

    /// <summary>A git repository with one commit and no remote at <paramref name="path"/>.</summary>
    private string InitRepo(string path)
    {
        Directory.CreateDirectory(path);
        File.WriteAllText(Path.Combine(path, "a.txt"), "a");
        _checkout.Git(path, "init", "-q", "-b", "main");
        _checkout.Git(path, "add", "-A");
        _checkout.Git(path, "commit", "-q", "-m", "init");
        return path;
    }

    [Fact]
    public async Task A_kept_marker_lists_the_folder_even_after_its_work_was_pushed()
    {
        var root = Path.Combine(_checkout.Root, "marker-root");
        Directory.CreateDirectory(Path.Combine(root, "wt-ab7-kept", ".octo"));
        File.WriteAllText(Path.Combine(root, "wt-ab7-kept", ".octo", OrphanedLaneFolders.KeptMarkerFile), "x");
        var (_, store, _) = CreateSupervisor();
        var config = store.Load();
        config.RootPath = root;

        var found = await new OrphanedLaneFolders().FindAsync(config);

        found.Should().ContainSingle().Which.Should().Match<OrphanedLaneFolder>(f => f.KeptMarker && f.Checkouts.Count == 0);
        OrphanedLaneFolders.Problem(found[0]).Should().Contain("KEPT-UNPUSHED-WORK");
    }
}
