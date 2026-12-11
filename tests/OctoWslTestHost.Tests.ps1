#Requires -Modules Pester
<#
    Pester tests for the WSL test host check (OctoWslTestHost.psm1).

    wsl.exe never starts: Invoke-OctoWslExe and Test-OctoWslAvailable are mocked inside the module, so the tests run on
    every OS and never touch a real distro. One exception: the node_modules scenarios run the real snapshot script in a
    temporary HOME of their own, with the local bash and rsync, or on Windows in a WSL distro that has rsync (skipped
    without either); they delete that HOME and touch nothing else.

    Run:  Invoke-Pester ./tests/OctoWslTestHost.Tests.ps1
#>

BeforeAll {
    $modules = Join-Path $PSScriptRoot '../modules'
    Import-Module (Join-Path $modules 'OctoJsonOutput.psm1') -Force
    Import-Module (Join-Path $modules 'OctoWslTestHost.psm1') -Force

    # A machine where every prerequisite answers; single answers are replaced per test.
    function Set-WslAnswers([hashtable]$override = @{}) {
        $answers = @{
            list      = [pscustomobject]@{ ExitCode = 0; Output = "Ubuntu-24.04`ndocker-desktop" }
            start     = [pscustomobject]@{ ExitCode = 0; Output = '' }
            dotnet    = [pscustomobject]@{ ExitCode = 0; Output = '10.0.404 [/home/dev/.dotnet/sdk]' }
            docker    = [pscustomobject]@{ ExitCode = 0; Output = '29.10.1 Docker Desktop' }
            mongodump = [pscustomobject]@{ ExitCode = 0; Output = 'mongodump version: 100.20.1' }
            rsync     = [pscustomobject]@{ ExitCode = 0; Output = '/usr/bin/rsync' }
        }
        foreach ($key in $override.Keys) { $answers[$key] = $override[$key] }
        $script:Answers = $answers
        $script:WslCalls = [System.Collections.Generic.List[string]]::new()
        Mock -ModuleName OctoWslTestHost Test-OctoWslAvailable { [pscustomobject]@{ Available = $true; Reason = $null } }
        Mock -ModuleName OctoWslTestHost Invoke-OctoWslExe {
            $line = $arguments -join ' '
            $script:WslCalls.Add($line)
            if ($line -eq '-l -q') { return $script:Answers.list }
            if ($line -match ' -e true$') { return $script:Answers.start }
            if ($line -match '--list-sdks') { return $script:Answers.dotnet }
            if ($line -match ' -e docker info') { return $script:Answers.docker }
            if ($line -match 'mongodump') { return $script:Answers.mongodump }
            if ($line -match 'rsync') { return $script:Answers.rsync }
            throw "unexpected wsl call: $line"
        }
    }

    function Get-Item([object]$report, [string]$name) { return @($report.items | Where-Object { $_.name -eq $name })[0] }
}

Describe 'Test-OctoWslTestHost' {
    It 'reports every prerequisite ok on a ready machine' {
        Set-WslAnswers
        $report = Test-OctoWslTestHost -distro 'Ubuntu-24.04' -PassThru
        $report.available | Should -BeTrue
        $report.ok | Should -BeTrue
        @($report.items | ForEach-Object name) | Should -Be @('distro', 'dotnet', 'docker', 'mongodump', 'rsync')
        @($report.items | Where-Object { $_.state -ne 'ok' }).Count | Should -Be 0
        @($report.items | Where-Object { $_.fix }).Count | Should -Be 0
        (Get-Item $report 'mongodump').detail | Should -Match '100\.20\.1'
    }

    It 'runs every check inside the named distro with -e (wsl.exe --exec), never through the distro''s default shell' {
        Set-WslAnswers
        $null = Test-OctoWslTestHost -distro 'Ubuntu-24.04' -PassThru
        @($script:WslCalls | Where-Object { $_ -ne '-l -q' }) | ForEach-Object { $_ | Should -Match '^-d Ubuntu-24\.04 -e ' }
    }

    It 'reports an unknown distro as missing with a fix, not as an exception' {
        Set-WslAnswers
        $report = Test-OctoWslTestHost -distro 'NoSuchDistro' -PassThru
        $report.ok | Should -BeFalse
        $report.available | Should -BeTrue
        $distro = Get-Item $report 'distro'
        $distro.state | Should -Be 'missing'
        $distro.detail | Should -Match 'NoSuchDistro is not installed'
        $distro.fix | Should -Match 'wsl --install -d NoSuchDistro'
        # Nothing inside a missing distro is asked.
        @($script:WslCalls) | Should -Be @('-l -q')
        (Get-Item $report 'dotnet').detail | Should -Match 'not checked'
    }

    It 'reports a distro that does not start as missing' {
        Set-WslAnswers @{ start = [pscustomobject]@{ ExitCode = 1; Output = 'The distribution failed to start.' } }
        $report = Test-OctoWslTestHost -PassThru
        (Get-Item $report 'distro').state | Should -Be 'missing'
        (Get-Item $report 'distro').detail | Should -Match 'does not start'
        $report.reason | Should -Match 'does not start'
    }

    It 'reports each missing tool with its own fix hint' -TestCases @(
        @{ name = 'dotnet'; answer = [pscustomobject]@{ ExitCode = 127; Output = 'dotnet not found' }; fix = 'dotnet-install\.sh' }
        @{ name = 'docker'; answer = [pscustomobject]@{ ExitCode = 1; Output = 'Cannot connect to the Docker daemon' }; fix = 'WSL integration' }
        @{ name = 'mongodump'; answer = [pscustomobject]@{ ExitCode = 1; Output = '' }; fix = 'mongodb-database-tools.*100\.20\.1' }
        @{ name = 'rsync'; answer = [pscustomobject]@{ ExitCode = 1; Output = '' }; fix = 'apt-get install -y rsync' }
    ) {
        Set-WslAnswers @{ $name = $answer }
        $report = Test-OctoWslTestHost -PassThru
        $report.ok | Should -BeFalse
        $item = Get-Item $report $name
        $item.state | Should -Be 'missing'
        $item.fix | Should -Match $fix
        @($report.items | Where-Object { $_.state -ne 'ok' } | ForEach-Object name) | Should -Be @($name)
        $report.reason | Should -Be "missing: $name"
    }

    It 'compares the SDK in WSL with the version a repository asks for' {
        Set-WslAnswers @{ dotnet = [pscustomobject]@{ ExitCode = 0; Output = '9.0.300 [/home/dev/.dotnet/sdk]' } }
        $report = Test-OctoWslTestHost -PassThru
        (Get-Item $report 'dotnet').state | Should -Be 'missing'
        (Get-Item $report 'dotnet').detail | Should -Match '9\.0\.300 .* does not match 10'

        Set-WslAnswers @{ dotnet = [pscustomobject]@{ ExitCode = 0; Output = '10.0.300 [/home/dev/.dotnet/sdk]' } }
        (Get-Item (Test-OctoWslTestHost -sdkVersion '10.0.404' -PassThru) 'dotnet').state | Should -Be 'missing'
        (Get-Item (Test-OctoWslTestHost -sdkVersion '10.0.100' -PassThru) 'dotnet').state | Should -Be 'missing'
        (Get-Item (Test-OctoWslTestHost -sdkVersion '10.0.100' -sdkRollForward 'latestFeature' -PassThru) 'dotnet').state | Should -Be 'ok'
    }

    It 'says not available on a machine without WSL and asks nothing' {
        Set-WslAnswers
        Mock -ModuleName OctoWslTestHost Test-OctoWslAvailable { [pscustomobject]@{ Available = $false; Reason = 'WSL exists only on Windows' } }
        $report = Test-OctoWslTestHost -PassThru
        $report.available | Should -BeFalse
        $report.ok | Should -BeFalse
        @($report.items).Count | Should -Be 1
        $report.items[0].name | Should -Be 'wsl'
        $report.items[0].state | Should -Be 'notAvailable'
        $script:WslCalls.Count | Should -Be 0
    }

    It 'says not available when the wsl.exe of Windows answers without WSL set up' {
        Set-WslAnswers @{ list = [pscustomobject]@{ ExitCode = 1; Output = 'Windows Subsystem for Linux has no installed distributions.' } }
        $report = Test-OctoWslTestHost -PassThru
        $report.available | Should -BeFalse
        $report.ok | Should -BeFalse
        @($report.items).Count | Should -Be 1
        $report.items[0].name | Should -Be 'wsl'
        $report.items[0].state | Should -Be 'notAvailable'
        $report.items[0].fix | Should -Match 'wsl --install -d Ubuntu-24.04'
        $report.reason | Should -Match 'not set up'
        @($script:WslCalls) | Should -Be @('-l -q')
    }

    It 'empties WSLENV for the wsl.exe call, so no Windows variable crosses into the distro, and restores it' -Skip:(-not $IsWindows) {
        $saved = $env:WSLENV
        try {
            $env:WSLENV = 'OCTO_SECRET/u'
            $script:SeenWslEnv = 'unset'
            Mock -ModuleName OctoWslTestHost wsl.exe { $script:SeenWslEnv = [string]$env:WSLENV; $global:LASTEXITCODE = 0 }
            $null = Invoke-OctoWslExe -arguments @('-l', '-q')
            $script:SeenWslEnv | Should -Be ''
            $env:WSLENV | Should -Be 'OCTO_SECRET/u'
        }
        finally { $env:WSLENV = $saved }
    }

    It 'writes the report in the JSON envelope' {
        Set-WslAnswers
        $doc = (Test-OctoWslTestHost -Json) | ConvertFrom-Json
        $doc.command | Should -Be 'Test-OctoWslTestHost'
        $doc.data.ok | Should -BeTrue
        $doc.data.distro | Should -Be 'Ubuntu-24.04'
    }
}

Describe 'Test-OctoWslSdkMatch' {
    It 'accepts <installed> for <required>: <expected>' -TestCases @(
        @{ installed = @('10.0.404 [/x]'); required = '10'; expected = $true }
        @{ installed = @('9.0.300 [/x]'); required = '10'; expected = $false }
        @{ installed = @('10.0.404 [/x]'); required = '10.0.400'; expected = $true }
        @{ installed = @('10.0.404 [/x]'); required = '10.0.405'; expected = $false }
        @{ installed = @('10.0.300 [/x]'); required = '10.0.404'; expected = $false }
        @{ installed = @('9.0.300 [/x]', '10.0.101 [/x]'); required = '10.0.100'; expected = $true }
        @{ installed = @('10.0.400 [/x]'); required = '10.0.350'; expected = $false }
        @{ installed = @('10.0.399 [/x]'); required = '10.0.350'; expected = $true }
    ) {
        Test-OctoWslSdkMatch -installed $installed -required $required | Should -Be $expected
    }

    It 'honours sdk.rollForward <rollForward>: <installed> for <required> is <expected>' -TestCases @(
        @{ rollForward = 'latestFeature'; installed = @('10.0.200 [/x]'); required = '10.0.100'; expected = $true }
        @{ rollForward = 'feature'; installed = @('10.1.100 [/x]'); required = '10.0.100'; expected = $false }
        @{ rollForward = 'latestPatch'; installed = @('10.0.200 [/x]'); required = '10.0.100'; expected = $false }
        @{ rollForward = ''; installed = @('10.0.200 [/x]'); required = '10.0.100'; expected = $false }
        @{ rollForward = 'latestMinor'; installed = @('10.1.100 [/x]'); required = '10.0.100'; expected = $true }
        @{ rollForward = 'minor'; installed = @('11.0.100 [/x]'); required = '10.0.100'; expected = $false }
        @{ rollForward = 'latestMajor'; installed = @('11.0.100 [/x]'); required = '10.0.100'; expected = $true }
        @{ rollForward = 'major'; installed = @('9.0.300 [/x]'); required = '10.0.100'; expected = $false }
        @{ rollForward = 'disable'; installed = @('10.0.101 [/x]'); required = '10.0.100'; expected = $false }
        @{ rollForward = 'disable'; installed = @('10.0.100 [/x]'); required = '10.0.100'; expected = $true }
        @{ rollForward = ''; installed = @('10.0.100-rc.2.25502.107 [/x]'); required = '10.0.100-rc.2.25502.107'; expected = $true }
        @{ rollForward = ''; installed = @('10.0.100 [/x]'); required = '10.0.100-rc.2.25502.107'; expected = $true }
        @{ rollForward = ''; installed = @('10.0.100-preview.7.1 [/x]'); required = '10.0.100-rc.2.25502.107'; expected = $false }
        @{ rollForward = ''; installed = @('10.0.100-rc.2.25502.107 [/x]'); required = '10.0.100'; expected = $false }
        @{ rollForward = 'disable'; installed = @('10.0.100 [/x]'); required = '10.0.100-rc.2.25502.107'; expected = $false }
    ) {
        Test-OctoWslSdkMatch -installed $installed -required $required -rollForward $rollForward | Should -Be $expected
    }
}

Describe 'The snapshot script' {
    It 'writes the paths of Octo.User.props as XML text' -Skip:(-not (Get-Command bash -ErrorAction SilentlyContinue) -or ($IsWindows -and (Get-Command bash).Source -like "$env:SystemRoot*")) {
        $script = InModuleScope OctoWslTestHost { $script:WslSnapshotScript }
        $xmlLine = @($script -split "`n" | Where-Object { $_ -like 'xml() *' })
        $xmlLine | Should -HaveCount 1
        $script | Should -Match ([regex]::Escape('<RestoreSources>$(xml "$feed;$cache")</RestoreSources>'))
        $out = & bash -c ($xmlLine[0] + '; xml "$1"') octo-test '/mnt/c/R&D/<x>;/b'
        $out | Should -Be '/mnt/c/R&amp;D/&lt;x&gt;;/b'
    }
}

BeforeDiscovery {
    # Where the real snapshot script can run: a bash with rsync and tar of its own (Linux, macOS), or on Windows a WSL
    # distro with rsync. The scenarios work in a temporary HOME of their own and delete it; nothing else is touched.
    Import-Module (Join-Path $PSScriptRoot '../modules/OctoWslTestHost.psm1') -Force
    $script:SnapshotHost = $null
    if ($IsWindows) {
        if ((Test-OctoWslAvailable).Available) {
            foreach ($distro in @(Get-OctoWslDistros | Where-Object { $_ -notlike 'docker-desktop*' })) {
                $probe = Invoke-OctoWslExe -arguments @('-d', $distro, '-e', 'bash', '-c', 'command -v rsync && command -v tar')
                if ($probe.ExitCode -eq 0) { $script:SnapshotHost = $distro; break }
            }
        }
    }
    elseif ((Get-Command bash -ErrorAction SilentlyContinue) -and (Get-Command rsync -ErrorAction SilentlyContinue) -and (Get-Command tar -ErrorAction SilentlyContinue)) {
        $script:SnapshotHost = 'local'
    }
}

Describe 'The snapshot script keeps no half-deleted node_modules' -Skip:(-not $script:SnapshotHost) -ForEach @(@{ SnapshotHost = $script:SnapshotHost }) {
    BeforeAll {
        # Two HEADs of a repository with an SPA (src/App/ClientApp): the snapshot of the first, then what a build leaves
        # (node_modules with the bin/ folders packages ship, a finished install writes npm's .package-lock.json last,
        # bin/ of the .NET project), then the snapshot of the second. Prints node_modules and the project's bin/.
        # $1 snapshot script, $2 finished|aborted, $3 package-lock.json of the second HEAD.
        $script:Scenario = @'
set -euo pipefail
snap="$1"; install="$2"; lock2="$3"
HOME="$(mktemp -d)"; export HOME; trap 'rm -rf "$HOME"' EXIT
t="$HOME/t"; mkdir -p "$t/feed" "$t/cache" "$t/catalog"
mkhead() {
  mkdir -p "$t/$1/src/App/ClientApp"
  printf '{"name":"app"}' > "$t/$1/src/App/ClientApp/package.json"
  printf '%s' "$2" > "$t/$1/src/App/ClientApp/package-lock.json"
  echo '<Project />' > "$t/$1/src/App/App.csproj"
  tar -cf "$t/$1.tar" -C "$t/$1" .
}
mkhead one lock-1; mkhead two "$lock2"
snapshot() { bash -c "$snap" octo-wsl-snapshot w repo "$t/$1.tar" "$t/feed" "$t/cache" "$t/catalog" '' '' > /dev/null; }
snapshot one
app="$HOME/w/repo/src/App"; modules="$app/ClientApp/node_modules"
mkdir -p "$modules/esbuild/bin" "$modules/@angular/build" "$app/bin/DebugL"
echo esbuild > "$modules/esbuild/bin/esbuild"; echo '{}' > "$modules/@angular/build/package.json"; echo dll > "$app/bin/DebugL/App.dll"
if [ "$install" = finished ]; then echo '{}' > "$modules/.package-lock.json"; fi
snapshot two
cd "$app"; { if [ -e ClientApp/node_modules ]; then find ClientApp/node_modules -type f; fi; find bin -type f; } | LC_ALL=C sort
'@
        $script:Scenario = $script:Scenario -replace "`r", ''
        function Invoke-SnapshotScenario([string]$install, [string]$lock2) {
            $snapshot = InModuleScope OctoWslTestHost { $script:WslSnapshotScript }
            if ($SnapshotHost -eq 'local') {
                $output = & bash -c $script:Scenario octo-test $snapshot $install $lock2 2>&1 | ForEach-Object { [string]$_ }
                $LASTEXITCODE | Should -Be 0 -Because ($output -join "`n")
                return @($output | Where-Object { $_ })
            }
            $answer = Invoke-OctoWslExe -arguments @('-d', $SnapshotHost, '-e', 'bash', '-c', $script:Scenario, 'octo-test', $snapshot, $install, $lock2)
            $answer.ExitCode | Should -Be 0 -Because $answer.Output
            return @($answer.Output -split "`n" | ForEach-Object { $_.Trim() } | Where-Object { $_ })
        }
    }

    It 'removes the whole node_modules when the package lock changed at the new HEAD' {
        $files = Invoke-SnapshotScenario -install 'finished' -lock2 'lock-2'
        $files | Should -Be @('bin/DebugL/App.dll')
    }

    It 'removes the whole node_modules of an install that did not finish, also at an unchanged lock' {
        $files = Invoke-SnapshotScenario -install 'aborted' -lock2 'lock-1'
        $files | Should -Be @('bin/DebugL/App.dll')
    }

    It 'keeps a finished install with unchanged package files as it is' {
        $files = Invoke-SnapshotScenario -install 'finished' -lock2 'lock-1'
        $files | Should -Be @('ClientApp/node_modules/.package-lock.json', 'ClientApp/node_modules/@angular/build/package.json', 'ClientApp/node_modules/esbuild/bin/esbuild', 'bin/DebugL/App.dll')
    }
}

Describe 'Shell scripts reach WSL with LF (AB#10493)' {
    It 'holds the snapshot script without CR, whatever the line endings of the checkout' {
        $script = InModuleScope OctoWslTestHost { $script:WslSnapshotScript }
        $script | Should -Not -Match "`r"
        $script | Should -Match '^set -euo pipefail\n'
    }

    It 'strips CR from the script after bash -<flags>c and leaves every other argument as it is' -ForEach @(
        @{ flag = '-lc' }, @{ flag = '-c' }
    ) {
        $in = @('-d', 'Ubuntu-24.04', '--cd', '/work', '-e', 'bash', $flag, "set -euo pipefail`r`necho ok`r`n", 'octo-wsl', "value`r", '-e')
        $out = ConvertTo-OctoWslArguments -arguments $in
        $out | Should -HaveCount $in.Count
        $out[7] | Should -BeExactly "set -euo pipefail`necho ok`n"
        $out[0..6] | Should -Be $in[0..6]
        $out[8..10] | Should -Be $in[8..10]
    }

    It 'changes nothing without a shell script' -ForEach @(
        @{ in = @('-l', '-q') },
        @{ in = @('-d', 'Ubuntu-24.04', '-e', 'docker', 'info', "a`r") },
        @{ in = @('-d', 'Ubuntu-24.04', '-e', 'bash', "script.sh`r") }
    ) {
        $out = ConvertTo-OctoWslArguments -arguments $in
        $out | Should -BeExactly $in
    }

    It 'hands wsl.exe the script without CR' -Skip:(-not $IsWindows) {
        $script:SeenArguments = $null
        Mock -ModuleName OctoWslTestHost wsl.exe { $script:SeenArguments = @($args); $global:LASTEXITCODE = 0 }
        $null = Invoke-OctoWslExe -arguments @('-d', 'Ubuntu-24.04', '-e', 'bash', '-lc', "set -euo pipefail`r`necho ok`r`n", 'octo-wsl', 'x')
        $script:SeenArguments | Should -HaveCount 8
        $script:SeenArguments[5] | Should -BeExactly "set -euo pipefail`necho ok`n"
        ($script:SeenArguments -join '') | Should -Not -Match "`r"
    }

    It 'hands wsl.exe a snapshot script read from a CRLF checkout without CR' -Skip:(-not $IsWindows) {
        $repo = Join-Path $TestDrive 'crlf-repo'
        New-Item -ItemType Directory -Force -Path $repo | Out-Null
        & git -C $repo init -q 2>&1 | Out-Null
        & git -C $repo config user.email 'test@example.invalid'
        & git -C $repo config user.name 'test'
        Set-Content -Path (Join-Path $repo 'a.txt') -Value 'a'
        & git -C $repo add -A 2>&1 | Out-Null
        & git -C $repo commit -q -m init 2>&1 | Out-Null
        $lane = Join-Path $TestDrive 'crlf-lane'
        foreach ($folder in @('nuget', '.nuget-packages', '.octo/local-catalog')) { New-Item -ItemType Directory -Force -Path (Join-Path $lane $folder) | Out-Null }
        $original = InModuleScope OctoWslTestHost { $script:WslSnapshotScript }
        try {
            # What a here-string of a CRLF work tree holds.
            InModuleScope OctoWslTestHost -Parameters @{ s = ($original -replace "`n", "`r`n") } { param($s) $script:WslSnapshotScript = $s }
            $script:SeenArguments = $null
            Mock -ModuleName OctoWslTestHost wsl.exe { $script:SeenArguments = @($args); $global:LASTEXITCODE = 0; 'WSL_WORK=/home/dev/w/repo' }
            $result = Sync-OctoWslSnapshot -distro 'Ubuntu-24.04' -repo 'repo' -laneKey 'lane-12345678' -repositoryPath $repo -laneFeed (Join-Path $lane 'nuget') -laneCache (Join-Path $lane '.nuget-packages') -laneCatalog (Join-Path $lane '.octo/local-catalog') -scratchFolder (Join-Path $TestDrive 'crlf-scratch')
            $result.Success | Should -BeTrue
            $script:SeenArguments[3..4] | Should -Be @('bash', '-lc')
            $script:SeenArguments[5] | Should -Not -Match "`r"
            $script:SeenArguments[5] | Should -BeExactly $original
        }
        finally {
            InModuleScope OctoWslTestHost -Parameters @{ s = $original } { param($s) $script:WslSnapshotScript = $s }
        }
    }

    It 'runs the normalised CRLF script in bash' -Skip:(-not (Get-Command bash -ErrorAction SilentlyContinue) -or ($IsWindows -and (Get-Command bash).Source -like "$env:SystemRoot*")) {
        $in = @('-e', 'bash', '-c', "set -euo pipefail`r`necho `"ok `$1`"`r`n", 'octo-test', 'x')
        $out = ConvertTo-OctoWslArguments -arguments $in
        $text = & bash -c $out[3] $out[4] $out[5] 2>&1
        $LASTEXITCODE | Should -Be 0
        $text | Should -Be 'ok x'
    }
}

Describe 'Get-OctoWslRepositoryState' {
    It 'counts a new, not ignored file as a change also with status.showUntrackedFiles=no' {
        $repo = Join-Path $TestDrive 'state-repo'
        New-Item -ItemType Directory -Force -Path $repo | Out-Null
        & git -C $repo init -q
        & git -C $repo -c user.name=t -c user.email=t@example.invalid commit -q --allow-empty -m init
        & git -C $repo config status.showUntrackedFiles no
        (InModuleScope OctoWslTestHost -Parameters @{ r = $repo } { param($r) Get-OctoWslRepositoryState -repositoryPath $r }).Clean | Should -BeTrue
        Set-Content -Path (Join-Path $repo 'A.Tests.cs') -Value 'class A {}'
        $state = InModuleScope OctoWslTestHost -Parameters @{ r = $repo } { param($r) Get-OctoWslRepositoryState -repositoryPath $r }
        $state.Clean | Should -BeFalse
        $state.Changes | Should -Contain '?? A.Tests.cs'
    }
}

Describe 'Get-OctoWslSdkRequirement' {
    It 'takes sdk.version of the nearest global.json, else the default major' {
        $repo = Join-Path $TestDrive 'lane/repo'
        New-Item -ItemType Directory -Force -Path $repo | Out-Null
        (Get-OctoWslSdkRequirement -repositoryPath $repo).Version | Should -Be '10'
        Set-Content -Path (Join-Path $repo 'global.json') -Value '{ "test": { "runner": "Microsoft.Testing.Platform" } }'
        (Get-OctoWslSdkRequirement -repositoryPath $repo).Version | Should -Be '10'
        Set-Content -Path (Join-Path $TestDrive 'lane/global.json') -Value '{ "sdk": { "version": "10.0.404" } }'
        $requirement = Get-OctoWslSdkRequirement -repositoryPath $repo
        $requirement.Version | Should -Be '10.0.404'
        $requirement.Source | Should -Be (Join-Path $TestDrive 'lane/global.json')
        $requirement.RollForward | Should -Be ''
        Set-Content -Path (Join-Path $TestDrive 'lane/global.json') -Value '{ "sdk": { "version": "10.0.100", "rollForward": "latestFeature" } }'
        (Get-OctoWslSdkRequirement -repositoryPath $repo).RollForward | Should -Be 'latestFeature'
    }
}

Describe 'ConvertTo-OctoWslPath' {
    It 'maps <path> to <expected>' -TestCases @(
        @{ path = 'D:\source\Octo\wt-a\repo'; expected = '/mnt/d/source/Octo/wt-a/repo' }
        @{ path = 'C:/Users/dev/'; expected = '/mnt/c/Users/dev' }
        @{ path = 'E:\'; expected = '/mnt/e' }
    ) {
        ConvertTo-OctoWslPath -path $path | Should -Be $expected
    }

    It 'refuses a path WSL cannot reach through /mnt' -TestCases @(@{ path = '\\server\share\x' }, @{ path = 'relative\x' }, @{ path = '/home/dev' }) {
        { ConvertTo-OctoWslPath -path $path } | Should -Throw '*only paths on a drive letter*'
    }
}

Describe 'ConvertTo-OctoBashLiteral' {
    It 'quotes a value as one bash word' {
        ConvertTo-OctoBashLiteral -value "it's" | Should -Be "'it'\''s'"
        ConvertTo-OctoBashLiteral -value '' | Should -Be "''"
    }
}

Describe 'Get-OctoWslLaneKey' {
    It 'names the lane folder after the environment or the lane, with a hash of its path' {
        Get-OctoWslLaneKey -environment 'ab-feature' -lanePath 'D:\src\wt-ab-feature' | Should -Match '^ab-feature-[0-9a-f]{8}$'
        Get-OctoWslLaneKey -lanePath 'D:\src\branches\main' | Should -Match '^main-[0-9a-f]{8}$'
        Get-OctoWslLaneKey -lanePath 'D:\src\branches\main\' | Should -Be (Get-OctoWslLaneKey -lanePath 'd:\src\branches\main')
        Get-OctoWslLaneKey -lanePath 'D:\src\branches\main' | Should -Not -Be (Get-OctoWslLaneKey -lanePath 'D:\other\branches\main')
        Get-OctoWslLaneKey -environment 'a b/c' -lanePath 'D:\x' | Should -Match '^a-b-c-[0-9a-f]{8}$'
    }
}

Describe 'Get-OctoWslDotnetArguments' {
    It 'passes the environment and the arguments as words, never through a second shell' {
        $arguments = Get-OctoWslDotnetArguments -distro 'Ubuntu-24.04' -workingDirectory '/home/dev/w/repo' -arguments @('test', 'a b.csproj', '--filter', 'Name~x|y') -environment ([ordered]@{ B = '2'; A = 'it''s 1' })
        $arguments[0..5] | Should -Be @('-d', 'Ubuntu-24.04', '--cd', '/home/dev/w/repo', '-e', 'bash')
        $arguments[6] | Should -Be '-lc'
        $arguments[7] | Should -Match 'exec env'
        $arguments[8..($arguments.Count - 1)] | Should -Be @('octo-wsl', '2', 'A=it''s 1', 'B=2', 'test', 'a b.csproj', '--filter', 'Name~x|y')
    }

    It 'refuses a variable name a shell could misread' {
        { Get-OctoWslDotnetArguments -distro 'd' -workingDirectory '/w' -arguments @('test') -environment @{ 'A;rm' = '1' } } | Should -Throw '*cannot be passed to WSL*'
    }
}

Describe 'Sync-OctoWslSnapshot' {
    BeforeAll {
        function New-GitRepo([string]$path) {
            New-Item -ItemType Directory -Force -Path $path | Out-Null
            & git -C $path init -q 2>&1 | Out-Null
            & git -C $path config user.email 'test@example.invalid'
            & git -C $path config user.name 'test'
            & git -C $path config core.autocrlf true
            Set-Content -Path (Join-Path $path 'a.txt') -Value "line1`r`nline2" -NoNewline
            & git -C $path add -A 2>&1 | Out-Null
            & git -C $path commit -q -m init 2>&1 | Out-Null
        }
        $script:Lane = Join-Path $TestDrive 'lane'
        foreach ($folder in @('nuget', '.nuget-packages', '.octo/local-catalog')) { New-Item -ItemType Directory -Force -Path (Join-Path $script:Lane $folder) | Out-Null }
        $script:Common = @{ distro = 'Ubuntu-24.04'; repo = 'repo'; laneKey = 'lane-12345678'; laneFeed = (Join-Path $script:Lane 'nuget'); laneCache = (Join-Path $script:Lane '.nuget-packages'); laneCatalog = (Join-Path $script:Lane '.octo/local-catalog'); scratchFolder = (Join-Path $TestDrive 'scratch') }
    }

    It 'refuses a dirty work tree and names the change' {
        $repo = Join-Path $script:Lane 'dirty'
        New-GitRepo $repo
        Set-Content -Path (Join-Path $repo 'b.txt') -Value 'new'
        Mock -ModuleName OctoWslTestHost Invoke-OctoWslExe { throw 'wsl must not be called' }
        $result = Sync-OctoWslSnapshot @script:Common -repositoryPath $repo
        $result.Success | Should -BeFalse
        $result.Error | Should -Match 'not clean .*b\.txt.*tests exactly the HEAD commit'
        $result.Head | Should -Match '^[0-9a-f]{40}$'
    }

    It 'archives HEAD with the line endings stored in git and hands it to WSL' -Skip:(-not $IsWindows) {
        $repo = Join-Path $script:Lane 'clean'
        New-GitRepo $repo
        Mock -ModuleName OctoWslTestHost Invoke-OctoWslExe {
            # The archive exists while WSL reads it: keep a copy for the assertions.
            $windows = $arguments[9] -replace '^/mnt/(\w)/', '$1:/'
            Copy-Item -LiteralPath $windows -Destination (Join-Path $TestDrive 'seen.tar')
            Set-Content -LiteralPath (Join-Path $TestDrive 'seen.args') -Value $arguments
            [pscustomobject]@{ ExitCode = 0; Output = "synced`nWSL_WORK=/home/dev/.octo-devstack/wsl/lane-12345678/repo" }
        }
        $result = Sync-OctoWslSnapshot @script:Common -repositoryPath $repo
        $result.Success | Should -BeTrue
        $result.WorkPath | Should -Be '/home/dev/.octo-devstack/wsl/lane-12345678/repo'
        $result.Head | Should -Be ((& git -C $repo rev-parse HEAD) | Select-Object -First 1)
        $seen = @(Get-Content -LiteralPath (Join-Path $TestDrive 'seen.args'))
        $seen[0..4] | Should -Be @('-d', 'Ubuntu-24.04', '-e', 'bash', '-lc')
        $seen[-8..-7] | Should -Be @('.octo-devstack/wsl/lane-12345678', 'repo')
        $seen[-5] | Should -Be (ConvertTo-OctoWslPath (Join-Path $script:Lane 'nuget'))
        # No global.json above the repository: an empty last argument (wsl.exe takes empty arguments).
        $seen[-1] | Should -BeNullOrEmpty
        # The archive is gone afterwards; its content has the LF stored in git, not the CRLF of the work tree.
        @(Get-ChildItem -LiteralPath (Join-Path $TestDrive 'scratch') -Filter '*.tar').Count | Should -Be 0
        $extract = Join-Path $TestDrive 'extract'
        New-Item -ItemType Directory -Force -Path $extract | Out-Null
        & (Join-Path $env:SystemRoot 'System32/tar.exe') -xf (Join-Path $TestDrive 'seen.tar') -C $extract
        [IO.File]::ReadAllText((Join-Path $extract 'a.txt')) | Should -Be "line1`nline2"
    }

    It 'hands WSL the global.json the repository inherits from the lane, and none when the repository has its own' {
        $lane = Join-Path $TestDrive 'inherit-lane'
        $repo = Join-Path $lane 'repo'
        New-Item -ItemType Directory -Force -Path $repo | Out-Null
        Set-Content -Path (Join-Path $lane 'global.json') -Value '{ "test": { "runner": "Microsoft.Testing.Platform" } }'
        InModuleScope OctoWslTestHost -Parameters @{ r = $repo } { param($r) Get-OctoInheritedGlobalJson -repositoryPath $r } | Should -Be (Join-Path $lane 'global.json')
        Set-Content -Path (Join-Path $repo 'global.json') -Value '{ }'
        InModuleScope OctoWslTestHost -Parameters @{ r = $repo } { param($r) Get-OctoInheritedGlobalJson -repositoryPath $r } | Should -BeNullOrEmpty
        $script = InModuleScope OctoWslTestHost { $script:WslSnapshotScript }
        $script | Should -Match ([regex]::Escape('then cp -f "$parentjson" "$root/global.json"; else rm -f "$root/global.json"; fi'))
    }

    It 'reports a failing WSL step with its last lines' -Skip:(-not $IsWindows) {
        $repo = Join-Path $script:Lane 'fails'
        New-GitRepo $repo
        Mock -ModuleName OctoWslTestHost Invoke-OctoWslExe { [pscustomobject]@{ ExitCode = 23; Output = "rsync: something`nrsync error: some files could not be transferred" } }
        $result = Sync-OctoWslSnapshot @script:Common -repositoryPath $repo
        $result.Success | Should -BeFalse
        $result.Error | Should -Match 'could not be put into WSL Ubuntu-24\.04 \(exit 23\).*rsync error'
    }
}

Describe 'The WSL work folders of a lane' {
    It 'are recorded per distro and deleted with the lane, the marker after them' {
        $lane = Join-Path $TestDrive 'wt-feat'
        $key = Get-OctoWslLaneKey -environment 'feat' -lanePath $lane
        Register-OctoWslLaneFolder -lanePath $lane -distro 'Ubuntu-24.04' -laneKey $key
        Register-OctoWslLaneFolder -lanePath $lane -distro 'Ubuntu-24.04' -laneKey $key
        Register-OctoWslLaneFolder -lanePath $lane -distro 'Debian' -laneKey $key
        @(Read-OctoWslLaneFolders -lanePath $lane).Count | Should -Be 2

        $script:Removals = [System.Collections.Generic.List[string]]::new()
        Mock -ModuleName OctoWslTestHost Test-OctoWslAvailable { [pscustomobject]@{ Available = $true; Reason = $null } }
        Mock -ModuleName OctoWslTestHost Invoke-OctoWslExe { if ($arguments[0] -eq '-l') { return [pscustomobject]@{ ExitCode = 0; Output = "Ubuntu-24.04`nDebian" } }; $script:Removals.Add($arguments -join ' '); [pscustomobject]@{ ExitCode = 0; Output = '' } }
        $result = Remove-OctoWslLaneFolder -lanePath $lane
        @($result.Removed) | Should -Be @("Ubuntu-24.04:~/.octo-devstack/wsl/$key", "Debian:~/.octo-devstack/wsl/$key")
        @($result.Errors).Count | Should -Be 0
        $script:Removals[0] | Should -Be ('-d Ubuntu-24.04 -e bash -c rm -rf -- "$HOME/.octo-devstack/wsl/$1" octo-wsl ' + $key)
        Test-Path (Get-OctoWslMarkerPath -lanePath $lane) | Should -BeFalse
    }

    It 'keeps the marker and names the folder when a removal fails, and never deletes a key that is not this lane''s' {
        $lane = Join-Path $TestDrive 'wt-odd'
        $own = Get-OctoWslLaneKey -environment 'odd' -lanePath $lane
        $foreign = Get-OctoWslLaneKey -environment 'odd' -lanePath (Join-Path $TestDrive 'wt-other')
        Register-OctoWslLaneFolder -lanePath $lane -distro 'Ubuntu-24.04' -laneKey $own
        $marker = Get-OctoWslMarkerPath -lanePath $lane
        $odd = foreach ($key in @('../..', '..', '.', $foreign, 'odd-1234567', ".-$(($own -split '-')[-1])")) { [pscustomobject]@{ distro = 'Ubuntu-24.04'; laneKey = $key; folder = 'x' } }
        $entries = @(Get-Content $marker -Raw | ConvertFrom-Json) + @($odd)
        Set-Content -LiteralPath $marker -Value (ConvertTo-Json -InputObject $entries)
        Mock -ModuleName OctoWslTestHost Test-OctoWslAvailable { [pscustomobject]@{ Available = $true; Reason = $null } }
        $script:Removals = [System.Collections.Generic.List[string]]::new()
        Mock -ModuleName OctoWslTestHost Invoke-OctoWslExe { if ($arguments[0] -eq '-l') { return [pscustomobject]@{ ExitCode = 1; Output = 'wsl failed' } }; $script:Removals.Add($arguments[-1]); [pscustomobject]@{ ExitCode = 1; Output = 'Permission denied' } }
        $result = Remove-OctoWslLaneFolder -lanePath $lane
        @($result.Errors) | Should -HaveCount 7
        foreach ($key in @('../..', '..', '.', $foreign, 'odd-1234567')) {
            $result.Errors -join ' ' | Should -Match ("refused to delete the WSL folder of lane key '" + [regex]::Escape($key) + "': it is not a folder of this lane")
        }
        $result.Errors -join ' ' | Should -Match 'not removed \(exit 1\): Permission denied'
        # The distro list failed too (mock): the error names the way out.
        $result.Errors -join ' ' | Should -Match 'gone for good, delete .*wsl.json'
        Test-Path $marker | Should -BeTrue
        @($script:Removals) | Should -Be @($own)
    }

    It 'reports an error and keeps the marker when folders are pending but WSL is not available' {
        $lane = Join-Path $TestDrive 'wt-nowsl'
        $key = Get-OctoWslLaneKey -environment 'nowsl' -lanePath $lane
        Register-OctoWslLaneFolder -lanePath $lane -distro 'Ubuntu-24.04' -laneKey $key
        Mock -ModuleName OctoWslTestHost Test-OctoWslAvailable { [pscustomobject]@{ Available = $false; Reason = 'wsl.exe missing' } }
        Mock -ModuleName OctoWslTestHost Invoke-OctoWslExe { throw 'not called' }
        $result = Remove-OctoWslLaneFolder -lanePath $lane
        @($result.Removed).Count | Should -Be 0
        @($result.Errors) | Should -HaveCount 1
        $result.Errors[0] | Should -Match 'WSL is not available: the work folders Ubuntu-24.04:.* were not removed'
        Test-Path (Get-OctoWslMarkerPath -lanePath $lane) | Should -BeTrue
    }

    It 'counts the folder of a distro that is no longer registered as removed and deletes the marker' {
        $lane = Join-Path $TestDrive 'wt-gone'
        $key = Get-OctoWslLaneKey -environment 'gone' -lanePath $lane
        Register-OctoWslLaneFolder -lanePath $lane -distro 'Old-Distro' -laneKey $key
        Register-OctoWslLaneFolder -lanePath $lane -distro 'Ubuntu-24.04' -laneKey $key
        Mock -ModuleName OctoWslTestHost Test-OctoWslAvailable { [pscustomobject]@{ Available = $true; Reason = $null } }
        $script:Removals = [System.Collections.Generic.List[string]]::new()
        Mock -ModuleName OctoWslTestHost Invoke-OctoWslExe { if ($arguments[0] -eq '-l') { return [pscustomobject]@{ ExitCode = 0; Output = 'Ubuntu-24.04' } }; $script:Removals.Add($arguments[1]); [pscustomobject]@{ ExitCode = 0; Output = '' } }
        $result = Remove-OctoWslLaneFolder -lanePath $lane
        @($result.Errors).Count | Should -Be 0
        @($result.Removed) | Should -Be @("Old-Distro:~/.octo-devstack/wsl/$key (distro no longer registered)", "Ubuntu-24.04:~/.octo-devstack/wsl/$key")
        @($script:Removals) | Should -Be @('Ubuntu-24.04')
        Test-Path (Get-OctoWslMarkerPath -lanePath $lane) | Should -BeFalse
    }

    It 'does nothing without a marker' {
        Mock -ModuleName OctoWslTestHost Test-OctoWslAvailable { throw 'not asked' }
        Mock -ModuleName OctoWslTestHost Invoke-OctoWslExe { throw 'not called' }
        $result = Remove-OctoWslLaneFolder -lanePath (Join-Path $TestDrive 'wt-none')
        @($result.Removed).Count | Should -Be 0
    }
}

Describe 'ConvertTo-OctoWslRepoPath' {
    It 'maps a path of the repository into its snapshot and refuses one outside it' {
        $repo = Join-Path $TestDrive 'repo'
        ConvertTo-OctoWslRepoPath -workPath '/home/dev/w/repo/' -repositoryPath $repo -path (Join-Path $repo 'tests/A/A.csproj') | Should -Be '/home/dev/w/repo/tests/A/A.csproj'
        ConvertTo-OctoWslRepoPath -workPath '/home/dev/w/repo' -repositoryPath $repo -path $repo | Should -Be '/home/dev/w/repo'
        { ConvertTo-OctoWslRepoPath -workPath '/w' -repositoryPath $repo -path (Join-Path $TestDrive 'other/x') } | Should -Throw '*outside the repository*'
    }
}
