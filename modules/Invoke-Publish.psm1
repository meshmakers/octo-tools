function Invoke-Publish
{
    param(
        [string]$configuration = "Release",
        [string]$repositoryPath = ".\",
        # dotnet publish parameters
        [Parameter(Mandatory=$false)]
        [string[]]
        $publishParameters = @(),
        # Lane isolation, same rules as Invoke-BuildAll (see Get-OctoRepositoryBuildEnvironment).
        [ValidateSet('Auto', 'On', 'Off')]
        [string]$laneIsolation = 'Auto',
        # One project of the repository to publish (a path relative to -repositoryPath, AB#11439); default: the folder itself.
        [string]$project,
        # Where dotnet publish writes (-o, AB#11439): a folder outside the repository. With -Json the result lists its files
        # with size and SHA-256.
        [string]$outputPath,
        # The log of restore and publish; default <repositoryPath>/Invoke-Build.log.
        [string]$logFile,
        # Print the lane environment this publish would use and exit without running dotnet.
        [switch]$DryRun,
        [switch]$Json
    )

    # AB#8954: a relative path follows the PowerShell location, not the process directory; resolved once, here.
    $repositoryPath = Resolve-OctoLocationPath -path $repositoryPath
    $target = Resolve-OctoPublishTarget -repositoryPath $repositoryPath -project $project -outputPath $outputPath
    if ($target.error) {
        $Global:LASTEXITCODE = 1
        if ($Json) {
            Write-OctoJson -Command 'Invoke-Publish' -Data (New-OctoActionResult -Success $false -ExitCode 1 -Extra @{ configuration = $configuration; repositoryPath = $repositoryPath; error = $target.error })
        }
        Write-Error $target.error
        return
    }
    $buildEnvironment = Get-OctoRepositoryBuildEnvironment -repositoryPath $repositoryPath -configuration $configuration -laneIsolation $laneIsolation
    if ($buildEnvironment.laneRoot -and -not (Test-OctoPathInLane -path $repositoryPath -laneRoot $buildEnvironment.laneRoot)) {
        # Safety net (AB#8954): never publish with the environment of a lane the repository is not part of.
        $message = "Invoke-Publish: repository $repositoryPath does not lie under the lane root $($buildEnvironment.laneRoot) - refused, dotnet was not started."
        $Global:LASTEXITCODE = 1
        if ($Json) {
            Write-OctoJson -Command 'Invoke-Publish' -Data (New-OctoActionResult -Success $false -ExitCode 1 -Extra @{ configuration = $configuration; repositoryPath = $repositoryPath; laneRoot = $buildEnvironment.laneRoot; error = $message })
        }
        Write-Error $message
        return
    }
    if ($DryRun) {
        Write-OctoLaneDryRun -command 'Invoke-Publish' -repositoryPath $repositoryPath -configuration $configuration -buildEnvironment $buildEnvironment -Json:$Json
        return
    }

    # Set for this publish only and restored afterwards; empty outside a lane and in main (legacy behaviour).
    $savedEnvironment = Set-OctoBuildEnvironment -environment $buildEnvironment.environment
    try {
        Invoke-PublishCore -configuration $configuration -repositoryPath $repositoryPath -publishParameters $publishParameters -target $target.path `
            -outputPath $target.outputPath -logFile $logFile -Json:$Json
    }
    finally {
        Restore-OctoBuildEnvironment -saved $savedEnvironment
    }
}

# What Invoke-Publish publishes (AB#11439): the repository folder or one project below it, and an output folder outside the
# repository. error names the first rule broken; nothing is started then.
function Resolve-OctoPublishTarget
{
    param(
        [Parameter(Mandatory = $true)]
        [string]$repositoryPath,
        [string]$project,
        [string]$outputPath
    )

    $withSeparator = { param([string]$value) if ([IO.Path]::EndsInDirectorySeparator($value)) { $value } else { $value + [IO.Path]::DirectorySeparatorChar } }
    $comparison = if ($IsWindows) { [StringComparison]::OrdinalIgnoreCase } else { [StringComparison]::Ordinal }
    $repo = & $withSeparator ([IO.Path]::GetFullPath($repositoryPath))
    $path = $repositoryPath
    if ($project) {
        if ([IO.Path]::IsPathRooted($project)) {
            return [pscustomobject]@{ error = "Invoke-Publish: -project '$project' must be a path relative to the repository $repositoryPath." }
        }
        $path = [IO.Path]::GetFullPath((Join-Path $repositoryPath $project))
        if (-not $path.StartsWith($repo, $comparison)) {
            return [pscustomobject]@{ error = "Invoke-Publish: -project '$project' lies outside the repository $repositoryPath - refused, dotnet was not started." }
        }
        if ([IO.Path]::GetExtension($path) -notin @('.csproj', '.fsproj') -or -not (Test-Path -LiteralPath $path -PathType Leaf)) {
            return [pscustomobject]@{ error = "Invoke-Publish: -project '$project' is no project file of the repository $repositoryPath (.csproj or .fsproj)." }
        }
    }
    $output = $null
    if ($outputPath) {
        $output = [IO.Path]::GetFullPath($outputPath)
        if ((& $withSeparator $output).StartsWith($repo, $comparison)) {
            return [pscustomobject]@{ error = "Invoke-Publish: -outputPath $outputPath lies inside the repository $repositoryPath - refused, dotnet was not started." }
        }
    }
    return [pscustomobject]@{ error = $null; path = $path; outputPath = $output }
}

# The files of a publish folder with size and SHA-256 (AB#11439), largest first: the single-file binary leads.
function Get-OctoPublishFiles
{
    param([Parameter(Mandatory = $true)][string]$outputPath)

    if (-not (Test-Path -LiteralPath $outputPath -PathType Container)) { return @() }
    return @(Get-ChildItem -LiteralPath $outputPath -File -Recurse | Sort-Object Length -Descending | ForEach-Object {
        [ordered]@{
            name   = [IO.Path]::GetRelativePath($outputPath, $_.FullName).Replace('\', '/')
            size   = $_.Length
            sha256 = (Get-FileHash -LiteralPath $_.FullName -Algorithm SHA256).Hash.ToLowerInvariant()
        }
    })
}

function Invoke-PublishCore
{
    param(
        [string]$configuration = "Release",
        [string]$repositoryPath = ".\",
        [string[]]
        $publishParameters = @(),
        [string]$target,
        [string]$outputPath,
        [string]$logFile,
        [switch]$Json
    )

    if (-not $target) { $target = $repositoryPath }
    if (-not $logFile) { $logFile = Join-Path $repositoryPath "Invoke-Build.log" }
    if (Test-Path $logFile) {
        Remove-Item $logFile
    }
    if ($outputPath) {
        New-Item -ItemType Directory -Force -Path $outputPath | Out-Null
        $publishParameters = @($publishParameters) + @('-o', $outputPath)
    }

    if (-not $Json) {
        Write-Host "[$configuration] Restore nuget packages $repositoryPath" -ForegroundColor Green
    }
    dotnet restore $target -f > $logFile

    if (-not $Json) {
        Write-Host "[$configuration] Publishing git repository $repositoryPath $publishParameters" -ForegroundColor Green
    }
    dotnet publish $target -c $configuration @publishParameters >> $logFile
    $exitCode = $LASTEXITCODE
    $state = $exitCode -eq 0
    if (-not $Json) {
        if ($state -eq $false) {
            Write-Host "[$configuration] Publish failed" -ForegroundColor Red
        }
        else {
            Write-Host "[$configuration] Publish finished" -ForegroundColor Green
        }
    }
    $Global:LASTEXITCODE = $exitCode

    if ($Json) {
        $extra = @{
            configuration = $configuration
            logFile       = $logFile
        }
        if ($outputPath) {
            $extra.project = $target
            $extra.outputPath = $outputPath
            # Assigned directly, not from an if expression: that would turn an empty list into $null.
            $extra.files = @()
            if ($state) { $extra.files = @(Get-OctoPublishFiles -outputPath $outputPath) }
        }
        Write-OctoJson -Command 'Invoke-Publish' -Data (New-OctoActionResult -Success $state -ExitCode $exitCode -Extra $extra)
        return
    }
}


Export-ModuleMember -Function @('Invoke-Publish')