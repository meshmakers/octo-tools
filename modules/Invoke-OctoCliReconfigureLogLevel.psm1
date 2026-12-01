function Invoke-OctoCliReconfigureLogLevel
{
    <#
    .SYNOPSIS
    Changes the log level of the running OctoMesh services through octo-cli

    .DESCRIPTION
    Calls `octo-cli -c ReconfigureLogLevel` once for each of the services Identity, AssetRepository, Bot,
    CommunicationController and PlatformServices of the current octo-cli context, with the same logger name and levels.

    .PARAMETER loggerName
    The logger whose levels are changed, e.g. "Microsoft.EntityFrameworkCore" (default: "*", every logger)

    .PARAMETER minLogLevel
    The minimum log level, e.g. Debug

    .PARAMETER maxLogLevel
    The maximum log level, e.g. Fatal

    .PARAMETER Json
    Prints no octo-cli output and writes one result envelope; exitCode is the last non-zero exit code of octo-cli

    .EXAMPLE
    Invoke-OctoCliReconfigureLogLevel -minLogLevel Debug -maxLogLevel Fatal

    .EXAMPLE
    Invoke-OctoCliReconfigureLogLevel -loggerName "Microsoft.EntityFrameworkCore" -minLogLevel Warning -maxLogLevel Fatal
    #>

    param(
        [string]$loggerName = "*",
        [Parameter(Mandatory=$true)]
        [string]$minLogLevel,
        [Parameter(Mandatory=$true)]
        [string]$maxLogLevel,
        [switch]$Json
    )

    $services = @('Identity', 'AssetRepository', 'Bot', 'CommunicationController', 'PlatformServices')

    if ($Json) {
        $exitCode = 0
        foreach ($svc in $services) {
            octo-cli -c ReconfigureLogLevel -n $svc -loggerName $loggerName -minL $minLogLevel -maxL $maxLogLevel | Out-Null
            if ($LASTEXITCODE -ne 0) { $exitCode = $LASTEXITCODE }
        }
        Write-OctoJson -Command 'Invoke-OctoCliReconfigureLogLevel' -Data (New-OctoActionResult -Success ($exitCode -eq 0) -ExitCode $exitCode)
        return
    }

    foreach ($svc in $services) {
        octo-cli -c ReconfigureLogLevel -n $svc -loggerName $loggerName -minL $minLogLevel -maxL $maxLogLevel
    }
}

Export-ModuleMember -Function @('Invoke-OctoCliReconfigureLogLevel')
