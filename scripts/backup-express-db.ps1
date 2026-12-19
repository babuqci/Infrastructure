<#
Daily full backup of one database on a SQL Server Express instance, which has no SQL Agent.

Runs as SYSTEM from the scheduled task "QCI - Backup <db>" (StockyardsAppServer: QCIDBDMZ on
.\SQLEXPRESS, 01:30 UTC). SYSTEM needs only db_backupoperator in the database: see
sql/grant-system-backup-express.sql, run once by a sysadmin.

1. BACKUP DATABASE to <dir>\<db>_yyyyMMdd_HHmmss.bak WITH CHECKSUM (Express cannot compress).
   RESTORE VERIFYONLY is skipped: it needs CREATE DATABASE, which SYSTEM is not given.
2. Only after a successful backup: keeps the newest $Keep files named <db>_yyyyMMdd_HHmmss.bak
   in <dir> and deletes older ones. Other files in the folder are never touched.
Logs to C:\ProgramData\QCI\SqlBackup\backup.log; exits 1 on failure so the task shows it.
#>
param(
    [string]$Instance = '.\SQLEXPRESS',
    [string]$Database = 'QCIDBDMZ',
    [string]$Dir      = 'F:\MSSQL\Backup\QCIDBDMZ',
    [int]$Keep        = 5
)
$ErrorActionPreference = 'Stop'
$logDir = 'C:\ProgramData\QCI\SqlBackup'
New-Item -ItemType Directory -Force -Path $logDir | Out-Null
function Log($m) { Add-Content -Path (Join-Path $logDir 'backup.log') -Value ((Get-Date).ToUniversalTime().ToString('yyyy-MM-dd HH:mm:ss') + 'Z ' + $m) }

$file = Join-Path $Dir ($Database + '_' + (Get-Date).ToUniversalTime().ToString('yyyyMMdd_HHmmss') + '.bak')
try {
    $c = New-Object System.Data.SqlClient.SqlConnection "Server=$Instance;Integrated Security=true;TrustServerCertificate=true;Connect Timeout=15"
    $c.Open()
    $cmd = $c.CreateCommand()
    $cmd.CommandTimeout = 0
    $q = '[' + $Database.Replace(']', ']]') + ']'
    $cmd.CommandText = "BACKUP DATABASE $q TO DISK = @file WITH CHECKSUM, INIT"
    [void]$cmd.Parameters.AddWithValue('@file', $file)
    [void]$cmd.ExecuteNonQuery()
    $c.Close()
    Log ("backup done: $file (" + [math]::Round((Get-Item -LiteralPath $file).Length / 1MB) + ' MB)')
} catch {
    Log ('backup FAILED: ' + $_.Exception.Message)
    exit 1
}

$pattern = '^' + [regex]::Escape($Database) + '_\d{8}_\d{6}\.bak$'
$old = Get-ChildItem -LiteralPath $Dir -File | Where-Object { $_.Name -match $pattern } |
    Sort-Object Name -Descending | Select-Object -Skip $Keep
foreach ($f in $old) { Remove-Item -LiteralPath $f.FullName; Log ('deleted ' + $f.Name) }
