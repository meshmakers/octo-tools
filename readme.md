OctoMesh is a powerful tool designed to seamlessly transform raw data into meaningful information, all while ensuring that the data is imbued with the context it needs to be truly insightful. Whether you're working with structured data, unstructured data, or anything in between, OctoMesh empowers you to harness the full potential of your data.

This repository contains tools to simplify the development and deployment of OctoMesh. It includes a PowerShell profile to simplify the development process and a set of scripts to manage the local infrastructure. **kind (`Install-OctoKubernetes`) is the only supported local infrastructure.** The docker-compose scripts (`Install-/Start-/Stop-/Uninstall-OctoInfrastructure`, `Backup-/Restore-OctoInfrastructure`) are deprecated and will be removed on 2026-12-31; see `kubernetes/README.md`, section "Migrating from docker-compose".

# Getting started

The complete documentation of OctoMesh is available at https://docs.meshmakers.cloud.

# Configuration

Some of the tooling needs values that are environment-specific (the OctoMesh
installations you want to talk to, your container registry, your Rancher /
Vault / Semaphore endpoints, your Telerik Kendo UI license). Those don't live
in this repo — they live in a per-developer config file outside of git.

1. **Create the config directory** and copy the example file there:

   ```bash
   mkdir -p ~/.config/octo-tools
   cp installations.example.json ~/.config/octo-tools/installations.json
   ```

   You can put the file somewhere else and point `OCTO_TOOLS_CONFIG` at it.

2. **Edit it** for your environment. See
   [`docs/installations-config.md`](docs/installations-config.md) for the
   schema reference. The minimum useful content is one `installations[]`
   entry — `local` (which the example provides) is enough for an
   all-on-localhost dev loop.

3. **Add a private profile** for anything that doesn't belong in a checked-in
   config (in particular: your Telerik Kendo UI license, your Rancher API
   token):

   * macOS: `~/.config/powershell/Microsoft.PowerShell_profile_private.ps1`
   * Linux and Windows: `~/.pwsh/profile.ps1`

   Typical content:

   ```powershell
   $env:TELERIK_LICENSE   = "<your Kendo UI license JWT — see https://www.telerik.com/account/your-licenses>"
   $env:RANCHER_API_TOKEN = "token-xxxxx:secret"
   ```

   `modules/profile.ps1` sources this file at the end of its bootstrap, so
   anything set here wins over the config-file defaults.

4. **Codex role shortcuts (optional).** When an `octo-claude-pm` checkout sits
   beside `octo-tools` (`octo-claude-pm/`, `main/octo-claude-pm/` or
   `branches/main/octo-claude-pm/` below the root folder), `modules/profile.ps1`
   imports its `scripts/CodexRoles.psm1` - the first path that exists wins - and
   the session gets the Codex role commands that module exports. Without such a
   checkout the profile loads as before.

# Fast local loop (partial DebugL rebuilds)

`Invoke-BuildAll -configuration DebugL` is the full reset: it wipes `<lane>/nuget`, deletes the
`meshmakers.*/999.0.0` folders of every package cache the lane restores into (isolated lane, i.e. `Octo.User.props` declares `RestorePackagesPath`: `<lane>/.nuget-packages` only; a legacy lane without it - main before `Initialize-OctoLaneUserProps -branch branches/main -AddRestorePackagesPath` - the global cache `NUGET_PACKAGES` / `~/.nuget/packages`, plus `<lane>/.nuget-packages` when `-laneIsolation Off` meets a `RestorePackagesPath`; never the whole cache), forces a restore and builds every solution
including its tests. For day-to-day work on a library in the chain (e.g. the construction-kit engine) use
`Invoke-BuildRange`, which rebuilds only a slice of the same build order:

```powershell
# 1. See what would happen (repositories, src/ projects, global-cache folders to purge, running services)
Invoke-BuildRange -branch main -from octo-construction-kit-engine -to octo-common-services `
    -include octo-asset-repo-services,octo-identity-services -WhatIf

# 2. Stop the local services (their bin/DebugL output is overwritten), build, start again
Stop-Octo -branch main
Invoke-BuildRange -branch main -from octo-construction-kit-engine -to octo-common-services `
    -include octo-asset-repo-services,octo-identity-services
Start-Octo -branch main -configuration DebugL -nonInteractive $true

# 3. Before handing the change to others: also compile the test projects (they are not run)
Invoke-BuildRange -branch main -from octo-construction-kit-engine -to octo-common-services `
    -include octo-asset-repo-services,octo-identity-services -verifyTests
```

> **Test projects are not compiled by a plain range run.** Only `src/` projects are built, so a test
> project that no longer compiles against the rebuilt packages stays invisible until CI. Use
> `-verifyTests` (src first, then every project outside `src/` is compiled, nothing is run) or
> `-includeTests` (whole solutions in one build) before every hand-off; a plain run prints this
> reminder at the end and reports `testsCompiled: false` / `hint` in `-Json`.

Per repository, in build order:

0. (DebugL) `Sync-OctoCkIntermediateVersions` brings the private catalog's intermediate versions of the
   repository's ckLanguage 2 CK models into `<lane>/.octo/local-catalog`, so the CK compile gate does not fail with
   `OCTO-CK203` (see "CK intermediate versions" below). `-skipCkSync` turns it off.
1. `dotnet build -c DebugL -nodeReuse:false` of the solution's `src/` projects only (a temporary
   `.slnf` in the temp folder; `-includeTests` builds the whole solution, `-verifyTests` compiles
   the projects outside `src/` right after with a second `.slnf`). There is no forced restore: the
   implicit restore only re-extracts the packages that were purged.
2. `Copy-NuGetPackages -onlyChanged` copies every package of the repository that `<checkout>/nuget`
   lacks or holds in an older, different version (SHA-512 compare). Pack is incremental, so this also
   catches a package written by an earlier, interrupted run (e.g. a `-verifyTests` failure) or by an IDE
   build. Orphaned nupkgs of removed projects (a `bin/DebugL` whose project folder has no project file
   any more, e.g. `Sdk.Common.Web` in `octo-sdk` after it moved to `octo-communication-sdk`) and
   packages older than the `nuget/` copy are left alone.
3. Exactly those packages are purged from `<cache>/<id>/999.0.0`, so the next repository restores
   them fresh from `<checkout>/nuget`. Nothing else in the cache and nothing else in
   `<checkout>/nuget` is touched.

**Lanes (main, feature environments).** `Invoke-BuildRange` uses the same lane isolation as `Invoke-BuildAll`
(`Get-OctoLaneBuildSettings`, `-laneIsolation Auto|On|Off`). A lane is isolated exactly when its
`<lane>/Octo.User.props` declares `<RestorePackagesPath>` - every feature environment does, and main does after a
one-time `Initialize-OctoLaneUserProps -branch branches/main -AddRestorePackagesPath` (adds the line, keeps the rest
of the file, writes `Octo.User.props.bak`). The user-level `NuGet.Config` plays no role. An isolated lane builds with
`NUGET_PACKAGES=<lane>/.nuget-packages` and `MSBUILDDISABLENODEREUSE=1`; in DebugL, repos whose
`Directory.Build.props` declares no `<RestoreSources>` also get `RestoreSources=<lane>/nuget;nuget.org` for their
build. The environment is restored afterwards. The package cache that is purged and checked for stale packages
follows the lane: `<lane>/.nuget-packages` for an isolated lane; for a legacy lane (no `RestorePackagesPath`) the
global cache (`NUGET_PACKAGES` or `~/.nuget/packages`). `-WhatIf` prints the lane, its environment, the caches and
the per-repo `RestoreSources`.

**Single repositories: `Invoke-Build` / `Invoke-Publish`.** They apply the same isolation to one repository: the lane
is the nearest folder above `-repositoryPath` that holds an `Octo.User.props` (`Find-OctoLaneRoot`). A relative
`-repositoryPath` (the default is `.\`) follows the **PowerShell location** (`Set-Location`, `$PWD`), not the folder
pwsh was started in: `Set-Location wt-<env>/<repo>; Invoke-Build -repositoryPath . -configuration DebugL` builds in
the environment, also in a pwsh started in `branches/main`. The path is resolved once, before the lane is chosen;
`-DryRun -Json` shows the resolved `repositoryPath` and `laneRoot`. Should the repository not lie under the lane root
that was found, the build refuses before `dotnet` starts and names both paths.

**Private feeds for library worktrees.** `-repoPaths @{ 'octo-construction-kit-engine' = '<absolute worktree folder>' }`
builds that repository from the given folder (e.g. a git worktree) instead of `<checkout>/<repo>`, at the same
position in the build order; the folder must exist and contain a `.sln`/`.slnx` or a `src/` folder.
`-feedPath <dir>` (DebugL) copies the built packages into `<dir>` instead of `<checkout>/nuget` and purges no
package cache; the caller provides the isolation (`NUGET_PACKAGES`, `RestoreSources` in its environment - the
run does not override them). `-WhatIf` shows both, `-Json` reports `feedPath` / `repoPaths`.

**Progress events.** `-EventsFile <file>` (also on `Invoke-Build` and `Invoke-BuildAll`) appends one JSON line per
event while the run is going: `plan`, per repository `repoStart` / `phase` / `repoDone`, and a closing `done`
(also when the run refuses or throws). The contract is in [docs/json-output.md](docs/json-output.md).

It stops at the first failing repository (fail fast, prints the repository name and the error lines
of its `Invoke-Build.log`) and prints per-repository timings at the end (`-Json` for a
machine-readable result). It refuses to start while processes run out of a repository in the range
(`Start-Octo` services); pass `-stopServices` to send `Stop-Octo` and wait, or
`-ignoreRunningServices` to build anyway. It never kills dotnet processes. Known gap on Windows: the
process list there has no working directory and Start-Octo starts services as `dotnet <Name>.dll`
(relative path), so running services are not detected - stop them with `Stop-Octo` first, otherwise the
build fails on locked files.

| Parameter | Meaning |
|-----------|---------|
| `-from` / `-to` | First / last repository of the range (inclusive; `-to` defaults to `-from`). Exact name, name without `octo-`, or a unique substring. |
| `-include` / `-exclude` | Add repositories outside the range (kept at their build-order position) / skip repositories inside it. |
| `-includeTests` | Build the whole solution instead of `src/` only. |
| `-verifyTests` | After each repo's `src/` build, compile its projects outside `src/` (tests, samples) without running them; fails fast with `failedStep: tests`. Extra `tests` timing column. Ignored with `-includeTests`. |
| `-laneIsolation` | `Auto` (default) / `On` / `Off`, as for `Invoke-BuildAll`. |
| `-excludeFrontend` | Default `$true`; frontends produce no NuGet packages. |
| `-configuration` | Default `DebugL`. Copy and purge only run for DebugL. |
| `-msbuildProperties` | Extra MSBuild global properties (`-p:Name=Value`) for the `dotnet build` of **every** repository in the run. Global properties override values set in project files. `Invoke-BuildAll` and `Invoke-Build` accept the same parameter. Not applied to `build.ps1` / frontend / zenon builds (warning). Do **not** use it for `OctoPublishCkModel`: that stops every CK model of the run from being published into the local catalog, so downstream CK compiles see stale models (a warning is printed when `OctoPublishCkModel=false` applies to more than one repository). |
| `-msbuildPropertiesPerRepo` | Properties for single repositories (overriding `-msbuildProperties`; a key outside the selected range is warned about, add it with `-include`), e.g. `@{ 'octo-identity-services' = @{ OctoPublishCkModel = 'false' } }` to keep only identity's CK model out of the shared local catalog. Also on `Invoke-BuildAll`. |
| `-purgeStaleCache` | Purge global-cache `999.0.0` folders whose recorded SHA-512 differs from `<checkout>/nuget` before the first build (see below). Without it they are only reported. |
| `-skipCkSync` | Skip the CK intermediate-version sync before each repository (also on `Invoke-BuildAll`). |
| `-WhatIf` / `-Json` | Print the plan only / emit one JSON document (early exits emit `success: false` and set `$LASTEXITCODE` to 1). |

The build order (`mm-*` -> pinned `octo-*` -> remaining `octo-*` alphabetically) lives in
`modules/OctoBuildOrder.psm1` (`Get-OctoBuildOrder`) and is shared with `Invoke-BuildAll`.
`Get-OctoBuildOrder -branchRootPath <checkout> | Format-Table Name, Group` shows it. Developer tool
repositories are never part of it, by one rule (`$script:OctoToolRepoPatterns`): `octo-tools` (with the
octo-devstack daemon in `devstack/`), a leftover clone of the retired `octo-devstack` repository and the Claude Code
plugin repositories `octo-claude-*` (`octo-claude-pm`,
`octo-claude-skills`, `octo-claude-meshify`), whether they are lane folders or `-additionalRepos`.

`Copy-AllNuGetPackages -branch main` (also used by `Sync-NuGetPackages`) copies the newest file per
package when several repositories contain the same `Meshmakers.*.999.0.0.nupkg` (e.g. a stale
`Sdk.Common.Web` in `octo-sdk/bin` after the project moved to `octo-communication-sdk`), warns about
such duplicates and never replaces a newer package already in `<checkout>/nuget`.

**Stale cache packages.** A package cache can hold another build of a `999.0.0` package (e.g. the
global cache that the legacy lane shares with repos and tools outside the lanes). Before building,
`Invoke-BuildRange` compares every `<checkout>/nuget/<id>.999.0.0.nupkg` with the SHA-512 NuGet
recorded for `<cache>/<id>/999.0.0` (`<id>.999.0.0.nupkg.sha512`) in each cache of the lane. A mismatch
(e.g. the folder was extracted from the dev checkout's build) or a missing hash file is reported in
`-WhatIf`, as a warning and in `-Json` (`staleGlobalCache`); `-purgeStaleCache` deletes those folders
so the restores in this checkout use its own packages.

Notes for the loop:

* Run a full `Invoke-BuildAll -branch main -configuration DebugL -excludeFrontend $true` once after a
  fresh clone, a pull or a branch switch. Use `Invoke-BuildRange` afterwards. When restores fail with
  NU1101/NU1102 for a `999.0.0` package, the chain is out of sync: run `Invoke-BuildAll` again.
* Repositories outside the range are not rebuilt. If they consume a rebuilt package they pick it up
  on their next build (its global-cache copy was purged).
* `octo-construction-kit` packages are not consumed by the service chain - skip them for engine changes.
* The `System*` CK models are embedded in the service DLLs and are imported automatically when a
  tenant is resolved (with a downgrade guard), so a rebuilt and restarted service brings its newer
  System model along. The local CK catalog is `<checkout>/.octo/local-catalog` (Start-Octo points
  `OCTO_LocalFileSystemCatalog__RootPath` at it).

**CK intermediate versions.** The compile gate of a `ckLanguage: 2` model (baseline source `Local`, the
default outside CI) compares the declared version with the newest version of the same major below it in the local
catalog (plus the cached GitHub catalogs, which `Octo.User.props` usually switches off). When the local catalog holds
`System.Identity` 2.26.0 but never got 2.27.0/2.28.0 (built only in other lanes or PR builds with
`OctoPublishCkModel=false`), the diff 2.26.0 -> 2.29.0 lacks the acknowledgements that 2.28.0 carries and the build fails
with 7x `OCTO-CK203`. `Invoke-BuildAll` and `Invoke-BuildRange` (DebugL) therefore run, before each repository,

```powershell
Sync-OctoCkIntermediateVersions -repositoryPath <repo> -localCatalogRoot <lane>/.octo/local-catalog [-WhatIf]
```

For every `ckModel.yaml` with `ckLanguage: 2` below `<repo>/src` it lists the private catalog's versions of the declared
major strictly between the newest local version below the declared one and the declared version (read from the GitHub
Pages mirror `https://meshmakers.github.io/construction-kit-libraries-build/`, no token) and publishes them byte for
byte, ascending, with `octo-ckc -c Publish -f <file> -c LocalFileSystemCatalog -lcr <lane>/.octo/local-catalog` (index
updated). Only published versions are copied; a local catalog without a version of that major gets nothing. An
unreachable mirror is a warning and changes nothing; a failed publish prints a warning with the exact command. octo-ckc
is the lane's `octo-construction-kit-engine/bin/DebugL/<net10.0 or net11.0>/publish/octo-ckc` (the newest published build; AB#9580; in a feature environment without the
engine: the base lane's), else the one on `PATH` (`-ckc`).

`Start-Octo` and the profile (octo-cli path) read the services' target framework folder from `OCTO_PUBLISH_TFM` (default `net10.0`; AB#9580), so a lane that builds for .NET 11 sets `OCTO_PUBLISH_TFM=net11.0`.
The logic is the script block of `octo-pipeline-templates/templates/steps/ck-sync-intermediate-versions.yml` (the same
rule the r* tag builds use to fill the public catalog), vendored verbatim as `modules/scripts/Sync-CkIntermediateVersions.ps1`;
`tests/CkIntermediateSync.Tests.ps1` checks the copy when a templates checkout is found (`OCTO_PIPELINE_TEMPLATES_PATH`).

# Running tests

`Invoke-OctoTestRun` runs the tests of one repository of a lane or feature environment - all test projects, single
ones, or a `dotnet test --filter` expression - and tells you which tests failed and why. `Invoke-BuildRange` and
`Invoke-BuildEnvironment` only build (`-includeTests`) or compile (`-verifyTests`) the test projects; they never run
them.

```powershell
# All test projects of a repository in a feature environment (or a lane: -branch branches/main);
# leaves out the slow tests (Category Performance and Stress), as CI does, and the load-sensitive ones (Category LoadSensitive),
# as the repositories' local full suite does (VSTest and xunit.v3 projects; TUnit, frontend and Pester projects run unchanged)
Invoke-OctoTestRun -env enum-null -repo construction-kit-engine

# The same with the slow tests (wall-clock budget and memory-pressure tests)
Invoke-OctoTestRun -env enum-null -repo construction-kit-engine-mongodb -includeSlow

# One project, one class
Invoke-OctoTestRun -env enum-null -repo construction-kit-engine -project Engine.Tests -filter 'FullyQualifiedName~EnumTests'

# Only what failed last time (repeat until it is green)
Invoke-OctoTestRun -env enum-null -repo construction-kit-engine -rerunFailed

# Only some Pester test files (Pester runs whole files: the filter is a file selection)
Invoke-OctoTestRun -env enum-null -repo octo-tools -project Pester -filter 'StartOctoJobHost, Build*'

# What would run, would it build, does it need the Docker lock?
Invoke-OctoTestRun -branch branches/main -repo octo-asset-repo-services -WhatIf

# Who is running Docker-heavy tests right now?
Get-OctoTestLock
```

- **No full rebuild.** A project whose build is current runs with `--no-build`. Otherwise `dotnet test` builds it
  incrementally first and the output says why (a source file changed, a referenced project or a lane package was
  rebuilt, no build output). `-build Always` / `-build Never` override the check. The build output is the
  project's `<AssemblyName>.dll` below `<project>/bin/<configuration>` or, in repositories that build every project
  into one folder at the repository root, `<repo>/bin/<configuration>` (the newest of both counts; each project only
  by its own assembly name). Each source is judged against the output the build writes for it: the test project's
  own sources against its assembly, a referenced project's sources (and the `Directory.Build.*` files above it)
  against that project's output - MSBuild keeps the
  test assembly when a referenced project changed only inside. The reference's dll next to the test assembly must be
  as new as its output (else only the library was built), and its reference assembly (`obj/<configuration>/<tfm>/ref`,
  rewritten only when the public API changed; not `refint`, which every compile writes) must not be newer than the
  test assembly. A multi-targeted reference is judged in the target framework of the test assembly. Sources of projects the test project does not reference do
  not count.
- **Readable result.** The failed tests come first: full name, first line of the error message, first stack frame.
  `-Json` returns per test project the totals, the duration, up to 50 failed tests (`-maxFailures`, `truncated`) and
  the paths of the TRX files and the log. Everything is kept in
  `<lane>/logFiles/test-results/<repo>/<project>/<run>/` (the newest 10 runs).
- **Same isolation as the build.** The run uses the lane's package cache and feed; an in-place worktree of an
  environment gets the environment's feed, cache and CK catalog. Feed credentials never appear on the command line or
  in the output.
- **Docker-heavy suites run one at a time on the machine.** A test project with a `Testcontainers` package reference
  (its own or one of a project it references) runs under a machine-wide lock, so the containers of two sessions do
  not starve each other and tests do not fail falsely. Waiting runs queue and take the lock in request order
 ; a run waits as long as the queue moves (`-lockTimeoutSeconds -1`, the default; 0 = no wait, a number
  = at most that many seconds) and says who holds the lock and its place in the queue; projects that need no Docker
  run first, without waiting. A holder that keeps the lock longer than its max hold time (default 3 h,
  `-lockMaxHoldSeconds`, `OCTO_TEST_LOCK_MAX_HOLD_SECONDS`) is flagged as overdue with the command its owner runs to
  end it, and the runs waiting for it give up with `failedStep: lock` - nothing ends another session's run on its
  own. `Get-OctoTestLock` shows the owner (pid, since when, which run, octo-devstack job, owner and session) and the
  queue. A lock whose owner process is gone is replaced by the next run;
  `Remove-OctoTestLock` removes it at once - and refuses while the owner still runs. `-dockerLock Always` takes the
  lock for a project the marker misses, `-dockerLock Never` skips it.
- **Test containers do not starve the local stack.** On Docker Desktop the test containers and the kind cluster of
  the local stack (MongoDB, CrateDB, RabbitMQ) share one VM. Before the Docker-heavy projects start, the run checks
  the engine's free memory (`docker info` minus what the running containers use) and refuses them below
  `-minDockerFreeMemoryGiB` (default 3; `-dockerCheck Warn` runs anyway, `Off` skips the check). While they run,
  every container Testcontainers starts is limited to `-dockerCpus` (default 4) with `docker update` - no change to
  the test code needed. Only containers of this run are touched: they carry the Testcontainers label and were
  created after the run took the test lock; a labelled container that existed before is never changed. That limit
  lands about a second after the container started, which is harmless for a CPU limit.
- **No memory limit by default.** `-dockerMemory <size>` (default none; `0` or `''` = none) adds a memory limit the
  same way, after the start - and that is unsafe: mongod sizes its WiredTiger cache to the whole Docker VM when it
  starts, so under a memory limit set a second later it is OOM-killed (exit 137) and the tests hang in database
  timeouts. Set it only for containers whose memory is bounded at creation; the run then warns and reports it in
  `docker.limits.memoryWarning`. A memory limit needs a bounded cache at creation, which only the fixture can set -
  it reads the values the run puts into its environment (`OCTO_TEST_CONTAINER_MEMORY_BYTES` only with
  `-dockerMemory`):

  ```csharp
  new MongoDbBuilder().WithCreateParameterModifier(p =>
  {
      // a memory limit only together with a cache that fits it: start mongod with --wiredTigerCacheSizeGB
      // well below the limit (WiredTiger takes about half of the memory it sees otherwise)
      if (long.TryParse(Environment.GetEnvironmentVariable("OCTO_TEST_CONTAINER_MEMORY_BYTES"), out var memory))
      { p.HostConfig.Memory = memory; p.HostConfig.MemorySwap = memory; }
      if (double.TryParse(Environment.GetEnvironmentVariable("OCTO_TEST_CONTAINER_CPUS"), NumberStyles.Float, CultureInfo.InvariantCulture, out var cpus))
      { p.HostConfig.NanoCPUs = (long)(cpus * 1_000_000_000); }
  })
  ```
- **Every kind of test project.** VSTest projects (xunit with `Microsoft.NET.Test.Sdk`) and projects on
  Microsoft.Testing.Platform (TUnit, xunit.v3 in a repository whose `global.json` selects that runner, e.g.
  octo-bot-services or octo-communication-operator) both run; the result says which runner a project used. `-filter`
  is passed on in the project's own filter language: an expression such as `FullyQualifiedName~OrderTests` for
  VSTest, a tree filter such as `/*/*/OrderTests/*` (namespace / class / method after the assembly) for TUnit and
  xunit.v3 on Microsoft.Testing.Platform. A project that cannot take the form you gave is not started and says
  which form it takes.
- **A filter over a whole repository.** Projects in which the filter matches nothing are reported as `noMatch`,
  not as failures; failed tests and errors fail the run as always, and so does a filter that matched nothing
  anywhere. Without a filter, a project that runs no test
  at all fails the run. `-includePassed` adds the names of the passed tests (the first 200, `-maxPassed`).
- `-EventsFile <file>` writes progress events (plan, lock wait, per project start and result, done) in the format of
  the build events, for octo-devstack.

**Running a Docker-heavy suite another way** (plain `dotnet test`, Rider, a script)? Take the same lock, so it and
`Invoke-OctoTestRun` never overlap:

```powershell
$lock = Enter-OctoTestLock -TimeoutSeconds 1800 -Run @{ command = 'dotnet test (by hand)'; lane = $PWD.Path; repo = 'octo-asset-repo-services'; projects = @('AssetRepositoryServices.IntegrationTests') }
if (-not $lock.Acquired) { throw "Test lock is held by pid $($lock.Owner['pid']) ($($lock.Owner['repo'])) - see Get-OctoTestLock" }
try { dotnet test tests/AssetRepositoryServices.IntegrationTests -c DebugL }
finally { Exit-OctoTestLock -Id $lock.Id | Out-Null }
```

Lock file contract (for a caller that is not PowerShell): the lock is the file `$OCTO_TEST_LOCK_PATH`, or
`$XDG_STATE_HOME/octo-tools/locks/docker-tests.lock` (default `~/.local/state/...`; Windows
`%LOCALAPPDATA%\octo-tools\locks\docker-tests.lock`). It exists exactly while somebody holds the lock and contains
one JSON object: `schemaVersion` (1), `id` (the owner's handle), `pid` and `processStartTime` (ISO-8601 UTC) of the
owning process, `since` (ISO-8601 UTC), `user`, `host`, `command`, `lane`, `environment`, `repo`, `projects`. To take
it, write the complete object to a file of another name in the same folder and move it onto the lock path **without
overwriting** (hard link + unlink, or a rename that fails when the target exists); when the move fails, somebody else
holds it. To release it, delete the file if its `id` is yours. A lock is stale when no process has `pid`, or the
process with that `pid` started at another time than `processStartTime` (2 seconds tolerance); only then may it be
replaced. The owner must live as long as the tests run - record the pid of the process that waits for them. Optional
fields: `maxHoldSeconds`, `job`, `devstackOwner`, `session`. Waiting runs queue in the folder
`<lock path>.queue`: a ticket `<n>.ticket` (exclusive create, `n` = highest number + 1; JSON with `id`, `pid`,
`processStartTime`, `requestedAt` and the run fields), its write time refreshed at least every 300 s; a caller takes
the lock only while no live ticket with a lower number exists (`docs/running-tests.md`). A caller that ignores the
queue still works, but can overtake queued runs.

**Integration tests in WSL (Windows).** Docker-heavy test projects can run in a WSL 2 distro instead of on Windows.
`Test-OctoWslTestHost` checks the one-time setup - the distro, the .NET SDK inside it, Docker from inside it
(Docker Desktop's WSL integration), `mongodump` and `rsync` - and prints each item with its fix:

```powershell
Test-OctoWslTestHost                         # Ubuntu-24.04, .NET SDK major 10
Test-OctoWslTestHost -distro Debian -Json    # another distro; JSON for tools (octo-devstack's setup_check)

# the container projects in WSL, the rest on Windows; tests exactly HEAD (a dirty work tree is refused)
Invoke-OctoTestRun -env enum-null -repo construction-kit-engine-mongodb -wslDistro Ubuntu-24.04 -wslProject docker
```

A WSL run builds a snapshot of the repository's `HEAD` inside the distro (line endings as stored in git), restores
offline from the lane's feed and package cache, and writes its trx files into the usual results folder on Windows; each
project says its `host`. octo-devstack passes these parameters from `tests.wsl` in `devstack.yaml`.

## Frontend tests of an app

`Invoke-OctoTestRun` also runs the frontend tests of a repository: a folder with `angular.json` and a `package.json`
that has a `test` script is a test project (named after the folder; two workspaces in folders of the same name get
their folder path relative to the repository, e.g. `apps.web`).

```powershell
Invoke-OctoTestRun -branch branches/main -repo <app-repo>                    # ng test, headless, JUnit report
Invoke-OctoTestRun -env apps -repo <app-repo> -filter 'Billing' # a regular expression over suite and test names
Invoke-OctoTestRun -branch branches/main -repo <app-repo> -rerunFailed       # only the spec files that held a failed test
```

It runs `npx ng test --watch=false --reporters=junit ...` in the app folder (after `npm ci` when there is no
`node_modules`) and reports the failed tests as `<spec file> :: <test name>` with the message and the place.

# Feature environments

A feature environment is a small lane of its own at `<rootPath>/wt-<env>` for one work item - the lane folder of the
octo-claude-pm lane `<env>`: git worktrees of the
repositories you change, its own NuGet feed and package cache, its own CK and blueprint catalogs and a manifest
(`.octo/environment.json`) that octo-devstack reads to run the environment's services in their own stack slot. Work
on several features at the same time without one build overwriting another's `999.0.0` packages, and without
touching `branches/main/nuget`.

```powershell
# 1. Create it: feature worktree(s) on <user>/AB#<id>_enum-null from origin/main, feed and catalogs copied from branches/main
New-OctoEnvironment -env enum-null -repos octo-construction-kit-engine -workItem AB#<id>

# 2. Which repositories does the change reach? Add the ones between the library and the service you run
Get-OctoAffectedRepos -env enum-null
Add-OctoEnvironmentRepo -env enum-null -repo octo-asset-repo-services -role consumer -addAffected

# 3. Work in wt-enum-null/octo-construction-kit-engine (Rider, dotnet build: isolated by Octo.User.props)
#    and build the environment: only what changed since its last build here, and what consumes it;
#    compile the tests before every hand-off
Invoke-BuildEnvironment -env enum-null -verifyTests
Invoke-BuildEnvironment -env enum-null -DryRun                          # what would be built, and why
Invoke-BuildEnvironment -env enum-null -repos construction-kit-engine,sdk   # only these
Invoke-BuildEnvironment -env enum-null -skip octo-docs                  # all but these
Invoke-BuildEnvironment -env enum-null -buildUnchanged                  # everything, changed or not
Invoke-BuildEnvironment -env enum-null -maxParallel 1                   # one repository after the other

# 4. main moved on? Take its new packages and catalog entries (yours keep winning)
Invoke-BuildEnvironment -env enum-null -syncMain        # or Sync-OctoEnvironment -env enum-null

# 5. Status, and clean-up after the PR is merged (refuses dirty worktrees and unpushed work that is not on main;
#    a squash- or rebase-merged branch is recognised; branches are kept)
Get-OctoEnvironment -env enum-null
Remove-OctoEnvironment -env enum-null
```

- **Removal after the merge**. After a squash or rebase merge GitHub deletes the branch, so its commits
  are on no remote although main has their changes. `Remove-OctoEnvironment` fetches origin's default branch and lets
  such a worktree go when every unpushed commit has a patch-equivalent commit on it (rebase merge, fast-forward),
  when every file the branch changed is identical there or the branch's whole change equals one commit there (squash
  merge), or when `gh` finds a pull request of the branch merged into the default branch whose head is the worktree's
  HEAD. Anything else is still refused, and the refusal names the commits that are not on the default branch. A dirty
  worktree is always refused; the dirty state and HEAD are read again right before the removal, so edits and commits
  made while the checks run are kept. `-Json` reports per repository `unpushed`, `unpushedCommits`, `merged`, `mergedVia`
  (`patch` | `tree` | `squash` | `pullRequest`), `mergedInto`, `pullRequest`, `unmergedCommits` and `mergeCheck` (why
  the check could not decide, e.g. origin unreachable).
- **Base: `origin/main`, not the local checkout.** New feature branches and consumer worktrees start from the
  upstream of the base checkout's branch (`branches/main`: `origin/main`), fetched first; a checkout without an
  upstream uses origin's default branch. A stale local `branches/main/<repo>` no longer leaks into the environment:
  when its HEAD differs, a warning names the repository and how far it is behind/ahead (`-Json`: `baseDrift`).
  `-localBase` (`New-OctoEnvironment`, `Add-OctoEnvironmentRepo`) starts from the local checkout's commit instead.
  An existing feature branch is checked out as it is. The manifest records per repository `baseCommit` (the commit
  the worktree started from) and `baseRef` (the remote ref it started from, e.g. `origin/main`; `HEAD`; or the existing branch).
- **Seeded packages come from the local base lane.** The feed is a copy of `branches/main/nuget`, built there from
  the local checkouts. The output (`-Json`: `feedSnapshot`) says which environment repositories are newer than
  those packages - `Invoke-BuildEnvironment` rebuilds them - and which libraries outside the environment are behind
  their upstream in the base lane, so their seeded packages may lack what the newer consumers need (`CS0246`):
  add them as consumers, or update and rebuild them in the base lane and run `Sync-OctoEnvironment`.
- **Building one repository by hand**: `Set-Location wt-<env>/<repo>; Invoke-Build -repositoryPath . -configuration DebugL`
  builds with the environment's feed and package cache - relative paths follow the PowerShell location, not the
  folder pwsh was started in. Check it first with `-DryRun -Json` (`laneRoot` is `wt-<env>`).
- **Consumers** are detached worktrees; treat them as read-only. A library
  change reaches a service only if every repository between them is rebuilt in the environment, otherwise main's
  prebuilt packages bind to the new library at runtime (`MissingMethodException`).
- **Developer tools** (`octo-tools`, which holds octo-devstack in `devstack/`) live next to the lanes
  (`<rootPath>/<repo>`), not in the base lane; `-repos octo-tools` / `Add-OctoEnvironmentRepo -repo octo-tools` add a
  worktree of it all the same.
  `Invoke-BuildEnvironment` does not build them (`-Json`: `environment.toolRepos`); an environment that holds only
  tools builds nothing and succeeds.
- **Frontend libraries.** octo-frontend-libraries has no solution and no build.ps1: `Invoke-BuildEnvironment` (and
  `Invoke-BuildRange`) build its npm workspace (`npm ci` when needed, `npm run build`), so the environment's tests and
  apps find its `dist`. An app whose build.ps1 builds `../octo-frontend-libraries` (octo-frontend-refinery-studio)
  waits for that build and uses exactly that `dist`. `Invoke-BuildAll` still leaves the workspace to the app's build.ps1.
- **Atomic creation.** A `New-OctoEnvironment` that fails (a worktree, the seeding, `-addAffected`) rolls back what
  it created - its worktrees, the environment folder and the branches it created, never a branch that existed
  before - so the same call can simply be repeated after the cause is fixed (`-Json`: `rolledBack`).
  `Add-OctoEnvironmentRepo` is repeatable instead: what it added stays in the manifest, the same call adds the rest.
- **Only what changed is built.** Every successful repository leaves a build stamp
  (`wt-<env>/.octo/build-stamps/<repo>.json`): its git state (HEAD, the changes of the tracked files, the untracked
  files) and the hashes of the environment-feed packages it consumes. A repository whose stamp still matches is
  skipped; one whose sources changed is built, and so is every consumer of a package it rewrote. `-repos` / `-skip`
  narrow the build by hand - a warning names a left-out repository that sits between a rebuilt library and a rebuilt
  consumer (stale packages). `-buildUnchanged` builds everything; use it after a change a stamp cannot see (a CK
  model consumed only through the local catalog, npm packages, `Octo.User.props`, an SDK update). `-Json` and the
  events file say per repository `built` or `skipped` and why.
- **Independent repositories build at the same time** (`-maxParallel`, default 2; `-maxParallel 1` builds one after
  the other). A repository starts when every environment repository it depends on is finished, each in its own
  child process with its own environment; packages are copied into the feed by rename, so a restore never sees half
  a package. Repositories with a CK model, and `build.ps1` / frontend / zenon repositories, do not overlap. After a
  failure nothing new starts and the running repositories finish. Measured with real builds of a throw-away
  workspace (one library, six independent consumers, one repository on top): 24.7 s sequential, 20-22 s with 2,
  17-18 s with 4; the gain grows with the number of independent repositories.
- **A first build without the waiting**. Two things used to eat a first environment build: every CK
  compile re-read both remote CK catalogs (1-2.5 minutes each time), and a new environment downloaded all
  third-party packages again (2-5 GB). Now a build run reads the catalogs at most once - not at all while they were
  read in the last 30 minutes; when that one read is not possible (no `octo-ckc`, it fails) every CK compile
  refreshes them itself as before, and a `construction-kits.yaml` restore always does - and `New-OctoEnvironment` fills `wt-<env>/.nuget-packages` from a local cache (APFS
  clones on macOS: seconds, no disk space, and copy-on-write, so environments cannot change each other's
  packages). `-refreshCatalogs` restores the per-compile refresh, `-skipPackageCacheSeed` the empty cache;
  `Initialize-OctoEnvironmentPackageCache -env <env>` fills the cache of an existing environment.
- **Snapshot, not live.** Main's packages and catalogs are copied when the environment is created and refreshed only
  on request (`Sync-OctoEnvironment`, `-syncMain`). Packages built in the environment always win; catalog indexes
  changed on both sides are merged. Main's feed is never added as a second NuGet source.
- **Existing worktrees** are adopted with `Add-OctoEnvironmentRepo -env <env> -path <worktree>`: an octo-claude-pm
  flat worktree `wt-<lane>-<repo>` or a Claude Code worktree `<repo>/.claude/worktrees/<name>` is moved
  (`git worktree move`, uncommitted work included) to `wt-<env>/<repo>`; refused while git has it locked or a process
  runs from it (a shell, an IDE or a Claude Code session in that folder; same matching as `Invoke-KillDotnet`,
  list-only). `-inPlace` leaves it where it is: `Invoke-BuildEnvironment` builds it with the environment's feed
  (plus the repo's own feeds, e.g. Telerik, and a private feed from `OctoNugetPrivateServer` in `Octo.User.props`;
  credentials in feed URLs are never printed), cache and CK catalog as global properties and includes it in the kill
  scope, but a plain `dotnet build` or Rider in that folder is **not** isolated, and `Remove-OctoEnvironment` only
  unregisters it (it belongs to its original owner).
- **Kill scope** per environment: `Invoke-KillDotnet -branchRootPath <rootPath>/wt-<env> -additionalRoots <in-place
  worktrees>`, run by `Invoke-BuildEnvironment` before the build (`-skipKill` to opt out); a main build never touches
  environment processes: a lane's scope leaves its own `<lane>/wt-*` folders out.
- **Running** the environment's services is octo-devstack's job (own stack slot per environment, fallback to main's
  binaries for the services the environment does not build). `Start-Octo` stays for main.
- **Two workspace layouts**. The base lane is the folder that holds the repositories, `nuget/` and `.octo/`:

  | Layout | Folders | Profile loaded from | Base lane | Environments |
  |--------|---------|---------------------|-----------|--------------|
  | lanes | `<root>/branches/main/<repo>`, `<root>/octo-tools` | `<root>/octo-tools` | `branches/main` | `<root>/wt-<env>` |
  | flat | `<root>/<repo>`, `<root>/octo-tools`, `<root>/.octo` (e.g. `~/RiderProjects/meshmakers/main`) | `<root>/octo-tools` | `.` (= `$rootPath`) | `<root>/wt-<env>`, next to the repositories |

  Without `-base`, `New-OctoEnvironment` takes `$env:OCTO_ENVIRONMENT_BASE` when it is set (relative to `$rootPath`
  or absolute), else `branches/main` when that folder holds a lane, else `$rootPath` itself when it holds one; a lane
  is a folder with `.octo/`, `Octo.User.props` or a git checkout of an `mm-*`/`octo-*` repository (`octo-tools` and
  `octo-devstack` do not count). The manifest records what was chosen (`base: "branches/main"` or `"."`); every other
  environment cmdlet and octo-devstack resolve it against `$rootPath`. When no lane is found, or a recorded base lane
  is gone, the error names both layouts, `-base` and `OCTO_ENVIRONMENT_BASE`. In the flat layout `wt-<env>` lies inside
  the base lane: its kill scope leaves `wt-*` out, `Get-OctoBuildOrder` only takes `mm-*`/`octo-*` folders and its
  package caches are `nuget/` and `.nuget-packages/` - but `Remove-BinAndObjFolders -path $rootPath` walks into every
  `wt-*` too, so pass a repository folder there. A base lane above `$rootPath` is refused, and so is a name whose
  `wt-<name>` already exists as an octo-claude-pm lane folder or flat worktree.

  Any other folder works as the base lane when it is passed with `-base` (relative to `$rootPath` or absolute) and
  recorded in the manifest - e.g. on Windows `D:/source/Octo` with the base checkout `D:/source/Octo/main`:
  `New-OctoEnvironment -env <env> -repos <repo> -base main` (manifest `base: "main"`, environment
  `D:/source/Octo/wt-<env>`); every later cmdlet reads the base from the manifest. Windows is supported.
- **Windows and agent sessions**.
  - `Invoke-BuildEnvironment` / `Invoke-BuildRange` look for processes running out of `<repo>/bin/` before a build
    (also under `-DryRun`). The scan never fails on a command line it cannot parse (leading whitespace, an empty
    first token, a quoted `"C:\Program Files\...\x.exe"`). It reports a process only with repository, PID, name (the
    executable or the entry assembly, e.g. `Meshmakers.Octo.X.dll`) and `match` (`cwd` | `bin-path`) - never its
    command line, which can carry secrets; `-Json` `runningProcesses[{repo, pid, name, match}]`.
  - With `-Json` both always write a JSON document: when `Invoke-BuildRange` throws, `error` carries its message
    (`Invoke-BuildRange failed: ...`) instead of `returned no JSON document`; the exception still reaches the caller
    after the document (read the output as a stream, e.g. `... -Json | ForEach-Object { .. }`, or from stdout).
  - The network git calls of the environment cmdlets (`ls-remote`, `fetch` in `New-OctoEnvironment`,
    `Add-OctoEnvironmentRepo`, `Remove-OctoEnvironment` and the feed snapshot) never wait for input: git runs with
    `GIT_TERMINAL_PROMPT=0` and `GCM_INTERACTIVE=never`, and ssh with `-o BatchMode=yes -o ConnectTimeout=<n>`
    added to the configured ssh command (`GIT_SSH_COMMAND`, else `core.sshCommand`, else `ssh`): right after an `ssh`
    program, so a configured `-o BatchMode=no` cannot win, at the end of a wrapper script; plink / TortoisePlink get
    `-batch` instead, and a program named by `GIT_SSH` is left as it is. Each call is stopped after
    `$env:OCTO_GIT_NETWORK_TIMEOUT_SECONDS` (default 60, at most 3600). Then the environment starts from the ref as
    last fetched, with a warning (`-Json` `warnings`); after a timed-out `ls-remote` the fetch is not tried again,
    and a host that did not answer is skipped by every further call of the same pwsh session for 10 minutes, so an
    environment with many repositories does not wait the full timeout once per repository. Why: a pwsh started by an agent tool has no console, and Windows OpenSSH (the
    `core.sshCommand` `C:/Windows/System32/OpenSSH/ssh.exe` of the developer machines) then waits forever for a
    host-key confirmation or a key passphrase; `-localBase` (no network call) stays the way around it.
- **Adopting a hand-made environment** (a `wt-<lane>` folder with worktrees but no `.octo/environment.json`, e.g. one
  built while `New-OctoEnvironment` refused the flat layout). Its own name is refused (`wt-<name>` exists without a
  manifest), so create an empty environment under a new name - without `-repos` it gets feed, cache, catalogs and
  manifest but no worktree (`-branchName` and `-addAffected` need `-repos`) - and record the existing worktrees in place:

  ```powershell
  New-OctoEnvironment -env adopt -workItem AB#<id>
  Add-OctoEnvironmentRepo -env adopt -path $rootPath/wt-csharp-optargs/octo-communication-sdk -inPlace
  Invoke-BuildEnvironment -env adopt -verifyTests
  ```

  From then on `Get-OctoEnvironment`, octo-devstack (`env_list`, its own stack slot) and the worktree sweep know the
  worktree. `-inPlace` keeps it where it is (see the in-place caveat above: a plain `dotnet build` there still uses
  the hand-made folder's `../nuget`); without `-inPlace` it is moved into `wt-<env>/<repo>` (refused while a process
  runs from it). `Remove-OctoEnvironment` only unregisters an in-place worktree; the hand-made folder stays until its
  owner removes it. Adopt only when no session works in the worktree any more, or with that session's agreement.
- **Removal stops the environment's dotnet processes first**. Once the checks passed (a refused removal
  stops nothing) and before the first worktree is removed, `Remove-OctoEnvironment` stops the dotnet processes of
  `wt-<env>` with the lane matching of `Invoke-KillDotnet` (working directory, entry assembly, on Windows loaded
  modules) - **on every OS**: on Windows they lock files, on macOS/Linux they would keep running on deleted files.
  In-place worktrees (outside `wt-<env>`), the base lane, other `wt-*` lanes, the octo-devstack daemon and processes
  that are not dotnet (shells, IDEs, Claude Code sessions) are never stopped. A matched process that still runs
  afterwards refuses the removal with its pid, and nothing is removed; after a stop the worktree state is read once more (files a stopped process wrote are kept). The console names every stopped process;
  `-Json` reports `kill` (`roots`, `processes` with `pid`, `name`, `reason`, `killedCount`, `failed`); `-WhatIf`
  lists the processes it would stop and stops none. (`Invoke-KillDotnet -action stop|list` does the same for any
  lane folder; the default `auto` stops on Windows and only lists on macOS/Linux.)
- **Long paths on Windows and half-removed lanes**. Every git call of the environment commands
  runs with `-c core.longpaths=true` on Windows (per call: no global, system or repository config and no OS setting is
  changed, no admin rights), so `git worktree remove` also deletes `node_modules`, `obj` and deep docs paths over 260
  characters; the `New-OctoEnvironment` rollback uses the same call. Before the fix git stopped half-way with
  `Filename too long`: it had already deleted part of the files and the worktree's `.git` file and unregistered the
  worktree. Such a leftover folder (no `.git`) is never handed to `git status` (it would read a parent repository).
  An empty one counts as removed. One with files is attached again for a moment at the feature branch, then at the
  manifest's `baseCommit` (`git worktree add --no-checkout` into a sibling folder, its `.git` file moved in,
  `git worktree repair`, `git reset` fills the index only; deleted `.gitignore` files are restored for the check);
  when `git status` shows nothing but deleted files - every other file is unchanged against that commit or ignored -
  the folder is deleted (`Remove-Item -Recurse`: long paths, read-only files, links removed as links; the feature
  branch is kept, so its commits stay - the unpushed/merged check of an intact worktree is not repeated for a
  leftover). Otherwise the
  removal is refused with the folder, the first differing files and the manual step, and nothing is deleted. The check
  always undoes itself (also under `-WhatIf`). `-Json` names deleted leftovers in `leftovers`, each repo state carries
  `leftover` (`empty` | `clean` | `changed` | `unchecked`). Tests: `tests/OctoEnvironment.LongPaths.Tests.ps1`.
- `Remove-OctoEnvironment` deletes only what the environment owns. Claims stay in the base lane,
  `<base>/.octo/claims/<repo>.md` (`branches/main/.octo/claims` or `$rootPath/.octo/claims`; with `Environment:` /
  `Worktree:` lines, format documented by octo-claude-pm), never in the environment folder.
- Foreign checkouts (a worktree added into `wt-<env>/` by hand, a separate clone; no repository of the manifest) are never
  deleted. One with uncommitted changes or commits on no remote branch refuses `Remove-OctoEnvironment` before anything
  changes, naming it and the ways out; `-keepForeign` removes the environment anyway and leaves
  `.octo/KEPT-UNPUSHED-WORK` in the kept folder. `-Json` reports `foreignCheckouts` (path, kind, mainCheckout, branch,
  dirty, unpushed) and `keptUnpushedMarker`; `Get-OctoEnvironment -env` lists them too
  (`Get-OctoEnvironmentForeignCheckouts`). Tests: `tests/OctoEnvironment.Foreign.Tests.ps1`.
- `Remove-OctoEnvironmentRepo -env <env> -repo <repo>` drops one repository: an in-place worktree only from the manifest
  (the folder is never touched), the environment's own worktree with `git worktree remove` after the checks of
  `Remove-OctoEnvironment` (refused while dirty or unpushed); the branch stays, the build stamp goes, and
  `Add-OctoEnvironmentRepo` can add the repository again.

# Pre-release lines (test branches)

`New-TestBranch`, `Sync-TestBranch` and `Remove-TestBranch` manage a pre-release line `test/0.<n>-<description>`
(`-MinorVersion` 2-999, `-Description` one word, letters/digits/`_`) in all repositories of `Invoke-CloneMainRepos`
(one shared list, `Get-OctoMainRepoNames` in `modules/OctoTestBranch.psm1`: `mm-common` and the other non-`octo-*`
repositories included; a repository the directory does not hold is skipped).

- **Directory.** Without `-branch` the checkouts live in `<parent of rootPath>/0.<n>-<description>`, e.g.
  `meshmakers/0.3-demo` next to `meshmakers/main`. Create it with `Invoke-CloneMainRepos -branch ../0.3-demo`. An explicit
  `-branch <folder>` (relative to `$rootPath`) is used as given, so existing lines such as `dev` or `demo` keep working.
- **Fresh main as base.** `New-TestBranch` runs `git fetch origin` and branches explicitly from `origin/main`, never from
  what the checkout has. A repository with uncommitted changes to tracked files is not branched: it is listed with its
  reason (console and `-Json`, `status: Dirty`) and the cmdlet sets a non-zero exit code; a repository already on the line
  branch is not refused. A branch that already exists is switched to. Pushes unless `-NoPush`; a later run without
  `-NoPush` publishes a branch that was never pushed. A local line branch that was published and deleted on origin since
  is not pushed again (`status: Stale`, non-zero exit code): delete it locally and run again to branch from `origin/main`.
- **Preview.** `-WhatIf` changes nothing in `New-TestBranch` and `Sync-TestBranch` (`status: Skipped`); both still fetch.

```powershell
Invoke-CloneMainRepos -branch ../0.3-demo
New-TestBranch -MinorVersion 3 -Description demo        # test/0.3-demo in meshmakers/0.3-demo
Sync-TestBranch -MinorVersion 3 -Description demo       # merge origin/main into the line
Remove-TestBranch -MinorVersion 3 -Description demo     # when merged or abandoned (-LocalOnly keeps origin)
```

Tests: `tests/TestBranch.Tests.ps1`.

# Working on many tenants

`Invoke-OctoTenantSweep` runs one octo-cli command against a list of tenants with per-tenant authentication
(octo-cli 3.5.27 or newer), a `-WhatIf` listing, a per-tenant result table and `-Json`; a tenant the operator is
not provisioned in is reported as `Denied` and the sweep goes on. `Register-OctoCliContext -TenantId a,b,c`
registers the contexts for it in one call. No token is ever read or printed. GraphQL over many tenants goes
through the octo-cli command `GraphQl` (`-IncludeOutput` returns the answer per tenant):

```powershell
$q = '{ constructionKit { models(first:1) { totalCount } } }'
Invoke-OctoTenantSweep -Context <parent-tenant-context> -Tenant <tenantA>,<tenantB> -IncludeOutput `
    -CliArguments '-c','GraphQl','-tid','{tenant}','-q',$q
```

Details and examples: [docs/tenant-sweep.md](docs/tenant-sweep.md).

# octo-devstack (local stack daemon)

octo-devstack is a background service that runs the local OctoMesh stack for several Claude Code sessions and
exposes it as an MCP server. Its sources are the folder [`devstack/`](devstack/README.md) of this repository (until
recently the separate repository meshmakers/octo-devstack, now retired); build and test it there with
`dotnet build Octo.DevStack.sln` / `dotnet test Octo.DevStack.sln` (see [devstack/CLAUDE.md](devstack/CLAUDE.md)).
Start it and register it once:

```powershell
Start-OctoDevStackDaemon                # builds it on first use (Invoke-Build), starts it in the background, waits for /health
claude mcp add --transport http --scope user octo-devstack http://127.0.0.1:5090/mcp
```

On Windows the daemon runs in a hidden window, its output goes to `daemon.log` and `daemon.err.log` in the state folder
(the previous run's logs are kept as `daemon.prev.log` and `daemon.err.prev.log`), and it inherits no handle of the
calling shell but its two log files (and NUL as input), so `Start-OctoDevStackDaemon -Json | ConvertFrom-Json` and other
piped or captured calls, also through further processes in between, return as soon as the daemon answers `/health`.

`Stop-OctoDevStackDaemon` stops the daemon only; the stack services keep running and the next start adopts them.
Other sessions use the daemon, so a stop asks it first (`GET /api/daemon`): while a build runs or waits,
`Stop-OctoDevStackDaemon` and `Start-OctoDevStackDaemon -Restart` stop nothing and name the builds and their owners;
`-Force` overrides (the builds go on and the next daemon re-attaches to them). Sessions holding a stack lease are listed
as a warning. A new octo-devstack version (a `git pull` of octo-tools) is deployed with `Start-OctoDevStackDaemon -Restart -Rebuild` (stop, build
Release, start; `-Rebuild` alone is refused while the daemon runs from those binaries).
On macOS both cmdlets need `lsof` to find the process on the port. On Linux without `lsof` the daemon names its own
pid (`GET /api/daemon`) - so a daemon that does not answer (an older version, one that hangs) is not found there:
`Stop-OctoDevStackDaemon` then reports that nothing runs. Install `lsof` to stop such a daemon.

As a background service that starts at login and after a crash (Windows: logon task, Linux: systemd user unit, macOS:
LaunchAgent; the stack services survive every restart of the daemon):

```powershell
Install-OctoDevStackDaemonService       # Uninstall-OctoDevStackDaemonService removes it, the stack keeps running
```

On macOS a daemon started by hand (the quick start above) must be stopped first - `Stop-OctoDevStackDaemon`, then
`Install-OctoDevStackDaemonService` - otherwise launchd would start a second one; the install refuses then. On Linux
the unit is only enabled while a daemon runs and takes over at the next login.

Under launchd and systemd `Start-OctoDevStackDaemon -Restart` goes through the service manager, and a start of an
installed service that does not run starts it through the service manager too - never a second daemon next to it. The
Windows logon task supervises nothing: it runs `Start-OctoDevStackDaemon` every 15 minutes, which does nothing while the
daemon answers. Details: `Get-Help Install-OctoDevStackDaemonService -Full` and [devstack/README.md](devstack/README.md).

From then on OctoMesh is managed through the daemon: MCP `http://127.0.0.1:5090/mcp`, status page
`http://127.0.0.1:5090/`, log `~/.local/state/octo-devstack/daemon.log` (Windows: also `daemon.err.log`),
configuration `devstack.yaml` in the octo-tools config folder (`~/.config/octo-tools/`, next to `installations.json`;
`Get-OctoWorkspace` names it), written on the first start. A `~/.config/octo-devstack/devstack.yaml` of an older
daemon is copied there once and left as it is.

**One-time migration from the octo-devstack clone.** An installed daemon service (`Install-OctoDevStackDaemonService`)
still points at the old clone (e.g. `~/dev/meshmakers/octo-devstack`). On macOS and Linux `Start-OctoDevStackDaemon`
without `-Path` uses the path of the installed LaunchAgent or systemd unit; on Windows the logon task holds the old path
(it runs `Start-OctoDevStackDaemon -Path <old clone>`). Move it once:

1. Once `daemon_status` reports `restart.safe: true` (no build runs or waits): `Uninstall-OctoDevStackDaemonService`
   (macOS and Linux: the service manager stops the daemon; the stack services keep running). On Windows also run
   `Stop-OctoDevStackDaemon`: uninstalling the logon task leaves the daemon running there, and the stop ends the old
   daemon hard (Stop-Process - its dll lies outside this octo-tools; the stack services keep running).
2. `Install-OctoDevStackDaemonService` without `-Path` (the new default is `<octo-tools>/devstack`): it builds Release
   when that build is missing and starts the daemon.
3. Check that `http://127.0.0.1:5090/health` shows the octo-tools commit, then reconnect the MCP server in Claude Code (`/mcp`).

A daemon that ran a build from before the rename comes back with renamed tools (`env_*` -> `lane_*`, `build_*` -> `job_*`).

# Tests

Pester tests for the build tooling live in `tests/` (they run against a fake checkout in `TestDrive`
and never build or touch the real NuGet folders):

```powershell
# once; -MaximumVersion keeps it on Pester 5 - -MinimumVersion alone installs Pester 6
Install-Module Pester -MinimumVersion 5.5 -MaximumVersion 5.99 -Scope CurrentUser
# Windows with Defender "Controlled Folder Access": Install-Module cannot write to Documents\PowerShell\Modules;
# save the modules to ~/.local/share/powershell/Modules instead (Save-Module needs the folder to exist), which
# profile.ps1 adds to PSModulePath on Windows - load the profile first (. ./modules/profile.ps1), or add the folder to
# $env:PSModulePath yourself. Also powershell-yaml, which Invoke-IdentityOverlay and Compare-Pipelines need:
#   New-Item -ItemType Directory -Force ~/.local/share/powershell/Modules
#   Save-Module Pester -MinimumVersion 5.5 -MaximumVersion 5.99 -Path ~/.local/share/powershell/Modules
#   Save-Module powershell-yaml -Path ~/.local/share/powershell/Modules
# every session: load Pester 5 explicitly (if Pester 6 is already loaded, start a fresh pwsh first)
Import-Module Pester -MinimumVersion 5.5 -MaximumVersion 5.99
Invoke-Pester ./tests
```

`Invoke-Pester ./tests` runs the test files one after the other (about three minutes). The same files in parallel
processes, with one merged result that fails when any file fails (exit code 1):

```powershell
./tests/Invoke-ParallelPester.ps1                    # every *.Tests.ps1, up to 8 processes
./tests/Invoke-ParallelPester.ps1 -ThrottleLimit 4   # fewer processes on a busy machine
```

**Supported platforms**: Windows (also with a German locale and a checkout with `core.autocrlf=true`) and Linux (the
`pester` workflow of GitHub, `ubuntu-latest`); the whole suite passes on both. macOS is meant to work but no workflow
runs it, so it is not verified. A test that cannot run on a platform skips with an explicit condition and a reason. Patterns for Windows (AB#10490): compare text files with `\r\n` normalized
(a CRLF checkout of an LF file), clear the read-only attribute of git objects in a file-level `TestDrive` in
`AfterAll` (`Clear-TestDriveReadOnly`), and mock the module's wrapper of an external tool (`Invoke-OctoNpm`,
`Invoke-OctoDotnetTest`) instead of the tool itself - on Windows `npm` is `npm.ps1`, which a mock named `npm` does not
replace.

Slow although nothing changed? Look at your temp folder (`[IO.Path]::GetTempPath()`): PowerShell's file cmdlets get
slow below a folder with tens of thousands of entries. The tests keep their fixtures in Pester's `TestDrive` for
that reason.

## Timing in tests

The Pester tests and the octo-devstack tests (`devstack/tests`) run on machines under heavy load: several lanes build
and test in parallel. A test asserts behaviour, never how long something took:

- **No fixed wall-clock assertion.** No `$watch.Elapsed ... | Should -BeLessThan`, no
  `watch.Elapsed.Should().BeLessThan(...)` as the proof that something happened "at once" or "did not wait".
- **Assert the condition instead.** Say what a slow or waiting implementation would do differently and check that:
  the state of a job when the call returned, which jobs a stop waited for (a pass-through mock or wrapper that records
  the calls), how many probes ran, the value a call returned after its limit. A pass-through mock in Pester 5 splats
  `@PesterBoundParameters`, never `@PSBoundParameters` (empty in a mock body): the real command would then miss its
  mandatory parameters and prompt, and a test file in `Invoke-ParallelPester.ps1` runs in a job without a console, so
  the prompt stops the whole file (the runner reports it as "job state Blocked ... waited for input").
- **Inject the clock** where the code under test decides by time: `TimeProvider` in the daemon
  (`FakeTimeProvider` in its tests); a seam or parameter in PowerShell.
- **Wait for a condition, with a generous bound.** Poll until the condition holds (a file, a port, a state, an end
  marker); the bound is a backstop for a hang, far above the normal time (minutes, not seconds), and a test that hits
  it names the step it reached.
- **Keep a time gap wide where a test needs one.** A stand-in that answers "later" answers far later than the limit
  under test (for example 5 s against a limit of 60 s), so load cannot move it across.
- **Lower bounds are fine** (`BeGreaterThan`): load only makes things slower. A test whose subject is a time budget
  (a performance test) carries the trait `Category=Performance` (.NET; run with `includeSlow`), or, in Pester, a bound
  far above the measured time with a comment that says so.
- **Check the test still catches the bug**: break the behaviour once (a mutation) and see the converted test fail.

# Customizing Windows Terminal Profile

1. Create Environment Variable MESHMAKERS with path to the OctoMesh repository.
2. In Windows add a new Profile and set the following settings in json:

**Terminal Profile:**

```json
{
  "altGrAliasing": true,
  "antialiasingMode": "grayscale",
  "backgroundImage": "%MESHMAKERS%\\octo-tools\\assets\\Logo_schwarz.png",
  "backgroundImageAlignment": "center",
  "backgroundImageOpacity": 0.3,
  "backgroundImageStretchMode": "fill",
  "closeOnExit": "automatic",
  "colorScheme": "Meshmakers",
  "commandline": "pwsh.exe -NoExit -ExecutionPolicy Bypass -Command . '%MESHMAKERS%\\octo-tools\\modules\\profile.ps1'",
  "cursorShape": "bar",
  "guid": "{df3c5fa9-c722-465c-b399-0ffc8bd1ba96}",
  "hidden": false,
  "historySize": 90001,
  "icon": "%MESHMAKERS%\\octo-tools\\assets\\meshmakers64.png",
  "name": "MeshConsole",
  "padding": "8, 8, 8, 8",
  "snapOnInput": true,
  "startingDirectory": "%MESHMAKERS%",
  "useAcrylic": true
}
```

**Color Scheme:**

```json
{
  "background": "#3A695C",
  "black": "#0C0C0C",
  "blue": "#0037DA",
  "brightBlack": "#767676",
  "brightBlue": "#3B78FF",
  "brightCyan": "#61D6D6",
  "brightGreen": "#16C60C",
  "brightPurple": "#B4009E",
  "brightRed": "#E74856",
  "brightWhite": "#F2F2F2",
  "brightYellow": "#F9F1A5",
  "cursorColor": "#FFFFFF",
  "cyan": "#3A96DD",
  "foreground": "#FFFFFF",
  "green": "#13A10E",
  "name": "Meshmakers",
  "purple": "#881798",
  "red": "#C50F1F",
  "selectionBackground": "#FFFFFF",
  "white": "#CCCCCC",
  "yellow": "#C19C00"
}
```

3. Further customization:

create a folder in the users directory: `.pwsh` and add a `profile.ps1`
This gets loaded when the terminal starts. You can for example disable the octo promt (`OCTO >`) by disabling `$Global:WantPromt = $true` in your custom `profile.ps1`.

# AI Bastion

The `Invoke-AiBastion` module drives the operator-side flow that registers an
Anthropic subscription token on an OctoMesh tenant — the bastion CLI from
ADR-15 / ADR-18 / #4123. Two cmdlets are exported once `profile.ps1` is sourced:

```powershell
Register-AiBastion -Tenant acme -AdapterUrl https://ai.example.com
Get-AiBastionStatus -Tenant acme -AdapterUrl https://ai.example.com
```

Authentication uses the operator's own OctoMesh OAuth token (the same one
`octo-cli login` deposits) — either passed via `-BearerToken` or read from
the `OCTO_BASTION_TOKEN` environment variable. The Anthropic device-code
flow runs on the operator's terminal; the resulting access + refresh token
pair is POSTed to the adapter's
`POST /{tenantId}/v1/credentials/register` endpoint, which encrypts both
tokens at rest before persistence.

Plaintext token material is held in process memory for the minimum time
needed and explicitly overwritten + GC-collected in a `finally` block, so
that Ctrl-C while waiting for the user to approve the device code still
wipes the credentials.

## Bastion host setup

The intended deployment runs this module on a dedicated bastion host.
Allowed SSH users are managed in the OctoMesh identity service; the host's
`/etc/ssh/sshd_config` restricts inbound shells to a dedicated operator
group. Each operator's session exports `OCTO_BASTION_TOKEN` from their
`octo-cli` login and runs `Register-AiBastion` with the tenant slug they're
onboarding.

The cmdlet doesn't persist anything to disk; the only artefact of a
successful run is the lease the adapter records server-side and a one-line
status echo on stdout.

# Agent instruction files

`Test-OctoAgentDocs` checks the files coding agents load in a repository - `AGENTS.md`,
its `CLAUDE.md` shim and `docs/` - and regenerates the parts that are derived.

```powershell
Test-OctoAgentDocs                                   # current repo, report only
Test-OctoAgentDocs -Path octo-communication-operator # or a repo name under $ROOTPATH
Test-OctoAgentDocs -Fix                              # rewrite the generated regions
Test-OctoAgentDocs -Fix -WhatIf                      # name what -Fix would write, write nothing
Test-OctoAgentDocs -Explain                          # plus why and how to fix, per rule that fired
Test-OctoAgentDocs -Explain -All                     # every rule with severity, limits, why, fix; no scan
Test-OctoAgentDocs -Explain doc-size                 # one rule; no scan
Test-OctoAgentDocs -Mode enforce -Json               # for a pipeline step
```

It checks that the always-loaded entry point stays inside its budget, that every doc is
reachable and every link resolves, and that no file carries invisible characters (Unicode
Tag, zero-width, bidirectional overrides) - text a reviewer cannot see but a model reads.
Findings are grouped in the order to fix them: integrity, entry point, docs, budgets.

Every `AGENTS.md` starts the same way. Rule `required-sections` (error) checks that the first
paragraph below the `# ` title is the opening sentence, and that the level-2 headings are
exactly these five, in this order:

```markdown
# AGENTS.md

Instructions for coding agents in this repository. Detail lives in `docs/`; read the matching file before changing the
code it covers.

## What this repo is
## Read before you change
## Build & test
## Before you commit
## Rules
```

Any other `## ` heading is an error: move its content to `docs/` or under one of the five as a
`###` section. Level-3 and lower headings are not checked. A `CLAUDE.md` that is still the entry
point is only checked for missing sections. The sentence and the headings are defined once, in
`modules/agent-docs.rules.json`.

`AGENTS.md` must work with any agent, so rule `no-eager-import` (error, non-relaxable)
reports every Claude-style `@path` import in it, in `docs/*.md` and in a `CLAUDE.md` that is
still the entry point; only the `CLAUDE.md` shim imports. Like Claude Code it reads an `@` at
the start of a line or after whitespace, outside code spans, fenced blocks and HTML comments.
The target counts as a path when it starts with `./`, `../`, `~/` or `/`, or names a file
(`@src/Foo.cs`, `@notes.txt`), so e-mail addresses, npm scopes such as `@angular/core`,
decorators and mentions are not reported. Borderline: `@/components` is reported, `**@x.txt**`
(no whitespace before the `@`) is not.

Rule `globs-match` (error; a repository may lower it in `.agent-docs.json`, with a reason)
reports each `applies_to` glob that matches no file, with the doc and the line, so a rename
cannot orphan a doc unnoticed; `background: true` docs are not checked. The files are what git
lists (tracked and not deleted, plus untracked files that are not ignored), or a folder walk
outside a git checkout, minus the folders in `scan.ignore`. `**` crosses folders, `*` and `?`
stay inside one, `{a,b}` alternates, a glob without a `/` matches at any depth, and matching
is case-sensitive.

References are Markdown links, backticked paths, and prose mentions of a sibling repository's
`CLAUDE.md` - `<sibling>/CLAUDE.md`, `<sibling> CLAUDE.md`, with or without backticks around either
part and with or without a section after it (`→`, `§`, `#`). A sibling is a name that matches
`siblingRepoPattern` and is looked up beside the repository (`$ROOTPATH`); each prose mention is
reported as `file:line` with the target repository:

| Target | Finding |
|---|---|
| has `AGENTS.md` (migrated) | `reference-to-shim`, at its severity: name `AGENTS.md` or the `docs/` file |
| checked out, not migrated yet | `reference-to-shim` as a warning: leave it until the target migrates |
| not beside this repository, others are | `reference-resolves` as a warning: probably not a repository name |
| no sibling checked out at all (CI) | nothing |

Mentions inside fenced code and of the repository's own name are skipped.

`-Fix` regenerates the routing table between the `<!-- >>> generated: routing -->` markers
from each doc's `applies_to` frontmatter, writes the `CLAUDE.md` shim, writes the opening
sentence below the title of `AGENTS.md` (inserted, or replacing a different first paragraph),
and writes the frontmatter values of `docs/*.md` in the canonical form (below). It never
writes headings or other prose, and leaves a `CLAUDE.md` with real content alone unless you
pass `-Force`. Never edit the routing table or the shim by hand: the next `-Fix` overwrites
them. Change the frontmatter instead.

Rules are `[severity, options]` with `off | warn | error` and cascade: the org defaults in
`modules/agent-docs.rules.json`, a repository's `.agent-docs.json`, `-ConfigPath`, `-Mode`.
A repository may raise a rule listed in `nonRelaxable` but not lower it, because its file
lives in the branch under review. `Get-Help Test-OctoAgentDocs -Full` has the rest.

## Frontmatter

Every `docs/*.md` starts with a frontmatter block of one-line `key: value` entries. Editors,
doc generators and other agents read it with a standard YAML parser, so the canonical form is
one that such a parser reads exactly as the checker does:

```yaml
---
description: How the build commands pick a builder and in which order they run.
applies_to: ["modules/Invoke-Build*.psm1", "tests/BuildRange.Tests.ps1"]
---
```

- `applies_to` holds the globs in double quotes: one glob as a string (`applies_to: "src/**"`),
  several as a list. Unquoted, a glob that starts with `*` or `{` (`**/Identity/**`,
  `{Runner,Program}.cs`) is an alias or a mapping to YAML, and `src/**, tests/**` is one
  string to YAML but two globs to the checker.
- `description` is one line, under the limit of `frontmatter-present`. Quote it when it
  contains `: ` or ` #`, or starts with a YAML indicator such as `*`, `&`, `[` or `{`.
- A doc has `applies_to` or `background: true` (reference material no path change should
  trigger), never both and never neither.

Rule `frontmatter-yaml` (warning) reports a value a YAML parser rejects or reads
differently, a line that is not a one-line `key: value` entry, and a repeated key, each with
`file:line`. `-Fix` rewrites the values: `applies_to` always into the canonical form,
`description` and other keys only when their plain form is misread. A value spread over
several lines and a repeated key stay yours to fix. The checker still reads the earlier,
unquoted comma-separated form with the same routing, so older repositories keep working until
they are converted. With `"frontmatter-yaml": "off"` in `.agent-docs.json` the rule is silent
and `-Fix` leaves the frontmatter as it is.

## Migrating a repository

The workflow from a hand-written CLAUDE.md to `AGENTS.md` with routed docs, in this order.
Run `Test-OctoAgentDocs -Path <repo>` after every step; each finding names its rule.

1. **`Initialize-OctoAgentDocs -Path <repo>`** writes `AGENTS-MIGRATION.md`, the brief with
   the start of `AGENTS.md`, the budgets and every rule ([Starting a repository](#starting-a-repository)).
2. **Move verbatim.** Create `AGENTS.md` with the title, the opening sentence, the five
   headings and the routing markers. Move the session-wide material of CLAUDE.md under the
   matching heading and everything else into `docs/<topic>.md`, one topic per file, with
   frontmatter. Do not shorten while moving: a reviewer can compare a pure move line by line.
3. **Trim in a separate commit.** Shortening, merging and deleting come after the move, as
   their own commit, so the review sees what was dropped. Delete the brief in the migration
   commit.
4. **`Test-OctoAgentDocs -Path <repo> -Fix`** writes the shim (once CLAUDE.md holds no real
   content), the routing table, the opening sentence and the canonical frontmatter.
5. **`Test-OctoAgentDocs -Path <repo> -Explain <rule>`** for any finding that is left: why the rule exists
   and how to fix it. `-Explain -All` lists every rule.
6. **Overrides** go into `.agent-docs.json` in the repository root, only where the rule is
   right in general and wrong for this repository. Give the reason in the pull request that adds
   the override; the file is JSON and has no comments:

   ```json
   {
     "schemaVersion": 1,
     "rules": {
       "doc-size": ["warn", { "maxCharacters": 30000 }],
       "globs-match": ["warn"]
     }
   }
   ```

   The same file may raise the mode (`"mode": "enforce"`) but never lower it, and cannot lower a
   rule listed in `nonRelaxable`.

What the migrations so far taught:

- Check the frontmatter with a real YAML parser, not by eye; rule `frontmatter-yaml` does that
  for you.
- Keep the description to one line that lets an agent decide whether to open the file.
- Give every doc `applies_to` globs, or `background: true` when no path change should load it.
- Keep `## Rules` for cross-cutting invariants that the code and the tests do not make evident.
  Anything that matters only for some files goes into the routed doc for those files.

**Modes.** In mode `logOnly` (the default) findings are reported and nothing fails. In mode
`enforce` an error-severity finding throws and sets exit code 1; warnings never fail. A
repository opts in with `"mode": "enforce"` in `.agent-docs.json`; a pipeline can pass
`-Mode enforce`.

## In a pipeline

`-Ci` writes Azure DevOps logging commands instead of the coloured report: one
`##vso[task.logissue]` line per finding with `sourcepath` (absolute, as the agent expects it),
`linenumber` when the finding has one, `code=<rule id>`, and the rule id with the finding as the
message. The message names only what is wrong (`26053 characters (limit 25000)`); after the
issues each rule that fired is explained once, as plain text (why and how to fix), then the
totals. A warning is `type=warning`. An error is `type=error` in mode `enforce`; in mode
`logOnly`, where the step does not fail, it is `type=warning` with `(error in enforce)` at the
end of its message, so a green build shows no red error entries, and the totals say how many
errors were shown as warnings. `-Json` and the report without `-Ci` keep the severity as it is.
The name is `-Ci` because the output is Azure DevOps only for now.

`-Path` is the repository folder. With a single checkout that is `$(Build.SourcesDirectory)`; a
pipeline with several checkouts puts each repository in a folder below it, so pass that folder
(otherwise the checker scans the parent, finds no entry point and fails in mode `enforce`):

```powershell
# single checkout
Test-OctoAgentDocs -Path $(Build.SourcesDirectory) -Ci -Mode enforce -RepositoryName octo-common-services
# several checkouts
Test-OctoAgentDocs -Path $(Build.SourcesDirectory)/octo-common-services -Ci -Mode enforce -RepositoryName octo-common-services
```

```text
Agent docs check: octo-common-services (entry point: AGENTS.md, mode: enforce)
##vso[task.logissue type=error;sourcepath=/home/vsts/work/1/s/docs/build.md;linenumber=3;code=globs-match]globs-match: applies_to glob 'src/Build/**' matches no file
##vso[task.logissue type=warning;sourcepath=/home/vsts/work/1/s/docs/;code=docs-count]docs-count: 13 routed docs (limit 12)
Why and how to fix, per rule:
  globs-match - why: A glob that matches no file routes an agent to a doc for code that was moved or renamed, ... fix: Update the glob to the new location, or remove it; ...
  docs-count - why: ... fix: ...
Sibling rules skipped: no sibling repository beside this checkout, so references into other repositories are checked only in a local workspace.
1 error(s), 1 warning(s) - mode enforce: the step fails
```

The same repository in mode `logOnly`:

```text
Agent docs check: octo-common-services (entry point: AGENTS.md, mode: logOnly)
##vso[task.logissue type=warning;sourcepath=/home/vsts/work/1/s/docs/build.md;linenumber=3;code=globs-match]globs-match: applies_to glob 'src/Build/**' matches no file (error in enforce)
##vso[task.logissue type=warning;sourcepath=/home/vsts/work/1/s/docs/;code=docs-count]docs-count: 13 routed docs (limit 12)
...
1 error(s) (shown as warnings in logOnly), 1 warning(s) - mode logOnly: the step does not fail
```

- **Gate.** Unlike `-Explain`, `-Ci` keeps the gate: in mode `enforce` an error-severity
  finding throws and sets exit code 1. Warnings never change the exit code, in either mode, and
  `-Ci` sets no task result itself (no `task.complete`), so a step with warnings only succeeds.
  In mode `logOnly` the same findings are written, errors as marked warnings, and the exit
  code is 0.
- **`-RepositoryName`.** A pipeline checks out into a folder named `s`; pass the real name so the
  report, the JSON and the exception name the repository, and a mention of its own name in prose
  is not taken for a sibling. Without it the folder name is used, as before.
- **Siblings.** A single-repository checkout has no sibling repositories beside it, so the
  rules that look into them (`reference-to-shim` and `reference-resolves` for a sibling, also a
  link such as `../octo-x/AGENTS.md`) cannot run there. `-Ci` then writes the one
  `Sibling rules skipped` line instead of a finding per reference; they run in a local
  workspace, where the siblings are checked out. Siblings count as absent when no folder beside
  the checkout matches `siblingRepoPattern`; a pipeline that checks out several `octo-*`
  repositories side by side gets the full sibling checks. Without `-Ci` a missing link into a
  sibling is still reported.
- `-Ci` and `-Json` are two output formats and cannot be combined.

The pipeline template downloads exactly four files from this repository at a pinned commit and
imports them without `profile.ps1`: `modules/Test-OctoAgentDocs.psm1`,
`modules/OctoAgentDocs.Common.psm1`, `modules/OctoJsonOutput.psm1` and
`modules/agent-docs.rules.json`. Keep them self-sufficient: a new module dependency of the
checker must be added to the template's file list in the same change (a test imports the four
files from an otherwise empty folder in a fresh `pwsh -NoProfile`). The Pester suite runs on
every pull request and push to `main` (`.github/workflows/pester.yml`), so a checker change is
tested before a template pins it.

### When the CI step reports a failure

The shared pipeline templates run the checker in the step `templates/steps/octo-agent-docs.yml`
on pull request, `main` and `test/*` builds. The pipeline variable `OctoAgentDocsMode` sets the
mode: `logOnly` (default) never fails the build, `enforce` fails it on an error-severity
finding, `off` skips the step. A repository raises the mode with `.agent-docs.json`, never
lowers it. A repository without `AGENTS.md` gets one warning and nothing else.

- **Findings** appear as build issues: rule id, `file:line` and the message, then why and how to
  fix once per rule. Reproduce them locally with `Test-OctoAgentDocs -Path <repo> -Explain`, fix
  them (most often `Test-OctoAgentDocs -Path <repo> -Fix` for a stale routing table, the shim or the
  frontmatter, or a glob that no longer matches after a rename), and push again.
- **`[agent docs] tool failure:`** means the check could not run at all (download, import or a
  crash of the checker). It is a warning and the step stays green unless the variable
  `OctoAgentDocsOnToolFailure` is `fail`. It is not about your files: run the build again, and
  report it to the template owners if it persists.
- The step pins this repository at a commit. A new checker rule or a new frontmatter form reaches
  CI only when the template moves its pin. Until then, keep the repository in the form the pinned
  checker reads and switch the new rule off in `.agent-docs.json` (for the frontmatter form:
  `"frontmatter-yaml": "off"`, see [Frontmatter](#frontmatter)); convert once the pin has moved.

## Starting a repository

```powershell
Initialize-OctoAgentDocs -Path octo-new-repo          # minimal shape, or a migration brief
Initialize-OctoAgentDocs -Path octo-new-repo -WhatIf  # show what it would write
```

`Initialize-OctoAgentDocs` never overwrites a file and ends with a five-row checklist
(`AGENTS.md`, `CLAUDE.md`, `docs/`, the migration brief, the check) and the next steps. A
repository without agent files gets `AGENTS.md` with the title, the opening sentence, the
required sections and the routing markers plus the `CLAUDE.md` shim. A repository with a hand-written `CLAUDE.md` gets only
`AGENTS-MIGRATION.md`, a brief for the agent and developer doing the migration, rendered
from the ruleset; its first step is the start shown above. The checker warns while it exists
and it is deleted in the migration commit.

Tests, from the `octo-tools` folder (Pester 5, see [Tests](#tests)): `Invoke-Pester ./tests`.

# Support and Feedback

If you encounter any issues or have questions while using OctoMesh, please don't hesitate to reach out to our support team at support@meshmakers.io. We value your feedback and are committed to helping you make the most of OctoMesh.

# License

OctoMesh is released under the MIT License. Feel free to use and modify it according to your needs, and we encourage contributions from the community to enhance the system further.

Thank you for choosing DTS as your data transformation solution. We look forward to seeing how it empowers you to turn data into valuable insights.

Happy transforming! 🚀
