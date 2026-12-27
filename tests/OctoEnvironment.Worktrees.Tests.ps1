#Requires -Modules Pester
<#
    Pester tests for feature environments (OctoEnvironment.psm1): adding and adopting worktrees, developer tools next to the lanes.

    Part of the OctoEnvironment tests, split over several files so they can run in parallel
    (tests/Invoke-ParallelPester.ps1). Setup and fixtures: tests/OctoEnvironment.TestHelpers.ps1 - everything runs in
    TestDrive, see OctoEnvironment.Tests.ps1.

    Run:  Invoke-Pester ./tests/OctoEnvironment.Worktrees.Tests.ps1
#>

BeforeAll { . (Join-Path $PSScriptRoot 'OctoEnvironment.TestHelpers.ps1') }

AfterAll { Restore-OctoEnvironmentTestState }

Describe 'Add-OctoEnvironmentRepo' {
    BeforeEach {
        $script:ws = New-FakeLaneWorkspace 'add-env-c' { New-OctoEnvironment -env 'env-c' -repos octo-construction-kit-engine -branchName 'feature/c' -Json }
        $script:envPath = Join-Path $ws.Root 'wt-env-c'
    }

    It 'adds a consumer detached at the base checkout''s commit' {
        $doc = Get-Doc (Add-OctoEnvironmentRepo -env 'env-c' -repo octo-identity-services -role consumer -Json)
        $doc.data.success | Should -BeTrue
        $wt = Join-Path $envPath 'octo-identity-services'
        (Invoke-TestGit $wt rev-parse --abbrev-ref HEAD) | Should -Be 'HEAD'
        (Invoke-TestGit $wt rev-parse HEAD) | Should -Be (Invoke-TestGit (Join-Path $ws.Main 'octo-identity-services') rev-parse HEAD)
        $manifest = Get-Content (Join-Path $envPath '.octo/environment.json') -Raw | ConvertFrom-Json
        ($manifest.repos | Where-Object name -eq 'octo-identity-services').role | Should -Be 'consumer'
        ($manifest.repos | Where-Object name -eq 'octo-identity-services').branch | Should -BeNullOrEmpty
    }

    It '-addAffected also adds the libraries between the feature repositories and the consumer' {
        $doc = Get-Doc (Add-OctoEnvironmentRepo -env 'env-c' -repo asset-repo-services -role consumer -addAffected -Json)
        $doc.data.success | Should -BeTrue
        @($doc.data.added.name) | Should -Be @('octo-asset-repo-services', 'octo-sdk')
        @($doc.data.added.role) | Should -Be @('consumer', 'consumer')
        Test-Path (Join-Path $envPath 'octo-sdk') | Should -BeTrue
        @((Get-Doc (Get-OctoAffectedRepos -env 'env-c' -Json)).data.affected | Where-Object { -not $_.inEnvironment } | ForEach-Object repo) | Should -Be @('octo-cli')
    }

    It 'adds a feature repository on the environment''s branch and is a no-op for a repository already present' {
        (Get-Doc (Add-OctoEnvironmentRepo -env 'env-c' -repo octo-sdk -Json)).data.success | Should -BeTrue
        (Invoke-TestGit (Join-Path $envPath 'octo-sdk') rev-parse --abbrev-ref HEAD) | Should -Be 'feature/c'
        (Get-Doc (Add-OctoEnvironmentRepo -env 'env-c' -repo octo-sdk -Json)).data.added.Count | Should -Be 0
    }

    It 'AB#10122: -role feature promotes a consumer: role and branch in the manifest, the worktree on the branch' {
        Add-OctoEnvironmentRepo -env 'env-c' -repo octo-identity-services -role consumer -Json | Out-Null
        $wt = Join-Path $envPath 'octo-identity-services'
        $head = Invoke-TestGit $wt rev-parse HEAD
        $doc = Get-Doc (Add-OctoEnvironmentRepo -env 'env-c' -repo octo-identity-services -role feature -Json)
        $doc.data.success | Should -BeTrue
        $doc.data.added.Count | Should -Be 0
        $doc.data.promoted[0].branch | Should -Be 'feature/c'
        $doc.data.promoted[0].branchCreated | Should -BeTrue
        (Invoke-TestGit $wt rev-parse --abbrev-ref HEAD) | Should -Be 'feature/c'
        (Invoke-TestGit $wt rev-parse HEAD) | Should -Be $head
        $manifest = Get-Content (Join-Path $envPath '.octo/environment.json') -Raw | ConvertFrom-Json
        $entry = $manifest.repos | Where-Object name -eq 'octo-identity-services'
        $entry.role | Should -Be 'feature'
        $entry.branch | Should -Be 'feature/c'
        $listed = (Get-Doc (Get-OctoEnvironment -env 'env-c' -Json)).data.repos | Where-Object name -eq 'octo-identity-services'
        $listed.role | Should -Be 'feature'
        # a second call is a no-op
        (Get-Doc (Add-OctoEnvironmentRepo -env 'env-c' -repo octo-identity-services -role feature -Json)).data.promoted | Should -BeNullOrEmpty
    }

    It 'AB#10122: promotion keeps commits already made in the consumer; Remove-OctoEnvironment then refuses them as a feature repository' {
        Add-OctoEnvironmentRepo -env 'env-c' -repo octo-identity-services -role consumer -Json | Out-Null
        $wt = Join-Path $envPath 'octo-identity-services'
        Set-Content -Path (Join-Path $wt 'x.txt') -Value 'x'
        Invoke-TestGit $wt add -A | Out-Null
        Invoke-TestGit $wt commit -q -m x | Out-Null
        $head = Invoke-TestGit $wt rev-parse HEAD
        (Get-Doc (Add-OctoEnvironmentRepo -env 'env-c' -repo octo-identity-services -role feature -Json)).data.success | Should -BeTrue
        (Invoke-TestGit $wt rev-parse HEAD) | Should -Be $head
        (Get-Doc (Get-OctoEnvironment -env 'env-c' -Json)).data.repos | Where-Object name -eq 'octo-identity-services' | ForEach-Object { $_.unpushed } | Should -Be 1
        (Get-Doc (Remove-OctoEnvironment -env 'env-c' -Json)).data.error | Should -Match 'octo-identity-services: 1 unpushed commit'
    }

    It 'AB#10122: a consumer that already stands on a hand-made branch gets that branch recorded' {
        Add-OctoEnvironmentRepo -env 'env-c' -repo octo-identity-services -role consumer -Json | Out-Null
        $wt = Join-Path $envPath 'octo-identity-services'
        Invoke-TestGit $wt switch -q -c 'by/hand' | Out-Null
        $doc = Get-Doc (Add-OctoEnvironmentRepo -env 'env-c' -repo octo-identity-services -role feature -Json)
        $doc.data.success | Should -BeTrue
        $doc.data.promoted[0].branch | Should -Be 'by/hand'
        $doc.data.promoted[0].branchAdopted | Should -BeTrue
        @($doc.data.warnings) | Should -Match 'by/hand'
        (Invoke-TestGit $wt rev-parse --abbrev-ref HEAD) | Should -Be 'by/hand'
    }

    It 'AB#10122: an existing branch that does not contain the worktree HEAD refuses the promotion and changes nothing' {
        Add-OctoEnvironmentRepo -env 'env-c' -repo octo-identity-services -role consumer -Json | Out-Null
        $wt = Join-Path $envPath 'octo-identity-services'
        $source = Join-Path $ws.Main 'octo-identity-services'
        Invoke-TestGit $source branch 'feature/c' | Out-Null
        Set-Content -Path (Join-Path $wt 'y.txt') -Value 'y'
        Invoke-TestGit $wt add -A | Out-Null
        Invoke-TestGit $wt commit -q -m y | Out-Null
        $doc = Get-Doc (Add-OctoEnvironmentRepo -env 'env-c' -repo octo-identity-services -role feature -Json)
        $doc.data.success | Should -BeFalse
        $doc.data.error | Should -Match 'does not contain'
        (Invoke-TestGit $wt rev-parse --abbrev-ref HEAD) | Should -Be 'HEAD'
        $manifest = Get-Content (Join-Path $envPath '.octo/environment.json') -Raw | ConvertFrom-Json
        ($manifest.repos | Where-Object name -eq 'octo-identity-services').role | Should -Be 'consumer'
    }

    It 'AB#10122: promotion together with -addAffected is refused (it would drop the affected repositories); promote first, then add them' {
        Add-OctoEnvironmentRepo -env 'env-c' -repo asset-repo-services -role consumer -Json | Out-Null
        $doc = Get-Doc (Add-OctoEnvironmentRepo -env 'env-c' -repo asset-repo-services -addAffected -Json)
        $doc.data.success | Should -BeFalse
        $doc.data.error | Should -Match 'promote it first'
        (Invoke-TestGit (Join-Path $envPath 'octo-asset-repo-services') rev-parse --abbrev-ref HEAD) | Should -Be 'HEAD'
        (Get-Doc (Add-OctoEnvironmentRepo -env 'env-c' -repo asset-repo-services -Json)).data.promoted[0].branch | Should -Be 'feature/c'
        $again = Get-Doc (Add-OctoEnvironmentRepo -env 'env-c' -repo asset-repo-services -addAffected -Json)
        $again.data.success | Should -BeTrue
        @($again.data.added.name) | Should -Contain 'octo-sdk'
    }

    It 'AB#10122: -role consumer never demotes a feature repository; -WhatIf promotes nothing' {
        Add-OctoEnvironmentRepo -env 'env-c' -repo octo-sdk -role feature -Json | Out-Null
        (Get-Doc (Add-OctoEnvironmentRepo -env 'env-c' -repo octo-sdk -role consumer -Json)).data.note | Should -Match 'already in'
        Add-OctoEnvironmentRepo -env 'env-c' -repo octo-identity-services -role consumer -Json | Out-Null
        (Get-Doc (Add-OctoEnvironmentRepo -env 'env-c' -repo octo-identity-services -role feature -WhatIf -Json)).data.dryRun | Should -BeTrue
        (Invoke-TestGit (Join-Path $envPath 'octo-identity-services') rev-parse --abbrev-ref HEAD) | Should -Be 'HEAD'
        $manifest = Get-Content (Join-Path $envPath '.octo/environment.json') -Raw | ConvertFrom-Json
        ($manifest.repos | Where-Object name -eq 'octo-sdk').role | Should -Be 'feature'
        ($manifest.repos | Where-Object name -eq 'octo-identity-services').role | Should -Be 'consumer'
    }

    It 'a consumer worktree does not block Remove-OctoEnvironment, a commit in it does' {
        Add-OctoEnvironmentRepo -env 'env-c' -repo octo-identity-services -role consumer -Json | Out-Null
        $wt = Join-Path $envPath 'octo-identity-services'
        Set-Content -Path (Join-Path $wt 'x.txt') -Value 'x'
        Invoke-TestGit $wt add -A | Out-Null
        Invoke-TestGit $wt commit -q -m x | Out-Null
        (Get-Doc (Remove-OctoEnvironment -env 'env-c' -Json)).data.error | Should -Match 'octo-identity-services: 1 unpushed commit'
        Invoke-TestGit $wt reset -q --hard HEAD~1 | Out-Null
        (Get-Doc (Remove-OctoEnvironment -env 'env-c' -Json)).data.success | Should -BeTrue
    }
}

Describe 'Add-OctoEnvironmentRepo -path (adopting existing worktrees)' {
    BeforeEach {
        $script:ws = New-FakeLaneWorkspace 'adopt-env-a' { New-OctoEnvironment -env env-a -repos mm-common -branchName 'feature/a' -Json }
        $script:envPath = Join-Path $ws.Root 'wt-env-a'
        # octo-claude-pm flat worktree next to the checkouts, with uncommitted work
        $script:flat = Join-Path $ws.Root 'wt-odysseus-kind-octo-sdk'
        Invoke-TestGit (Join-Path $ws.Main 'octo-sdk') worktree add -q -b 'reimar/AB#5_flat' $flat | Out-Null
        Set-Content -Path (Join-Path $flat 'wip.txt') -Value 'work in progress'
        # Claude Code worktree inside a repository
        $script:claude = Join-Path $ws.Main 'octo-identity-services/.claude/worktrees/feature-x'
        Invoke-TestGit (Join-Path $ws.Main 'octo-identity-services') worktree add -q -b 'reimar/feature-x' $claude | Out-Null
        Mock -ModuleName OctoEnvironment Get-OctoProcessesUnderFolder { @() }
    }

    It 'moves a flat octo-claude-pm worktree into the environment, uncommitted work included, and reports both paths' {
        $doc = Get-Doc (Add-OctoEnvironmentRepo -env env-a -path $flat -Json)
        $doc.data.success | Should -BeTrue
        $doc.data.repo | Should -Be 'octo-sdk'
        $doc.data.oldPath | Should -Be $flat
        $doc.data.newPath | Should -Be (Join-Path $envPath 'octo-sdk')
        $doc.data.inPlace | Should -BeFalse
        Test-Path $flat | Should -BeFalse
        Get-Content (Join-Path $envPath 'octo-sdk/wip.txt') -Raw | Should -Match 'work in progress'
        (Invoke-TestGit (Join-Path $envPath 'octo-sdk') rev-parse --abbrev-ref HEAD) | Should -Be 'reimar/AB#5_flat'
        $manifest = Get-Content (Join-Path $envPath '.octo/environment.json') -Raw | ConvertFrom-Json
        $entry = $manifest.repos | Where-Object name -eq 'octo-sdk'
        $entry.path | Should -Be (Join-Path $envPath 'octo-sdk')
        $entry.branch | Should -Be 'reimar/AB#5_flat'
        $entry.baseCommit | Should -Be (Invoke-TestGit (Join-Path $ws.Main 'octo-sdk') rev-parse HEAD)
    }

    It 'moves a Claude Code worktree from <repo>/.claude/worktrees' {
        $doc = Get-Doc (Add-OctoEnvironmentRepo -env env-a -path $claude -Json)
        $doc.data.success | Should -BeTrue
        $doc.data.repo | Should -Be 'octo-identity-services'
        Test-Path $claude | Should -BeFalse
        (Invoke-TestGit (Join-Path $envPath 'octo-identity-services') rev-parse --abbrev-ref HEAD) | Should -Be 'reimar/feature-x'
    }

    It 'clears the restore no-op caches of an adopted worktree, so the lane build restores against the lane feed (AB#9808)' {
        # restored earlier against the base lane: obj/project.nuget.cache and project.assets.json of two projects
        foreach ($project in @('src/Identity/obj', 'tests/Identity.Tests/obj', 'src/web/node_modules/x/obj')) {
            New-Item -ItemType Directory -Force -Path (Join-Path $claude $project) | Out-Null
            Set-Content -Path (Join-Path $claude "$project/project.nuget.cache") -Value '{"dgSpecHash":"old"}'
            Set-Content -Path (Join-Path $claude "$project/project.assets.json") -Value '{}'
        }
        $doc = Get-Doc (Add-OctoEnvironmentRepo -env env-a -path $claude -inPlace -Json)
        $doc.data.success | Should -BeTrue
        $doc.data.restoreCachesCleared | Should -Be 2
        Test-Path (Join-Path $claude 'src/Identity/obj/project.nuget.cache') | Should -BeFalse
        Test-Path (Join-Path $claude 'tests/Identity.Tests/obj/project.nuget.cache') | Should -BeFalse
        Test-Path (Join-Path $claude 'src/Identity/obj/project.assets.json') | Should -BeTrue
        Test-Path (Join-Path $claude 'src/web/node_modules/x/obj/project.nuget.cache') | Should -BeTrue   # node_modules is not entered
    }

    It 'refuses to move a locked worktree or one a process runs from; -WhatIf moves nothing' {
        Invoke-TestGit (Join-Path $ws.Main 'octo-sdk') worktree lock $flat | Out-Null
        $doc = Get-Doc (Add-OctoEnvironmentRepo -env env-a -path $flat -Json)
        $doc.data.success | Should -BeFalse
        $doc.data.error | Should -Match 'locked'
        Invoke-TestGit (Join-Path $ws.Main 'octo-sdk') worktree unlock $flat | Out-Null

        $script:running = @([pscustomobject]@{ pid = 4711; name = 'zsh'; reason = 'cwd' })
        Mock -ModuleName OctoEnvironment Get-OctoProcessesUnderFolder { if ($path -eq $flat) { $script:running } else { @() } }
        $doc = Get-Doc (Add-OctoEnvironmentRepo -env env-a -path $flat -Json)
        $doc.data.success | Should -BeFalse
        $doc.data.error | Should -Match 'pid 4711 zsh \(cwd\)'
        Test-Path $flat | Should -BeTrue

        $script:running = @()
        (Get-Doc (Add-OctoEnvironmentRepo -env env-a -path $flat -WhatIf -Json)).data.dryRun | Should -BeTrue
        Test-Path $flat | Should -BeTrue
    }

    It 'refuses a main checkout, a repository already in the environment and -inPlace without -path' {
        (Get-Doc (Add-OctoEnvironmentRepo -env env-a -path (Join-Path $ws.Main 'octo-sdk') -Json)).data.error | Should -Match 'no linked git worktree'
        $other = Join-Path $ws.Root 'wt-other-mm-common'
        Invoke-TestGit (Join-Path $ws.Main 'mm-common') worktree add -q -b 'other' $other | Out-Null
        (Get-Doc (Add-OctoEnvironmentRepo -env env-a -path $other -Json)).data.error | Should -Match 'already in env-a'
        (Get-Doc (Add-OctoEnvironmentRepo -env env-a -repo octo-sdk -inPlace -Json)).data.error | Should -Match '-inPlace needs -path'
    }

    It '-inPlace records the worktree where it is; Remove keeps it' {
        $doc = Get-Doc (Add-OctoEnvironmentRepo -env env-a -path $claude -inPlace -Json)
        $doc.data.success | Should -BeTrue
        $doc.data.newPath | Should -Be $claude
        Test-Path $claude | Should -BeTrue
        $one = (Get-Doc (Get-OctoEnvironment -env env-a -Json)).data
        ($one.repos | Where-Object name -eq 'octo-identity-services').inPlace | Should -BeTrue
        ($one.repos | Where-Object name -eq 'mm-common').inPlace | Should -BeFalse

        Set-Content -Path (Join-Path $claude 'dirty.txt') -Value 'x'    # not the environment's: no refusal
        $removed = Get-Doc (Remove-OctoEnvironment -env env-a -Json)
        $removed.data.success | Should -BeTrue
        @($removed.data.keptInPlace) | Should -Be @($claude)
        Test-Path (Join-Path $claude 'dirty.txt') | Should -BeTrue
        Test-Path $envPath | Should -BeFalse
    }
}

Describe 'Credentials file and adoption base commit (CodeRabbit on 7328531)' {
    It 'New-OctoRestoreConfigFile removes its folder and rethrows when writing the credentials fails' {
        InModuleScope OctoEnvironment {
            # The folder this call created, not a before/after listing of the temp folder: other test files run in
            # parallel processes and create octo-restore-* folders there at the same time.
            $script:WrittenConfigPaths = [System.Collections.Generic.List[string]]::new()
            Mock Write-OctoRestoreConfigText { $script:WrittenConfigPaths.Add($path); if ($text) { throw 'disk full' } else { [IO.File]::WriteAllText($path, '') } }
            { New-OctoRestoreConfigFile -sources @('https://a.invalid/v3') -credentials @{ 'https://a.invalid/v3' = @{ User = 'u'; Password = 'secret' } } -userConfigPath '' } | Should -Throw '*disk full*'
            $folders = @($script:WrittenConfigPaths | ForEach-Object { Split-Path -Parent $_ } | Select-Object -Unique)
            $folders.Count | Should -Be 1
            (Split-Path -Leaf $folders[0]) | Should -BeLike 'octo-restore-*'
            Test-Path -LiteralPath $folders[0] | Should -BeFalse
        }
    }

    It 'baseCommit: merge base, else the main checkout''s HEAD, else origin''s default branch, else none - never the adopted HEAD' {
        InModuleScope OctoEnvironment {
            $info = [pscustomobject]@{ Repo = 'octo-sdk'; MainCheckout = '/main/octo-sdk'; Branch = 'b'; Head = 'adoptedhead' }
            $script:gitCase = 'merge-base'
            Mock Invoke-OctoEnvironmentGit {
                $joined = $arguments -join ' '
                $ok = { param($out) [pscustomobject]@{ ExitCode = 0; Output = @($out) } }
                $bad = [pscustomobject]@{ ExitCode = 128; Output = @('fatal') }
                if ($joined -eq 'rev-parse HEAD') { if ($script:gitCase -eq 'no-main-head' -or $script:gitCase -eq 'nothing') { return $bad }; return & $ok 'mainhead' }
                if ($joined -like 'merge-base*') { if ($script:gitCase -eq 'merge-base') { return & $ok 'mergebase' }; return $bad }
                if ($joined -like '*refs/remotes/origin/HEAD*') { if ($script:gitCase -eq 'nothing') { return $bad }; return & $ok 'originhead' }
                return $bad
            }
            (Get-OctoAdoptedWorktreeEntry -info $info -path '/wt' -role feature).baseCommit | Should -Be 'mergebase'
            $script:gitCase = 'no-merge-base'
            (Get-OctoAdoptedWorktreeEntry -info $info -path '/wt' -role feature).baseCommit | Should -Be 'mainhead'
            $script:gitCase = 'no-main-head'
            (Get-OctoAdoptedWorktreeEntry -info $info -path '/wt' -role feature).baseCommit | Should -Be 'originhead'
            $script:gitCase = 'nothing'
            (Get-OctoAdoptedWorktreeEntry -info $info -path '/wt' -role feature).baseCommit | Should -BeNullOrEmpty
        }
    }

    It 'without a base commit every commit no remote has counts as unpushed, so Remove refuses' {
        $script:ws = New-FakeWorkspace
        New-OctoEnvironment -env env-nb -repos octo-sdk -branchName 'feature/nb' -Json | Out-Null
        $wt = Join-Path $ws.Root 'wt-env-nb/octo-sdk'
        Set-Content -Path (Join-Path $wt 'adopted.txt') -Value 'x'
        Invoke-TestGit $wt add -A | Out-Null
        Invoke-TestGit $wt commit -q -m 'adopted work' | Out-Null
        $manifestPath = Join-Path $ws.Root 'wt-env-nb/.octo/environment.json'
        $manifest = Get-Content $manifestPath -Raw | ConvertFrom-Json
        $manifest.repos[0].baseCommit = $null
        Set-Content -Path $manifestPath -Value ($manifest | ConvertTo-Json -Depth 6)
        $doc = Get-Doc (Remove-OctoEnvironment -env env-nb -Json)
        $doc.data.success | Should -BeFalse
        $doc.data.error | Should -Match 'octo-sdk: 1 unpushed commit'
    }
}

Describe 'Developer tools next to the lanes in an environment (AB#8815)' {
    BeforeEach {
        $script:ws = New-FakeLaneWorkspace 'tool-repos' {
            foreach ($tool in @('octo-tools', 'octo-devstack')) {
                New-FakeRepo $global:rootPath $tool { param($r) New-Item -ItemType Directory -Force -Path (Join-Path $r 'src') | Out-Null; Set-Content -Path (Join-Path $r 'src/readme.txt') -Value 'tool' }
            }
        }
        Mock -ModuleName Invoke-BuildRange Get-OctoRunningRepoProcesses { @() }
        Mock -ModuleName OctoEnvironment Invoke-KillDotnet { Write-OctoJson -Command 'Invoke-KillDotnet' -Data ([ordered]@{ success = $true; exitCode = 0; killedCount = 0; processes = @() }) }
        $script:built = [System.Collections.Generic.List[string]]::new()
        Mock -ModuleName Invoke-BuildRange Invoke-OctoBuildRangeRepo { $script:built.Add($entry.Name); [pscustomobject]@{ Success = $true; LogFile = $null } }
    }

    It 'New-OctoEnvironment and Add-OctoEnvironmentRepo take octo-tools / octo-devstack from <rootPath>; the build skips them' {
        $doc = Get-Doc (New-OctoEnvironment -env 'env-t' -repos 'octo-sdk,tools' -branchName 'feature/t' -Json)
        $doc.data.success | Should -BeTrue
        @($doc.data.toolRepos) | Should -Be @('octo-tools')
        $envPath = Join-Path $ws.Root 'wt-env-t'
        (Invoke-TestGit (Join-Path $envPath 'octo-tools') rev-parse --abbrev-ref HEAD) | Should -Be 'feature/t'
        @(Invoke-TestGit (Join-Path $ws.Root 'octo-tools') worktree list).Count | Should -Be 2

        $doc = Get-Doc (Add-OctoEnvironmentRepo -env 'env-t' -repo octo-devstack -Json)
        $doc.data.success | Should -BeTrue
        @($doc.data.toolRepos) | Should -Be @('octo-devstack')

        $plan = Get-Doc (Invoke-BuildEnvironment -env 'env-t' -DryRun -Json)
        $plan.data.whatIf | Should -BeTrue
        @($plan.data.repositories.repo) | Should -Be @('octo-sdk')
        @($plan.data.environment.toolRepos) | Should -Be @('octo-tools', 'octo-devstack')

        $run = Get-Doc (Invoke-BuildEnvironment -env 'env-t' -Json)
        $run.data.success | Should -BeTrue
        @($script:built) | Should -Be @('octo-sdk')

        (Get-Doc (Remove-OctoEnvironment -env 'env-t' -Json)).data.success | Should -BeTrue
        Test-Path $envPath | Should -BeFalse
        @(Invoke-TestGit (Join-Path $ws.Root 'octo-tools') worktree list).Count | Should -Be 1
    }

    It 'an environment that holds only tools has nothing to build: success, a plan, a done event' {
        (Get-Doc (New-OctoEnvironment -env 'env-u' -repos octo-tools -branchName 'feature/u' -Json)).data.success | Should -BeTrue
        $plan = Get-Doc (Invoke-BuildEnvironment -env 'env-u' -DryRun -Json)
        $plan.data.success | Should -BeTrue
        $plan.data.whatIf | Should -BeTrue
        @($plan.data.repositories).Count | Should -Be 0
        $plan.data.note | Should -Match 'only developer tools \(octo-tools\)'
        $events = Join-Path $TestDrive 'events-tools.jsonl'
        $run = Get-Doc (Invoke-BuildEnvironment -env 'env-u' -EventsFile $events -Json)
        $run.data.success | Should -BeTrue
        $global:LASTEXITCODE | Should -Be 0
        @(Get-Content $events | ForEach-Object { ($_ | ConvertFrom-Json).event }) | Should -Be @('plan', 'done')
        $script:built.Count | Should -Be 0
    }

    It 'an in-place tool worktree in the manifest does not break the build plan' {
        New-OctoEnvironment -env 'env-v' -repos octo-sdk -branchName 'feature/v' -Json | Out-Null
        $toolWorktree = Join-Path $ws.Root 'octo-tools/.claude/worktrees/x'
        Invoke-TestGit (Join-Path $ws.Root 'octo-tools') worktree add -q -b 'feature/tool' $toolWorktree | Out-Null
        (Get-Doc (Add-OctoEnvironmentRepo -env 'env-v' -path $toolWorktree -inPlace -Json -WarningAction SilentlyContinue)).data.success | Should -BeTrue
        $plan = Get-Doc (Invoke-BuildEnvironment -env 'env-v' -DryRun -Json)
        @($plan.data.repositories.repo) | Should -Be @('octo-sdk')
        @($plan.data.environment.toolRepos) | Should -Be @('octo-tools')
        $plan.data.environment.inPlace.PSObject.Properties.Name | Should -Not -Contain 'octo-tools'
        (Get-Doc (Invoke-BuildEnvironment -env 'env-v' -Json)).data.success | Should -BeTrue
        @($script:built) | Should -Be @('octo-sdk')
    }

    It 'a missing worktree of a real repository is a failure, not "only developer tools"' {
        (Get-Doc (New-OctoEnvironment -env 'env-m' -repos 'octo-sdk,octo-tools' -branchName 'feature/m' -Json)).data.success | Should -BeTrue
        Invoke-TestGit (Join-Path $ws.Main 'octo-sdk') worktree remove --force (Join-Path $ws.Root 'wt-env-m/octo-sdk') | Out-Null
        $doc = Get-Doc (Invoke-BuildEnvironment -env 'env-m' -DryRun -Json)
        $doc.data.success | Should -BeFalse
        $doc.data.error | Should -Match 'worktree\(s\) of octo-sdk are missing'
    }

    It 'octo-claude-pm in the base lane is a developer tool: a lane of octo-tools and octo-claude-pm has nothing to build, no missing worktree' {
        New-FakeRepo $ws.Main 'octo-claude-pm' { param($r) New-Item -ItemType Directory -Force -Path (Join-Path $r 'src') | Out-Null; Set-Content -Path (Join-Path $r 'src/readme.txt') -Value 'plugin' } | Out-Null
        $created = Get-Doc (New-OctoEnvironment -env 'env-p' -repos 'octo-tools,octo-claude-pm' -branchName 'feature/p' -Json)
        $created.data.success | Should -BeTrue
        @($created.data.toolRepos) | Should -Be @('octo-tools', 'octo-claude-pm')
        Test-Path (Join-Path $ws.Root 'wt-env-p/octo-claude-pm/.git') | Should -BeTrue

        $doc = Get-Doc (Invoke-BuildEnvironment -env 'env-p' -repos 'octo-tools' -buildUnchanged -Json)

        $doc.data.success | Should -BeTrue -Because $doc.data.error
        $doc.data.error | Should -BeNullOrEmpty
        @($doc.data.environment.toolRepos) | Should -Be @('octo-tools', 'octo-claude-pm')
        $script:built.Count | Should -Be 0
    }

    It 'a tool name is refused when it is no checkout next to the lanes' {
        Remove-Item (Join-Path $ws.Root 'octo-devstack') -Recurse -Force
        (Get-Doc (New-OctoEnvironment -env 'env-w' -repos octo-devstack -Json)).data.error | Should -Match "not a git checkout in .* or "
    }
}

Describe 'octo-tools builds its devstack solution in a lane (AB#11812)' {
    # Invariant: a lane build never builds in the base checkout or the daemon checkout. One test per abuse case: an
    # in-place path, a '..' path, a symlinked path, a path equal to the running octo-tools or the daemon checkout.
    BeforeEach {
        $script:ws = New-FakeLaneWorkspace 'tool-solution' {
            New-FakeRepo $global:rootPath 'octo-tools' {
                param($r)
                New-Item -ItemType Directory -Force -Path (Join-Path $r 'src'), (Join-Path $r 'devstack') | Out-Null
                Set-Content -Path (Join-Path $r 'src/readme.txt') -Value 'tool'
                Set-Content -Path (Join-Path $r 'devstack/Octo.DevStack.sln') -Value 'Microsoft Visual Studio Solution File, Format Version 12.00'
            } | Out-Null
            New-FakeRepo $global:rootPath 'octo-tools-daemon' { param($r) New-Item -ItemType Directory -Force -Path (Join-Path $r 'devstack') | Out-Null; Set-Content -Path (Join-Path $r 'devstack/Octo.DevStack.sln') -Value 'daemon' } | Out-Null
            New-FakeRepo (Join-Path $global:rootPath 'branches/main') 'octo-claude-pm' { param($r) New-Item -ItemType Directory -Force -Path (Join-Path $r 'src') | Out-Null; Set-Content -Path (Join-Path $r 'src/readme.txt') -Value 'plugin' } | Out-Null
        }
        Mock -ModuleName Invoke-BuildRange Get-OctoRunningRepoProcesses { @() }
        Mock -ModuleName OctoEnvironment Invoke-KillDotnet { Write-OctoJson -Command 'Invoke-KillDotnet' -Data ([ordered]@{ success = $true; exitCode = 0; killedCount = 0; processes = @() }) }
        $script:built = [System.Collections.Generic.List[string]]::new()
        Mock -ModuleName Invoke-BuildRange Invoke-OctoBuildRangeRepo { $script:built.Add($entry.Name); [pscustomobject]@{ Success = $true; LogFile = $null } }
        $script:toolBuilt = [System.Collections.Generic.List[string]]::new()
        $script:toolExit = 0
        Mock -ModuleName OctoEnvironment Invoke-OctoToolSolutionBuild { $script:toolBuilt.Add($solutionPath); Set-Content -Path $logFile -Value 'log'; return $script:toolExit }
        $script:manifestOf = { param([string]$env) Join-Path $ws.Root "wt-$env/.octo/environment.json" }
        $script:setToolPath = {
            param([string]$env, [string]$path)
            $file = & $script:manifestOf $env
            $manifest = Get-Content $file -Raw | ConvertFrom-Json -AsHashtable
            foreach ($repo in $manifest['repos']) { if ($repo['name'] -eq 'octo-tools') { $repo['path'] = $path } }
            Set-Content -Path $file -Value ($manifest | ConvertTo-Json -Depth 10)
        }
    }

    It 'a lane of octo-tools and octo-claude-pm builds the devstack solution: a repositories row, repoStart / repoDone events' {
        (Get-Doc (New-OctoEnvironment -env 'env-s' -repos 'octo-tools,octo-claude-pm' -branchName 'feature/s' -Json)).data.success | Should -BeTrue
        $lanePath = Join-Path $ws.Root 'wt-env-s/octo-tools'

        $plan = Get-Doc (Invoke-BuildEnvironment -env 'env-s' -repos 'octo-tools' -DryRun -Json)
        $plan.data.success | Should -BeTrue -Because $plan.data.error
        @($plan.data.repositories).Count | Should -Be 1
        $plan.data.repositories[0].repo | Should -Be 'octo-tools'
        $plan.data.repositories[0].action | Should -Be 'build'
        $plan.data.repositories[0].path | Should -Be $lanePath
        $script:toolBuilt.Count | Should -Be 0

        $events = Join-Path $TestDrive 'events-tool-solution.jsonl'
        $run = Get-Doc (Invoke-BuildEnvironment -env 'env-s' -repos 'tools' -EventsFile $events -Json)
        $run.data.success | Should -BeTrue -Because $run.data.error
        $global:LASTEXITCODE | Should -Be 0
        $run.data.repositories[0].status | Should -Be 'built'
        @($script:toolBuilt) | Should -Be @((Join-Path $lanePath 'devstack/Octo.DevStack.sln'))
        $lines = @(Get-Content $events | ForEach-Object { $_ | ConvertFrom-Json })
        @($lines.event) | Should -Be @('plan', 'repoStart', 'repoDone', 'done')
        ($lines | Where-Object event -eq 'repoDone').repo | Should -Be 'octo-tools'
        ($lines | Where-Object event -eq 'repoDone').status | Should -Be 'built'
        ($lines | Where-Object event -eq 'done').success | Should -BeTrue
        $script:built.Count | Should -Be 0
    }

    It 'without -repos octo-tools the lane of tools still has nothing to build, and the note names the way' {
        (Get-Doc (New-OctoEnvironment -env 'env-n' -repos 'octo-tools' -branchName 'feature/n' -Json)).data.success | Should -BeTrue
        $doc = Get-Doc (Invoke-BuildEnvironment -env 'env-n' -Json)
        $doc.data.success | Should -BeTrue
        $doc.data.note | Should -Match '-repos octo-tools builds'
        $script:toolBuilt.Count | Should -Be 0
    }

    It 'next to a repository: the tool builds first, the repository follows; named alone, the repository is not selected' {
        (Get-Doc (New-OctoEnvironment -env 'env-x' -repos 'octo-sdk,octo-tools' -branchName 'feature/x' -Json)).data.success | Should -BeTrue
        $both = Get-Doc (Invoke-BuildEnvironment -env 'env-x' -repos 'octo-tools,octo-sdk' -buildUnchanged -Json)
        $both.data.success | Should -BeTrue -Because $both.data.error
        @($both.data.repositories.repo) | Should -Be @('octo-tools', 'octo-sdk')
        $script:toolBuilt.Count | Should -Be 1
        @($script:built) | Should -Be @('octo-sdk')

        $script:built.Clear()
        $alone = Get-Doc (Invoke-BuildEnvironment -env 'env-x' -repos 'octo-tools' -Json)
        $alone.data.success | Should -BeTrue -Because $alone.data.error
        ($alone.data.repositories | Where-Object repo -eq 'octo-sdk').reason | Should -Be 'notSelected'
        $script:built.Count | Should -Be 0
        $script:toolBuilt.Count | Should -Be 2
    }

    It 'a failed tool build fails the build, names the log, and the repositories after it do not build' {
        (Get-Doc (New-OctoEnvironment -env 'env-f' -repos 'octo-sdk,octo-tools' -branchName 'feature/f' -Json)).data.success | Should -BeTrue
        $script:toolExit = 1
        $events = Join-Path $TestDrive 'events-tool-failed.jsonl'
        $doc = Get-Doc (Invoke-BuildEnvironment -env 'env-f' -repos 'octo-tools,octo-sdk' -buildUnchanged -EventsFile $events -Json)
        $doc.data.success | Should -BeFalse
        $doc.data.error | Should -Match 'octo-tools failed, see .*octo-tools-build\.log'
        $global:LASTEXITCODE | Should -Be 1
        $script:built.Count | Should -Be 0
        (@(Get-Content $events | ForEach-Object { $_ | ConvertFrom-Json }) | Where-Object event -eq 'done').success | Should -BeFalse
    }

    It 'abuse case: an in-place octo-tools worktree is refused before anything builds' {
        New-OctoEnvironment -env 'env-i' -repos octo-sdk -branchName 'feature/i' -Json | Out-Null
        $toolWorktree = Join-Path $ws.Root 'octo-tools/.claude/worktrees/i'
        Invoke-TestGit (Join-Path $ws.Root 'octo-tools') worktree add -q -b 'feature/tool-i' $toolWorktree | Out-Null
        (Get-Doc (Add-OctoEnvironmentRepo -env 'env-i' -path $toolWorktree -inPlace -Json -WarningAction SilentlyContinue)).data.success | Should -BeTrue
        foreach ($dry in @($true, $false)) {
            $doc = Get-Doc (Invoke-BuildEnvironment -env 'env-i' -repos 'octo-tools' -DryRun:$dry -Json)
            $doc.data.success | Should -BeFalse
            $doc.data.error | Should -Match 'refuses to build the developer tool octo-tools: .*in-place worktree is never built'
        }
        $script:toolBuilt.Count | Should -Be 0
        $script:built.Count | Should -Be 0
    }

    It 'abuse case: a path with a .. segment is refused, also when it ends in the lane''s own folder' {
        (Get-Doc (New-OctoEnvironment -env 'env-d' -repos 'octo-tools' -branchName 'feature/d' -Json)).data.success | Should -BeTrue
        & $script:setToolPath 'env-d' (Join-Path $ws.Root 'wt-env-d/sub/../octo-tools')
        $doc = Get-Doc (Invoke-BuildEnvironment -env 'env-d' -repos 'octo-tools' -Json)
        $doc.data.success | Should -BeFalse
        $doc.data.error | Should -Match "contains '\.\.'"
        & $script:setToolPath 'env-d' (Join-Path $ws.Root 'wt-env-d/../octo-tools-daemon')
        (Get-Doc (Invoke-BuildEnvironment -env 'env-d' -repos 'octo-tools' -Json)).data.error | Should -Match "contains '\.\.'"
        $script:toolBuilt.Count | Should -Be 0
    }

    It 'abuse case: a symlinked worktree folder that points to the base checkout is refused' {
        (Get-Doc (New-OctoEnvironment -env 'env-l' -repos 'octo-tools' -branchName 'feature/l' -Json)).data.success | Should -BeTrue
        $lanePath = Join-Path $ws.Root 'wt-env-l/octo-tools'
        Invoke-TestGit (Join-Path $ws.Root 'octo-tools') worktree remove --force $lanePath | Out-Null
        New-Item -ItemType SymbolicLink -Path $lanePath -Target (Join-Path $ws.Root 'octo-tools') | Out-Null
        $doc = Get-Doc (Invoke-BuildEnvironment -env 'env-l' -repos 'octo-tools' -Json)
        $doc.data.success | Should -BeFalse
        $doc.data.error | Should -Match 'is a symbolic link'
        $script:toolBuilt.Count | Should -Be 0
    }

    It 'abuse case: a symlinked solution inside the lane''s worktree is refused' {
        (Get-Doc (New-OctoEnvironment -env 'env-k' -repos 'octo-tools' -branchName 'feature/k' -Json)).data.success | Should -BeTrue
        $devstack = Join-Path $ws.Root 'wt-env-k/octo-tools/devstack'
        Remove-Item -LiteralPath $devstack -Recurse -Force
        New-Item -ItemType SymbolicLink -Path $devstack -Target (Join-Path $ws.Root 'octo-tools-daemon/devstack') | Out-Null
        (Get-Doc (Invoke-BuildEnvironment -env 'env-k' -repos 'octo-tools' -Json)).data.error | Should -Match 'devstack is a symbolic link'
        $script:toolBuilt.Count | Should -Be 0
    }

    It 'abuse case: the lane path equal to the running octo-tools or the daemon checkout is refused' {
        (Get-Doc (New-OctoEnvironment -env 'env-r' -repos 'octo-tools' -branchName 'feature/r' -Json)).data.success | Should -BeTrue
        $lanePath = Join-Path $ws.Root 'wt-env-r/octo-tools'
        InModuleScope OctoEnvironment -Parameters @{ lane = $lanePath; envPath = (Join-Path $ws.Root 'wt-env-r'); daemon = (Join-Path $ws.Root 'octo-tools-daemon') } {
            param($lane, $envPath, $daemon)
            Get-OctoToolRepoBuildRefusal -name 'octo-tools' -path $lane -environmentPath $envPath -protectedPaths @($daemon) | Should -BeNullOrEmpty
            Get-OctoToolRepoBuildRefusal -name 'octo-tools' -path $lane -environmentPath $envPath -protectedPaths @($lane) | Should -Match 'is the protected checkout'
            $protected = @(Get-OctoToolRepoProtectedPaths -name 'octo-tools' -basePath $null)
            $protected | Should -Contain ([IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..')))
            $protected | Should -Contain $daemon
        }
        # The running octo-tools (here: the lane's own worktree) is never built by its own lane build.
        Mock -ModuleName OctoEnvironment Get-OctoToolRepoProtectedPaths { @($lanePath) }.GetNewClosure()
        $doc = Get-Doc (Invoke-BuildEnvironment -env 'env-r' -repos 'octo-tools' -Json)
        $doc.data.success | Should -BeFalse
        $doc.data.error | Should -Match 'is the protected checkout'
        $script:toolBuilt.Count | Should -Be 0
    }

    It 'abuse case: a worktree folder that is no linked worktree (a copy with a .git folder) is refused' {
        (Get-Doc (New-OctoEnvironment -env 'env-c2' -repos 'octo-tools' -branchName 'feature/c2' -Json)).data.success | Should -BeTrue
        $lanePath = Join-Path $ws.Root 'wt-env-c2/octo-tools'
        Remove-Item -LiteralPath (Join-Path $lanePath '.git') -Force
        New-Item -ItemType Directory -Path (Join-Path $lanePath '.git') | Out-Null
        (Get-Doc (Invoke-BuildEnvironment -env 'env-c2' -repos 'octo-tools' -Json)).data.error | Should -Match 'no linked git worktree'
        $script:toolBuilt.Count | Should -Be 0
    }
}
