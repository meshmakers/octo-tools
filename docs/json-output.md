---
description: The -Json envelope and the -EventsFile build event file that octo-tools commands share
applies_to: ["modules/OctoJsonOutput.psm1", "tests/BuildEvents.Tests.ps1"]
---

### Machine-readable output (`-Json`)
Most query/status/compare commands (and many action commands) accept a `-Json` switch that suppresses
the colored human output and instead writes a single JSON document to the success stream, so the result
can be parsed by scripts, CI, or agents (`... -Json | ConvertFrom-Json`, or `... -Json > out.json`).

Every `-Json` document shares the same envelope:
```json
{ "schemaVersion": 1, "command": "Get-AllGitRepStatus", "timestamp": "<ISO-8601 UTC>", "data": <command-specific> }
```
- Query/compare commands put their results in `data` (e.g. an array of repo statuses, build results, version-diff rows).
- Pure action commands put a `{ "success": <bool>, "exitCode": <int>, ... }` summary in `data`.
- `Invoke-BuildAll -Json`: `data` = `{ branch, configuration, success, repositories: [{repo, success, durationSeconds}], skippedRepositories: [{repo, reason, detail}], summary: {total, succeeded, failed, skipped, percentSuccessful, elapsedSeconds}, catalogs, error? }`. `success` is false when a built repository failed or the run stopped; `failed` counts only repositories that were built and failed. Every `octo-*`/`mm-*` folder of the lane that was not built is `skipped` with a `reason`: `toolRepository` (a developer tool repository such as octo-tools, never built), `notInBuildOrder` (left out of this run, e.g. by `-excludeAdditional`), `runStopped` (the run stopped before it), `notBuilt`. `total = succeeded + failed + skipped`. octo-devstack decides a kind=all job from `success` and the per-repository results, never from `summary.failed`.
- Interactive/blocking commands (`Invoke-MongoPortForward`, `Start-Octo`)
  do **not** support `-Json` — a single-emit JSON contract is meaningless while they block on input.
- Secret-bearing commands (`Get-RancherKubeConfig`, `Request-BreakGlassKubeConfig`) emit only safe metadata
  (cluster, context, kube file path; for break-glass also `expiresAt` and `taskId`) under `-Json`; they never include the kubeconfig or any token.

**Build event file (`-EventsFile <path>`, Invoke-Build / Invoke-BuildRange / Invoke-BuildAll)** - live progress for a caller (octo-devstack): one compact JSON object per line (UTF-8, no BOM, flushed per line; `Write-OctoBuildEvent` in `OctoJsonOutput.psm1`, never throws), `{"schemaVersion":1,"ts":"<ISO-8601 UTC>","command":"<cmdlet>","event":"<event>",...}`. Events: `plan` {repos:[{repo,mode,action,reason,dependsOn}],count,parallel,maxParallel} (mode as in the plan: dotnet/script/frontend/zenon/none) · `repoStart` {repo,index (1-based),count} · `phase` {repo,phase: catalogs|restore|build|tests|packages|purge} (`catalogs` only for a repository that uses a CK model) · `repoSkipped` {repo,index,count,reason,detail} (a repository that is not built: unchanged, not selected, excluded) · `repoDone` {repo,index,count,success,status,reason,seconds,buildSeconds,testSeconds,packageSeconds,copied,purged,logFile} (copied/purged = counts; BuildAll: null) · `done` {success,failedRepo,failedStep,elapsedSeconds}. Rules: a run that stops before its first `repoStart` on a refusal (invalid arguments, missing folder, running services) writes only `done` (`failedStep: preflight`, `failedRepo: null`); a lane cleanup failure (`failedStep: cleanup`) or a DebugL package purge failure (`failedStep: purge`) of `Invoke-BuildAll` also stops before the first `repoStart`, but only after `plan`, so that run writes `plan` and `done`; once a repository started it always gets its `repoDone` before `done` - after a throw a `repoDone` with `success: false` and null `buildSeconds`/`testSeconds`/`packageSeconds`/`copied`/`purged` (`seconds` is set), and `done` names that repository and the running phase. Invoke-BuildAll stops before building when the lane cleanup (`failedStep: cleanup`) or the DebugL package purge (`purge`) fails, and stops after a repository whose package copy failed (`packages`). `done` is best-effort on Ctrl+C (the finally block may not run to the end). A relative `-EventsFile` resolves against `$PWD`. Nothing under `-WhatIf` / `-DryRun`; the `-Json` document is unchanged. Phases: Invoke-Build restore/build; Invoke-BuildRange build/tests/packages/purge; Invoke-BuildAll build (restore included)/packages.
Only `Invoke-BuildRange` (and so `Invoke-BuildEnvironment`) sends the full `plan` and the `status` / `reason` of `repoDone`; `Invoke-BuildAll` and `Invoke-Build` send `plan.repos[{repo,mode}]` and a `repoDone` with `catalogSeconds` but without `status` / `reason`.

**Test events (`Invoke-OctoTestRun -EventsFile <path>`)** - same file format, `command` = `Invoke-OctoTestRun`: `plan` {repo,environment,projects:[{project,runner: vstest|mtp|ng,docker,noBuild,buildReason,skip,noMatch}],count} · `lockWait` {path,timeoutSeconds,owner{pid,since,heldSeconds,command,lane,environment,repo,projects,..}} (once, when another run holds the machine-wide test lock) · `lockAcquired` {path,waitedSeconds} · `testProjectStart` {repo,project,index (1-based),count,runner,docker,noBuild,buildReason,calls} · `testProjectDone` {repo,project,index,count,success,state: passed|failed|error|noTests|noMatch,total,passed,failed,skipped,seconds,trx[],logFile} · `lockReleased` {path} · `done` {success,failedRepo,failedProject,failedStep: preflight|lock|docker|build|tests|canceled,elapsedSeconds,total,passed,failed,skipped}. A run that stops in the preflight writes only `done`; skipped projects (`-rerunFailed` without failed tests) get no start/done pair; nothing under `-WhatIf`.

The shared helpers live in `modules/OctoJsonOutput.psm1` (`Write-OctoJson`, `New-OctoActionResult`), loaded
first by `profile.ps1`. New cmdlets should reuse them rather than calling `ConvertTo-Json` directly (the
helper sets a safe `-Depth` so nested data isn't silently truncated).
