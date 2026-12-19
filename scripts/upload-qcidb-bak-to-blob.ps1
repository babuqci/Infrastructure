<#
Copies the newest native QCIDB full backup to blob storage for the Grok bot.

Runs hourly as SYSTEM from the scheduled task "QCI - Upload QCIDB backup to blob".
Reads msdb for the newest finished, non-copy-only QCIDB full written to a disk file
(not Azure Backup's, which go to a virtual device); uploads it once to
  https://qcisqlbakfiles.blob.core.windows.net/qcidb/<server>/<file>
signing in with the VM's managed identity (role "QCI Backup Blob Uploader":
write only, no read/list/delete). The container's lifecycle rule deletes files
after 2 days. Uploaded file names are recorded in uploaded.txt.
#>
$ErrorActionPreference = 'Stop'
$dir    = 'C:\ProgramData\QCI\BlobUpload'
$azcopy = 'C:\Program Files\AzCopy\azcopy.exe'
$dest   = 'https://qcisqlbakfiles.blob.core.windows.net/qcidb/' + $env:COMPUTERNAME.ToLower() + '/'
$done   = Join-Path $dir 'uploaded.txt'
$log    = Join-Path $dir 'upload.log'
New-Item -ItemType Directory -Force -Path $dir | Out-Null
function Log($m) { Add-Content -Path $log -Value ((Get-Date).ToUniversalTime().ToString('yyyy-MM-dd HH:mm:ss') + 'Z ' + $m) }

$c = New-Object System.Data.SqlClient.SqlConnection 'Server=.;Integrated Security=true;TrustServerCertificate=true;Connect Timeout=15'
$c.Open()
$cmd = $c.CreateCommand()
$cmd.CommandText = @"
SELECT TOP 1 mf.physical_device_name
FROM msdb.dbo.backupset b JOIN msdb.dbo.backupmediafamily mf ON mf.media_set_id = b.media_set_id
WHERE b.database_name = 'QCIDB' AND b.type = 'D' AND b.is_copy_only = 0 AND b.backup_finish_date IS NOT NULL
  AND mf.device_type = 2  -- disk file; Azure Backup's fulls go to a virtual device (7) named by a GUID
ORDER BY b.backup_finish_date DESC
"@
$file = $cmd.ExecuteScalar()
$c.Close()

if (-not $file) { return }
if (-not (Test-Path -LiteralPath $file)) { Log "missing on disk: $file"; return }
$name = Split-Path $file -Leaf
if ((Test-Path $done) -and (Select-String -Path $done -SimpleMatch -Pattern $name -Quiet)) { return }

Log "upload start: $file ($([math]::Round((Get-Item -LiteralPath $file).Length/1GB,1)) GB)"
$env:AZCOPY_AUTO_LOGIN_TYPE   = 'MSI'
$env:AZCOPY_LOG_LOCATION      = $dir
$env:AZCOPY_JOB_PLAN_LOCATION = $dir
$out = & $azcopy copy $file ($dest + $name) --overwrite=true --put-md5 --check-length=false --output-level=essential 2>&1
if ($LASTEXITCODE -eq 0) {
    Add-Content -Path $done -Value $name
    Log "upload done: $name"
} else {
    Log ("upload FAILED ($LASTEXITCODE): " + (($out | Select-Object -Last 5) -join ' | '))
    exit 1
}
