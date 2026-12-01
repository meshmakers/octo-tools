#Requires -Modules Pester
<#
    Pester tests for checkouts in an environment folder that are no repository of the environment and for
    dropping a repository from an environment with Remove-OctoEnvironmentRepo.

    Part of the OctoEnvironment tests, split over several files so they can run in parallel
    (tests/Invoke-ParallelPester.ps1). Setup and fixtures: tests/OctoEnvironment.TestHelpers.ps1 - everything runs in
    TestDrive, see OctoEnvironment.Tests.ps1.

    Run:  Invoke-Pester ./tests/OctoEnvironment.Foreign.Tests.ps1
#>

BeforeAll {
    . (Join-Path $PSScriptRoot 'OctoEnvironment.TestHelpers.ps1')

    # A worktree of another repository added into the environment folder by hand, with one commit no remote has.
    function Add-ForeignWorktree([string]$envPath, [switch]$commit) {
        $path = Join-Path $envPath 'octo-sdk'
        Invoke-TestGit (Join-Path $script:ws.Main 'octo-sdk') worktree add -q -b 'other/foreign' $path | Out-Null
        if ($commit) {
            Set-Content -Path (Join-Path $path 'foreign.txt') -Value 'work of another lane'
            Invoke-TestGit $path add -A | Out-Null
            Invoke-TestGit $path commit -q -m 'foreign work' | Out-Null
        }
        return $path
    }

    # A separate clone in the environment folder, fully pushed.
    function Add-ForeignClone([string]$envPath) {
        $path = Join-Path $envPath 'mm-common-ro'
        Invoke-TestGit $TestDrive clone -q (Join-Path $TestDrive 'origins/mm-common.git') $path | Out-Null
        return $path
    }
}

AfterAll { Restore-OctoEnvironmentTestState }

Describe 'Remove-OctoEnvironment with foreign checkouts in the folder' {
    BeforeEach {
        $script:ws = New-FakeLaneWorkspace 'foreign-env-f' { New-OctoEnvironment -env env-f -repos octo-construction-kit-engine -branchName 'feature/f' -Json }
        $script:envPath = Join-Path $ws.Root 'wt-env-f'
    }

    It 'refuses, removes nothing and names a foreign worktree with an unpushed commit and the ways out' {
        $foreign = Add-ForeignWorktree -envPath $envPath -commit

        $doc = Get-Doc (Remove-OctoEnvironment -env env-f -Json)

        $doc.data.success | Should -BeFalse
        $doc.data.error | Should -Match 'nothing removed'
        $doc.data.error | Should -Match ([regex]::Escape($foreign))
        $doc.data.error | Should -Match '1 unpushed commit\(s\): \w+ foreign work'
        $doc.data.error | Should -Match '-keepForeign'
        $row = @($doc.data.foreignCheckouts)[0]
        $row.kind | Should -Be 'worktree'
        $row.branch | Should -Be 'other/foreign'
        $row.unpushed | Should -Be 1
        $row.mainCheckout | Should -Be (Join-Path $ws.Main 'octo-sdk')
        Test-Path (Join-Path $envPath '.octo/environment.json') | Should -BeTrue
        Test-Path (Join-Path $envPath 'octo-construction-kit-engine') | Should -BeTrue
    }

    It 'refuses a foreign checkout with uncommitted changes too' {
        $foreign = Add-ForeignWorktree -envPath $envPath
        Set-Content -Path (Join-Path $foreign 'wip.txt') -Value 'not committed'

        $doc = Get-Doc (Remove-OctoEnvironment -env env-f -Json)

        $doc.data.success | Should -BeFalse
        $doc.data.error | Should -Match 'uncommitted changes'
    }

    It '-keepForeign removes the lane, keeps the checkout and writes the marker naming it' {
        $foreign = Add-ForeignWorktree -envPath $envPath -commit

        $doc = Get-Doc (Remove-OctoEnvironment -env env-f -keepForeign -Json)

        $doc.data.success | Should -BeTrue
        Test-Path (Join-Path $envPath '.octo/environment.json') | Should -BeFalse
        Test-Path (Join-Path $envPath 'octo-construction-kit-engine') | Should -BeFalse
        Test-Path (Join-Path $foreign 'foreign.txt') | Should -BeTrue
        $doc.data.keptUnpushedMarker | Should -Be (Join-Path $envPath '.octo/KEPT-UNPUSHED-WORK')
        (Get-Content -Raw (Join-Path $envPath '.octo/KEPT-UNPUSHED-WORK')) | Should -Match ([regex]::Escape($foreign))
    }

    It 'removes the lane and keeps a clean, pushed foreign clone, naming it' {
        $clone = Add-ForeignClone -envPath $envPath

        $doc = Get-Doc (Remove-OctoEnvironment -env env-f -Json)

        $doc.data.success | Should -BeTrue
        Test-Path $clone | Should -BeTrue
        $row = @($doc.data.foreignCheckouts)[0]
        $row.kind | Should -Be 'clone'
        $row.unpushed | Should -Be 0
        $row.dirty | Should -BeFalse
        $doc.data.keptUnpushedMarker | Should -BeNullOrEmpty
        @($doc.data.leftOver) | Should -Contain 'mm-common-ro'
    }

    It 'Get-OctoEnvironment -env lists the foreign checkouts; the manifest repositories are not foreign' {
        $foreign = Add-ForeignWorktree -envPath $envPath -commit

        $one = (Get-Doc (Get-OctoEnvironment -env env-f -Json)).data

        @($one.foreignCheckouts).Count | Should -Be 1
        @($one.foreignCheckouts)[0].path | Should -Be $foreign
    }
    It 'refuses a checkout with unpushed work inside a lane worktree also with -keepForeign (it would go with the worktree)' {
        $own = Join-Path $envPath 'octo-construction-kit-engine'
        $nested = Join-Path $own '.claude/worktrees/agent-x'
        Invoke-TestGit (Join-Path $ws.Main 'octo-sdk') worktree add -q -b 'other/nested' $nested | Out-Null
        Set-Content -Path (Join-Path $nested 'n.txt') -Value 'nested work'
        Invoke-TestGit $nested add -A | Out-Null
        Invoke-TestGit $nested commit -q -m 'nested work' | Out-Null

        $doc = Get-Doc (Remove-OctoEnvironment -env env-f -keepForeign -Json)

        $doc.data.success | Should -BeFalse
        $doc.data.error | Should -Match 'inside the lane''s worktrees'
        $doc.data.error | Should -Match ([regex]::Escape($nested))
        Test-Path (Join-Path $nested 'n.txt') | Should -BeTrue
        Test-Path (Join-Path $envPath '.octo/environment.json') | Should -BeTrue
    }

    It 'refuses when a checkout inside a lane worktree gets work after the first scan (read again right before the removal)' {
        $own = Join-Path $envPath 'octo-construction-kit-engine'
        $script:lateNested = Join-Path $own '.claude/worktrees/agent-late'
        $script:scans = 0
        # The first scan sees nothing; the commit lands right after it, before the removal reads the state again.
        Mock -ModuleName OctoEnvironment Get-OctoEnvironmentForeignCheckouts {
            $script:scans++
            if ($script:scans -eq 1) {
                Invoke-TestGit (Join-Path $script:ws.Main 'octo-sdk') worktree add -q -b 'other/late' $script:lateNested | Out-Null
                Set-Content -Path (Join-Path $script:lateNested 'late.txt') -Value 'late work'
                Invoke-TestGit $script:lateNested add -A | Out-Null
                Invoke-TestGit $script:lateNested commit -q -m 'late work' | Out-Null
                return @()
            }
            return @([pscustomobject]@{ path = $script:lateNested; kind = 'worktree'; mainCheckout = $null; branch = 'other/late'; dirty = $false
                    unpushed = 1; unpushedCommits = @('abc1234 late work'); problem = $null; nested = $true })
        }

        $doc = Get-Doc (Remove-OctoEnvironment -env env-f -Json)

        $doc.data.success | Should -BeFalse
        $doc.data.error | Should -Match 'inside a lane worktree'
        $doc.data.error | Should -Match ([regex]::Escape($script:lateNested))
        $script:scans | Should -BeGreaterThan 1
        Test-Path (Join-Path $script:lateNested 'late.txt') | Should -BeTrue
        Test-Path (Join-Path $envPath '.octo/environment.json') | Should -BeTrue
    }
}

Describe 'Remove-OctoEnvironmentRepo' {
    BeforeEach {
        $script:ws = New-FakeLaneWorkspace 'remove-repo-env-r' { New-OctoEnvironment -env env-r -repos octo-construction-kit-engine -branchName 'feature/r' -Json }
        $script:envPath = Join-Path $ws.Root 'wt-env-r'
        Mock -ModuleName OctoEnvironment Get-OctoProcessesUnderFolder { @() }
    }

    It 'drops an in-place worktree from the manifest and never touches its folder, also when it is dirty' {
        $other = Join-Path $ws.Root 'wt-other-lane-octo-sdk'
        Invoke-TestGit (Join-Path $ws.Main 'octo-sdk') worktree add -q -b 'other/lane' $other | Out-Null
        (Get-Doc (Add-OctoEnvironmentRepo -env env-r -path $other -inPlace -Json)).data.success | Should -BeTrue
        Set-Content -Path (Join-Path $other 'wip.txt') -Value 'the other lane''s work'

        $doc = Get-Doc (Remove-OctoEnvironmentRepo -env env-r -repo sdk -Json)

        $doc.data.success | Should -BeTrue
        $doc.data.removed.inPlace | Should -BeTrue
        $doc.data.removed.worktreeRemoved | Should -BeFalse
        Test-Path (Join-Path $other 'wip.txt') | Should -BeTrue
        $manifest = Get-Content (Join-Path $envPath '.octo/environment.json') -Raw | ConvertFrom-Json
        @($manifest.repos.name) | Should -Not -Contain 'octo-sdk'
    }

    It 'removes the lane''s own clean worktree, keeps its branch, and the repository can be added again' {
        (Get-Doc (Add-OctoEnvironmentRepo -env env-r -repo octo-sdk -role consumer -Json)).data.success | Should -BeTrue
        $wt = Join-Path $envPath 'octo-sdk'
        New-Item -ItemType Directory -Force -Path (Join-Path $envPath '.octo/build-stamps') | Out-Null
        Set-Content -Path (Join-Path $envPath '.octo/build-stamps/octo-sdk.json') -Value '{}'

        $doc = Get-Doc (Remove-OctoEnvironmentRepo -env env-r -repo octo-sdk -Json)

        $doc.data.success | Should -BeTrue
        $doc.data.removed.worktreeRemoved | Should -BeTrue
        Test-Path $wt | Should -BeFalse
        Test-Path (Join-Path $envPath '.octo/build-stamps/octo-sdk.json') | Should -BeFalse
        (Get-Doc (Add-OctoEnvironmentRepo -env env-r -repo octo-sdk -role consumer -Json)).data.success | Should -BeTrue
        Test-Path $wt | Should -BeTrue
    }

    It 'refuses the lane''s own worktree while it holds uncommitted or unpushed work, and changes nothing' {
        $wt = Join-Path $envPath 'octo-construction-kit-engine'
        Set-Content -Path (Join-Path $wt 'wip.txt') -Value 'not committed'

        $dirty = Get-Doc (Remove-OctoEnvironmentRepo -env env-r -repo octo-construction-kit-engine -Json)
        $dirty.data.success | Should -BeFalse
        $dirty.data.error | Should -Match 'nothing changed.*uncommitted changes'

        Invoke-TestGit $wt add -A | Out-Null
        Invoke-TestGit $wt commit -q -m 'local work' | Out-Null
        $unpushed = Get-Doc (Remove-OctoEnvironmentRepo -env env-r -repo octo-construction-kit-engine -Json)
        $unpushed.data.success | Should -BeFalse
        $unpushed.data.error | Should -Match '1 unpushed commit\(s\): \w+ local work'
        Test-Path (Join-Path $wt 'wip.txt') | Should -BeTrue
        $manifest = Get-Content (Join-Path $envPath '.octo/environment.json') -Raw | ConvertFrom-Json
        @($manifest.repos.name) | Should -Contain 'octo-construction-kit-engine'
    }

    It 'refuses a repository that is not in the environment, naming the ones that are' {
        $doc = Get-Doc (Remove-OctoEnvironmentRepo -env env-r -repo octo-nothing -Json)
        $doc.data.success | Should -BeFalse
        $doc.data.error | Should -Match 'octo-nothing is no repository of env-r \(it has: octo-construction-kit-engine\)'
    }

    It 'drops the repository''s packages built in the lane and syncs the base lane''s copies back' {
        (Get-Doc (Add-OctoEnvironmentRepo -env env-r -repo octo-sdk -role consumer -Json)).data.success | Should -BeTrue
        $wt = Join-Path $envPath 'octo-sdk'
        $ids = @(InModuleScope OctoEnvironment -Parameters @{ p = $wt } { param($p) (Get-OctoRepoPackageInfo -path $p).Produces })
        $ids.Count | Should -BeGreaterThan 0
        $id = $ids[0]
        $laneNupkg = Join-Path $envPath "nuget/$id.999.0.0.nupkg"
        Set-Content -Path $laneNupkg -Value 'built in the lane' -NoNewline
        $cached = Join-Path $envPath ".nuget-packages/$($id.ToLowerInvariant())/999.0.0"
        New-Item -ItemType Directory -Force -Path $cached | Out-Null
        New-FakePackage -folder (Join-Path $ws.Main 'nuget') -id $id -content 'from the base lane' | Out-Null

        $doc = Get-Doc (Remove-OctoEnvironmentRepo -env env-r -repo octo-sdk -Json)

        $doc.data.success | Should -BeTrue
        @($doc.data.removed.packagesReset) | Should -Contain $id
        Test-Path $cached | Should -BeFalse
        Get-Content -Raw $laneNupkg | Should -Be 'from the base lane'
    }

    It 'refuses the lane''s own worktree while a checkout inside it holds unpushed work' {
        $own = Join-Path $envPath 'octo-construction-kit-engine'
        $nested = Join-Path $own '.claude/worktrees/agent-y'
        Invoke-TestGit (Join-Path $ws.Main 'octo-sdk') worktree add -q -b 'other/nested-y' $nested | Out-Null
        Set-Content -Path (Join-Path $nested 'y.txt') -Value 'nested'
        Invoke-TestGit $nested add -A | Out-Null
        Invoke-TestGit $nested commit -q -m 'nested y' | Out-Null

        $doc = Get-Doc (Remove-OctoEnvironmentRepo -env env-r -repo octo-construction-kit-engine -Json)

        $doc.data.success | Should -BeFalse
        $doc.data.error | Should -Match 'a checkout inside it with work no remote has'
        Test-Path (Join-Path $nested 'y.txt') | Should -BeTrue
    }
}
