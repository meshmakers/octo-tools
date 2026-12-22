function Uninstall-OctoKubernetes {
    param(
        [Parameter()] [string]$ClusterName = "kind",
        [Parameter()] [switch]$Force,
        # By default the OS-level trust of the local root CA (added by Install-OctoKubernetes
        # via Add-OctoLocalCaTrust) is removed on teardown, so no orphaned
        # 'OctoMesh Local Dev Root CA' is left trusted in the system store after the cluster
        # — whose private key it relied on — is gone. Pass -KeepCaTrust to leave it in place.
        [Parameter()] [switch]$KeepCaTrust,
        [Parameter()] [switch]$Json
    )
    if (-not ((& kind get clusters 2>$null) -split "`n" | Where-Object { $_ -eq $ClusterName })) {
        if ($Json) {
            Write-OctoJson -Command 'Uninstall-OctoKubernetes' -Data (New-OctoActionResult -Success $true -Extra @{ cluster = $ClusterName; note = "cluster does not exist" })
            return
        }
        Write-Host "kind cluster '$ClusterName' does not exist." -ForegroundColor Yellow
        return
    }
    if (-not $Force) {
        Write-Warning "This deletes the kind cluster '$ClusterName' and ALL its data (Mongo + CrateDB PVCs are destroyed)."
        $ans = Read-Host "Type 'yes' to continue"
        if ($ans -ne "yes") { Write-Host "Aborted." -ForegroundColor Yellow; return }
    }
    # Read before the delete: a move to the fixed API port gives the node its volume by name, and kind does not delete that one.
    $nodeVolume = "$(docker inspect --type container --format '{{range .Mounts}}{{if eq .Destination "/var"}}{{.Name}}{{end}}{{end}}' "$ClusterName-control-plane" 2>$null)".Trim()
    & kind delete cluster --name $ClusterName
    if ($LASTEXITCODE -ne 0) {
        if ($Json) {
            Write-OctoJson -Command 'Uninstall-OctoKubernetes' -Data (New-OctoActionResult -Success $false -ExitCode $LASTEXITCODE -Extra @{ cluster = $ClusterName; error = "kind delete cluster failed" })
            return
        }
        Write-Error "kind delete cluster failed with exit code $LASTEXITCODE"; return
    }
    if (-not $Json) { Write-Host "Cluster '$ClusterName' deleted." -ForegroundColor Green }

    # The host relay container of the local S3 store (only present on clusters created before the
    # store's host port was mapped by kind-cluster.yaml) outlives the cluster: remove it so the host
    # port is free again. Never touches anything else.
    if (Get-Command Remove-OctoKubernetesS3Relay -ErrorAction SilentlyContinue) {
        if ((Remove-OctoKubernetesS3Relay -ClusterName $ClusterName) -and -not $Json) { Write-Host "S3 store relay container removed." -ForegroundColor Green }
    }

    if (Get-Command Remove-OctoKubernetesMovedVolume -ErrorAction SilentlyContinue) { Remove-OctoKubernetesMovedVolume -ClusterName $ClusterName -NodeVolume $nodeVolume }

    # Reverse the OS-level CA trust that Install-OctoKubernetes added. The CA's private key
    # died with the cluster, but its public cert lingers as a trusted root in the system
    # store until removed. Non-fatal + guarded so a missing cmdlet or a declined sudo prompt
    # doesn't fail the teardown. Prompts for sudo on macOS/Linux.
    if (-not $KeepCaTrust -and (Get-Command Remove-OctoLocalCaTrust -ErrorAction SilentlyContinue)) {
        try {
            Remove-OctoLocalCaTrust
        }
        catch {
            Write-Warning "Could not remove local CA trust: $($_.Exception.Message). Remove it manually with 'Remove-OctoLocalCaTrust'."
        }
    }

    if ($Json) {
        Write-OctoJson -Command 'Uninstall-OctoKubernetes' -Data (New-OctoActionResult -Success $true -Extra @{ cluster = $ClusterName })
        return
    }
}

Export-ModuleMember -Function @('Uninstall-OctoKubernetes')
