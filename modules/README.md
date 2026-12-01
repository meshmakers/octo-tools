# Octo PowerShell Modules

This directory contains PowerShell modules for managing OctoMesh repositories.

## Modules

### Update-OctoVersionAndBranches
Updates the OctoVersion in all `octo-*` repositories and manages Git branches including submodules.

- `Update-OctoVersionAndBranches.psm1` - PowerShell Module
- `Update-OctoVersionAndBranches.psd1` - Module Manifest

### Remove-OctoBranch  
Removes branches from all `octo-*` repositories and switches back to main.

- `Remove-OctoBranch.psm1` - PowerShell Module
- `Remove-OctoBranch.psd1` - Module Manifest

### Test-OctoBuildChain
Read-only "build doctor" for the base lane (AB#6350): why does the DebugL build fail (NU1101/NU1102) and which is the
smallest `Invoke-BuildRange` that fixes it. It writes nothing, runs only read-only git commands (never a fetch), prints
no environment variable except lane paths and only prints the fixes, it never runs them.

- `Test-OctoBuildChain.psm1` - PowerShell Module (imported by `profile.ps1`)

```powershell
Test-OctoBuildChain                                  # base lane of the profile (-branch <lane> or -LaneRoot <path> for another)
Test-OctoBuildChain -BuildLog ./build.log            # also map NU1101/NU1102/NU1103 of a failed build to the producing repository
Test-OctoBuildChain -Json | ConvertFrom-Json         # machine-readable; $LASTEXITCODE is 1 when a blocking finding exists
```

Checks (`findings[].check`): `branch` (a chain repository is not on `main`, or detached; blocking when it builds code),
`dirty` (uncommitted changes), `missingPackage` (a 999.0.0 package a repository produces is not in `<lane>/nuget`, the
NU1101 case; blocking), `outdatedPackage` (older than the last commit of its repository), `staleCache` (a 999.0.0
package-cache folder differs from `<lane>/nuget`; found with `Get-OctoStaleGlobalPackages`, fix carries
`-purgeStaleCache`), `buildLog` (`-BuildLog`; blocking for a `Meshmakers.*` package), `notGit`.
Every finding carries `fix` (the smallest `Invoke-BuildRange -from <producer> -to <producer>` or the `git ... switch main`
command) and `fixWithConsumers` (the range up to the last repository that references what is rebuilt); with `-BuildLog`
the fix ends at the repository whose restore failed. When the checked lane is not the profile's own checkout (`-branch <lane>`,
or a `-LaneRoot` below `$rootPath`) the printed commands carry `-branch <lane>`. The `branch` check is not run in a feature
environment (`<lane>/.octo/environment.json`): its repositories are on feature branches or detached by design. `-branch` and `-LaneRoot` exclude each other. `-BuildLog` reads the `NU110x` code and the package id, so a translated message text works.

`-Json` writes the standard envelope (`schemaVersion`, `command` = `Test-OctoBuildChain`, `timestamp`, `data`):
`data` = `{ success, exitCode, laneRoot, laneFeed, packageCaches[], elapsedSeconds, summary{ blocking, warning, recommendedFix },
repositories[]{ name, group, branch, detached, dirty, dirtyCount, commit },
findings[]{ id, check, severity (blocking|warning), repo, package, packages[], reason, message, fix, fixWithConsumers } }`.
`summary.recommendedFix` is one `Invoke-BuildRange` slice over every affected producer.

Not duplicated here (octo-devstack, MCP): `build_plan` (predicted build/skip per repository), `stack_attention` (failed
builds, lane problems, profile drift), `setup_check` (machine prerequisites). Lane conflicts are solved by feature
environments (AB#8700) and are not checked. Tests: `tests/BuildChain.Tests.ps1`.

### Invoke-OctoCliReconfigureLogLevel
Changes the log level of the running services Identity, AssetRepository, Bot, CommunicationController and
PlatformServices through `octo-cli -c ReconfigureLogLevel` in the current octo-cli context, one call per service with
the same logger name and levels.

- `Invoke-OctoCliReconfigureLogLevel.psm1` - PowerShell Module (imported by `profile.ps1`)

```powershell
Invoke-OctoCliReconfigureLogLevel -minLogLevel Debug -maxLogLevel Fatal                       # every logger ("*")
Invoke-OctoCliReconfigureLogLevel -loggerName Microsoft.EntityFrameworkCore -minLogLevel Warning -maxLogLevel Fatal
Invoke-OctoCliReconfigureLogLevel -minLogLevel Information -maxLogLevel Fatal -Json            # one result envelope
```

- **loggerName** (Optional): The logger whose levels are changed; default `*` (every logger)
- **minLogLevel** (Required): The minimum log level
- **maxLogLevel** (Required): The maximum log level
- **Json** (Optional): Writes one result envelope instead of the octo-cli output; `exitCode` is the last non-zero exit
  code of octo-cli

Tests: `tests/InvokeOctoCliReconfigureLogLevel.Tests.ps1`.

## Installation

Both modules are automatically loaded when you source the Octo profile:

```powershell
. /path/to/octo-tools/modules/profile.ps1
```

## Usage

### Update-OctoVersionAndBranches

```powershell
# Update version only (affects 0.x versions)
Update-OctoVersionAndBranches -Version "0.2"

# Update version and create new branch with submodule management
Update-OctoVersionAndBranches -Version "0.3" -Branch "dev/gerald/mcp"

# Update version, create branch, manage submodules and push changes
Update-OctoVersionAndBranches -Version "0.3" -Branch "dev/gerald/mcp" -Push
```

### Remove-OctoBranch

```powershell
# Delete local branch and switch to main
Remove-OctoBranch -Branch "dev/gerald/mcp"

# Delete both local and remote branch
Remove-OctoBranch -Branch "dev/gerald/mcp" -DeleteRemote

# Delete branch, switch to main and pull latest
Remove-OctoBranch -Branch "dev/gerald/mcp" -DeleteRemote -Pull
```

## Parameters

### Update-OctoVersionAndBranches
- **Version** (Required): The new version number (e.g., "0.2", "0.3")
- **Branch** (Optional): Name of the branch to create
- **Push** (Optional): Automatically push changes to remote
- **RootPath** (Optional): Root directory path (uses `$Global:ROOTPATH`)

### Remove-OctoBranch
- **Branch** (Required): Name of the branch to delete
- **DeleteRemote** (Optional): Also delete from remote repository
- **Pull** (Optional): Pull latest changes after switching to main
- **RootPath** (Optional): Root directory path (uses `$Global:ROOTPATH`)

## Submodule Management

### Update-OctoVersionAndBranches handles complex submodule structures:

**octo-common-services structure:**
- Contains `octo-construction-kit-engine-mongodb` as submodule
- When creating branches, both main repo and submodule get the same branch

**Other OctoMesh services structure:**
- Contain `octo-common-services` as submodule  
- `octo-common-services` contains `octo-construction-kit-engine-mongodb` as nested submodule
- When creating branches, all levels (main → submodule → nested submodule) get the same branch

**Automatic handling:**
- Detects submodule relationships automatically
- Creates branches in submodules when they don't exist
- Switches to existing branches in submodules when available
- Manages nested submodules (octo-construction-kit-engine-mongodb within octo-common-services)

## How they work

Both modules:
1. Search for all `octo-*` directories in the root path
2. Skip directories without `.git` folder
3. Process each Git repository individually
4. Provide colorized output for better visibility

### Update-OctoVersionAndBranches specifically:
- Updates only lines starting with "0." (not major versions like "3.2.*")
- Pattern: `<OctoVersion Condition="'$(OctoNugetPrivateServer)'!='' And '$(OctoVersion)'==''">`0.x.*</OctoVersion>`
- Manages Git submodules automatically
- Creates consistent branch structure across all repositories and submodules
- Only commits if changes were made

### Remove-OctoBranch specifically:  
- Auto-detects main vs master branch
- Safety check: won't delete main/master branches
- Handles both local and remote branch deletion

## Requirements

- Git installed and configured
- PowerShell Core
- All octo-* repositories must be Git repositories
- Octo profile loaded (provides `$Global:ROOTPATH`)
- Proper Git submodule setup for octo-common-services relationships

## Help

For detailed help and examples, run:
```powershell
Get-Help Update-OctoVersionAndBranches -Full
Get-Help Remove-OctoBranch -Full
```

## Integration

Both modules are automatically imported in the Octo profile, so the functions are available immediately after loading the profile.

## Migration Note

The old `Update-OctoVersion` function has been replaced by `Update-OctoVersionAndBranches` to better reflect its enhanced capabilities with submodule management.
