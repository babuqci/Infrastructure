/*
  Add a cleanup step to the table-export job on LammesSQLServer: keep the newest 5 dated
  table backup sets in K:\SQLBackup\qcidb\TableBackups and delete the rest.

  The export (step 1, C:\Installation\Install_Scripts\QCI-Run-QCIDB-Backup.ps1) keeps 14
  sets itself; this step trims to 5 after each successful export. Only folders named
  yyyyMMdd_HHmmss are counted or deleted. If the export fails, the job stops and nothing
  is deleted. Runs as NT SERVICE\SQLSERVERAGENT, which owns the folders the export writes.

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
$sets = @(Get-ChildItem -LiteralPath $root -Directory | Where-Object { $_.Name -match ''^\d{8}_\d{6}$'' } | Sort-Object Name -Descending)
foreach ($d in @($sets | Select-Object -Skip $keep)) {
    Write-Output (''Deleting '' + $d.FullName)
    Remove-Item -LiteralPath $d.FullName -Recurse -Force -ErrorAction Stop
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
