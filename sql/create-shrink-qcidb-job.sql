/*
  Create (or replace) the SQL Agent job "QCI - Shrink QCIDB (one-time)": shrink the qcidb data
  file to a per-server target in 25 GB steps.

  Why the plain shrink job stalled: DBCC SHRINKFILE "completed" but could not move some pages at
  the end of the file (seen on columnstore tables the ETL writes to all the time, e.g.
  qcids.Fact_UserNotification), so the file never got smaller. Rebuilding those tables moves
  their pages lower in the file, after which the shrink goes through (tested on NewDevelopSQL
  2026-12-06: 875708 -> 873000 MB after rebuilding the 3 tables at the end of the file).

  So, each step:
    1. DBCC SHRINKFILE to (size - 25 GB), waiting at low priority for its locks.
    2. If the file did not get smaller, rebuild the tables that still own pages above that size
       (most pages there first; only tables up to @maxRebuildGB, bigger ones are reported, not
       rebuilt), then try again. Five tries in a row without progress stop the job as failed.
       These servers are Standard edition, so rebuilds are OFFLINE: the table is blocked for the
       length of its rebuild, and for up to 10 s (LOCK_TIMEOUT) while the rebuild waits for its lock.
  Rebuilding or dropping tables never makes the file smaller by itself: only the shrink returns
  space to the disk. Rebuilds use free space inside the file, so the file does not grow.

  Stops at the first 07:30 server time after it starts (backup window; a shrink step or rebuild
  already running finishes first) and does nothing if started between 07:30 and 09:30. Runs
  nightly at 22:00 until the target is reached, then disables itself. Safe to re-run: if the
  job exists (even while it runs) only its step command is updated. Run as sysadmin.
*/
SET NOCOUNT ON;
DECLARE @db sysname = N'qcidb', @targetMB int, @maxRebuildGB int = 10;
IF @@SERVERNAME = N'NewDevelopSQL'       SET @targetMB = 266240;  -- 260 GB (210 GB used)
ELSE IF @@SERVERNAME = N'qcidemosql'     SET @targetMB = 122880;  -- 120 GB (98 GB used)
ELSE IF @@SERVERNAME = N'NewDevelop2SQL' SET @targetMB = 194560;  -- 190 GB
IF @targetMB IS NULL
BEGIN
    RAISERROR(N'No shrink target defined for server %s; nothing created.', 16, 1, @@SERVERNAME);
    RETURN;
END;
IF DB_ID(@db) IS NULL BEGIN RAISERROR(N'Database %s not found; nothing created.', 16, 1, @db); RETURN; END;

DECLARE @job sysname = N'QCI - Shrink QCIDB (one-time)';
DECLARE @cmd nvarchar(max) = N'
SET NOCOUNT ON;
SET LOCK_TIMEOUT 10000;  -- an offline rebuild waits at most 10 s for its table lock (queries queue behind it meanwhile)
-- Stop at the next 07:30; do nothing inside the 07:30-09:30 backup window.
IF CAST(GETDATE() AS time) >= ''07:30'' AND CAST(GETDATE() AS time) < ''09:30''
BEGIN PRINT N''Inside the backup window; not starting.''; RETURN; END;
DECLARE @deadline datetime = DATEADD(minute, 450, CAST(CAST(GETDATE() AS date) AS datetime));  -- today 07:30
IF GETDATE() >= @deadline SET @deadline = DATEADD(day, 1, @deadline);
DECLARE @target int = {target}, @stepMB int = 25600, @maxPages bigint = {maxGB} * 131072;
DECLARE @fileId int = (SELECT file_id FROM sys.database_files WHERE type = 0);
DECLARE @size int, @next int, @after int, @fails int = 0, @last nvarchar(2048) = N'''';
DECLARE @name nvarchar(300), @tot bigint, @heap int, @sql nvarchar(400);
WHILE 1 = 1
BEGIN
    IF GETDATE() >= @deadline
    BEGIN PRINT N''Stopped at 07:30 (backup window); the nightly run continues from here.''; BREAK; END;
    SELECT @size = size / 128 FROM sys.database_files WHERE file_id = @fileId;
    IF @size <= @target
    BEGIN
        PRINT N''Reached target: '' + CAST(@size AS nvarchar(12)) + N'' MB. Disabling this job.'';
        EXEC msdb.dbo.sp_update_job @job_name = N''{job}'', @enabled = 0;
        BREAK;
    END;
    SET @next = CASE WHEN @size - @stepMB > @target THEN @size - @stepMB ELSE @target END;
    BEGIN TRY
        DBCC SHRINKFILE (@fileId, @next) WITH WAIT_AT_LOW_PRIORITY, NO_INFOMSGS;
    END TRY
    BEGIN CATCH
        SET @last = N''shrink to '' + CAST(@next AS nvarchar(12)) + N'' MB: '' + ERROR_MESSAGE();
        RAISERROR(@last, 0, 1) WITH NOWAIT;
    END CATCH;
    SELECT @after = size / 128 FROM sys.database_files WHERE file_id = @fileId;
    IF @after < @size BEGIN SET @fails = 0; CONTINUE; END;

    SET @fails += 1;
    IF @fails >= 5
    BEGIN
        RAISERROR(N''No progress after 5 tries at %d MB; stopping. Last: %s'', 16, 1, @size, @last);
        RETURN;
    END;
    -- Pages above @next could not be moved: rebuild the tables that own them, then try again.
    DECLARE c CURSOR LOCAL FAST_FORWARD FOR
        SELECT QUOTENAME(OBJECT_SCHEMA_NAME(a.object_id)) + N''.'' + QUOTENAME(OBJECT_NAME(a.object_id)),
               (SELECT SUM(ps.reserved_page_count) FROM sys.dm_db_partition_stats ps WHERE ps.object_id = a.object_id),
               CASE WHEN EXISTS (SELECT 1 FROM sys.indexes i WHERE i.object_id = a.object_id AND i.index_id = 0) THEN 1 ELSE 0 END
        FROM (SELECT p.object_id, COUNT_BIG(*) pages
              FROM sys.dm_db_database_page_allocations(DB_ID(), NULL, NULL, NULL, ''LIMITED'') p
              WHERE p.is_allocated = 1 AND p.allocated_page_file_id = @fileId
                AND p.allocated_page_page_id >= CAST(@next AS bigint) * 128
              GROUP BY p.object_id) a
        JOIN sys.objects o ON o.object_id = a.object_id AND o.type = ''U'' AND o.is_ms_shipped = 0
        ORDER BY a.pages DESC;
    OPEN c; FETCH NEXT FROM c INTO @name, @tot, @heap;
    WHILE @@FETCH_STATUS = 0
    BEGIN
        IF GETDATE() >= @deadline BREAK;
        IF @tot > @maxPages
        BEGIN
            SET @last = N''not rebuilding '' + @name + N'' ('' + CAST(@tot / 128 AS nvarchar(12))
                      + N'' MB, above the size limit); rebuild it by hand if the shrink stays stuck'';
            RAISERROR(@last, 0, 1) WITH NOWAIT;
        END
        ELSE
        BEGIN
            SET @sql = CASE WHEN @heap = 1 THEN N''ALTER TABLE '' + @name + N'' REBUILD''
                            ELSE N''ALTER INDEX ALL ON '' + @name + N'' REBUILD'' END;
            BEGIN TRY
                EXEC (@sql);
                RAISERROR(N''Rebuilt %s'', 0, 1, @name) WITH NOWAIT;
            END TRY
            BEGIN CATCH
                SET @last = N''rebuild '' + @name + N'': '' + ERROR_MESSAGE();
                RAISERROR(@last, 0, 1) WITH NOWAIT;
            END CATCH;
        END;
        FETCH NEXT FROM c INTO @name, @tot, @heap;
    END;
    CLOSE c; DEALLOCATE c;
END;';
SET @cmd = REPLACE(REPLACE(REPLACE(@cmd, N'{target}', CAST(@targetMB AS nvarchar(12))),
                   N'{maxGB}', CAST(@maxRebuildGB AS nvarchar(6))), N'{job}', REPLACE(@job, N'''', N''''''));

DECLARE @owner sysname = SUSER_SNAME(0x01), @desc nvarchar(512) = N'Shrink ' + @db + N' data file to '
    + CAST(@targetMB AS nvarchar(12)) + N' MB, rebuilding tables whose pages block the shrink. '
    + N'Managed by QCI Infrastructure repo (sql/create-shrink-qcidb-job.sql).';
-- Update in place only a job shaped as this script makes it (one T-SQL step, no proxy); anything
-- else is deleted and recreated below. Every setting that matters is set again, not inherited.
IF EXISTS (SELECT 1 FROM msdb.dbo.sysjobs j JOIN msdb.dbo.sysjobsteps s ON s.job_id = j.job_id
           WHERE j.name = @job AND s.step_id = 1 AND s.step_name = N'Shrink in steps'
             AND s.subsystem = N'TSQL' AND s.proxy_id IS NULL
             AND NOT EXISTS (SELECT 1 FROM msdb.dbo.sysjobsteps s2 WHERE s2.job_id = j.job_id AND s2.step_id <> 1))
BEGIN
    -- Works while the job runs (the new command applies from its next start).
    EXEC msdb.dbo.sp_update_jobstep @job_name = @job, @step_id = 1, @command = @cmd, @database_name = @db,
         @on_success_action = 1, @on_fail_action = 2;
    EXEC msdb.dbo.sp_update_job @job_name = @job, @description = @desc, @owner_login_name = @owner, @enabled = 1;
    PRINT N'Updated job "' + @job + N'": ' + @db + N' -> ' + CAST(@targetMB AS nvarchar(12)) + N' MB';
    RETURN;
END;
IF EXISTS (SELECT 1 FROM msdb.dbo.sysjobs WHERE name = @job) EXEC msdb.dbo.sp_delete_job @job_name = @job;
EXEC msdb.dbo.sp_add_job @job_name = @job, @owner_login_name = @owner, @description = @desc;
EXEC msdb.dbo.sp_add_jobstep @job_name = @job, @step_id = 1, @step_name = N'Shrink in steps',
     @subsystem = N'TSQL', @database_name = @db, @command = @cmd, @on_success_action = 1, @on_fail_action = 2;
EXEC msdb.dbo.sp_add_jobschedule @job_name = @job, @name = N'Nightly until done',
     @freq_type = 4, @freq_interval = 1, @active_start_time = 220000;
EXEC msdb.dbo.sp_add_jobserver @job_name = @job, @server_name = N'(local)';
PRINT N'Created job "' + @job + N'": ' + @db + N' -> ' + CAST(@targetMB AS nvarchar(12)) + N' MB';
