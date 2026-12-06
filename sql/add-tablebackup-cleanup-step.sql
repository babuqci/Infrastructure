/*
  Add a cleanup step to the table-export job on LammesSQLServer: keep the newest 5 dated
  table backup sets in K:\SQLBackup\qcidb\TableBackups and delete the rest.

  The export (step 1, C:\Installation\Install_Scripts\QCI-Run-QCIDB-Backup.ps1) keeps 14
  sets itself; this step trims to 5 after each successful export. Only folders named
  yyyyMMdd_HHmmss, not dated in the future, not junctions/links, and owned by the account
  the step runs as (NT SERVICE\SQLSERVERAGENT, which the export also runs as) are counted
  or deleted, so folders planted by other users can neither push real sets out nor be
  followed. If the export fails, the job stops and nothing is deleted.

  Safe to re-run: replaces an earlier copy of the step. Run as sysadmin.
*/
SET NOCOUNT ON;
SET XACT_ABORT ON;
DECLARE @job sysname = N'LAMS_239_qcidb_backup';
DECLARE @stepName sysname = N'Keep newest 5 table backup sets';

-- PowerShell step; no "$(" anywhere, which SQL Agent would read as a job token.
DECLARE @ps nvarchar(max) = N'
$root = ''K:\SQLBackup\qcidb\TableBackups''
$keep = 5
$me = [Security.Principal.WindowsIdentity]::GetCurrent().User   # SID of NT Service\SQLSERVERAGENT, which the export runs as
$limit = (Get-Date).AddHours(1)
$inv = [Globalization.CultureInfo]::InvariantCulture
$sets = @()
foreach ($d in @(Get-ChildItem -LiteralPath $root -Directory)) {
    $dt = [datetime]::MinValue
    $ok = ($d.Name -match ''^\d{8}_\d{6}$'') -and
          [datetime]::TryParseExact($d.Name, ''yyyyMMdd_HHmmss'', $inv, [Globalization.DateTimeStyles]::None, [ref]$dt) -and
          ($dt -le $limit)                                                                         # a real, not future, date
    if ($ok) { $ok = -not ($d.Attributes -band [IO.FileAttributes]::ReparsePoint) }               # not a junction/link
    if ($ok) {                                                                                     # made by the export
        try { $ok = (Get-Acl -LiteralPath $d.FullName).GetOwner([Security.Principal.SecurityIdentifier]) -eq $me } catch { $ok = $false }
    }
    if ($ok) { $sets += $d } else { Write-Output (''Ignoring '' + $d.FullName + '' (not an export set)'') }
}
$sets = @($sets | Sort-Object Name -Descending)
foreach ($d in @($sets | Select-Object -Skip $keep)) {
    Write-Output (''Deleting '' + $d.FullName)
    # rd /s removes any junction or link inside the set without following it (Remove-Item -Recurse may follow one).
    & (Join-Path $env:SystemRoot ''System32\cmd.exe'') /d /c rd /s /q $d.FullName
    if (Test-Path -LiteralPath $d.FullName) { throw (''Could not delete '' + $d.FullName) }
}
Write-Output (''Kept '' + [Math]::Min($keep, $sets.Count) + '' of '' + $sets.Count + '' table backup sets in '' + $root)';

DECLARE @jobId uniqueidentifier = (SELECT job_id FROM msdb.dbo.sysjobs WHERE name = @job);
IF @jobId IS NULL BEGIN RAISERROR(N'Job "%s" not found; nothing changed.', 16, 1, @job); RETURN; END;

BEGIN TRAN;

DECLARE @old int = (SELECT step_id FROM msdb.dbo.sysjobsteps WHERE job_id = @jobId AND step_name = @stepName);
IF @old IS NOT NULL EXEC msdb.dbo.sp_delete_jobstep @job_id = @jobId, @step_id = @old;

IF (SELECT COUNT(*) FROM msdb.dbo.sysjobsteps WHERE job_id = @jobId) <> 1
BEGIN
    ROLLBACK;
    RAISERROR(N'Job "%s" does not have exactly one step (the export) besides cleanup; nothing changed.', 16, 1, @job);
    RETURN;
END;

-- Export: on success go on to cleanup, on failure quit reporting failure (nothing deleted).
EXEC msdb.dbo.sp_update_jobstep @job_id = @jobId, @step_id = 1, @on_success_action = 3, @on_fail_action = 2;

EXEC msdb.dbo.sp_add_jobstep @job_id = @jobId, @step_id = 2, @step_name = @stepName,
     @subsystem = N'PowerShell', @command = @ps,
     @on_success_action = 1, @on_fail_action = 2;

COMMIT;

SELECT step_id, step_name, subsystem, on_success_action, on_fail_action
FROM msdb.dbo.sysjobsteps WHERE job_id = @jobId ORDER BY step_id;
