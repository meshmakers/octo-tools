<#
    The WSL test host: what a Windows workstation needs to run integration test projects inside a WSL distro, and the
    helpers Invoke-OctoTestRun uses to run them there.

    Every call of wsl.exe goes through Invoke-OctoWslExe (tests mock it). Commands inside the distro run with
    `wsl.exe -d <distro> -e ...` (--exec: no second shell parses the arguments) and, where the user's PATH matters
    (dotnet in ~/.dotnet, tools in ~/.local/bin), through `bash -lc` so ~/.profile is read.
#>

$script:DefaultWslDistro = 'Ubuntu-24.04'
$script:DefaultSdkMajor = '10'
$script:MongoToolsVersion = '100.20.1'

# The wsl.exe arguments with every shell script text in LF form: the argument after `-c` (or a flag group ending in c,
# such as `-lc`) of the shell that `-e`/`--exec` starts. A script written in this module reaches it with CRLF when
# octo-tools is checked out with core.autocrlf=true (a here-string keeps the line endings of the file), and bash then
# reads `pipefail\r` (AB#10493). The arguments after the script ($0, $1, ...) are values and pass unchanged.
function ConvertTo-OctoWslArguments {
    param([Parameter(Mandatory = $true)] [AllowEmptyString()] [AllowEmptyCollection()] [string[]]$arguments)
    $result = [string[]]@($arguments)
    $exec = [Array]::FindIndex($result, [Predicate[string]] { param($a) $a -eq '-e' -or $a -eq '--exec' })
    if ($exec -lt 0 -or $exec + 1 -ge $result.Count -or ($result[$exec + 1] -replace '^.*/', '') -notmatch '^(ba|da|z)?sh$') { return , $result }
    for ($i = $exec + 2; $i -lt $result.Count - 1; $i++) {
        if ($result[$i] -notmatch '^-[A-Za-z]+$') { break }
        if ($result[$i] -cmatch '^-[A-Za-z]*c$') { $result[$i + 1] = $result[$i + 1] -replace "`r", ''; break }
    }
    return , $result
}

# The one place that starts wsl.exe. Returns { ExitCode; Output } with the output as UTF-8 text (WSL_UTF8=1 makes
# wsl.exe's own messages UTF-8 too; without it they are UTF-16). $null output on a missing wsl.exe. WSLENV is emptied
# for the call, so no Windows variable crosses into the distro: the run passes the values it needs by name (env).
# A shell script among the arguments goes in LF form (ConvertTo-OctoWslArguments), whatever the checkout's line endings.
function Invoke-OctoWslExe {
    param(
        [Parameter(Mandatory = $true)] [AllowEmptyString()] [string[]]$arguments,
        [string]$logFile = ''
    )
    $arguments = ConvertTo-OctoWslArguments -arguments $arguments
    $saved = $env:WSL_UTF8
    $savedWslEnv = $env:WSLENV
    $env:WSL_UTF8 = '1'
    $env:WSLENV = ''
    try {
        if ($logFile) {
            & wsl.exe @arguments *>> $logFile
            return [pscustomobject]@{ ExitCode = $LASTEXITCODE; Output = '' }
        }
        $output = & wsl.exe @arguments 2>&1 | ForEach-Object { [string]$_ }
        return [pscustomobject]@{ ExitCode = $LASTEXITCODE; Output = (($output | Where-Object { $null -ne $_ }) -join "`n") }
    }
    finally {
        $env:WSL_UTF8 = $saved
        $env:WSLENV = $savedWslEnv
    }
}

function Test-OctoWslAvailable {
    # Whether this machine can run WSL at all: Windows with wsl.exe on PATH.
    if (-not $IsWindows) { return [pscustomobject]@{ Available = $false; Reason = 'WSL exists only on Windows' } }
    if (-not (Get-Command wsl.exe -ErrorAction SilentlyContinue)) {
        return [pscustomobject]@{ Available = $false; Reason = 'wsl.exe is not installed' }
    }
    return [pscustomobject]@{ Available = $true; Reason = $null }
}

function ConvertTo-OctoWslPath {
    <#
        The path of a Windows folder as WSL sees it: D:\source\x -> /mnt/d/source/x. A UNC or relative path is refused
        (WSL reaches only drive letters through /mnt).
    #>
    [OutputType([string])]
    param([Parameter(Mandatory = $true)] [string]$path)
    $full = $path -replace '/', '\'
    if ($full -notmatch '^(?<drive>[A-Za-z]):(\\(?<rest>.*))?$') { throw "WSL cannot reach '$path': only paths on a drive letter (X:\...) map to /mnt/<drive>." }
    $rest = ([string]$Matches['rest']).TrimEnd('\') -replace '\\', '/'
    $drive = $Matches['drive'].ToLowerInvariant()
    if ($rest) { return "/mnt/$drive/$rest" }
    return "/mnt/$drive"
}

function ConvertTo-OctoBashLiteral {
    # A value as one single-quoted bash word.
    [OutputType([string])]
    param([AllowEmptyString()] [Parameter(Mandatory = $true)] [string]$value)
    return "'" + ($value -replace "'", "'\''") + "'"
}

function Get-OctoWslDistros {
    # The registered distros (wsl.exe -l -q), or $null when wsl.exe failed.
    $answer = Invoke-OctoWslExe -arguments @('-l', '-q')
    if ($null -eq $answer -or $answer.ExitCode -ne 0) { return $null }
    return @(($answer.Output -replace "`0", '') -split "`r?`n" | ForEach-Object { $_.Trim() } | Where-Object { $_ })
}

function Get-OctoWslSdkRequirement {
    <#
        The .NET SDK a repository asks for: sdk.version of its global.json (or one above it), else the major version
        the platform targets. Returns { Version; Source }.
    #>
    param([string]$repositoryPath = '', [string]$defaultMajor = $script:DefaultSdkMajor)
    $folder = $repositoryPath
    while ($folder) {
        $file = Join-Path $folder 'global.json'
        if (Test-Path -LiteralPath $file -PathType Leaf) {
            try {
                $json = Get-Content -LiteralPath $file -Raw | ConvertFrom-Json -AsHashtable -ErrorAction Stop
                if ($json -is [System.Collections.IDictionary] -and $json['sdk'] -is [System.Collections.IDictionary] -and $json['sdk']['version']) {
                    return [pscustomobject]@{ Version = [string]$json['sdk']['version']; Source = $file; RollForward = [string]$json['sdk']['rollForward'] }
                }
            }
            catch { Write-Verbose "Cannot read $file - $($_.Exception.Message)" }
        }
        $parent = Split-Path -Parent $folder
        if ($parent -eq $folder) { break }
        $folder = $parent
    }
    return [pscustomobject]@{ Version = $defaultMajor; Source = 'default'; RollForward = '' }
}

function Test-OctoWslSdkMatch {
    <#
        Whether one of the installed SDK versions satisfies the requirement: a bare major ('10') needs any SDK of that
        major; a full version ('10.0.404') an SDK at or above it within the scope of global.json's sdk.rollForward:
        patch/latestPatch (the default) the same feature band, feature/latestFeature the same major.minor,
        minor/latestMinor the same major, major/latestMajor any, disable exactly that version.
    #>
    param([string[]]$installed = @(), [Parameter(Mandatory = $true)] [string]$required, [string]$rollForward = '')
    # A prerelease (10.0.100-rc.2.25502.107): the numbers decide first; on equal numbers a release is above every
    # prerelease of it, and two prereleases compare by their label.
    $required = $required.Trim()
    $needPre = if ($required.Contains('-')) { $required.Substring($required.IndexOf('-') + 1) } else { '' }
    $parts = $required.Split('-')[0].Split('.')
    $policy = if ([string]::IsNullOrWhiteSpace($rollForward)) { 'patch' } else { $rollForward.Trim().ToLowerInvariant() -replace '^latest', '' }
    foreach ($text in $installed) {
        $version = ($text -split '\s+')[0]
        $havePre = if ($version.Contains('-')) { $version.Substring($version.IndexOf('-') + 1) } else { '' }
        $have = $version.Split('-')[0].Split('.')
        if ($parts.Count -eq 1) { if ($have[0] -eq $parts[0]) { return $true } else { continue } }
        if ($have.Count -lt 3 -or $parts.Count -lt 3) { continue }
        $h = @([int]$have[0], [int]$have[1], [int]$have[2]); $n = @([int]$parts[0], [int]$parts[1], [int]$parts[2])
        $sameCore = $h[0] -eq $n[0] -and $h[1] -eq $n[1] -and $h[2] -eq $n[2]
        $preAtLeast = if (-not $havePre) { $true } elseif (-not $needPre) { $false } else { [string]::CompareOrdinal($havePre, $needPre) -ge 0 }
        $atLeast = ($h[0] -gt $n[0]) -or ($h[0] -eq $n[0] -and ($h[1] -gt $n[1] -or ($h[1] -eq $n[1] -and ($h[2] -gt $n[2] -or ($sameCore -and $preAtLeast)))))
        # Feature band: the hundreds of the patch number (10.0.4xx), truncated (10.0.350 is band 3).
        $sameBand = [Math]::Floor($h[2] / 100) -eq [Math]::Floor($n[2] / 100)
        $match = switch ($policy) {
            'disable' { $version -eq $required }
            'feature' { $atLeast -and $h[0] -eq $n[0] -and $h[1] -eq $n[1] }
            'minor' { $atLeast -and $h[0] -eq $n[0] }
            'major' { $atLeast }
            default { $atLeast -and $h[0] -eq $n[0] -and $h[1] -eq $n[1] -and $sameBand }
        }
        if ($match) { return $true }
    }
    return $false
}

# The bash snippet that finds dotnet: ~/.dotnet first (the user-local install the setup describes), else PATH.
$script:DotnetLocator = 'd="$HOME/.dotnet/dotnet"; [ -x "$d" ] || d="$(command -v dotnet)"; [ -n "$d" ] || { echo "dotnet not found" >&2; exit 127; }'

function Get-OctoWslSetupHint {
    # The one-line fix of an item (also in docs/running-tests.md, "WSL test host").
    param([Parameter(Mandatory = $true)] [string]$item, [string]$distro = $script:DefaultWslDistro, [string]$sdk = $script:DefaultSdkMajor)
    switch ($item) {
        'wsl' { return "install WSL 2 (wsl --install, as administrator) and restart Windows; with WSL installed but no distro: wsl --install -d $distro" }
        'distro' { return "wsl --install -d $distro, then open it once to create the user (or set tests.wsl.distro in devstack.yaml to an installed distro)" }
        'dotnet' { return "in WSL: curl -sSL https://dot.net/v1/dotnet-install.sh | bash -s -- --channel $($sdk.Split('.')[0]).0 --install-dir ~/.dotnet (dotnet must stay in the WSL file system)" }
        'docker' { return "Docker Desktop: Settings > Resources > WSL integration > enable it for $distro, Apply & restart" }
        'mongodump' { return "in WSL: download mongodb-database-tools-ubuntu2404-x86_64-$($script:MongoToolsVersion).tgz from https://fastdl.mongodb.org/tools/db/, extract it to ~/.local/opt and link its bin/* into ~/.local/bin" }
        'rsync' { return 'in WSL: sudo apt-get install -y rsync' }
        default { return $null }
    }
}

function Test-OctoWslTestHost {
    <#
    .SYNOPSIS
        Checks whether this machine can run integration test projects in a WSL distro: the distro, the .NET SDK in it,
        Docker from inside it, mongodump and rsync. Read-only apart from starting a stopped distro.
    .PARAMETER distro
        The WSL distro (default Ubuntu-24.04; octo-devstack passes tests.wsl.distro).
    .PARAMETER sdkVersion
        The .NET SDK required: a major ('10', the default) or a version from global.json ('10.0.404').
    .PARAMETER sdkRollForward
        sdk.rollForward of that global.json (patch when empty): how far above sdkVersion an installed SDK may be.
    .OUTPUTS
        Human lines by default; -PassThru returns { available, ok, distro, sdkVersion, reason, items: [{ name,
        state: ok|missing|notAvailable, detail, fix }] }, -Json writes the same in the standard envelope.
        On a machine without WSL: available false, ok false, one item 'wsl' in state notAvailable.
    #>
    [CmdletBinding()]
    param(
        [string]$distro = $script:DefaultWslDistro,
        [string]$sdkVersion = $script:DefaultSdkMajor,
        [string]$sdkRollForward = '',
        [switch]$PassThru,
        [switch]$Json
    )
    if ([string]::IsNullOrWhiteSpace($distro)) { $distro = $script:DefaultWslDistro }
    $items = [System.Collections.Generic.List[object]]::new()
    $add = {
        param([string]$name, [string]$state, [string]$detail)
        $items.Add([ordered]@{ name = $name; state = $state; detail = $detail; fix = $(if ($state -eq 'ok') { $null } else { Get-OctoWslSetupHint -item $name -distro $distro -sdk $sdkVersion }) })
    }
    $available = $true
    $reason = $null

    $wsl = Test-OctoWslAvailable
    if (-not $wsl.Available) {
        $available = $false
        $reason = $wsl.Reason
        & $add 'wsl' 'notAvailable' "not available: $($wsl.Reason)"
    }
    $distros = $null
    if ($available) { $distros = Get-OctoWslDistros }
    if ($available -and $null -eq $distros) {
        # Windows ships a wsl.exe stub also without WSL: a failing distro list means WSL is not set up at all.
        $available = $false
        $reason = 'WSL is not set up or has no distro (wsl.exe -l failed, no distro list)'
        & $add 'wsl' 'notAvailable' "not available: $reason"
    }
    elseif ($available) {
        if ($distros -notcontains $distro) {
            $reason = "distro $distro is not installed"
            & $add 'distro' 'missing' "$distro is not installed (installed: $(if ($distros.Count) { $distros -join ', ' } else { 'none' }))"
        }
        else {
            # Starts a stopped distro; an error here is a broken or not initialised distro.
            $start = Invoke-OctoWslExe -arguments @('-d', $distro, '-e', 'true')
            if ($start.ExitCode -ne 0) {
                $reason = "distro $distro does not start"
                & $add 'distro' 'missing' "$distro does not start (exit $($start.ExitCode)): $(($start.Output -split "`n" | Select-Object -First 2) -join ' ')"
            }
            else { & $add 'distro' 'ok' "$distro is installed and running" }
        }

        if ($reason) {
            # Without a running distro nothing inside it can be checked.
            foreach ($name in @('dotnet', 'docker', 'mongodump', 'rsync')) { & $add $name 'missing' "not checked: $reason" }
        }
        else {
            $sdks = Invoke-OctoWslExe -arguments @('-d', $distro, '-e', 'bash', '-lc', "$script:DotnetLocator; `"`$d`" --list-sdks")
            $installed = @(if ($sdks.ExitCode -eq 0) { $sdks.Output -split "`n" | ForEach-Object { $_.Trim() } | Where-Object { $_ -match '^\d+\.\d+\.\d+' } })
            if ($installed.Count -eq 0) { & $add 'dotnet' 'missing' "no .NET SDK in $distro (neither ~/.dotnet/dotnet nor dotnet on the login PATH)" }
            elseif (Test-OctoWslSdkMatch -installed $installed -required $sdkVersion -rollForward $sdkRollForward) { & $add 'dotnet' 'ok' ".NET SDK $(($installed | ForEach-Object { ($_ -split '\s+')[0] }) -join ', ') (needs $sdkVersion)" }
            else { & $add 'dotnet' 'missing' ".NET SDK $(($installed | ForEach-Object { ($_ -split '\s+')[0] }) -join ', ') in $distro does not match $sdkVersion" }

            $docker = Invoke-OctoWslExe -arguments @('-d', $distro, '-e', 'docker', 'info', '--format', '{{.ServerVersion}} {{.OperatingSystem}}')
            if ($docker.ExitCode -eq 0 -and $docker.Output.Trim()) { & $add 'docker' 'ok' "docker info in $distro answers: $($docker.Output.Trim())" }
            else { & $add 'docker' 'missing' "docker info in $distro fails (exit $($docker.ExitCode)): $(($docker.Output -split "`n" | Select-Object -First 1))" }

            $mongo = Invoke-OctoWslExe -arguments @('-d', $distro, '-e', 'bash', '-lc', 'command -v mongodump >/dev/null && mongodump --version | head -n 1')
            if ($mongo.ExitCode -eq 0 -and $mongo.Output -match 'version') { & $add 'mongodump' 'ok' "$($mongo.Output.Trim()) (the backup and restore tests start it)" }
            else { & $add 'mongodump' 'missing' "mongodump is not on the login PATH in ${distro}: the backup and restore tests of the MongoDB engine fail without it" }

            $rsync = Invoke-OctoWslExe -arguments @('-d', $distro, '-e', 'bash', '-lc', 'command -v rsync')
            if ($rsync.ExitCode -eq 0 -and $rsync.Output.Trim()) { & $add 'rsync' 'ok' 'rsync copies the repository snapshot into the WSL work folder' }
            else { & $add 'rsync' 'missing' "rsync is not installed in $distro" }
        }
    }

    $ok = $available -and @($items | Where-Object { $_.state -ne 'ok' }).Count -eq 0
    if (-not $ok -and -not $reason -and $available) {
        $reason = 'missing: ' + (@($items | Where-Object { $_.state -ne 'ok' } | ForEach-Object { $_.name }) -join ', ')
    }
    $data = [ordered]@{ available = $available; ok = $ok; distro = $distro; sdkVersion = $sdkVersion; reason = $reason; items = @($items) }
    if ($Json) { Write-OctoJson -Command 'Test-OctoWslTestHost' -Data $data; return }
    if ($PassThru) { return [pscustomobject]$data }
    foreach ($item in $items) {
        $color = switch ($item.state) { 'ok' { 'Green' } 'notAvailable' { 'DarkGray' } default { 'Yellow' } }
        Write-Host ("{0,-10} {1,-12} {2}" -f $item.name, $item.state, $item.detail) -ForegroundColor $color
        if ($item.fix) { Write-Host ("{0,-23} fix: {1}" -f '', $item.fix) -ForegroundColor DarkGray }
    }
}

# ---------------------------------------------------------------------------------------------------------------
# Running test projects in WSL (Invoke-OctoTestRun -wslDistro)
# ---------------------------------------------------------------------------------------------------------------

function Get-OctoWslLaneKey {
    <#
        The folder name of a lane in WSL (~/.octo-devstack/wsl/<key>): the environment name, else the lane folder's
        name, plus a short hash of the lane path so two lanes with the same name never share a folder.
    #>
    [OutputType([string])]
    param([string]$environment = '', [Parameter(Mandatory = $true)] [string]$lanePath)
    $name = if ($environment) { $environment } else { Split-Path -Leaf ([IO.Path]::TrimEndingDirectorySeparator($lanePath)) }
    $name = ($name -replace '[^A-Za-z0-9._-]', '-').Trim('-')
    if (-not $name) { $name = 'lane' }
    $bytes = [Text.Encoding]::UTF8.GetBytes(([IO.Path]::GetFullPath($lanePath)).TrimEnd('\', '/').ToLowerInvariant())
    $hash = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($bytes)).Substring(0, 8).ToLowerInvariant()
    return "$name-$hash"
}

function ConvertTo-OctoWslRepoPath {
    # A path inside the Windows repository as the same path inside its snapshot in WSL (<workPath>/<relative path>).
    [OutputType([string])]
    param([Parameter(Mandatory = $true)] [string]$workPath, [Parameter(Mandatory = $true)] [string]$repositoryPath, [Parameter(Mandatory = $true)] [string]$path)
    $relative = [IO.Path]::GetRelativePath($repositoryPath, $path) -replace '\\', '/'
    if ($relative -eq '.') { return $workPath.TrimEnd('/') }
    if ($relative -like '../*' -or $relative -eq '..' -or [IO.Path]::IsPathRooted($relative)) { throw "$path lies outside the repository $repositoryPath and has no place in its WSL snapshot." }
    return "$($workPath.TrimEnd('/'))/$relative"
}

function Get-OctoWslWorkRoot {
    # The lane's folder in WSL, relative to the WSL user's home (the scripts expand $HOME).
    [OutputType([string])]
    param([Parameter(Mandatory = $true)] [string]$laneKey)
    return ".octo-devstack/wsl/$laneKey"
}

# The snapshot script: unpacks the archive of the repository's HEAD into a stage folder and syncs it into the work folder
# by content (--checksum, no times kept: an unchanged file keeps its old timestamp, a changed one gets the current
# time, so the incremental build in WSL sees exactly the changed files), keeps bin/ and obj/, keeps a node_modules only
# when its install finished and its package files did not change (else removes it whole), copies the lane's CK
# catalog, links <root>/nuget to the lane feed, writes the lane's Octo.User.props (offline restore: the lane feed and the lane's package cache, both read
# through /mnt) and purges the 999.0.0 packages of the WSL package cache, so the lane's current packages are taken.
# $1 work root below $HOME, $2 repository, $3 archive (/mnt path), $4 lane feed, $5 lane package cache, $6 lane CK catalog,
# $7 the Windows user's remote CK catalog caches (~/.octo/ck-catalog/cache): copied to the same place in WSL, so the CK
# compiles there resolve from them without the network (the run passes OctoRefreshRemoteCatalogs=false); $8 the global.json
# the repository inherits from a folder above it (lane or workspace; empty: none) - copied to the work root, so the SDK and
# test runner settings (MTP) are the same in WSL; a global.json of the repository itself stays authoritative.
$script:WslSnapshotScript = @'
set -euo pipefail
root="$HOME/$1"; repo="$2"; archive="$3"; feed="$4"; cache="$5"; catalog="$6"; ckcache="${7:-}"; parentjson="${8:-}"
mkdir -p "$root/$repo" "$root/.nuget-packages" "$root/.octo/local-catalog"
stage="$root/.stage-$repo"
rm -rf "$stage"; mkdir -p "$stage"
tar -xf "$archive" -C "$stage"
# node_modules never go through rsync: its --exclude='bin/' also protects the bin/ folders of the packages, so --delete
# left a half-emptied node_modules behind that the next build took for installed (an SPA target that runs npm install
# only when node_modules is missing). A node_modules of an earlier run stays only when its install finished (the state
# file the package manager writes last) and the package files beside it are the same at the new HEAD; otherwise it is
# removed as a whole and the build installs again.
while IFS= read -r -d '' modules; do
  dir="${modules%/node_modules}"; rel="${dir#"$root/$repo"}"; keep=0
  for state in .package-lock.json .modules.yaml .yarn-integrity .yarn-state.yml; do
    if [ -e "$modules/$state" ]; then keep=1; fi
  done
  for file in package.json package-lock.json npm-shrinkwrap.json yarn.lock pnpm-lock.yaml; do
    if [ -e "$dir/$file" ] || [ -e "$stage$rel/$file" ]; then
      if ! cmp -s "$dir/$file" "$stage$rel/$file"; then keep=0; fi
    fi
  done
  if [ "$keep" = 0 ]; then
    rm -rf "$modules"
    echo "removed .${rel}/node_modules: its install did not finish or the package files changed"
  fi
done < <(find "$root/$repo" -type d -name node_modules -prune -print0)
rsync -rlpD --checksum --delete --exclude='bin/' --exclude='obj/' --exclude='TestResults/' --exclude='node_modules/' "$stage/" "$root/$repo/"
rm -rf "$stage"
if [ -d "$catalog" ]; then rsync -rlpD --checksum --delete "$catalog/" "$root/.octo/local-catalog/"; fi
# The local catalog's cache names Windows paths: the first compile rebuilds it from the catalog folder.
rm -rf "$root/.octo/local-catalog/cache"
if [ -n "$ckcache" ] && [ -d "$ckcache" ]; then
  mkdir -p "$HOME/.octo/ck-catalog/cache"
  for f in "$ckcache"/*-github-catalog-cache.json; do [ -f "$f" ] && cp -f "$f" "$HOME/.octo/ck-catalog/cache/"; done
fi
if [ -n "$parentjson" ] && [ -f "$parentjson" ]; then cp -f "$parentjson" "$root/global.json"; else rm -f "$root/global.json"; fi
# The repositories read <root>/nuget (the lane feed next to them, DebugL): a link to the lane's feed.
if [ -e "$root/nuget" ] && [ ! -L "$root/nuget" ]; then rm -rf "$root/nuget"; fi
ln -sfn "$feed" "$root/nuget"
# Paths as XML text (a Windows folder may hold & < >).
xml() { printf '%s' "$1" | sed -e 's/&/\&amp;/g' -e 's/</\&lt;/g' -e 's/>/\&gt;/g'; }
props="<Project>
  <PropertyGroup>
    <RestoreSources>$(xml "$feed;$cache")</RestoreSources>
    <RestorePackagesPath>$(xml "$root/.nuget-packages/")</RestorePackagesPath>
    <OctoLocalCatalogRootPath>$(xml "$root/.octo/local-catalog")</OctoLocalCatalogRootPath>
  </PropertyGroup>
</Project>"
if [ ! -f "$root/Octo.User.props" ] || [ "$(cat "$root/Octo.User.props")" != "$props" ]; then printf '%s' "$props" > "$root/Octo.User.props"; fi
find "$root/.nuget-packages" -mindepth 2 -maxdepth 2 -type d -name '999.0.0' -exec rm -rf {} +
echo "WSL_WORK=$root/$repo"
'@
# The here-string keeps the line endings of this file: LF also in a CRLF checkout (AB#10493).
$script:WslSnapshotScript = $script:WslSnapshotScript -replace "`r", ''

function Get-OctoInheritedGlobalJson {
    # The global.json a repository inherits from a folder above it ($null: none, or the repository has its own).
    [OutputType([string])]
    param([Parameter(Mandatory = $true)] [string]$repositoryPath)
    if (Test-Path -LiteralPath (Join-Path $repositoryPath 'global.json') -PathType Leaf) { return $null }
    $folder = Split-Path -Parent ([IO.Path]::GetFullPath($repositoryPath).TrimEnd('\', '/'))
    while ($folder) {
        $file = Join-Path $folder 'global.json'
        if (Test-Path -LiteralPath $file -PathType Leaf) { return $file }
        $parent = Split-Path -Parent $folder
        if (-not $parent -or $parent -eq $folder) { break }
        $folder = $parent
    }
    return $null
}

function Get-OctoWslRepositoryState {
    <#
        HEAD of a repository and whether its work tree is clean (git status --porcelain: tracked changes and untracked,
        not ignored files). Returns { Head; Clean; Changes; Submodules; Error }.
    #>
    param([Parameter(Mandatory = $true)] [string]$repositoryPath)
    $output = @(& git -C $repositoryPath rev-parse HEAD 2>&1)
    $head = [string]($output | Select-Object -First 1)
    if ($LASTEXITCODE -ne 0) { return [pscustomobject]@{ Head = $null; Clean = $false; Changes = @(); Submodules = $false; Error = "git rev-parse HEAD failed in ${repositoryPath}: $head" } }
    $status = @(& git -C $repositoryPath status --porcelain --untracked-files=normal 2>&1 | ForEach-Object { [string]$_ } | Where-Object { $_ })
    if ($LASTEXITCODE -ne 0) { return [pscustomobject]@{ Head = [string]$head; Clean = $false; Changes = @(); Submodules = $false; Error = "git status failed in ${repositoryPath}: $($status -join ' ')" } }
    return [pscustomobject]@{
        Head       = ([string]$head).Trim()
        Clean      = $status.Count -eq 0
        Changes    = @($status | Select-Object -First 10)
        Submodules = Test-Path -LiteralPath (Join-Path $repositoryPath '.gitmodules') -PathType Leaf
        Error      = $null
    }
}

function Sync-OctoWslSnapshot {
    <#
        Puts the HEAD commit of a repository into the lane's work folder in WSL (Get-OctoWslLaneKey). Refuses a dirty
        work tree (the run tests exactly HEAD) and a repository with submodules (git archive leaves them out). The
        archive is written with core.autocrlf=false - the files arrive with the line endings stored in git, as on CI.
        Returns { Success; Error; Head; WorkPath (WSL path); Seconds }.
    #>
    param(
        [Parameter(Mandatory = $true)] [string]$distro,
        [Parameter(Mandatory = $true)] [string]$repositoryPath,
        [Parameter(Mandatory = $true)] [string]$repo,
        [Parameter(Mandatory = $true)] [string]$laneKey,
        [Parameter(Mandatory = $true)] [string]$laneFeed,
        [Parameter(Mandatory = $true)] [string]$laneCache,
        [Parameter(Mandatory = $true)] [string]$laneCatalog,
        [Parameter(Mandatory = $true)] [string]$scratchFolder,
        [string]$logFile = ''
    )
    $watch = [Diagnostics.Stopwatch]::StartNew()
    $result = [ordered]@{ Success = $false; Error = $null; Head = $null; WorkPath = $null; Seconds = 0.0 }
    $finish = { $result.Seconds = [Math]::Round($watch.Elapsed.TotalSeconds, 1); [pscustomobject]$result }
    $state = Get-OctoWslRepositoryState -repositoryPath $repositoryPath
    $result.Head = $state.Head
    if ($state.Error) { $result.Error = $state.Error; return (& $finish) }
    if (-not $state.Clean) {
        $result.Error = "the work tree of $repo is not clean ($($state.Changes -join '; ')): a WSL run tests exactly the HEAD commit - commit or stash the changes, or run with testHost windows"
        return (& $finish)
    }
    if ($state.Submodules) { $result.Error = "$repo has git submodules, which a WSL run cannot take over (git archive leaves them out) - run it with testHost windows"; return (& $finish) }

    [void][IO.Directory]::CreateDirectory($scratchFolder)
    $archive = Join-Path $scratchFolder "$repo-$($state.Head.Substring(0, 12))-$PID.tar"
    try {
        & git -C $repositoryPath -c core.autocrlf=false archive --format=tar -o $archive $state.Head 2>&1 | ForEach-Object { if ($logFile) { [string]$_ | Add-Content -LiteralPath $logFile } }
        if ($LASTEXITCODE -ne 0 -or -not (Test-Path -LiteralPath $archive -PathType Leaf)) { $result.Error = "git archive of $repo at $($state.Head) failed"; return (& $finish) }
        try {
            $arguments = @('-d', $distro, '-e', 'bash', '-lc', $script:WslSnapshotScript, 'octo-wsl-snapshot',
                (Get-OctoWslWorkRoot -laneKey $laneKey), $repo, (ConvertTo-OctoWslPath $archive), (ConvertTo-OctoWslPath $laneFeed),
                (ConvertTo-OctoWslPath $laneCache), (ConvertTo-OctoWslPath $laneCatalog))
            # The remote CK catalog caches of the Windows user (the engine's user-level cache, refreshed by lane_build).
            $ckCache = if ($env:OCTO_CK_CACHE_DIRECTORY) { $env:OCTO_CK_CACHE_DIRECTORY } else { Join-Path ([Environment]::GetFolderPath('UserProfile')) '.octo/ck-catalog/cache' }
            $arguments += if (Test-Path -LiteralPath $ckCache -PathType Container) { ConvertTo-OctoWslPath $ckCache } else { '' }
            $inherited = Get-OctoInheritedGlobalJson -repositoryPath $repositoryPath
            $arguments += if ($inherited) { ConvertTo-OctoWslPath $inherited } else { '' }
        }
        catch { $result.Error = $_.Exception.Message; return (& $finish) }
        $answer = Invoke-OctoWslExe -arguments $arguments
        if ($logFile -and $answer.Output) { "Invoke-OctoTestRun: WSL snapshot of $repo at $($state.Head)" | Add-Content -LiteralPath $logFile; $answer.Output | Add-Content -LiteralPath $logFile }
        $work = @($answer.Output -split "`n" | Where-Object { $_ -like 'WSL_WORK=*' } | Select-Object -Last 1)
        if ($answer.ExitCode -ne 0 -or $work.Count -eq 0) {
            $tail = @($answer.Output -split "`n" | Where-Object { $_.Trim() } | Select-Object -Last 3) -join ' '
            $result.Error = "the snapshot of $repo could not be put into WSL $distro (exit $($answer.ExitCode)): $tail"
            return (& $finish)
        }
        $result.WorkPath = $work[0].Substring('WSL_WORK='.Length).Trim()
        $result.Success = $true
        return (& $finish)
    }
    finally {
        Remove-Item -LiteralPath $archive -Force -ErrorAction SilentlyContinue
    }
}

function Get-OctoWslMarkerPath {
    # <lane>/.octo/wsl.json: which distros hold a work folder of the lane (written by a WSL run, read by the removal).
    [OutputType([string])]
    param([Parameter(Mandatory = $true)] [string]$lanePath)
    return Join-Path $lanePath '.octo/wsl.json'
}

function Register-OctoWslLaneFolder {
    # Records in the lane that a WSL run put a work folder of it into the distro, so Remove-OctoEnvironment can delete it.
    param([Parameter(Mandatory = $true)] [string]$lanePath, [Parameter(Mandatory = $true)] [string]$distro, [Parameter(Mandatory = $true)] [string]$laneKey)
    $file = Get-OctoWslMarkerPath -lanePath $lanePath
    $entries = @(Read-OctoWslLaneFolders -lanePath $lanePath | Where-Object { -not ($_.distro -eq $distro -and $_.laneKey -eq $laneKey) })
    $entries += [pscustomobject]@{ distro = $distro; laneKey = $laneKey; folder = "~/$(Get-OctoWslWorkRoot -laneKey $laneKey)" }
    [void][IO.Directory]::CreateDirectory((Split-Path -Parent $file))
    Set-Content -LiteralPath $file -Value (ConvertTo-Json -InputObject @($entries) -Depth 4) -Encoding utf8
}

function Read-OctoWslLaneFolders {
    param([Parameter(Mandatory = $true)] [string]$lanePath)
    $file = Get-OctoWslMarkerPath -lanePath $lanePath
    if (-not (Test-Path -LiteralPath $file -PathType Leaf)) { return @() }
    try { return @(Get-Content -LiteralPath $file -Raw | ConvertFrom-Json | Where-Object { $_.distro -and $_.laneKey }) }
    catch { Write-Warning "Cannot read $file - $($_.Exception.Message)"; return @() }
}

function Remove-OctoWslLaneFolder {
    <#
        Deletes the work folders a lane's WSL runs left in their distros (<lane>/.octo/wsl.json) and the marker. Returns
        { removed: [distro:folder]; errors: [...] }. Nothing to do without the marker. With a marker but no WSL (wsl.exe
        missing, off Windows) an error, and the marker stays; a distro that is no longer registered took its folders with it
        (counted as removed).
    #>
    param([Parameter(Mandatory = $true)] [string]$lanePath)
    $removed = [System.Collections.Generic.List[string]]::new()
    $errors = [System.Collections.Generic.List[string]]::new()
    $entries = @(Read-OctoWslLaneFolders -lanePath $lanePath)
    if ($entries.Count -eq 0) { return [pscustomobject]@{ Removed = @(); Errors = @() } }
    # Folders are pending but WSL cannot be reached: an error, so the marker stays and a later removal finishes the job.
    if (-not (Test-OctoWslAvailable).Available) {
        $pending = @($entries | ForEach-Object { "$($_.distro):$($_.folder)" }) -join ', '
        return [pscustomobject]@{ Removed = @(); Errors = @("WSL is not available: the work folders $pending were not removed; run the removal again when WSL works, or delete $(Get-OctoWslMarkerPath -lanePath $lanePath) if WSL and its distros are gone for good") }
    }
    # The registered distros; unknown (null or an empty answer) means every entry is tried.
    $distros = @(Get-OctoWslDistros | Where-Object { $_ })
    # Only this lane's own folders: a key is <name>-<hash of this lane's path>, never '.', '..' or another lane's key.
    $suffix = '-' + ((Get-OctoWslLaneKey -lanePath $lanePath) -split '-')[-1]
    foreach ($entry in $entries) {
        $key = [string]$entry.laneKey
        if ($key -cnotmatch '^[A-Za-z0-9][A-Za-z0-9._-]*-[0-9a-f]{8}$' -or -not $key.EndsWith($suffix, [StringComparison]::Ordinal)) {
            $errors.Add("refused to delete the WSL folder of lane key '$key': it is not a folder of this lane"); continue
        }
        if ($distros.Count -gt 0 -and $distros -notcontains [string]$entry.distro) { $removed.Add("$($entry.distro):$($entry.folder) (distro no longer registered)"); continue }
        $answer = Invoke-OctoWslExe -arguments @('-d', [string]$entry.distro, '-e', 'bash', '-c', 'rm -rf -- "$HOME/.octo-devstack/wsl/$1"', 'octo-wsl', [string]$entry.laneKey)
        if ($answer.ExitCode -eq 0) { $removed.Add("$($entry.distro):$($entry.folder)") }
        else {
            # wsl -l -q did not answer (WSL uninstalled but its stub left, or no distro left): name the way out too.
            $hint = if ($distros.Count -eq 0) { "; if WSL or the distro $($entry.distro) is gone for good, delete $(Get-OctoWslMarkerPath -lanePath $lanePath)" } else { '' }
            $errors.Add("WSL folder $($entry.folder) in $($entry.distro) not removed (exit $($answer.ExitCode)): $(($answer.Output -split "`n" | Select-Object -First 1))$hint")
        }
    }
    if ($errors.Count -eq 0) { Remove-Item -LiteralPath (Get-OctoWslMarkerPath -lanePath $lanePath) -Force -ErrorAction SilentlyContinue }
    return [pscustomobject]@{ Removed = @($removed); Errors = @($errors) }
}

function Get-OctoWslDotnetArguments {
    <#
        The wsl.exe arguments that run `dotnet <arguments>` in a folder of the distro with the given environment
        variables: `wsl -d <distro> --cd <folder> -e bash -lc '<locate dotnet>; exec env ... "$d" "$@"' octo-wsl <args>`.
        The values travel as arguments, never through a second shell. The folder of that dotnet goes first on PATH and
        into DOTNET_ROOT: tests that start `dotnet` by name (and the test host) find the same SDK.
    #>
    param(
        [Parameter(Mandatory = $true)] [string]$distro,
        [Parameter(Mandatory = $true)] [string]$workingDirectory,
        [Parameter(Mandatory = $true)] [string[]]$arguments,
        [System.Collections.IDictionary]$environment = @{}
    )
    $assignments = @(foreach ($name in @($environment.Keys | Sort-Object)) {
            if ($name -notmatch '^[A-Za-z_][A-Za-z0-9_]*$') { throw "Environment variable name '$name' cannot be passed to WSL." }
            "$name=$($environment[$name])"
        })
    $script = "$script:DotnetLocator; r=`"`$(dirname `"`$(readlink -f `"`$d`")`")`"; export PATH=`"`$r:`$PATH`" DOTNET_ROOT=`"`$r`"; " +
        "n=`$1; shift; exec env `"`${@:1:n}`" `"`$d`" `"`${@:n+1}`""
    return @('-d', $distro, '--cd', $workingDirectory, '-e', 'bash', '-lc', $script, 'octo-wsl', [string]$assignments.Count) + $assignments + $arguments
}

Export-ModuleMember -Function Test-OctoWslTestHost, ConvertTo-OctoWslPath, ConvertTo-OctoBashLiteral, Get-OctoWslSdkRequirement, Test-OctoWslSdkMatch, Invoke-OctoWslExe, ConvertTo-OctoWslArguments, Get-OctoWslDistros, Test-OctoWslAvailable, Get-OctoWslSetupHint,
    Get-OctoWslLaneKey, Get-OctoWslWorkRoot, ConvertTo-OctoWslRepoPath, Get-OctoWslRepositoryState, Sync-OctoWslSnapshot, Get-OctoWslDotnetArguments,
    Get-OctoWslMarkerPath, Register-OctoWslLaneFolder, Read-OctoWslLaneFolders, Remove-OctoWslLaneFolder
