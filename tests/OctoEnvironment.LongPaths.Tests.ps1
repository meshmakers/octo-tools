#Requires -Modules Pester
<#
    Pester tests for removing a feature environment whose worktrees hold paths over Windows' MAX_PATH (AB#9864) and
    for finishing a removal that stopped half-way (AB#9864, AB#9856).

    - Every git call of the environment commands runs with '-c core.longpaths=true' on Windows, so git worktree remove
      deletes node_modules / obj / deep docs paths over 260 characters; the New-OctoEnvironment rollback uses the same
      call. No global, system or repository config and no OS setting is changed.
    - A worktree folder without .git (git worktree remove deletes the files first and unregisters the worktree also
      when a delete failed) is never handed to git status: an empty one is deleted; one with files is attached again
      at the feature branch / base commit and deleted only when git status shows nothing but deleted files (every
      other file unchanged or ignored); otherwise the removal is refused and nothing is deleted.

    The Windows tests build a real path over 260 characters in TestDrive; they are skipped elsewhere (no MAX_PATH).
    Part of the OctoEnvironment tests (tests/Invoke-ParallelPester.ps1). Setup: tests/OctoEnvironment.TestHelpers.ps1.

    Run:  Invoke-Pester ./tests/OctoEnvironment.LongPaths.Tests.ps1
#>

BeforeAll {
    . (Join-Path $PSScriptRoot 'OctoEnvironment.TestHelpers.ps1')

    # A file below <folder>/bin (ignored by the fake repositories) whose full path is longer than 300 characters.
    function New-LongIgnoredFile([string]$folder) {
        $deep = [IO.Path]::GetFullPath((Join-Path $folder ('bin\' + (('d' * 60 + '\') * 5))))
        [IO.Directory]::CreateDirectory($deep) | Out-Null
        $file = Join-Path $deep 'package.json'
        [IO.File]::WriteAllText($file, '{}')
        $file.Length | Should -BeGreaterThan 300
        return $file
    }

    function Get-WorktreeList([string]$repo) { @(Invoke-TestGit $repo worktree list --porcelain | Where-Object { $_ -like 'worktree *' } | ForEach-Object { ($_ -replace '^worktree ', '') -replace '\\', '/' }) }

    # The state an interrupted git worktree remove leaves: the worktree is unregistered and its .git file is gone,
    # the files are (partly) still there.
    function Clear-WorktreeRegistration([string]$worktree, [string]$owner) {
        Remove-Item -LiteralPath (Join-Path $worktree '.git') -Force
        Invoke-TestGit $owner worktree prune | Out-Null
    }
}

AfterAll { Restore-OctoEnvironmentTestState }

Describe 'git calls of the feature environments allow long paths on Windows (AB#9864)' {
    It 'passes -c core.longpaths=true on Windows and nothing elsewhere; no git config is written' {
        $arguments = InModuleScope OctoEnvironment { @(Get-OctoGitLongPathArguments) }
        if ($IsWindows) { $arguments | Should -Be @('-c', 'core.longpaths=true') } else { $arguments | Should -BeNullOrEmpty }
        $ws = New-FakeWorkspace
        New-OctoEnvironment -env 'env-cfg' -repos octo-sdk -branchName 'feature/cfg' -Json | Out-Null
        # per call only: neither the main checkout nor the worktree gets core.longpaths in its config
        & git -C (Join-Path $ws.Main 'octo-sdk') config --local --get core.longpaths | Should -BeNullOrEmpty
        & git -C (Join-Path $ws.Root 'wt-env-cfg/octo-sdk') config --local --get core.longpaths | Should -BeNullOrEmpty
    }
}

Describe 'network git calls keep the subcommand first for their messages (AB#9864)' {
    It 'passes the long-path options separately, so a timeout message names the subcommand, not -c' {
        Mock -ModuleName OctoEnvironment Get-OctoGitLongPathArguments { @('-c', 'core.longpaths=true') }
        Mock -ModuleName OctoEnvironment Get-OctoGitRemoteHost { $null }
        Mock -ModuleName OctoEnvironment Get-OctoNonInteractiveSshCommand { $null }
        Mock -ModuleName OctoEnvironment Invoke-OctoGitProcess {
            [pscustomobject]@{ ExitCode = 124; TimedOut = $true; Output = @("git $($arguments[0]) did not finish"); Global = $globalArguments }
        }
        $result = InModuleScope OctoEnvironment { Invoke-OctoEnvironmentGit -path $TestDrive -arguments @('fetch', '--quiet', 'origin') -noPrompt }
        $result.Output | Should -Be @('git fetch did not finish')
        $result.Global | Should -Be @('-c', 'core.longpaths=true')
    }
}

Describe 'Remove-OctoEnvironment removes worktrees with paths over 260 characters (AB#9864)' -Skip:(-not $IsWindows) {
    BeforeEach {
        $script:ws = New-FakeWorkspace
        $doc = Get-Doc (New-OctoEnvironment -env 'env-lp' -repos octo-sdk, octo-cli -branchName 'feature/lp' -Json)
        $doc.data.success | Should -BeTrue
        $script:envPath = Join-Path $ws.Root 'wt-env-lp'
        $script:sdk = Join-Path $envPath 'octo-sdk'
        $script:cli = Join-Path $envPath 'octo-cli'
        New-LongIgnoredFile $sdk | Out-Null
        New-LongIgnoredFile $cli | Out-Null
    }

    It 'removes the clean lane completely: worktrees gone and unregistered, lane folder gone' {
        $doc = Get-Doc (Remove-OctoEnvironment -env 'env-lp' -Json)

        $doc.data.success | Should -BeTrue
        @($doc.data.errors) | Should -BeNullOrEmpty
        Test-Path -LiteralPath $envPath | Should -BeFalse
        Get-WorktreeList (Join-Path $ws.Main 'octo-sdk') | Should -Not -Contain ($sdk -replace '\\', '/')
        Get-WorktreeList (Join-Path $ws.Main 'octo-cli') | Should -Not -Contain ($cli -replace '\\', '/')
    }

    It 'without the option git stops half-way (the bug), and a second Remove-OctoEnvironment finishes the removal' {
        # The test reproduces the bug: plain git (no core.longpaths) cannot delete the long path.
        Mock -ModuleName OctoEnvironment Get-OctoGitLongPathArguments { @() }
        $first = Get-Doc (Remove-OctoEnvironment -env 'env-lp' -Json)
        $first.data.success | Should -BeFalse
        ($first.data.errors -join ' ') | Should -Match 'Filename too long'
        # git unregistered the worktree and deleted its .git file although files are left: the half-removed state
        Test-Path -LiteralPath $sdk | Should -BeTrue
        Test-Path -LiteralPath (Join-Path $sdk '.git') | Should -BeFalse
        Get-WorktreeList (Join-Path $ws.Main 'octo-sdk') | Should -Not -Contain ($sdk -replace '\\', '/')

        # With the fix the next run checks the leftover against the branch and deletes it.
        Mock -ModuleName OctoEnvironment Get-OctoGitLongPathArguments { @('-c', 'core.longpaths=true') }
        $second = Get-Doc (Remove-OctoEnvironment -env 'env-lp' -Json)
        $second.data.success | Should -BeTrue
        ($second.data.leftovers -join ' ') | Should -Match 'octo-sdk: clean leftover folder'
        Test-Path -LiteralPath $envPath | Should -BeFalse
    }

    It 'the New-OctoEnvironment rollback removes a worktree with a long path' {
        $report = InModuleScope OctoEnvironment -Parameters @{ main = $ws.Main; root = $ws.Root } {
            param($main, $root)
            $environmentPath = Join-Path $root 'wt-env-rollback'
            New-Item -ItemType Directory -Force -Path $environmentPath | Out-Null
            $added = Add-OctoEnvironmentWorktree -basePath $main -environmentPath $environmentPath -repo 'octo-identity-services' -role feature -branchName 'feature/rollback'
            $deep = [IO.Path]::GetFullPath((Join-Path $added.Entry['path'] ('obj\' + (('r' * 60 + '\') * 5))))
            [IO.Directory]::CreateDirectory($deep) | Out-Null
            [IO.File]::WriteAllText((Join-Path $deep 'project.assets.json'), '{}')
            Undo-OctoEnvironmentCreation -environmentPath $environmentPath -created @($added)
        }
        @($report.errors) | Should -BeNullOrEmpty
        $report.folder | Should -BeTrue
        Test-Path -LiteralPath (Join-Path $ws.Root 'wt-env-rollback') | Should -BeFalse
        & git -C (Join-Path $ws.Main 'octo-identity-services') rev-parse --verify --quiet 'refs/heads/feature/rollback' | Should -BeNullOrEmpty
    }
}

Describe 'Remove-OctoEnvironment finishes a half-removed lane, but never deletes work (AB#9864, AB#9856)' {
    BeforeEach {
        $script:ws = New-FakeLaneWorkspace 'half-removed-env-h' { (Get-Doc (New-OctoEnvironment -env 'env-h' -repos octo-sdk -branchName 'feature/h' -Json)).data.success | Should -BeTrue }
        $script:envPath = Join-Path $ws.Root 'wt-env-h'
        $script:wt = Join-Path $envPath 'octo-sdk'
        $script:owner = Join-Path $ws.Main 'octo-sdk'
        # build output (ignored) next to the tracked files
        New-Item -ItemType Directory -Force -Path (Join-Path $wt 'bin/DebugL') | Out-Null
        Set-Content -Path (Join-Path $wt 'bin/DebugL/Sdk.dll') -Value 'binary'
    }

    It 'an empty leftover folder counts as removed: the lane is removed and the result names it' {
        Invoke-TestGit $owner worktree remove --force $wt | Out-Null
        New-Item -ItemType Directory -Path $wt | Out-Null

        $doc = Get-Doc (Remove-OctoEnvironment -env 'env-h' -Json)

        $doc.data.success | Should -BeTrue
        ($doc.data.leftovers -join ' ') | Should -Match 'octo-sdk: empty leftover folder'
        Test-Path -LiteralPath $envPath | Should -BeFalse
    }

    It 'a leftover whose files are unchanged or ignored (also with its .gitignore already deleted) is deleted' {
        Clear-WorktreeRegistration $wt $owner
        # git deleted part of the tree before it stopped - here the .gitignore whose rule ignores bin/
        Remove-Item -LiteralPath (Join-Path $wt '.gitignore') -Force
        Remove-Item -LiteralPath (Join-Path $wt 'octo-sdk.slnx') -Force

        $doc = Get-Doc (Remove-OctoEnvironment -env 'env-h' -Json)

        $doc.data.success | Should -BeTrue
        ($doc.data.leftovers -join ' ') | Should -Match 'octo-sdk: clean leftover folder'
        Test-Path -LiteralPath $envPath | Should -BeFalse
        # the temporary registration of the check is gone again
        Get-WorktreeList $owner | Should -Be @(($owner -replace '\\', '/'))
    }

    It 'a leftover with a file that is neither in the commit nor ignored is refused, nothing deleted, folder as it was' {
        Clear-WorktreeRegistration $wt $owner
        Remove-Item -LiteralPath (Join-Path $wt '.gitignore') -Force
        Set-Content -Path (Join-Path $wt 'notes.md') -Value 'work that is on no branch'
        $before = @(Get-ChildItem -LiteralPath $wt -Recurse -Force | ForEach-Object { $_.FullName.Substring($wt.Length) } | Sort-Object)

        $doc = Get-Doc (Remove-OctoEnvironment -env 'env-h' -Json)

        $doc.data.success | Should -BeFalse
        $doc.data.error | Should -Match 'nothing removed'
        $doc.data.error | Should -Match 'not a git worktree \(no \.git\)'
        $doc.data.error | Should -Match 'notes\.md'
        $doc.data.error | Should -Match 'delete the folder by hand'
        Test-Path -LiteralPath (Join-Path $wt 'notes.md') | Should -BeTrue
        $after = @(Get-ChildItem -LiteralPath $wt -Recurse -Force | ForEach-Object { $_.FullName.Substring($wt.Length) } | Sort-Object)
        $after | Should -Be $before
        Get-WorktreeList $owner | Should -Be @(($owner -replace '\\', '/'))
    }

    It 'a leftover with a tracked file changed against the branch is refused' {
        Clear-WorktreeRegistration $wt $owner
        Add-Content -Path (Join-Path $wt 'src/Sdk.Common/Sdk.Common.csproj') -Value '<!-- local edit -->'

        $doc = Get-Doc (Remove-OctoEnvironment -env 'env-h' -Json)

        $doc.data.success | Should -BeFalse
        $doc.data.error | Should -Match 'Sdk\.Common\.csproj'
        Test-Path -LiteralPath $wt | Should -BeTrue
        Test-Path -LiteralPath (Join-Path $wt '.git') | Should -BeFalse
    }

    It 'a leftover is compared with the feature branch: a committed (and kept) change is no reason to refuse' {
        # the work was committed on the feature branch before the removal stopped; the branch is kept
        Set-Content -Path (Join-Path $wt 'feature.txt') -Value 'committed'
        Invoke-TestGit $wt add feature.txt | Out-Null
        Invoke-TestGit $wt commit -q -m 'feature work' | Out-Null
        Invoke-TestGit $wt push -q origin 'feature/h' | Out-Null
        Clear-WorktreeRegistration $wt $owner

        $doc = Get-Doc (Remove-OctoEnvironment -env 'env-h' -Json)

        $doc.data.success | Should -BeTrue
        Test-Path -LiteralPath $envPath | Should -BeFalse
        & git -C $owner rev-parse --verify --quiet 'refs/heads/feature/h' | Should -Not -BeNullOrEmpty
    }

    It 'a check folder of the same name that this run did not create is left alone and the removal is refused' {
        Clear-WorktreeRegistration $wt $owner
        $foreign = "$([IO.Path]::GetFullPath($wt)).octo-leftover-check-$PID"
        New-Item -ItemType Directory -Force -Path $foreign | Out-Null
        Set-Content -Path (Join-Path $foreign 'someone-elses.txt') -Value 'keep'

        $doc = Get-Doc (Remove-OctoEnvironment -env 'env-h' -Json)

        $doc.data.success | Should -BeFalse
        $doc.data.error | Should -Match 'already exists'
        Test-Path -LiteralPath (Join-Path $foreign 'someone-elses.txt') | Should -BeTrue
        Test-Path -LiteralPath (Join-Path $wt 'src') | Should -BeTrue
        Remove-Item -LiteralPath $foreign -Recurse -Force
    }

    It 'the dry run (-WhatIf) checks a leftover but leaves it exactly as it was' {
        Clear-WorktreeRegistration $wt $owner
        Remove-Item -LiteralPath (Join-Path $wt '.gitignore') -Force

        $doc = Get-Doc (Remove-OctoEnvironment -env 'env-h' -Json -WhatIf)

        $doc.data.dryRun | Should -BeTrue
        @($doc.data.repos)[0].leftover | Should -Be 'clean'
        Test-Path -LiteralPath (Join-Path $wt 'bin/DebugL/Sdk.dll') | Should -BeTrue
        Test-Path -LiteralPath (Join-Path $wt '.gitignore') | Should -BeFalse
        Test-Path -LiteralPath (Join-Path $wt '.git') | Should -BeFalse
        Get-WorktreeList $owner | Should -Be @(($owner -replace '\\', '/'))
    }

    It 'the repo state never runs git status in a folder without .git (no fall-through to a parent repository)' {
        Clear-WorktreeRegistration $wt $owner
        # make the lane root a git repository: git status in the leftover would read it
        Invoke-TestGit $envPath init -q | Out-Null
        $state = InModuleScope OctoEnvironment -Parameters @{ path = $wt } { param($path) Get-OctoEnvironmentRepoState -repo ([ordered]@{ name = 'octo-sdk'; role = 'feature'; path = $path; branch = 'feature/h' }) }
        $state.leftover | Should -Be 'unchecked'
        $state.problem | Should -Match 'not a git worktree'
        $state.dirty | Should -BeFalse
        Remove-Item -LiteralPath (Join-Path $envPath '.git') -Recurse -Force
    }
}

Describe 'Remove-OctoDirectoryTree deletes links as links (AB#9864)' {
    It 'removes a folder with a link to an outside folder without touching the outside folder' {
        $outside = Join-Path $TestDrive 'outside-target'
        New-Item -ItemType Directory -Force -Path $outside | Out-Null
        Set-Content -Path (Join-Path $outside 'keep.txt') -Value 'keep'
        $tree = Join-Path $TestDrive 'tree-with-link'
        New-Item -ItemType Directory -Force -Path (Join-Path $tree 'node_modules') | Out-Null
        $linkType = if ($IsWindows) { 'Junction' } else { 'SymbolicLink' }
        New-Item -ItemType $linkType -Path (Join-Path $tree 'node_modules/linked') -Target $outside | Out-Null
        $readOnly = Join-Path $tree 'readonly.txt'
        Set-Content -Path $readOnly -Value 'x'
        (Get-Item -LiteralPath $readOnly).IsReadOnly = $true

        InModuleScope OctoEnvironment -Parameters @{ tree = $tree } { param($tree) Remove-OctoDirectoryTree -path $tree }

        Test-Path -LiteralPath $tree | Should -BeFalse
        Test-Path -LiteralPath (Join-Path $outside 'keep.txt') | Should -BeTrue
    }
}
