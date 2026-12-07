/*
  APISQL: keep a fixed NUMBER of full backups per database (QCIDB 7, QCIGEO 3) instead of 7 days.

  Why (Dec 2026): QCIGEO backups are ~210 GB compressed and B: could not hold 3 old ones plus the
  new one, so the maintenance-plan backup of QCIGEO failed on 12-06 and 12-07 with
  "112(There is not enough space on the disk.)". The age-based cleanup kept all 3 because none
  was older than 7 days.

  What it does: rewrites the two cleanup steps that run BEFORE the maintenance-plan backup
  (step 3, Subplan_1) of job "DatabaseBackup.Subplan_1". Each step lists the .bak files in its
  folder that msdb records as completed full backups of <db>, keeps the newest (@keep - 1) by
  backup finish time and deletes the rest one file at a time
  with xp_delete_file (runs as the SQL Server service, which owns the files). After the backup
  succeeds the folder holds @keep backups. If the backup fails, @keep - 1 remain, and the next run
  deletes nothing more until a new backup exists (it only ever keeps the newest @keep - 1).
  A failed cleanup does not skip the backup.

  Safe to re-run. Run as sysadmin on APISQL.
*/
SET NOCOUNT ON;
SET XACT_ABORT ON;
DECLARE @job sysname = N'DatabaseBackup.Subplan_1';
DECLARE @targets TABLE (id int IDENTITY, db sysname, dir nvarchar(260), keep int);  -- dir: trailing \
INSERT @targets (db, dir, keep) VALUES (N'QCIDB',  N'B:\MSSQL\Backup\QCIDB\',  7),
                                       (N'QCIGEO', N'B:\MSSQL\Backup\QCIGEO\', 3);

DECLARE @jobId uniqueidentifier = (SELECT job_id FROM msdb.dbo.sysjobs WHERE name = @job);
IF @jobId IS NULL BEGIN RAISERROR(N'Job "%s" not found; nothing changed.', 16, 1, @job); RETURN; END;

DECLARE @tmpl nvarchar(max) = N'
-- Runs before the backup: keep the newest {keep} - 1 backups so that {keep} remain after it.
DECLARE @db sysname = N''{db}'', @dir nvarchar(260) = N''{dir}'', @keep int = {keep};
DECLARE @f TABLE (subdirectory nvarchar(512), depth int, isfile int);
INSERT @f EXEC master.sys.xp_dirtree @dir, 1, 1;
DECLARE @file nvarchar(512), @path nvarchar(800), @n int = 0;
IF @keep < 2 BEGIN PRINT N''@keep must be at least 2; nothing deleted.''; RETURN; END;
-- Candidates: only files on disk that msdb records as completed FULL backups of @db, newest first.
-- Anything else in the folder (partial or foreign files) is never deleted.
DECLARE c CURSOR LOCAL FAST_FORWARD FOR
    SELECT x.subdirectory FROM (
        SELECT f.subdirectory, MAX(b.backup_finish_date) AS fin
        FROM @f f
        JOIN msdb.dbo.backupmediafamily m
          ON m.physical_device_name COLLATE DATABASE_DEFAULT = (@dir + f.subdirectory) COLLATE DATABASE_DEFAULT
        JOIN msdb.dbo.backupset b ON b.media_set_id = m.media_set_id AND b.database_name = @db AND b.type = ''D''
                                 AND b.is_copy_only = 0   -- manual copy-only backups are never counted or deleted
        WHERE f.isfile = 1 AND f.subdirectory LIKE @db + N''[_]backup[_]%.bak''   -- maintenance-plan file names only
        GROUP BY f.subdirectory) x
    ORDER BY x.fin DESC, x.subdirectory DESC OFFSET (@keep - 1) ROWS;
OPEN c; FETCH c INTO @file;
WHILE @@FETCH_STATUS = 0
BEGIN
    SET @path = @dir + @file;
    PRINT N''Deleting '' + @path;
    EXEC master.sys.xp_delete_file 0, @path;
    SET @n += 1;
    FETCH c INTO @file;
END;
CLOSE c; DEALLOCATE c;
PRINT N''Deleted '' + CAST(@n AS nvarchar(10)) + N'' old '' + @db + N'' backup(s); kept newest '' + CAST(@keep - 1 AS nvarchar(10)) + N''.'';';

BEGIN TRAN;
DECLARE @i int = 1, @db sysname, @dir nvarchar(260), @keep int, @cmd nvarchar(max), @sid int, @name sysname;
WHILE @i <= (SELECT MAX(id) FROM @targets)
BEGIN
    SELECT @db = db, @dir = dir, @keep = keep FROM @targets WHERE id = @i;
    SET @sid = (SELECT step_id FROM msdb.dbo.sysjobsteps WHERE job_id = @jobId AND subsystem = N'TSQL'
                AND step_name LIKE N'Delete ' + @db + N' backups[ ,]%');
    IF @sid IS NULL
    BEGIN
        ROLLBACK;
        RAISERROR(N'Cleanup step for %s not found in job "%s"; nothing changed.', 16, 1, @db, @job);
        RETURN;
    END;
    SET @cmd = REPLACE(REPLACE(REPLACE(@tmpl, N'{db}', @db), N'{dir}', @dir), N'{keep}', CAST(@keep AS nvarchar(5)));
    SET @name = N'Delete ' + @db + N' backups, keep newest ' + CAST(@keep AS nvarchar(5));
    EXEC msdb.dbo.sp_update_jobstep @job_id = @jobId, @step_id = @sid, @step_name = @name, @command = @cmd,
         @on_success_action = 3, @on_fail_action = 3;  -- always go on to the next step (the backup)
    SET @i += 1;
END;
COMMIT;

SELECT step_id, step_name, subsystem, on_success_action, on_fail_action
FROM msdb.dbo.sysjobsteps WHERE job_id = @jobId ORDER BY step_id;
