#Requires -Modules Pester
<#
    Pester tests for tests/Invoke-ParallelPester.ps1 (AB#8811): the merged result of the parallel runner must fail
    whenever a single file fails - a failed test, a failed BeforeAll, a file that cannot be discovered, a file
    without tests.

    The runner is pointed at small test files written into TestDrive, never at ./tests itself.

    Run:  Invoke-Pester ./tests/ParallelPester.Tests.ps1
#>

BeforeAll {
    $script:Runner = Join-Path $PSScriptRoot 'Invoke-ParallelPester.ps1'

    function New-SampleSuite([string]$name, [hashtable]$files) {
        $folder = Join-Path $TestDrive $name
        New-Item -ItemType Directory -Force -Path $folder | Out-Null
        foreach ($file in $files.Keys) { Set-Content -Path (Join-Path $folder $file) -Value $files[$file] }
        return $folder
    }

    $script:Passing = "Describe 'ok' { It 'one' { 1 | Should -Be 1 }; It 'two' { 2 | Should -Be 2 } }"
    $script:Failing = "Describe 'mixed' { It 'passes' { 1 | Should -Be 1 }; It 'fails' { 1 | Should -Be 2 }; It 'is skipped' -Skip { } }"
}

Describe 'Invoke-ParallelPester' {
    It 'merges the counts of all files and succeeds when every file passes' {
        $suite = New-SampleSuite 'green' @{ 'A.Tests.ps1' = $script:Passing; 'B.Tests.ps1' = $script:Passing; 'helper.ps1' = 'throw "not a test file"' }

        $result = & $script:Runner -Path $suite -ThrottleLimit 2 -PassThru

        $result.Success | Should -BeTrue
        $result.TotalCount | Should -Be 4
        $result.PassedCount | Should -Be 4
        $result.FailedCount | Should -Be 0
        $result.FailedFileCount | Should -Be 0
        @($result.Files.File) | Should -Be @('A.Tests.ps1', 'B.Tests.ps1')
        @($result.Files.Success | Sort-Object -Unique) | Should -Be @($true)
    }

    It 'prints one line per finished file with its seconds also with -PassThru, outside the result' {
        $suite = New-SampleSuite 'lines' @{ 'A.Tests.ps1' = $script:Passing; 'B.Tests.ps1' = $script:Failing }

        $output = @(& $script:Runner -Path $suite -ThrottleLimit 2 -PassThru 6>&1)

        $lines = @($output | Where-Object { $_ -is [System.Management.Automation.InformationRecord] } | ForEach-Object { "$_" })
        $result = @($output | Where-Object { $_ -isnot [System.Management.Automation.InformationRecord] })
        $result.Count | Should -Be 1 -Because 'the lines go to the host, the result stays the one object'
        $result[0].TotalCount | Should -Be 5
        @($lines | Where-Object { $_ -match '^\[\+\] A\.Tests\.ps1 .* \d+([.,]\d)?s$' }).Count | Should -Be 1
        @($lines | Where-Object { $_ -match '^\[-\] B\.Tests\.ps1 .* \d+([.,]\d)?s$' }).Count | Should -Be 1
        @($lines | Where-Object { $_ -match '\[-\] mixed\.fails' }).Count | Should -Be 1
    }

    It 'names the passed tests of each file only with -IncludePassed' {
        $suite = New-SampleSuite 'passed-names' @{ 'A.Tests.ps1' = $script:Passing; 'B.Tests.ps1' = $script:Failing }

        $result = & $script:Runner -Path (Join-Path $suite 'B.Tests.ps1') -PassThru -IncludePassed
        @($result.Files.File) | Should -Be @('B.Tests.ps1')
        @($result.Files[0].PassedTests) | Should -Be @('mixed.passes')

        $plain = & $script:Runner -Path (Join-Path $suite 'A.Tests.ps1') -PassThru
        $plain.Files[0].PSObject.Properties['PassedTests'] | Should -BeNullOrEmpty
    }

    It 'fails the merged result when one file has a failed test, and names the test' {
        # the failing file sits in a subfolder: found like Invoke-Pester finds it
        $suite = New-SampleSuite 'red' @{ 'A.Tests.ps1' = $script:Passing }
        [void](New-SampleSuite 'red/nested/deeper' @{ 'B.Tests.ps1' = $script:Failing })

        $result = & $script:Runner -Path $suite -PassThru

        $result.Success | Should -BeFalse
        $result.TotalCount | Should -Be 5
        $result.PassedCount | Should -Be 3
        $result.FailedCount | Should -Be 1
        $result.SkippedCount | Should -Be 1
        $result.FailedFileCount | Should -Be 1
        ($result.Files | Where-Object File -eq 'A.Tests.ps1').Success | Should -BeTrue
        $failed = $result.Files | Where-Object File -eq 'B.Tests.ps1'
        $failed.Success | Should -BeFalse
        @($failed.FailedTests.Name) | Should -Be @('mixed.fails')
        $failed.FailedTests[0].Error | Should -Match 'Expected 2'
    }

    It 'fails for a file whose BeforeAll throws, a file that cannot be parsed and a file without tests' {
        $suite = New-SampleSuite 'broken' @{
            'A.Tests.ps1'       = $script:Passing
            'Setup.Tests.ps1'   = "Describe 'setup' { BeforeAll { throw 'setup broke' }; It 'never runs' { 1 | Should -Be 1 } }"
            'Syntax.Tests.ps1'  = "Describe 'syntax' { It 'unclosed' { "
            'Nothing.Tests.ps1' = "# no tests in here"
        }

        $result = & $script:Runner -Path $suite -PassThru

        $result.Success | Should -BeFalse
        $result.FailedFileCount | Should -Be 3
        ($result.Files | Where-Object File -eq 'A.Tests.ps1').Success | Should -BeTrue
        foreach ($name in 'Setup.Tests.ps1', 'Syntax.Tests.ps1', 'Nothing.Tests.ps1') {
            $file = $result.Files | Where-Object File -eq $name
            $file.Success | Should -BeFalse -Because "$name must not count as passed"
            ($file.Error -or $file.FailedCount -gt 0) | Should -BeTrue -Because "$name must say what failed"
        }
        ($result.Files | Where-Object File -eq 'Nothing.Tests.ps1').Error | Should -Be 'the file ran no test'
    }

    It 'fails a file whose test waits for input and says so, instead of waiting with it' {
        # A job has no console: a mandatory parameter left out makes the job wait for input (state Blocked). The runner
        # must end such a file as failed and name the prompt, not report it as running or wait for it.
        $suite = New-SampleSuite 'prompt' @{
            'A.Tests.ps1'      = $script:Passing
            'Prompt.Tests.ps1' = "Describe 'prompt' { It 'asks' { Microsoft.PowerShell.Core\Wait-Job } }"
        }

        $result = & $script:Runner -Path $suite -PassThru

        $result.Success | Should -BeFalse
        ($result.Files | Where-Object File -eq 'A.Tests.ps1').Success | Should -BeTrue
        $prompt = $result.Files | Where-Object File -eq 'Prompt.Tests.ps1'
        $prompt.Success | Should -BeFalse
        $prompt.Error | Should -BeLike '*job state Blocked*waited for input*'
    }

    It 'sets the exit code: 1 when a file fails, 0 when all pass' {
        $red = New-SampleSuite 'exit-red' @{ 'B.Tests.ps1' = $script:Failing }
        $green = New-SampleSuite 'exit-green' @{ 'A.Tests.ps1' = $script:Passing }

        & $script:Runner -Path $red 6>$null
        $LASTEXITCODE | Should -Be 1
        & $script:Runner -Path $green 6>$null
        $LASTEXITCODE | Should -Be 0
    }

    It 'names the Pester version it runs in the first line of a run' {
        $suite = New-SampleSuite 'names-version' @{ 'A.Tests.ps1' = $script:Passing }

        $lines = @(& pwsh -NoProfile -NonInteractive -Command "& '$script:Runner' -Path '$suite'")

        $LASTEXITCODE | Should -Be 0
        $lines[0] | Should -Match '^Invoke-ParallelPester: Pester 5\.\d+\.\d+ \(.*Pester\.psd1\)$'
    }

    It 'picks the highest Pester 5.5-5.99 and never Pester 6 when none is loaded: <case>' -ForEach @(
        @{ case = 'Pester 6 next to Pester 5'; Installed = @('6.2.0', '5.6.0', '5.7.1', '5.3.0'); Expected = '5.7.1' }
        @{ case = 'only Pester 6'; Installed = @('6.2.0'); Expected = $null }
    ) {
        $modules = Join-Path $TestDrive "modules-$($Installed -join '-')"
        foreach ($version in $Installed) {
            $folder = Join-Path $modules "Pester/$version"
            New-Item -ItemType Directory -Force -Path $folder | Out-Null
            Set-Content -Path (Join-Path $folder 'Pester.psd1') -Value "@{ ModuleVersion = '$version'; GUID = 'a699dea5-2c73-4616-a270-1f7abb777e71' }"
        }
        $suite = New-SampleSuite "pick-$($Installed -join '-')" @{ 'A.Tests.ps1' = $script:Passing }
        # A fresh pwsh that sees only the fake modules: no Pester is loaded there.
        $command = "`$env:PSModulePath = '$modules'; try { & '$script:Runner' -Path '$suite' -ShowPester | ForEach-Object { 'picked ' + `$_.Version } } catch { 'error ' + `$_.Exception.Message }"

        $answer = (& pwsh -NoProfile -NonInteractive -Command $command) -join "`n"

        if ($Expected) {
            $answer | Should -Be "picked $Expected"
        }
        else {
            $answer | Should -Match '^error Invoke-ParallelPester: Pester 5\.5-5\.99 is not installed'
            $answer | Should -Match 'Install-Module Pester -MinimumVersion 5\.5 -MaximumVersion 5\.99'
        }
    }

    It 'takes single files and refuses a path that does not exist or holds no test file' {
        $suite = New-SampleSuite 'single' @{ 'A.Tests.ps1' = $script:Passing; 'B.Tests.ps1' = $script:Failing }

        $result = & $script:Runner -Path (Join-Path $suite 'A.Tests.ps1') -PassThru
        $result.Success | Should -BeTrue
        @($result.Files.File) | Should -Be @('A.Tests.ps1')

        { & $script:Runner -Path (Join-Path $suite 'missing') -PassThru } | Should -Throw '*does not exist*'
        $empty = New-SampleSuite 'empty' @{ 'readme.txt' = 'nothing' }
        { & $script:Runner -Path $empty -PassThru } | Should -Throw '*no *.Tests.ps1*'
    }
}
