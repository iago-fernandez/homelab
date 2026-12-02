# On-demand incremental pull backup from the homelab server to a dedicated local folder.
# Requires rclone configured with an SFTP remote (default name: "homelab").

param(
    [string]$RcloneRemote = "homelab",
    [string]$SshTarget = "raspberry",
    [string]$DestinationRoot = "D:\HomelabBackup",
    [string]$RemoteResticPath = "/var/backups/homelab/restic",
    [string]$RemoteSeafilePath = "/srv/seafile/data"
)

$ErrorActionPreference = "Stop"
$DateStamp = Get-Date -Format "yyyy-MM-dd_HHmm"
$ArchiveDir = Join-Path $DestinationRoot "archived\$DateStamp"

# Enforce read-only SFTP and elevated hash verification on the server without write access
$SftpReadOnlyCmd = "sudo -n /usr/lib/openssh/sftp-server -R"
$SftpMd5Cmd = "sudo -n md5sum"

function Invoke-Checked {
    param([scriptblock]$Command, [string]$StepName)
    & $Command
    if ($LASTEXITCODE -ne 0) {
        Write-Host ""
        Write-Host "Backup failed during: $StepName (exit code $LASTEXITCODE)." -ForegroundColor Red
        Read-Host "Press Enter to close"
        exit $LASTEXITCODE
    }
}

Write-Host "Starting incremental homelab backup to $DestinationRoot..." -ForegroundColor Cyan

# Sync only inside dedicated subfolders so external files on the drive are never touched
Invoke-Checked -StepName "Restic repository sync" -Command {
    rclone sync "${RcloneRemote}:${RemoteResticPath}" (Join-Path $DestinationRoot "restic") `
        --sftp-server-command $SftpReadOnlyCmd `
        --sftp-md5sum-command $SftpMd5Cmd `
        --progress `
        --transfers 4 `
        --checkers 8
}

Invoke-Checked -StepName "Seafile data sync" -Command {
    rclone sync "${RcloneRemote}:${RemoteSeafilePath}" (Join-Path $DestinationRoot "seafile-data") `
        --sftp-server-command $SftpReadOnlyCmd `
        --sftp-md5sum-command $SftpMd5Cmd `
        --backup-dir $ArchiveDir `
        --progress `
        --transfers 4 `
        --checkers 8
}

# Update off-site backup timestamp marker on the server for reminder alerts
Invoke-Checked -StepName "Remote timestamp update" -Command {
    ssh $SshTarget "mkdir -p ~/.local/state && date -Iseconds > ~/.local/state/homelab-last-offsite-backup"
}

Write-Host ""
Write-Host "Backup completed successfully." -ForegroundColor Green
Read-Host "Press Enter to close"
