#Requires -Modules Pester
<#
    Pester tests for Get-OctoKubernetesStatus -Json: the read fails fast with a reason when Docker or the kind API server
    does not answer, instead of hanging on kubectl. No docker, kind, kubectl or helm runs: Invoke-OctoStatusProbe is mocked.

    Run:  Invoke-Pester ./tests/OctoKubernetesStatus.Tests.ps1
#>

BeforeAll {
    Import-Module (Join-Path $PSScriptRoot '../modules/OctoJsonOutput.psm1') -Force
    Import-Module (Join-Path $PSScriptRoot '../modules/OctoKubernetesHostPorts.psm1') -Force
    Import-Module (Join-Path $PSScriptRoot '../modules/Get-OctoKubernetesStatus.psm1') -Force
}

Describe 'Get-OctoKubernetesStatus -Json when something does not answer' {
    It 'answers at once with step docker, a reason and the next step when the Docker engine is down' {
        Mock Invoke-OctoStatusProbe -ModuleName Get-OctoKubernetesStatus -ParameterFilter { $FilePath -eq 'docker' } {
            [pscustomobject]@{ ExitCode = 1; Output = ''; TimedOut = $false }
        }
        Mock Invoke-OctoStatusProbe -ModuleName Get-OctoKubernetesStatus -ParameterFilter { $FilePath -ne 'docker' } {
            throw 'no other call may run while Docker is down'
        }

        $result = (Get-OctoKubernetesStatus -SkipS3Probe -Json | ConvertFrom-Json).data
        # At once: one docker probe and nothing after it (the mock above throws for every other call), no retry.
        Should -Invoke Invoke-OctoStatusProbe -ModuleName Get-OctoKubernetesStatus -Times 1 -Exactly

        $result.dockerReachable | Should -BeFalse
        $result.step | Should -Be 'docker'
        $result.reason | Should -Match 'Docker engine not reachable'
        $result.nextStep | Should -Match 'Start Docker Desktop'
    }

    It 'names the timeout when docker info hangs' {
        Mock Invoke-OctoStatusProbe -ModuleName Get-OctoKubernetesStatus {
            [pscustomobject]@{ ExitCode = -1; Output = ''; TimedOut = $true }
        }

        $result = (Get-OctoKubernetesStatus -Json -RequestTimeoutSeconds 3 | ConvertFrom-Json).data
        $result.reason | Should -Match 'did not answer within 3 s'
    }

    It 'reports the API server when Docker runs but the cluster does not answer, and reads no pods' {
        Mock Invoke-OctoStatusProbe -ModuleName Get-OctoKubernetesStatus -ParameterFilter { $FilePath -eq 'docker' } {
            [pscustomobject]@{ ExitCode = 0; Output = "28.0.1`n"; TimedOut = $false }
        }
        Mock Invoke-OctoStatusProbe -ModuleName Get-OctoKubernetesStatus -ParameterFilter { $FilePath -eq 'kind' } {
            [pscustomobject]@{ ExitCode = 0; Output = "kind`n"; TimedOut = $false }
        }
        Mock Invoke-OctoStatusProbe -ModuleName Get-OctoKubernetesStatus -ParameterFilter { $FilePath -eq 'kubectl' } {
            [pscustomobject]@{ ExitCode = -1; Output = ''; TimedOut = $true }
        }

        $result = (Get-OctoKubernetesStatus -Json | ConvertFrom-Json).data
        $result.dockerReachable | Should -BeTrue
        $result.apiServerReachable | Should -BeFalse
        $result.step | Should -Be 'apiServer'
        $result.reason | Should -Match "kind cluster 'kind'"
        Should -Invoke Invoke-OctoStatusProbe -ModuleName Get-OctoKubernetesStatus -ParameterFilter { $FilePath -eq 'kubectl' } -Times 1 -Exactly
    }

    It 'passes a request timeout to every kubectl call' {
        Mock Invoke-OctoStatusProbe -ModuleName Get-OctoKubernetesStatus -ParameterFilter { $FilePath -eq 'docker' } {
            [pscustomobject]@{ ExitCode = 0; Output = "28.0.1`n"; TimedOut = $false }
        }
        Mock Invoke-OctoStatusProbe -ModuleName Get-OctoKubernetesStatus -ParameterFilter { $FilePath -eq 'kind' } {
            [pscustomobject]@{ ExitCode = 0; Output = "kind`n"; TimedOut = $false }
        }
        Mock Invoke-OctoStatusProbe -ModuleName Get-OctoKubernetesStatus -ParameterFilter { $FilePath -in 'kubectl', 'helm' } {
            [pscustomobject]@{ ExitCode = 1; Output = ''; TimedOut = $false }
        }
        Mock Invoke-OctoStatusProbe -ModuleName Get-OctoKubernetesStatus -ParameterFilter { $FilePath -eq 'kubectl' -and ($Arguments -contains '/readyz') } {
            [pscustomobject]@{ ExitCode = 0; Output = 'ok'; TimedOut = $false }
        }
        Mock Test-HostPortOpen -ModuleName Get-OctoKubernetesStatus { $false }

        $result = (Get-OctoKubernetesStatus -Json -RequestTimeoutSeconds 4 | ConvertFrom-Json).data
        $result.clusterExists | Should -BeTrue
        $result.apiServerReachable | Should -BeTrue
        Should -Invoke Invoke-OctoStatusProbe -ModuleName Get-OctoKubernetesStatus -ParameterFilter {
            $FilePath -eq 'kubectl' -and -not ($Arguments -contains '--request-timeout=4s')
        } -Times 0 -Exactly
        Should -Invoke Invoke-OctoStatusProbe -ModuleName Get-OctoKubernetesStatus -ParameterFilter { $FilePath -eq 'kubectl' } -Times 5 -Exactly
    }

    It 'reports step kind, not a missing cluster, when kind get clusters <case>' -ForEach @(
        @{ case = 'times out'; ExitCode = -1; TimedOut = $true; Expected = 'did not answer within 5 s' }
        @{ case = 'fails or kind is missing'; ExitCode = -1; TimedOut = $false; Expected = 'exit code -1.*PATH' }
    ) {
        Mock Invoke-OctoStatusProbe -ModuleName Get-OctoKubernetesStatus -ParameterFilter { $FilePath -eq 'docker' } {
            [pscustomobject]@{ ExitCode = 0; Output = "28.0.1`n"; TimedOut = $false }
        }
        Mock Invoke-OctoStatusProbe -ModuleName Get-OctoKubernetesStatus -ParameterFilter { $FilePath -eq 'kind' } {
            [pscustomobject]@{ ExitCode = $ExitCode; Output = ''; TimedOut = $TimedOut }
        }
        Mock Invoke-OctoStatusProbe -ModuleName Get-OctoKubernetesStatus -ParameterFilter { $FilePath -notin 'docker', 'kind' } {
            throw 'no call may follow a kind that did not answer'
        }

        $result = (Get-OctoKubernetesStatus -Json | ConvertFrom-Json).data
        $result.dockerReachable | Should -BeTrue
        $result.PSObject.Properties.Name | Should -Not -Contain 'clusterExists'
        $result.step | Should -Be 'kind'
        $result.reason | Should -Match $Expected
        $result.nextStep | Should -Match 'kind version'
    }

    It 'says the cluster does not exist without asking kubectl' {
        Mock Invoke-OctoStatusProbe -ModuleName Get-OctoKubernetesStatus -ParameterFilter { $FilePath -eq 'docker' } {
            [pscustomobject]@{ ExitCode = 0; Output = "28.0.1`n"; TimedOut = $false }
        }
        Mock Invoke-OctoStatusProbe -ModuleName Get-OctoKubernetesStatus -ParameterFilter { $FilePath -ne 'docker' } {
            [pscustomobject]@{ ExitCode = 0; Output = "other`n"; TimedOut = $false }
        }

        $result = (Get-OctoKubernetesStatus -Json | ConvertFrom-Json).data
        $result.clusterExists | Should -BeFalse
        Should -Invoke Invoke-OctoStatusProbe -ModuleName Get-OctoKubernetesStatus -ParameterFilter { $FilePath -eq 'kubectl' } -Times 0 -Exactly
    }
}

Describe 'Invoke-OctoStatusProbe' {
    It 'gives up after the timeout and says so' -Skip:($IsWindows) {
        # A probe that ignored the timeout would wait for sleep to end and report exit code 0, not a timeout; no time
        # is asserted.
        $probe = Invoke-OctoStatusProbe -FilePath 'sleep' -Arguments @('30') -TimeoutSeconds 1
        $probe.TimedOut | Should -BeTrue
        $probe.ExitCode | Should -Be -1
    }

    It 'returns exit code -1 for a command that does not exist' {
        $probe = Invoke-OctoStatusProbe -FilePath 'octo-no-such-command-xyz' -TimeoutSeconds 1
        $probe.ExitCode | Should -Be -1
        $probe.TimedOut | Should -BeFalse
    }
}
