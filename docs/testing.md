---
description: How the Pester tests are installed, written and run - fake checkout, no real builds, parallel runner, keeping the suite fast
applies_to: "tests/**"
---
# Tests (Pester 5)

The tests in `tests/` are Pester 5 tests (`Invoke-Pester ./tests`). They use a fake checkout in `TestDrive` and mock the
build step - never run real builds or touch the real NuGet folders from tests.

## Installing Pester 5

`Install-Module Pester -MinimumVersion 5.5 -MaximumVersion 5.99 -Scope CurrentUser`. Without `-MaximumVersion` you get
Pester 6. On Windows with Controlled Folder Access, which blocks `Documents\PowerShell\Modules`, run
`New-Item -ItemType Directory -Force ~/.local/share/powershell/Modules`, then
`Save-Module ... -Path ~/.local/share/powershell/Modules`, which `profile.ps1` adds to `PSModulePath` on Windows - load
the profile or add the folder to `$env:PSModulePath` yourself; also for `powershell-yaml`.

## Running them

- `./tests/Invoke-ParallelPester.ps1 [-Path <folder|files>] [-ThrottleLimit <n>] [-PassThru [-IncludePassed]]` runs every `*.Tests.ps1`
  in its own pwsh process (default: up to 8 at a time, biggest files first) and merges the results; exit code 1 when any
  file has a failed test, a failed block or container, no result or no test at all (`tests/ParallelPester.Tests.ps1`).
  A file whose test waits for input (its job reads `Blocked`: `Read-Host`, a confirmation, a mandatory parameter left
  out) is ended unread and fails with "waited for input", instead of handing the prompt to the runner.
  `-IncludePassed` adds the names of the passed tests to each file of the `-PassThru` result. The line per finished
  file with its seconds is printed also with `-PassThru` (host output, not part of the result), so the log of a
  `lane_test` run shows the time of every file.
- One or a few files through octo-devstack: `lane_test(repo="octo-tools", project=["Pester"], filter="StartOctoJobHost")`
  (`Invoke-OctoTestRun -project Pester -filter <files>`; the filter of the Pester project is a file selection, see
  `docs/running-tests.md`).
  The workflow `.github/workflows/pester.yml` runs it on every pull request and every push to `main`, after loading
  Pester 5.5-5.99. The script itself picks Pester 5.5-5.99 for its child processes - the one already loaded when it is
  such a version, else the highest installed one, never Pester 6 (which throws where Pester 5 falls through to the real
  command) - names it in its first line, and stops with the install command above when there is none;
  `-ShowPester` only shows the choice.
- `Invoke-OctoTestRun` (octo-devstack `lane_test`/`base_test`) runs the project `Pester` with that script; in a
  repository without it, it imports Pester with `-MinimumVersion 5.5 -MaximumVersion 5.99`. With only Pester 6
  installed the project fails with the install command (`Test-OctoPester5`).
- `Invoke-Pester ./tests` stays the reference run.

## Keeping the suite fast

A faster test never trades a condition wait for a fixed sleep or a wall-clock assertion: the rules for time in tests
are in [Timing in tests](../readme.md#timing-in-tests).

- Fixtures go into `$TestDrive`, never `[IO.Path]::GetTempPath()` (PowerShell's file cmdlets cost 30-150 ms per call
  below a temp folder with tens of thousands of entries).
- A fixture that needs many `git` calls is built once per file and copied per test (`New-FakeWorkspace` /
  `Initialize-FakeWorkspaceTemplate` in `tests/OctoEnvironment.TestHelpers.ps1`: a native process started from pwsh
  costs 15-30 ms).
- Lanes are set up once per block and copied per test, never in every test: a `BeforeEach` whose tests all start from
  the same lanes calls `New-FakeLaneWorkspace '<name>' { New-OctoEnvironment ...; Add-OctoEnvironmentRepo ... }`. The
  first call of a name runs the setup and keeps a snapshot of the workspace; every later call copies the snapshot back
  in place (`tests/OctoEnvironment.TestHelpers.ps1`, about 2 s of git calls saved per test). One name per block
  (the snapshot lives until its `Describe` ends), and the setup must not depend on a mock of one test. A test whose
  subject is creating a lane (`New-OctoEnvironment`, `Add-OctoEnvironmentRepo`, a failing or rolled-back setup) calls it
  in the test itself. `tests/TestBranch.Tests.ps1` does the same for its clones (`Copy-Workspace`).
- A test file that grows past about a minute is split (the `OctoEnvironment*.Tests.ps1` files share that helper),
  because the parallel run is as slow as its slowest file.

## Shared machine state

The test lock is a machine-wide file: the lock tests in `tests/OctoTests.Tests.ps1` pass a `-LockPath` below `TestDrive`
(lines 39 and 140; its queue folder `<lock>.queue` lies beside it, so it is below `TestDrive` too), and the Docker engine is mocked through `Invoke-OctoDocker` (line 303). Follow the same seams in new
tests (details: `docs/running-tests.md`).
