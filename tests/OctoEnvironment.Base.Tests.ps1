#Requires -Modules Pester
<#
    Pester tests for feature environments (OctoEnvironment.psm1): the origin base of a new environment and the atomic create.

    Part of the OctoEnvironment tests, split over several files so they can run in parallel
    (tests/Invoke-ParallelPester.ps1). Setup and fixtures: tests/OctoEnvironment.TestHelpers.ps1 - everything runs in
    TestDrive, see OctoEnvironment.Tests.ps1.

    Run:  Invoke-Pester ./tests/OctoEnvironment.Base.Tests.ps1
#>

BeforeAll { . (Join-Path $PSScriptRoot 'OctoEnvironment.TestHelpers.ps1') }

AfterAll { Restore-OctoEnvironmentTestState }

Describe 'Environment base: origin instead of the local checkout (AB#8815)' {
    BeforeAll {
        # A commit that only origin has: pushed from a second clone, so the base checkout's remote ref is stale too.
        function Add-OriginCommit([string]$name, [string]$file = 'upstream.txt') {
            $clone = Join-Path $TestDrive "clones/$name-$([Guid]::NewGuid().ToString('N').Substring(0, 8))"
            Invoke-TestGit $TestDrive clone -q (Join-Path $TestDrive "origins/$name.git") $clone | Out-Null
            Set-Content -Path (Join-Path $clone $file) -Value 'upstream'
            Invoke-TestGit $clone add -A | Out-Null
            Invoke-TestGit $clone commit -q -m "upstream $name" | Out-Null
            Invoke-TestGit $clone push -q origin main | Out-Null
            return [string](Invoke-TestGit $clone rev-parse HEAD)
        }
    }
    BeforeEach { $script:ws = New-FakeWorkspace }

    It 'a consumer starts from the fetched origin/main, and the drift of the stale local checkout is reported' {
        New-OctoEnvironment -env 'env-o' -repos octo-sdk -branchName 'feature/o' -Json | Out-Null
        $identity = Join-Path $ws.Main 'octo-identity-services'
        $local = [string](Invoke-TestGit $identity rev-parse HEAD)
        $upstream = Add-OriginCommit 'octo-identity-services'

        $doc = Get-Doc (Add-OctoEnvironmentRepo -env 'env-o' -repo octo-identity-services -role consumer -Json -WarningAction SilentlyContinue)
        $doc.data.success | Should -BeTrue
        $wt = Join-Path $ws.Root 'wt-env-o/octo-identity-services'
        (Invoke-TestGit $wt rev-parse HEAD) | Should -Be $upstream
        (Invoke-TestGit $identity rev-parse HEAD) | Should -Be $local          # the base checkout itself is not moved
        @($doc.data.baseDrift).Count | Should -Be 1
        $doc.data.baseDrift[0].repo | Should -Be 'octo-identity-services'
        $doc.data.baseDrift[0].baseRef | Should -Be 'origin/main'
        $doc.data.baseDrift[0].behind | Should -Be 1
        $doc.data.baseDrift[0].ahead | Should -Be 0
        $doc.data.baseDrift[0].localCommit | Should -Be $local
        ($doc.data.warnings -join ' ') | Should -Match 'octo-identity-services: the local checkout .* is 1 commit\(s\) behind and 0 ahead of origin/main'
        $entry = (Get-Content (Join-Path $ws.Root 'wt-env-o/.octo/environment.json') -Raw | ConvertFrom-Json).repos | Where-Object name -eq 'octo-identity-services'
        $entry.baseCommit | Should -Be $upstream
        $entry.baseRef | Should -Be 'origin/main'
        # a consumer at origin's commit has no unpushed work: Remove is not blocked
        (Get-Doc (Get-OctoEnvironment -env 'env-o' -Json)).data.repos | Where-Object name -eq 'octo-identity-services' | ForEach-Object unpushed | Should -Be 0
    }

    It '-localBase keeps the local checkout''s commit (also when it is ahead of origin)' {
        New-OctoEnvironment -env 'env-l' -repos octo-sdk -branchName 'feature/l' -Json | Out-Null
        $identity = Join-Path $ws.Main 'octo-identity-services'
        Add-OriginCommit 'octo-identity-services' | Out-Null
        Set-Content -Path (Join-Path $identity 'local.txt') -Value 'local'
        Invoke-TestGit $identity add -A | Out-Null
        Invoke-TestGit $identity commit -q -m 'local only' | Out-Null
        $local = [string](Invoke-TestGit $identity rev-parse HEAD)

        $doc = Get-Doc (Add-OctoEnvironmentRepo -env 'env-l' -repo octo-identity-services -role consumer -localBase -Json)
        $doc.data.localBase | Should -BeTrue
        @($doc.data.baseDrift).Count | Should -Be 0
        (Invoke-TestGit (Join-Path $ws.Root 'wt-env-l/octo-identity-services') rev-parse HEAD) | Should -Be $local
        $doc.data.added[0].baseRef | Should -Be 'HEAD'

        # without the switch: 1 behind, 1 ahead
        $doc = Get-Doc (Add-OctoEnvironmentRepo -env 'env-l' -repo octo-cli -role consumer -Json)
        @($doc.data.baseDrift).Count | Should -Be 0     # octo-cli is in step with origin
    }

    It 'a new feature branch starts from origin/main without tracking it; an existing branch is not rebased' {
        $upstream = Add-OriginCommit 'octo-sdk'
        Invoke-TestGit (Join-Path $ws.Main 'mm-common') branch 'feature/n' | Out-Null
        Add-OriginCommit 'mm-common' | Out-Null
        $doc = Get-Doc (New-OctoEnvironment -env 'env-n' -repos 'octo-sdk,mm-common' -branchName 'feature/n' -Json -WarningAction SilentlyContinue)
        $doc.data.success | Should -BeTrue
        $sdk = Join-Path $ws.Root 'wt-env-n/octo-sdk'
        (Invoke-TestGit $sdk rev-parse HEAD) | Should -Be $upstream
        (& git -C $sdk config --get 'branch.feature/n.merge') | Should -BeNullOrEmpty
        @($doc.data.baseDrift.repo) | Should -Be @('octo-sdk')
        # mm-common: the existing branch decides - still at the old commit, baseCommit = merge base, no drift row
        $common = $doc.data.manifest.repos | Where-Object name -eq 'mm-common'
        (Invoke-TestGit (Join-Path $ws.Root 'wt-env-n/mm-common') rev-parse HEAD) | Should -Be (Invoke-TestGit (Join-Path $ws.Main 'mm-common') rev-parse HEAD)
        $common.baseCommit | Should -Be (Invoke-TestGit (Join-Path $ws.Main 'mm-common') rev-parse HEAD)
        $common.baseRef | Should -Be 'feature/n'
    }

    It 'an existing branch that forked before the base checkout''s HEAD gives no drift row' {
        $cli = Join-Path $ws.Main 'octo-cli'
        Invoke-TestGit $cli branch 'feature/old' | Out-Null
        Set-Content -Path (Join-Path $cli 'later.txt') -Value 'later'
        Invoke-TestGit $cli add -A | Out-Null
        Invoke-TestGit $cli commit -q -m 'main moved on' | Out-Null
        Invoke-TestGit $cli push -q origin main | Out-Null
        $doc = Get-Doc (New-OctoEnvironment -env 'env-old' -repos octo-cli -branchName 'feature/old' -Json)
        $doc.data.success | Should -BeTrue
        @($doc.data.baseDrift).Count | Should -Be 0
        $doc.data.manifest.repos[0].baseCommit | Should -Be (Invoke-TestGit $cli rev-parse 'feature/old')
    }

    It 'network calls never ask for credentials on the terminal, and the setting does not stay behind' {
        $before = $env:GIT_TERMINAL_PROMPT
        InModuleScope OctoEnvironment -Parameters @{ repo = (Join-Path $ws.Main 'octo-cli') } {
            (Invoke-OctoEnvironmentGit -path $repo -arguments @('config', '--get', 'user.name') -noPrompt).ExitCode | Should -BeIn @(0, 1)
            # with an upstream: fetch; without: ls-remote, then fetch
            foreach ($upstreamExit in @(0, 1)) {
                $script:seen = @()
                $script:upstreamExit = $upstreamExit
                Mock Invoke-OctoEnvironmentGit {
                    $script:seen += , @{ Arguments = $arguments; NoPrompt = [bool]$noPrompt }
                    if ($arguments -contains '@{upstream}') { return [pscustomobject]@{ ExitCode = $script:upstreamExit; Output = @('origin/main') } }
                    if ($arguments[0] -eq 'ls-remote') { return [pscustomobject]@{ ExitCode = 0; Output = @("ref: refs/heads/main`tHEAD") } }
                    [pscustomobject]@{ ExitCode = 0; Output = @('0123456789abcdef') }
                }
                Resolve-OctoEnvironmentBase -source $repo | Out-Null
                $network = @($script:seen | Where-Object { $_.Arguments[0] -in 'fetch', 'ls-remote' })
                $network.Count | Should -Be (1 + $upstreamExit)
                foreach ($call in $network) { $call.NoPrompt | Should -BeTrue }
                ($network | Where-Object { $_.Arguments[0] -eq 'fetch' }).Arguments[-1] | Should -Be '+refs/heads/main:refs/remotes/origin/main'
            }
        }
        $env:GIT_TERMINAL_PROMPT | Should -Be $before
    }

    It 'a base checkout without an upstream uses origin''s default branch; an unreachable origin falls back to the last fetched ref with a warning' {
        $cli = Join-Path $ws.Main 'octo-cli'
        $upstream = Add-OriginCommit 'octo-cli'
        Invoke-TestGit $cli checkout -q --detach | Out-Null
        New-OctoEnvironment -env 'env-d' -repos octo-sdk -branchName 'feature/d' -Json | Out-Null
        $doc = Get-Doc (Add-OctoEnvironmentRepo -env 'env-d' -repo octo-cli -role consumer -Json -WarningAction SilentlyContinue)
        (Invoke-TestGit (Join-Path $ws.Root 'wt-env-d/octo-cli') rev-parse HEAD) | Should -Be $upstream

        # origin renamed its default branch: the stale local origin/HEAD (main) must not decide
        $common = Join-Path $ws.Main 'mm-common'
        $bare = Join-Path $TestDrive 'origins/mm-common.git'
        Invoke-TestGit $common push -q origin 'main:trunk' | Out-Null
        Invoke-TestGit $bare symbolic-ref HEAD refs/heads/trunk | Out-Null
        $clone = Join-Path $TestDrive 'clones/mm-common-trunk'
        Invoke-TestGit $TestDrive clone -q $bare $clone | Out-Null
        Set-Content -Path (Join-Path $clone 'trunk.txt') -Value 'trunk'
        Invoke-TestGit $clone add -A | Out-Null
        Invoke-TestGit $clone commit -q -m 'on trunk' | Out-Null
        Invoke-TestGit $clone push -q origin trunk | Out-Null
        Invoke-TestGit $common remote set-head origin main | Out-Null
        Invoke-TestGit $common checkout -q --detach | Out-Null
        $doc = Get-Doc (Add-OctoEnvironmentRepo -env 'env-d' -repo mm-common -role consumer -Json -WarningAction SilentlyContinue)
        $doc.data.added[0].baseRef | Should -Be 'origin/trunk'
        (Invoke-TestGit (Join-Path $ws.Root 'wt-env-d/mm-common') rev-parse HEAD) | Should -Be (Invoke-TestGit $clone rev-parse HEAD)

        $identity = Join-Path $ws.Main 'octo-identity-services'
        Invoke-TestGit $identity remote set-url origin (Join-Path $TestDrive 'origins/gone.git') | Out-Null
        $doc = Get-Doc (Add-OctoEnvironmentRepo -env 'env-d' -repo octo-identity-services -role consumer -Json -WarningAction SilentlyContinue)
        $doc.data.success | Should -BeTrue
        ($doc.data.warnings -join ' ') | Should -Match 'git fetch origin main failed'
        (Invoke-TestGit (Join-Path $ws.Root 'wt-env-d/octo-identity-services') rev-parse HEAD) | Should -Be (Invoke-TestGit $identity rev-parse HEAD)
    }

    It 'says which environment repositories are newer than the seeded packages and which libraries outside are behind' {
        Add-OriginCommit 'octo-sdk' | Out-Null
        Add-OriginCommit 'octo-construction-kit-engine' | Out-Null
        $doc = Get-Doc (New-OctoEnvironment -env 'env-f' -repos octo-sdk -branchName 'feature/f' -Json -WarningAction SilentlyContinue)
        $doc.data.success | Should -BeTrue
        @($doc.data.feedSnapshot.rebuildInEnvironment) | Should -Be @('octo-sdk')
        @($doc.data.feedSnapshot.staleProducers).Count | Should -Be 1
        $doc.data.feedSnapshot.staleProducers[0].repo | Should -Be 'octo-construction-kit-engine'
        $doc.data.feedSnapshot.staleProducers[0].behind | Should -Be 1
        @($doc.data.feedSnapshot.staleProducers[0].consumedBy) | Should -Be @('octo-sdk')
        ($doc.data.feedSnapshot.hints -join ' ') | Should -Match 'Invoke-BuildEnvironment -env env-f rebuilds them'
        ($doc.data.feedSnapshot.hints -join ' ') | Should -Match 'Add-OctoEnvironmentRepo -env env-f -repo octo-construction-kit-engine -role consumer'

        # a later Add-OctoEnvironmentRepo of a repository in step with origin still reports the earlier one
        $doc = Get-Doc (Add-OctoEnvironmentRepo -env 'env-f' -repo octo-identity-services -role consumer -Json)
        @($doc.data.baseDrift).Count | Should -Be 0
        @($doc.data.feedSnapshot.rebuildInEnvironment) | Should -Be @('octo-sdk')
        @($doc.data.feedSnapshot.staleProducers.repo) | Should -Be @('octo-construction-kit-engine')
        @($doc.data.feedSnapshot.staleProducers[0].consumedBy) | Should -Be @('octo-sdk')   # identity consumes only mm-common
        # an added consumer in step with origin that reaches the engine (through the sdk) is named too: it is rebuilt
        # against the stale package just the same
        $doc = Get-Doc (Add-OctoEnvironmentRepo -env 'env-f' -repo octo-asset-repo-services -role consumer -Json)
        @($doc.data.feedSnapshot.rebuildInEnvironment) | Should -Be @('octo-sdk')
        @($doc.data.feedSnapshot.staleProducers.repo) | Should -Be @('octo-construction-kit-engine')
        @($doc.data.feedSnapshot.staleProducers[0].consumedBy | Sort-Object) | Should -Be @('octo-asset-repo-services', 'octo-sdk')

        # in step with origin, or -localBase: nothing to say
        $doc = Get-Doc (New-OctoEnvironment -env 'env-g' -repos octo-cli -branchName 'feature/g' -Json)
        @($doc.data.feedSnapshot.rebuildInEnvironment).Count | Should -Be 0
        @($doc.data.feedSnapshot.hints).Count | Should -Be 0
        $doc = Get-Doc (New-OctoEnvironment -env 'env-h' -repos octo-sdk -branchName 'feature/h' -localBase -Json)
        @($doc.data.feedSnapshot.staleProducers).Count | Should -Be 0
        $doc.data.feedSnapshot.checked | Should -BeTrue
    }

    It 'names a library whose base-lane package was built from an older commit than its pulled checkout, also in Invoke-BuildEnvironment (AB#9808)' {
        # The base lane packed the engine and the sdk at their first commit; then both checkouts were pulled, not rebuilt.
        $engine = Join-Path $ws.Main 'octo-construction-kit-engine'
        $sdk = Join-Path $ws.Main 'octo-sdk'
        $packedEngine = [string](Invoke-TestGit $engine rev-parse HEAD)
        $packedSdk = [string](Invoke-TestGit $sdk rev-parse HEAD)
        foreach ($pair in @(@('Meshmakers.Octo.Runtime.Engine', $packedEngine), @('Meshmakers.Octo.Sdk.Common', $packedSdk))) {
            $file = Join-Path $ws.Main "nuget/$($pair[0]).999.0.0.nupkg"
            Remove-Item -LiteralPath $file -Force
            $zip = [System.IO.Compression.ZipFile]::Open($file, 'Create')
            try {
                $writer = [System.IO.StreamWriter]::new($zip.CreateEntry("$($pair[0]).nuspec").Open())
                $writer.Write("<package><metadata><id>$($pair[0])</id><repository type=""git"" url=""https://example.invalid/x"" commit=""$($pair[1])"" /></metadata></package>")
                $writer.Dispose()
            }
            finally { $zip.Dispose() }
        }
        Add-OriginCommit 'octo-construction-kit-engine' | Out-Null
        Add-OriginCommit 'octo-sdk' | Out-Null
        foreach ($checkout in @($engine, $sdk)) { Invoke-TestGit $checkout pull -q --ff-only | Out-Null }

        $doc = Get-Doc (New-OctoEnvironment -env 'env-p' -repos octo-sdk -branchName 'feature/p' -Json -WarningAction SilentlyContinue)
        $doc.data.success | Should -BeTrue
        @($doc.data.baseDrift).Count | Should -Be 0                                    # the checkouts are in step with origin ...
        @($doc.data.feedSnapshot.rebuildInEnvironment) | Should -Be @('octo-sdk')      # ... their packages are not
        $doc.data.feedSnapshot.checked | Should -BeTrue
        @($doc.data.feedSnapshot.staleProducers.repo) | Should -Be @('octo-construction-kit-engine')
        $doc.data.feedSnapshot.staleProducers[0].builtFrom | Should -Be $packedEngine
        $doc.data.feedSnapshot.staleProducers[0].builtFromSource | Should -Be 'package'
        $doc.data.feedSnapshot.staleProducers[0].behind | Should -Be 1
        ($doc.data.feedSnapshot.hints -join ' ') | Should -Match 'Add-OctoEnvironmentRepo -env env-p -repo octo-construction-kit-engine -role consumer'

        $build = Get-Doc (Invoke-BuildEnvironment -env 'env-p' -DryRun -Json -WarningAction SilentlyContinue)
        @($build.data.feedSnapshot.staleProducers.repo) | Should -Be @('octo-construction-kit-engine')
        $build.data.feedSnapshot.checked | Should -BeTrue
    }

    It 'builds the lane once, then still names the stale producer (AB#9808)' {
        Add-OriginCommit 'octo-sdk' | Out-Null
        Add-OriginCommit 'octo-construction-kit-engine' | Out-Null
        $doc = Get-Doc (New-OctoEnvironment -env 'env-r' -repos octo-sdk -branchName 'feature/r' -Json -WarningAction SilentlyContinue)
        @($doc.data.feedSnapshot.staleProducers.repo) | Should -Be @('octo-construction-kit-engine')

        # A lane build packs octo-sdk from its worktree into the lane feed: that package is as new as the worktree.
        $worktreeHead = [string](Invoke-TestGit (Join-Path $ws.Root 'wt-env-r/octo-sdk') rev-parse HEAD)
        $file = Join-Path $ws.Root 'wt-env-r/nuget/Meshmakers.Octo.Sdk.Common.999.0.0.nupkg'
        if (Test-Path -LiteralPath $file) { Remove-Item -LiteralPath $file -Force }
        $zip = [System.IO.Compression.ZipFile]::Open($file, 'Create')
        try {
            $writer = [System.IO.StreamWriter]::new($zip.CreateEntry('Meshmakers.Octo.Sdk.Common.nuspec').Open())
            $writer.Write("<package><metadata><id>Meshmakers.Octo.Sdk.Common</id><repository type=""git"" url=""https://example.invalid/x"" commit=""$worktreeHead"" /></metadata></package>")
            $writer.Dispose()
        }
        finally { $zip.Dispose() }

        # The base lane's package is still older than the worktree, so the engine stays named on every later build.
        $build = Get-Doc (Invoke-BuildEnvironment -env 'env-r' -DryRun -Json -WarningAction SilentlyContinue)
        $build.data.feedSnapshot.checked | Should -BeTrue
        @($build.data.feedSnapshot.rebuildInEnvironment) | Should -Be @('octo-sdk')
        @($build.data.feedSnapshot.staleProducers.repo) | Should -Be @('octo-construction-kit-engine')
        @($build.data.feedSnapshot.staleProducers[0].consumedBy) | Should -Be @('octo-sdk')
    }

    It 'reports a check that could not be made as failed, not as an empty list (AB#9808)' {
        Add-OriginCommit 'octo-sdk' | Out-Null
        New-OctoEnvironment -env 'env-q' -repos octo-sdk -branchName 'feature/q' -Json -WarningAction SilentlyContinue | Out-Null
        InModuleScope OctoEnvironment -Parameters @{ main = $ws.Main } {
            $manifest = Read-OctoEnvironmentManifest -env 'env-q'
            $manifest['repos'][0]['baseCommit'] = '0123456789abcdef0123456789abcdef01234567'   # a commit git does not know
            $report = Get-OctoEnvironmentFeedSnapshotReport -env 'env-q' -manifest $manifest -basePath $main -noFetch
            $report.checked | Should -BeFalse
            ($report.errors -join ' ') | Should -Match 'octo-sdk: git rev-list'
            ($report.hints -join ' ') | Should -Match 'stale-package check is incomplete'
        }
    }
}

Describe 'New-OctoEnvironment is atomic (AB#8815)' {
    BeforeEach {
        $script:ws = New-FakeWorkspace
        $script:common = Join-Path $ws.Main 'mm-common'
        $script:engine = Join-Path $ws.Main 'octo-construction-kit-engine'
        $script:sdk = Join-Path $ws.Main 'octo-sdk'
        $script:envPath = Join-Path $ws.Root 'wt-env-x'
    }

    It 'rolls back worktrees, folder and the branches it created - never a branch that existed - and the same call succeeds after the fix' {
        Invoke-TestGit $common branch 'feature/x' | Out-Null          # existed before: must survive the rollback
        Invoke-TestGit $sdk checkout -q -b 'feature/x' | Out-Null     # checked out in the base lane: worktree add fails
        $doc = Get-Doc (New-OctoEnvironment -env 'env-x' -repos 'mm-common,octo-construction-kit-engine,octo-sdk' -branchName 'feature/x' -Json)
        $doc.data.success | Should -BeFalse
        $global:LASTEXITCODE | Should -Be 1
        $doc.data.error | Should -Match 'rolled back'
        $doc.data.error | Should -Match 'git worktree add failed for octo-sdk'
        @($doc.data.rolledBack.worktrees).Count | Should -Be 2
        @($doc.data.rolledBack.branches) | Should -Be @('octo-construction-kit-engine: feature/x')
        $doc.data.rolledBack.folder | Should -BeTrue
        @($doc.data.rolledBack.errors).Count | Should -Be 0

        Test-Path $envPath | Should -BeFalse
        foreach ($repo in @($common, $engine, $sdk)) { @(Invoke-TestGit $repo worktree list).Count | Should -Be 1 }
        (& git -C $engine rev-parse --verify --quiet 'refs/heads/feature/x') | Should -BeNullOrEmpty
        (& git -C $common rev-parse --verify --quiet 'refs/heads/feature/x') | Should -Not -BeNullOrEmpty
        (Get-Doc (Get-OctoEnvironment -Json)).data.environments.Count | Should -Be 0

        Invoke-TestGit $sdk checkout -q main | Out-Null
        $doc = Get-Doc (New-OctoEnvironment -env 'env-x' -repos 'mm-common,octo-construction-kit-engine,octo-sdk' -branchName 'feature/x' -Json)
        $doc.data.success | Should -BeTrue
        @($doc.data.manifest.repos.name) | Should -Be @('mm-common', 'octo-construction-kit-engine', 'octo-sdk')
        foreach ($name in @('mm-common', 'octo-construction-kit-engine', 'octo-sdk')) { (Invoke-TestGit (Join-Path $envPath $name) rev-parse --abbrev-ref HEAD) | Should -Be 'feature/x' }
    }

    It 'rolls back when the feed snapshot report fails (it is part of the transaction)' {
        Mock -ModuleName OctoEnvironment Get-OctoEnvironmentFeedSnapshotReport { throw 'project file unreadable' }
        $doc = Get-Doc (New-OctoEnvironment -env 'env-x' -repos octo-sdk -branchName 'feature/z' -Json)
        $doc.data.success | Should -BeFalse
        $doc.data.error | Should -Match 'project file unreadable'
        $doc.data.rolledBack.folder | Should -BeTrue
        Test-Path $envPath | Should -BeFalse
        (& git -C $sdk rev-parse --verify --quiet 'refs/heads/feature/z') | Should -BeNullOrEmpty
    }

    It 'rolls back when seeding the feed fails, and when a consumer of -addAffected fails' {
        Mock -ModuleName OctoEnvironment Invoke-OctoEnvironmentSync { throw 'disk full' }
        $doc = Get-Doc (New-OctoEnvironment -env 'env-x' -repos octo-sdk -branchName 'feature/y' -Json)
        $doc.data.success | Should -BeFalse
        $doc.data.error | Should -Match 'disk full'
        Test-Path $envPath | Should -BeFalse
        (& git -C $sdk rev-parse --verify --quiet 'refs/heads/feature/y') | Should -BeNullOrEmpty

        Mock -ModuleName OctoEnvironment Invoke-OctoEnvironmentSync { [pscustomobject]@{ Nuget = $null; Catalogs = @(); PurgedFromCache = @() } }
        Mock -ModuleName OctoEnvironment Get-OctoEnvironmentAffected { [pscustomobject]@{ Features = @('octo-construction-kit-engine'); Graph = [pscustomobject]@{ Affected = @([pscustomobject]@{ repo = 'octo-sdk' }, [pscustomobject]@{ repo = 'octo-gone' }); Consumers = @{} } } }
        $doc = Get-Doc (New-OctoEnvironment -env 'env-x' -repos octo-construction-kit-engine -branchName 'feature/y' -addAffected -Json)
        $doc.data.success | Should -BeFalse
        $doc.data.error | Should -Match "octo-gone"
        @($doc.data.rolledBack.worktrees).Count | Should -Be 2
        Test-Path $envPath | Should -BeFalse
        foreach ($repo in @($engine, $sdk)) { @(Invoke-TestGit $repo worktree list).Count | Should -Be 1 }
        (& git -C $engine rev-parse --verify --quiet 'refs/heads/feature/y') | Should -BeNullOrEmpty
    }

    It 'without -Json a failure ends with an error that says it was rolled back' {
        Invoke-TestGit $sdk checkout -q -b 'feature/x' | Out-Null
        New-OctoEnvironment -env 'env-x' -repos octo-sdk -branchName 'feature/x' -ErrorVariable problems -ErrorAction SilentlyContinue
        # (git's own stderr lines are recorded too; the cmdlet's error is the last one)
        "$($problems[-1])" | Should -Match 'rolled back .* run the same call again'
        Test-Path $envPath | Should -BeFalse
    }
}
