using System.ComponentModel;
using Meshmakers.Octo.DevStack.Runtime;
using ModelContextProtocol.Server;

namespace Meshmakers.Octo.DevStack.Tools;

/// <summary>Lanes (octo-tools: feature environments): listed by the daemon, created, changed and removed by the octo-tools cmdlets.</summary>
[McpServerToolType]
public sealed class LaneTools(EnvironmentManager environments, LongOperations? operations = null)
{
    private const string LaneName = "Lane name (lane_list).";

    [McpServerTool(Name = "lane_list", ReadOnly = true)]
    [Description("Lists the lanes - the workspaces of one work item each (octo-tools: feature environments, <rootPath>/wt-<lane> with a manifest): " +
                 "name, work item, base lane, owner, repos with their paths (feature: own branch; consumer: detached at the base commit; a path " +
                 "may lie outside the folder when a worktree was adopted in place) - edit there -, the lane's stack with health and lease (held " +
                 "by 'lane:<name>', with the session that changed it last, lastActivityAt and idleMinutes), queued/running jobs, inSharedStack " +
                 "(the shared stack's services that run the lane's build now, source 'lane:<name>'), disk (the lane folder's size on disk, measured in the " +
                 "background: sizeGb = apparent size, packageCacheGb = its cloned package cache, freesGb = what lane_remove is expected to free, ageMinutes, lastActivity) and volumeFreeGb, caBundlePath (AB#11458: an owner-only PEM file with the system roots plus the lane stack's " +
                 "development certificate, no key - set SSL_CERT_FILE (Python, curl) or NODE_EXTRA_CA_CERTS (Node) to it to reach the lane stack over HTTPS; made at " +
                 "the stack's first start, refreshed by lane_list(lane) while the stack runs, deleted by lane_remove), and a problem when the manifest cannot be used. Without lane it also " +
                 "lists lane folders whose lane is gone but that still hold git checkouts with uncommitted changes or unpushed commits (orphaned=true, " +
                 "problem names them) - push or move that work before such a folder is deleted. " +
                 "With lane: that lane only, plus Get-OctoEnvironment's details (per repo exists, dirty, unpushed, role, path, branch). Pass " +
                 "the name as lane to lane_build, lane_test, stack_*, service_* and job_cancel. Read-only.")]
    public Task<List<EnvironmentRow>> List(
        [Description("One lane, with octo-tools' details per repo.")] string? lane = null,
        CancellationToken cancellationToken = default) =>
        ToolGuard.Run(() => environments.ListAsync(lane, cancellationToken));

    [McpServerTool(Name = "lane_create")]
    [Description("Creates the lane of a work item with octo-tools New-OctoEnvironment: <rootPath>/wt-<lane> with feature worktrees of the given " +
                 "repos on 'branch', its own Octo.User.props (own package cache), a snapshot of the base lane's feed and catalogs, the manifest " +
                 "and its own stack slot; the package cache is filled from a local cache (a note says how much, how and how long). Nothing " +
                 "builds or runs yet. The flow: edit in the paths lane_list shows, lane_build(lane), lane_test(lane, repo), stack_start(lane), " +
                 "verify, lane_remove(lane) after the merge. The name also names the lane's stack (lowercase letters, digits, '-'). A note names " +
                 "libraries outside the lane whose base-lane packages were built from a commit behind their upstream (CS0246/CS1061 in the lane's " +
                 "consumers), with the fix lane_add_repo(role=consumer), and says when that check could not be made. A repo whose global.json " +
                 "pins an SDK the daemon's dotnet lacks gives the lane its own .NET setting (as lane_dotnet) with a known dotnet root that has " +
                 "it, or a note that lane_build refuses until lane_dotnet names one (AB#11814). Refused while " +
                 "the daemon's octo-tools lacks the cmdlet." + ToolGuard.LongCallNote)]
    public Task<object> Create(
        [Description(StackTools.OwnerDescription)] string owner,
        [Description("Lane name (slug), e.g. 'ab8625-enum-null'.")] string lane,
        [Description("Repos to change (feature worktrees), e.g. ['octo-sdk'].")] List<string>? repos = null,
        [Description("Git branch of the feature worktrees, e.g. '<user>/AB#8625_enum-null' (default: the cmdlet's).")] string? branch = null,
        [Description("Work item, e.g. 'AB#8625'.")] string? workItem = null,
        [Description(StackTools.SessionDescription)] string? session = null,
        [Description("Also add the repos affected by the feature repos as consumer worktrees (rebuilt against them).")] bool addAffected = false,
        [Description("Do not fill the lane's package cache from a local cache (filled by default, so the first build downloads nothing; " +
                     "admin_lane_seed_cache does it later).")]
        bool skipPackageCacheSeed = false,
        CancellationToken cancellationToken = default) =>
        ToolGuard.Long(operations, "lane_create", $"lane {lane}", owner, async token =>
        {
            using var caller = StackTools.Caller(session, owner, lane);
            return await environments.CreateAsync(owner, lane, repos ?? [], workItem, branch, addAffected, token, skipPackageCacheSeed);
        }, cancellationToken, new { repos, branch, workItem, addAffected, skipPackageCacheSeed });

    [McpServerTool(Name = "lane_add_repo")]
    [Description("Adds a repo to a lane with octo-tools Add-OctoEnvironmentRepo: 'repo' creates a feature worktree (or a consumer one, detached at " +
                 "the base commit, with role=consumer; addAffected also adds the repos that consume it), 'path' adopts an existing worktree (a " +
                 "flat wt-<lane>-<repo> or <repo>/.claude/worktrees/<name>; inPlace keeps it where it is). role=feature for a repo that is already in the " +
                 "lane as a consumer promotes it (its branch is created and recorded; promoted[] in the answer). While a build or test run of the lane " +
                 "runs or waits, the call waits for it up to 45 s (a note says how long); a job still running then is named in " +
                 "retryAfterJob - nothing was added, call again after job_status(<id>, waitSeconds) ended. Refused while a service of that " +
                 "repo runs in the lane's stack (stop it first). The added repo's obj/project.nuget.cache files are deleted, so the next " +
                 "lane_build restores it against the lane feed. Notes name stale base-lane packages as lane_create does. Build afterwards " +
                 "with lane_build." + ToolGuard.LongCallNote)]
    public Task<object> AddRepo(
        [Description(StackTools.OwnerDescription)] string owner,
        [Description(LaneName)] string lane,
        [Description("Repo to add as a new worktree, e.g. 'octo-sdk'.")] string? repo = null,
        [Description("An existing worktree to adopt instead of repo (absolute, or relative to rootPath).")] string? path = null,
        [Description("'feature' (own branch) or 'consumer' (detached at the base commit); default: the cmdlet's.")] string? role = null,
        [Description("Also add the repos affected by it as consumers.")] bool addAffected = false,
        [Description("With path: adopt the worktree where it is instead of moving it.")] bool inPlace = false,
        [Description(StackTools.SessionDescription)] string? session = null,
        CancellationToken cancellationToken = default) =>
        ToolGuard.Long(operations, "lane_add_repo", $"lane {lane} {repo ?? path}", owner, async token =>
        {
            using var caller = StackTools.Caller(session, owner, lane);
            return await environments.AddRepoAsync(owner, lane, repo, path, role, addAffected, inPlace, token);
        }, cancellationToken, new { repo, path, role, addAffected, inPlace });

    [McpServerTool(Name = "lane_dotnet")]
    [Description("Gives a lane its own .NET SDK (AB#9580), e.g. for a move to a new .NET major while the other lanes stay on the daemon's: " +
                 "dotnetRoot (absolute folder with the dotnet host and sdk/<version>, e.g. '/opt/homebrew/opt/dotnet/libexec') goes first on the " +
                 "PATH of the lane's build steps, test runs and the services of its own repos, with DOTNET_ROOT set to it and the variables that " +
                 "pin MSBuild to another SDK removed; targetFramework (e.g. 'net11.0') is the build output folder those services run from. Each " +
                 "is optional and kept when left out; clear=true goes back to the daemon's SDK and targetFramework. Nothing changes for the base " +
                 "lane, other lanes or the shared stack's other services. Applies from the lane's next build step, test run or service start. " +
                 "Only the lane's owner. lane_list shows the setting (dotnet). lane_create sets it by itself when a repo's global.json pins an " +
                 "SDK the daemon's dotnet lacks; lane_build refuses while neither this root nor the daemon's has a pinned SDK.")]
    public Task<LaneDotnetResult> Dotnet(
        [Description(StackTools.OwnerDescription)] string owner,
        [Description(LaneName)] string lane,
        [Description("Absolute dotnet root with the SDK the lane builds with, e.g. '/opt/homebrew/opt/dotnet/libexec'.")] string? dotnetRoot = null,
        [Description("Target framework of the lane's own build output, e.g. 'net11.0' (default: the config's targetFramework).")] string? targetFramework = null,
        [Description("Remove the lane's setting: back to the daemon's SDK and targetFramework.")] bool clear = false,
        [Description(StackTools.SessionDescription)] string? session = null) =>
        ToolGuard.Run(() =>
        {
            using var caller = StackTools.Caller(session, owner, lane);
            return Task.FromResult(environments.SetDotnet(owner, lane, dotnetRoot, targetFramework, clear));
        });

    [McpServerTool(Name = "lane_sync")]
    [Description("Refreshes a lane's snapshot of the base lane's packages and catalogs with octo-tools Sync-OctoEnvironment (packages the lane " +
                 "built win) - after a library change was merged and built into the base lane. Refused while a range/all build of the base lane " +
                 "runs or waits (it would copy a half-built feed) and while the lane builds. lane_build(syncMain=true) does the same first." + ToolGuard.LongCallNote)]
    public Task<object> Sync(
        [Description(StackTools.OwnerDescription)] string owner,
        [Description(LaneName)] string lane,
        [Description(StackTools.SessionDescription)] string? session = null,
        CancellationToken cancellationToken = default) =>
        ToolGuard.Long(operations, "lane_sync", $"lane {lane}", owner, async token =>
        {
            using var caller = StackTools.Caller(session, owner, lane);
            return await environments.SyncAsync(owner, lane, token);
        }, cancellationToken);

    [McpServerTool(Name = "lane_takeover")]
    [Description("Makes you the owner of a lane another owner and session created (AB#10934). Every changing call on a lane - stack_*, service_*, " +
                 "stack_setup, lane_build, lane_test, lane_sync, lane_add_repo, lane_remove_repo, lane_remove, job_cancel of its jobs - passes only " +
                 "for the lane's recorded owner (the branch lane_create was called with; the session grants nothing), and is refused for anyone " +
                 "else with that owner named. Use this only when that session is gone and your lead handed the lane to you (agent-operating-rules " +
                 "4a.3); a replacement that keeps the lane's branch passes that branch as owner and needs no takeover. The takeover is logged " +
                 "(daemon log, warning) and kept with the lane's record: previous owner and session, yours, the reason and the time. Read-only " +
                 "calls never need it.")]
    public Task<object> TakeOver(
        [Description(StackTools.OwnerDescription)] string owner,
        [Description(LaneName)] string lane,
        [Description("Why you take the lane over and on whose hand-over, e.g. 'Daidalos-2 gone after /reload-plugins; Odin hands the lane over'. Required.")]
        string reason,
        [Description(StackTools.SessionDescription)] string? session = null) =>
        ToolGuard.Run(() =>
        {
            using var caller = StackTools.Caller(session, owner, lane);
            return Task.FromResult<object>(environments.TakeOver(owner, session, lane, reason));
        });

    [McpServerTool(Name = "lane_affected", ReadOnly = true)]
    [Description("Lists the repos a lane's changes reach (octo-tools Get-OctoAffectedRepos: package graph from the csproj files, transitive " +
                 "consumers of the feature repos, the ones on the path to 'target') - candidates for lane_add_repo role=consumer. Read-only.")]
    public Task<EnvironmentCommandResult> Affected(
        [Description(LaneName)] string lane,
        [Description("Only the repos on the path to this repo or service repo, e.g. 'octo-asset-repo-services'.")] string? target = null,
        CancellationToken cancellationToken = default) =>
        ToolGuard.Run(() => environments.AffectedAsync(lane, target, cancellationToken));

    [McpServerTool(Name = "admin_lane_seed_cache")]
    [Description("Admin: fills or tops up the package cache of an existing lane from a local package cache with octo-tools " +
                 "Initialize-OctoEnvironmentPackageCache (clone where the file system can, else copy; local 999.0.0 builds and incomplete packages " +
                 "are left out), so its next build restores without downloading. For lanes created before octo-tools AB#8831, which start with " +
                 "an empty cache; safe to repeat (packages already there are kept). The answer says how many package versions, the size, the " +
                 "method and the time. dryRun=true only reports. Refused while the lane builds or tests." + ToolGuard.LongCallNote)]
    public Task<object> SeedCache(
        [Description(StackTools.OwnerDescription)] string owner,
        [Description(LaneName)] string lane,
        [Description("Only report what would be taken (-WhatIf).")] bool dryRun = false,
        [Description(StackTools.SessionDescription)] string? session = null,
        CancellationToken cancellationToken = default) =>
        ToolGuard.Long(operations, "admin_lane_seed_cache", $"lane {lane}", owner, async token =>
        {
            using var caller = StackTools.Caller(session, owner, lane);
            return await environments.SeedCacheAsync(owner, lane, dryRun, token);
        }, cancellationToken, new { dryRun });

    [McpServerTool(Name = "lane_remove_repo", Destructive = true)]
    [Description("Drops a repo from a lane with octo-tools Remove-OctoEnvironmentRepo - the way back from lane_add_repo, e.g. for a worktree " +
                 "of another lane adopted in place by mistake. An in-place worktree is only dropped from the manifest, its folder is never " +
                 "touched; the lane's own worktree (feature or consumer) is removed with git worktree remove and refused, with nothing changed, " +
                 "while it has uncommitted changes or commits no remote has (commits already merged into origin's default branch do not count; " +
                 "read again right before the removal), while a Claude Code worktree inside it holds such work, or while a process holds files " +
                 "in it. Its feature branch is deleted when it has no commit beyond its base commit, else kept and listed in 'branches'. The " +
                 "repo's packages built in the lane are dropped from its feed and cache and the base lane's copies synced back " +
                 "(data.removed.packagesReset). Refused while a service of that repo runs in the lane's stack (stop it first), a job of the lane " +
                 "runs or waits, or the lane is being removed. Afterwards lane_add_repo can add the repo again." + ToolGuard.LongCallNote)]
    public Task<object> RemoveRepo(
        [Description(StackTools.OwnerDescription)] string owner,
        [Description(LaneName)] string lane,
        [Description("Repo of the lane to drop (exact name or without 'octo-'), e.g. 'octo-cli'.")] string repo,
        [Description(StackTools.SessionDescription)] string? session = null,
        CancellationToken cancellationToken = default) =>
        ToolGuard.Long(operations, "lane_remove_repo", $"lane {lane} {repo}", owner, async token =>
        {
            using var caller = StackTools.Caller(session, owner, lane);
            return await environments.RemoveRepoAsync(owner, lane, repo, token);
        }, cancellationToken);

    [McpServerTool(Name = "lane_remove", Destructive = true)]
    [Description("Removes a lane after its work is merged, leaving nothing behind. While it runs the lane is marked as being removed (lane_list: " +
                 "removing): every changing call on it from any session - stack, build, test, lane_* - is refused. First it checks which processes hold files below the lane " +
                 "folder: the lane stack's own services are stopped, anything else - an MSBuild node a plain `dotnet build` left running, a shell, " +
                 "an IDE, a service of another stack running the lane's build - refuses the removal with that list (pid, name, start time) and how " +
                 "to stop them, and nothing is changed. Then it stops the lane's stack, releases its lease and octo-tools Remove-OctoEnvironment " +
                 "removes the worktrees and the folder (it refuses dirty or unpushed worktrees; there is no force: commit and push, or discard, the " +
                 "work first). Afterwards the daemon drops the lane stack's data: system, tenant and Hangfire databases, RabbitMQ queues and " +
                 "exchanges, CrateDB schemas, the octo-cli installation entry and contexts, the stack's state folder and the lane's secret files; " +
                 "'dataDrop' reports every step. When every step succeeded the stack's slot index is free again; otherwise it stays retired and " +
                 "'leftovers' lists what remains (admin_slot_drop_data tries again). S3 artifacts are not checked, only listed; that blocks nothing. " +
                 "The lane's feature branches (Remove-OctoEnvironment keeps them as local refs in the base lane's checkouts): one without a commit " +
                 "beyond its base commit is deleted, one with commits stays - 'branches' lists each with the reason and the command to delete it " +
                 "after the merge. Git checkouts in the lane folder that are no repository of the lane (a worktree added by hand, a separate clone) are never " +
                 "deleted: one with uncommitted changes or commits no remote has refuses the removal before a worktree or data is removed (the lane " +
                 "stack is stopped by then), naming it and the " +
                 "ways out (push, move it, adopt it with lane_add_repo(path), or keepForeign=true); clean ones are kept and named in a note - except Claude Code worktrees inside the lane's own worktrees " +
                 "(.claude/worktrees), which go with that worktree and are named as removed " +
                 "(data.foreignCheckouts). Refused while a job of the lane runs or waits, or another session holds the lane stack's lease." + ToolGuard.LongCallNote)]
    public Task<object> Remove(
        [Description(StackTools.OwnerDescription)] string owner,
        [Description(LaneName)] string lane,
        [Description(StackTools.SessionDescription)] string? session = null,
        [Description("true: keep the lane stack's data; its slot index stays retired (no new stack finds the data) until admin_slot_drop_data drops it. The lane's secret files go all the same (a failed deletion is listed in leftovers).")]
        bool keepData = false,
        [Description("true: keep every feature branch of the lane, also the ones without commits (they are listed in 'branches').")]
        bool keepBranches = false,
        [Description("true: remove the lane although its folder holds foreign checkouts with uncommitted or unpushed work; they stay and " +
                     ".octo/KEPT-UNPUSHED-WORK in the kept folder names them (lane_list shows such folders).")]
        bool keepForeign = false,
        CancellationToken cancellationToken = default) =>
        ToolGuard.Long(operations, "lane_remove", $"lane {lane}", owner, async token =>
        {
            using var caller = StackTools.Caller(session, owner, lane);
            return await environments.RemoveAsync(owner, lane, keepData, token, keepBranches, keepForeign);
        }, cancellationToken, new { keepData, keepBranches, keepForeign });
}
