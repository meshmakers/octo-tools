Write-Host "Loading Octo Profile"
$startPath = Get-Location
$modulePath = Split-Path -Parent $MyInvocation.MyCommand.Definition
$rootPath = Join-Path $modulePath "../../"
$rootPath = Resolve-Path $rootPath
$env:PSModulePath += "$([System.IO.Path]::PathSeparator)$modulePath"
# Target framework folder of the published octo-cli (AB#9580): OCTO_PUBLISH_TFM overrides, default is today's net10.0.
$publishVersion = if ($env:OCTO_PUBLISH_TFM) { $env:OCTO_PUBLISH_TFM } else { "net10.0" }
$usersFolderPath = [System.Environment]::GetFolderPath([System.Environment+SpecialFolder]::UserProfile)
$privateProfilePath = Join-Path $usersFolderPath ".pwsh/profile.ps1";

# Windows with Defender "Controlled Folder Access": Install-Module cannot write to Documents\PowerShell\Modules (and
# without admin rights there is no other module folder), so modules octo-tools needs (powershell-yaml) are saved to
# ~/.local/share/powershell/Modules - the folder pwsh itself uses for CurrentUser on macOS/Linux - and found here:
#   Save-Module powershell-yaml -Path ~/.local/share/powershell/Modules
$userModulesOutsideDocuments = Join-Path $usersFolderPath '.local/share/powershell/Modules'
if ($IsWindows -and (Test-Path -LiteralPath $userModulesOutsideDocuments) -and
    -not (($env:PSModulePath -split [System.IO.Path]::PathSeparator) -contains $userModulesOutsideDocuments)) {
    $env:PSModulePath += "$([System.IO.Path]::PathSeparator)$userModulesOutsideDocuments"
}

$pathSep = [System.IO.Path]::PathSeparator

if ($IsMacOS) {
    $octoCliPath = Join-Path $rootPath "octo-cli/bin/Release/$publishVersion/osx-x64"
    $env:PATH += "$pathSep$octoCliPath"
    $privateProfilePath = Join-Path $usersFolderPath ".config/powershell/Microsoft.PowerShell_profile_private.ps1";
}
elseif ($IsLinux) {
    $octoCliPath = Join-Path $rootPath "octo-cli/bin/Release/$publishVersion/linux-x64"
    $env:PATH += "$pathSep$octoCliPath"
}
else {
    $octoCliPath = Join-Path $rootPath "octo-cli/bin/Release/$publishVersion/win-x64"
    $env:PATH += "$pathSep$octoCliPath"
}
$toolsPath = Resolve-Path (Join-Path $rootPath "octo-tools/")
$infrastructurePath = Resolve-Path (Join-Path $toolsPath "infrastructure/")
$kubernetesPath = Resolve-Path (Join-Path $toolsPath "kubernetes/")

$globalNugetPackagesPath = Join-Path $usersFolderPath ".nuget/packages/"

$Global:WantPromt = $true

# extend path variable here so that the tools are available in the current session, and also in any child processes
$env:PATH += "$pathSep$toolsPath"

# Environment-specific values (TELERIK_LICENSE, SEMAPHORE_URL, VAULT_ADDR, RANCHER_URL,
# SEMAPHORE_BREAKGLASS_PROJECT_ID, SEMAPHORE_BREAKGLASS_TEMPLATE_ID) are intentionally not
# hardcoded here. They come from one of two places, in this order:
#   1. ~/.config/octo-tools/installations.json    -> populated below from Get-OctoToolsConfig
#   2. your private profile (loaded near the end of this file)
# See docs/installations-config.md for the config schema and `installations.example.json`
# in the repo root for a starting template. Cmdlets that need any of these env vars throw
# a clear error if neither path has set them.

function Test-SubPath( [string]$directory, [string]$subpath ) {
    $dPath = [IO.Path]::GetFullPath( $directory )
    $sPath = [IO.Path]::GetFullPath( $subpath )
    return $sPath.StartsWith( $dPath, [StringComparison]::OrdinalIgnoreCase )
}

Import-Module "$modulePath/OctoJsonOutput.psm1"
Import-Module "$modulePath/Get-OctoToolsConfig.psm1"
Import-Module "$modulePath/Get-OctoInfrastructureStatus.psm1"
Import-Module "$modulePath/Sync-AllGitRepos.psm1"
Import-Module "$modulePath/Sync-AllSubmodules.psm1"
Import-Module "$modulePath/Sync-GitRepo.psm1"
Import-Module "$modulePath/Sync-Submodule.psm1"
Import-Module "$modulePath/Push-GitRepo.psm1"
Import-Module "$modulePath/Push-AllGitRepos.psm1"
Import-Module "$modulePath/Invoke-AiBastion.psm1"
Import-Module "$modulePath/OctoComposeInfra.psm1"
Import-Module "$modulePath/Install-OctoInfrastructure.psm1"
Import-Module "$modulePath/OctoKubernetesS3Store.psm1"
Import-Module "$modulePath/Update-OctoCrateDb.psm1"
Import-Module "$modulePath/Install-OctoKubernetes.psm1"
Import-Module "$modulePath/Uninstall-OctoInfrastructure.psm1"
Import-Module "$modulePath/Invoke-BuildAndStartOcto.psm1"
Import-Module "$modulePath/Get-OctoLaneBuildSettings.psm1"
Import-Module "$modulePath/OctoBuildOrder.psm1"
Import-Module "$modulePath/Invoke-Build.psm1"
Import-Module "$modulePath/Invoke-BuildAll.psm1"
Import-Module "$modulePath/Sync-OctoCkIntermediateVersions.psm1"
Import-Module "$modulePath/OctoBuildStamp.psm1"
Import-Module "$modulePath/OctoCkCatalogRefresh.psm1"
Import-Module "$modulePath/Invoke-BuildRange.psm1"
Import-Module "$modulePath/Test-OctoBuildChain.psm1"
Import-Module "$modulePath/OctoEnvironment.psm1"
Import-Module "$modulePath/OctoTestBranch.psm1"
Import-Module "$modulePath/Invoke-CloneMainRepos.psm1"
Import-Module "$modulePath/Start-Octo.psm1"
Import-Module "$modulePath/Test-OctoEncryption.psm1"
Import-Module "$modulePath/OctoAgentDocs.Common.psm1"
Import-Module "$modulePath/Test-OctoAgentDocs.psm1"
Import-Module "$modulePath/Initialize-OctoAgentDocs.psm1"

# The PM checkout is optional and may live beside octo-tools or under main.
foreach ($relativePath in @(
    'octo-claude-pm/scripts/CodexRoles.psm1'
    'main/octo-claude-pm/scripts/CodexRoles.psm1'
    'branches/main/octo-claude-pm/scripts/CodexRoles.psm1'
)) {
    $codexRolesModule = Join-Path $rootPath $relativePath
    if (Test-Path -LiteralPath $codexRolesModule -PathType Leaf) {
        Import-Module $codexRolesModule
        break
    }
}
Import-Module "$modulePath/Stop-Octo.psm1"
Import-Module "$modulePath/Start-OctoInfrastructure.psm1"
Import-Module "$modulePath/Stop-OctoInfrastructure.psm1"
Import-Module "$modulePath/Copy-AllNuGetPackages.psm1"
Import-Module "$modulePath/Copy-NuGetPackages.psm1"
Import-Module "$modulePath/Remove-GlobalNuGetPackages.psm1"
Import-Module "$modulePath/Invoke-Publish.psm1"
Import-Module "$modulePath/Sync-NuGetPackages.psm1"
Import-Module "$modulePath/Register-OctoCliContext.psm1"
Import-Module "$modulePath/Invoke-OctoTenantSweep.psm1"
Import-Module "$modulePath/Invoke-IdentityOverlay.psm1"
Import-Module "$modulePath/Invoke-KillDotnet.psm1"
Import-Module "$modulePath/Remove-BinAndObjFolders.psm1"
Import-Module "$modulePath/Get-AllGitRepStatus.psm1"
Import-Module "$modulePath/Join-KubeConfigs.psm1"
Import-Module "$modulePath/Remove-KubeConfig.psm1"
Import-Module "$modulePath/Request-BreakGlassKubeConfig.psm1"
Import-Module "$modulePath/Get-RancherKubeConfig.psm1"
Import-Module "$modulePath/Import-OctoImageToKind.psm1"
Import-Module "$modulePath/Deploy-OctoOperator.psm1"
Import-Module "$modulePath/OctoKubernetesHostPorts.psm1"
Import-Module "$modulePath/Get-OctoKubernetesStatus.psm1"
Import-Module "$modulePath/Move-OctoKubernetesApiPort.psm1"
Import-Module "$modulePath/Uninstall-OctoKubernetes.psm1"
Import-Module "$modulePath/Invoke-OctoCliReconfigureLogLevel.psm1"
Import-Module "$modulePath/Invoke-CleanAllGitRepos.psm1"
Import-Module "$modulePath/Invoke-BuildZenonPlug.psm1"
Import-Module "$modulePath/New-RootCertificate.psm1"
Import-Module "$modulePath/New-ServerCertificate.psm1"
Import-Module "$modulePath/AspNetDeveloperCertificate.psm1"
Import-Module "$modulePath/Sync-YamlTemplates.psm1"
Import-Module "$modulePath/Update-MeshmakerVersion.psm1"
Import-Module "$modulePath/Find-AllGitRepos.psm1"
Import-Module "$modulePath/Invoke-SwitchAllBranches.psm1"
Import-Module "$modulePath/Compare-BranchStatus.psm1"
Import-Module "$modulePath/Invoke-MongoPortForward.psm1"
Import-Module "$modulePath/New-TestBranch.psm1"
Import-Module "$modulePath/Remove-TestBranch.psm1"
Import-Module "$modulePath/Sync-TestBranch.psm1"
Import-Module "$modulePath/Get-BranchAvailability.psm1"
Import-Module "$modulePath/Invoke-CleanupInfraContainerDisks.psm1"
Import-Module "$modulePath/Invoke-StarOrgRepos.psm1"
Import-Module "$modulePath/Manage-OctoInfrastructureBackup.psm1"
Import-Module "$modulePath/Compare-Pipelines.psm1"
Import-Module "$modulePath/Compare-CkVersions.psm1"
Import-Module "$modulePath/OctoWslTestHost.psm1"
Import-Module "$modulePath/OctoTests.psm1"
Import-Module "$modulePath/Get-CiWasteReport.psm1"
Import-Module "$modulePath/OctoDevStack.psm1"

if (!(Test-SubPath $rootPath $startPath)) {
    Set-Location $rootPath
}

# Hydrate env vars from the user's octo-tools config, if present. Silent no-op if the
# config doesn't exist yet — the user can also set these via the private profile below,
# or leave them unset for cmdlets that don't need them.
if (Test-Path (Get-OctoToolsConfigPath)) {
    try {
        $octoConfig = Get-OctoToolsConfig
        if (-not $env:RANCHER_URL                       -and $octoConfig.rancher.url)               { $env:RANCHER_URL                       = $octoConfig.rancher.url }
        if (-not $env:VAULT_ADDR                        -and $octoConfig.vault.addr)                { $env:VAULT_ADDR                        = $octoConfig.vault.addr }
        if (-not $env:SEMAPHORE_URL                     -and $octoConfig.semaphore.url)             { $env:SEMAPHORE_URL                     = $octoConfig.semaphore.url }
        if (-not $env:SEMAPHORE_BREAKGLASS_PROJECT_ID   -and $octoConfig.semaphore.breakGlassProjectId)   { $env:SEMAPHORE_BREAKGLASS_PROJECT_ID   = [string]$octoConfig.semaphore.breakGlassProjectId }
        if (-not $env:SEMAPHORE_BREAKGLASS_TEMPLATE_ID  -and $octoConfig.semaphore.breakGlassTemplateId)  { $env:SEMAPHORE_BREAKGLASS_TEMPLATE_ID  = [string]$octoConfig.semaphore.breakGlassTemplateId }
    }
    catch {
        Write-Warning "octo-tools config present but could not be loaded: $($_.Exception.Message)"
    }
}

if (Test-Path $privateProfilePath) {
    Write-Host "Loading private profile '$privateProfilePath'"
    . $privateProfilePath
}

$Global:ROOTPATH = $rootPath
$env:ROOTPATH = $rootPath
$Global:GLOBALNUGETPACKAGESPATH = $globalNugetPackagesPath
$Global:INFRASTRUCTUREPATH = $infrastructurePath

write-host "ROOTPATH: $Global:ROOTPATH"
write-host "GLOBALNUGETPACKAGESPATH: $Global:GLOBALNUGETPACKAGESPATH"
write-host "INFRASTRUCTUREPATH: $Global:INFRASTRUCTUREPATH"
write-host "WANT PROMT: $Global:WantPromt"


if ($Global:WantPromt) {
    function  Global:prompt { "OCTO $PWD> " }
}
