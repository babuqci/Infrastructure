/*
  Create (or replace) the SQL Agent job "QCI - Reclaim Space (nightly until done)": give the free space
  inside the app database's data file back to the disk.

  Why plain shrinks stalled: DBCC SHRINKFILE cannot move some pages at the end of the file (columnstore
  tables the ETL writes all the time, large-text LOB data), so the file never got smaller.

  Each night, 22:00-06:00 Pacific (06:00-14:00 UTC; the servers run on UTC):
    1. DBCC SHRINKFILE in 10 GB steps toward used + 15%, waiting at low priority for its locks.
    2. When a step makes no progress, move the tables owning pages above that size lower in the file:
       - columnstore and rowstore tables: ALTER INDEX ALL / ALTER TABLE REBUILD (ONLINE on Developer
         edition, waiting at low priority, so ETL jobs are not blocked);
       - rowstore tables that are mostly LOB data (a rebuild does not move LOB pages): in ONE
         transaction copy the rows to dbo.QCI_Reclaim_<object_id>, TRUNCATE the table (frees all its
         pages), copy the rows back (identity values kept), remove the copy. The table keeps its
         definition, indexes, constraints, permissions and dependencies; any error rolls it all back.
         Skipped (reported) when the table is referenced by a foreign key, has triggers, schema-bound
         dependents, change tracking, row-level security, encrypted or masked columns, is
         temporal/replicated/CDC/memory-optimized/graph, or has rowversion columns.
       New table work stops at 23:00 Pacific or whenever a backup is running on the server.
       Tables over 80 GB are reported, not touched. Five tries in a row without progress stop the job
       as failed.
    3. Quiet 23:00 Pacific until the midnight backup has finished (no shrink may overlap a backup).
  Disables itself once the target is reached. Disables the older "QCI - Shrink QCIDB (one-time)" job.
  Safe to re-run: recreates the job (refuses while it is running). Run as sysadmin.
  Log: <SQL log dir>\QCI_ReclaimSpace.txt (appended each night).
*/
SET NOCOUNT ON;
DECLARE @db sysname = CASE @@SERVERNAME WHEN N'DevSQLServer' THEN N'QCIDB-Develop'
                                        WHEN N'NewDevelopSQL' THEN N'QCIDB' WHEN N'qcihotfixsql' THEN N'QCIDB' END;
IF @db IS NULL OR DB_ID(@db) IS NULL
BEGIN RAISERROR(N'No reclaim-space database defined or found on server %s; nothing created.', 16, 1, @@SERVERNAME); RETURN; END;
IF DATEDIFF(minute, GETUTCDATE(), GETDATE()) <> 0
BEGIN RAISERROR(N'Server clock is not UTC; the 06:00-14:00 UTC window would be wrong. Nothing created.', 16, 1); RETURN; END;

DECLARE @job sysname = N'QCI - Reclaim Space (nightly until done)';
DECLARE @cmd nvarchar(max) = N'
SET NOCOUNT ON;
SET LOCK_TIMEOUT 30000;  -- a table lock waits at most 30 s; that table is skipped this round
DECLARE @dryrun bit = {dryrun};  -- 1: report what would be done, change nothing
DECLARE @job sysname = N''{job}'';
DECLARE @stepMB int = 10240, @maxPages bigint = CAST(80 AS bigint) * 131072;  -- 10 GB shrink steps; tables up to 80 GB
DECLARE @fileId int = (SELECT file_id FROM sys.database_files WHERE type = 0);
DECLARE @online bit = CASE WHEN SERVERPROPERTY(''EngineEdition'') = 3 THEN 1 ELSE 0 END;  -- Developer/Enterprise
DECLARE @day datetime = CAST(CAST(GETDATE() AS date) AS datetime);
DECLARE @end datetime = DATEADD(hour, 14, @day);  -- 14:00 UTC = 6 am Pacific (PST)
DECLARE @size int, @used int, @target int, @next int, @after int, @fails int = 0, @msg nvarchar(2048);
DECLARE @oid int, @name nvarchar(300), @above bigint, @tot bigint, @lob bigint, @cci int, @heap int,
        @why nvarchar(200), @sql nvarchar(max), @cols nvarchar(max), @ident int, @stage nvarchar(300);

IF @dryrun = 0 AND (GETDATE() < DATEADD(hour, 6, @day) OR GETDATE() >= @end)
BEGIN PRINT N''Outside the 22:00-06:00 Pacific window; not starting.''; RETURN; END;
IF @dryrun = 1 SET @end = DATEADD(hour, 1, GETDATE());

SELECT @size = size / 128, @used = FILEPROPERTY(name, ''SpaceUsed'') / 128 FROM sys.database_files WHERE file_id = @fileId;
SET @target = CEILING(@used * 1.15 / 1024.0) * 1024;  -- used + 15%, whole GB
SET @msg = CONVERT(nvarchar(19), GETDATE(), 120) + N'' '' + DB_NAME() + N'': file '' + CAST(@size AS nvarchar(12))
         + N'' MB, used '' + CAST(@used AS nvarchar(12)) + N'' MB, target '' + CAST(@target AS nvarchar(12)) + N'' MB''
         + CASE WHEN @dryrun = 1 THEN N'' (DRY RUN)'' ELSE N'''' END;
RAISERROR(@msg, 0, 1) WITH NOWAIT;

WHILE 1 = 1
BEGIN
    IF GETDATE() >= @end BEGIN PRINT N''Window over (6 am Pacific); the next nightly run continues.''; BREAK; END;
    -- Quiet from 23:00 Pacific until the midnight backup is done: no shrink may overlap a backup.
    IF @dryrun = 0 AND ((CAST(GETDATE() AS time) >= ''07:00'' AND CAST(GETDATE() AS time) < ''09:30'')
        OR EXISTS (SELECT 1 FROM sys.dm_exec_requests WHERE command LIKE N''BACKUP%''))  -- any backup on the server
    BEGIN WAITFOR DELAY ''00:05:00''; CONTINUE; END;

    SELECT @size = size / 128 FROM sys.database_files WHERE file_id = @fileId;
    IF @size <= @target
    BEGIN
        SET @msg = N''Reached target: '' + CAST(@size AS nvarchar(12)) + N'' MB. Disabling job '' + @job + N''.'';
        RAISERROR(@msg, 0, 1) WITH NOWAIT;
        IF @dryrun = 0 EXEC msdb.dbo.sp_update_job @job_name = @job, @enabled = 0;
        BREAK;
    END;
    SET @next = CASE WHEN @size - @stepMB > @target AND @dryrun = 0 THEN @size - @stepMB ELSE @target END;
    IF @dryrun = 0
    BEGIN TRY
        DBCC SHRINKFILE (@fileId, @next) WITH WAIT_AT_LOW_PRIORITY, NO_INFOMSGS;
    END TRY
    BEGIN CATCH
        SET @msg = N''shrink to '' + CAST(@next AS nvarchar(12)) + N'' MB: '' + ERROR_MESSAGE();
        RAISERROR(@msg, 0, 1) WITH NOWAIT;
    END CATCH;
    SELECT @after = size / 128 FROM sys.database_files WHERE file_id = @fileId;
    IF @after < @size
    BEGIN
        SET @fails = 0;
        SET @msg = CONVERT(nvarchar(19), GETDATE(), 120) + N'' shrunk to '' + CAST(@after AS nvarchar(12)) + N'' MB'';
        RAISERROR(@msg, 0, 1) WITH NOWAIT;
        CONTINUE;
    END;
    SET @fails += 1;
    IF @fails >= 5
    BEGIN
        RAISERROR(N''No progress after 5 tries at %d MB; stopping. Tables listed above could not be moved.'', 16, 1, @size);
        RETURN;
    END;

    -- Pages above @next could not be moved: move the tables that own them lower in the file.
    -- Columnstore / rowstore: rebuild (online on Developer). Rowstore with mostly large-text (LOB) data,
    -- which a rebuild does not move: copy out, truncate, copy back in one transaction.
    DECLARE c CURSOR LOCAL FAST_FORWARD FOR
        SELECT a.object_id, QUOTENAME(OBJECT_SCHEMA_NAME(a.object_id)) + N''.'' + QUOTENAME(OBJECT_NAME(a.object_id)), a.pages,
               ps.tot, ps.lob,
               CASE WHEN EXISTS (SELECT 1 FROM sys.indexes i WHERE i.object_id = a.object_id AND i.type IN (5, 6)) THEN 1 ELSE 0 END,
               CASE WHEN EXISTS (SELECT 1 FROM sys.indexes i WHERE i.object_id = a.object_id AND i.index_id = 0) THEN 1 ELSE 0 END,
               CASE WHEN EXISTS (SELECT 1 FROM sys.foreign_keys f WHERE f.referenced_object_id = a.object_id) THEN N''referenced by a foreign key''
                    WHEN EXISTS (SELECT 1 FROM sys.triggers tr WHERE tr.parent_id = a.object_id AND tr.is_disabled = 0) THEN N''has triggers''
                    WHEN EXISTS (SELECT 1 FROM sys.sql_expression_dependencies d WHERE d.referenced_id = a.object_id
                                 AND OBJECTPROPERTY(d.referencing_id, ''IsSchemaBound'') = 1) THEN N''schema-bound objects depend on it''
                    WHEN t.temporal_type <> 0 OR t.is_replicated = 1 OR t.is_tracked_by_cdc = 1 OR t.is_memory_optimized = 1
                         OR t.is_node = 1 OR t.is_edge = 1 THEN N''temporal, replicated, CDC, memory-optimized or graph''
                    WHEN EXISTS (SELECT 1 FROM sys.change_tracking_tables ct WHERE ct.object_id = a.object_id) THEN N''change tracking enabled''
                    WHEN EXISTS (SELECT 1 FROM sys.security_predicates sp WHERE sp.target_object_id = a.object_id) THEN N''row-level security policy''
                    WHEN EXISTS (SELECT 1 FROM sys.columns cl WHERE cl.object_id = a.object_id
                                 AND (cl.encryption_type IS NOT NULL OR cl.is_masked = 1)) THEN N''encrypted or masked column''
                    WHEN EXISTS (SELECT 1 FROM sys.columns cl WHERE cl.object_id = a.object_id
                                 AND (cl.system_type_id = 189 OR cl.is_column_set = 1 OR cl.is_filestream = 1)) THEN N''rowversion, column set or filestream column''
                    ELSE NULL END
        FROM (SELECT p.object_id, COUNT_BIG(*) pages
              FROM sys.dm_db_database_page_allocations(DB_ID(), NULL, NULL, NULL, ''LIMITED'') p
              WHERE p.is_allocated = 1 AND p.allocated_page_file_id = @fileId
                AND p.allocated_page_page_id >= CAST(@next AS bigint) * 128
              GROUP BY p.object_id HAVING COUNT_BIG(*) >= 128) a  -- 1 MB+; a shrink moves stray pages itself
        JOIN sys.tables t ON t.object_id = a.object_id AND t.is_ms_shipped = 0
        CROSS APPLY (SELECT SUM(reserved_page_count) tot, SUM(lob_reserved_page_count) lob
                     FROM sys.dm_db_partition_stats WHERE object_id = a.object_id) ps
        ORDER BY a.pages DESC;
    OPEN c; FETCH NEXT FROM c INTO @oid, @name, @above, @tot, @lob, @cci, @heap, @why;
    WHILE @@FETCH_STATUS = 0
    BEGIN
        IF GETDATE() >= @end OR (@dryrun = 0 AND ((CAST(GETDATE() AS time) >= ''07:00'' AND CAST(GETDATE() AS time) < ''09:30'')
            OR EXISTS (SELECT 1 FROM sys.dm_exec_requests WHERE command LIKE N''BACKUP%''))) BREAK;
        SET @sql = NULL;
        IF @tot > @maxPages
            SET @msg = N''skip '' + @name + N'' ('' + CAST(@tot / 128 AS nvarchar(12)) + N'' MB, above the 80 GB limit)'';
        ELSE IF @cci = 0 AND @lob > 16384 AND @lob * 10 > @tot  -- rowstore, over 128 MB and 10% LOB
        BEGIN
            IF @why IS NOT NULL
                SET @msg = N''skip '' + @name + N'' (LOB data; cannot copy back: '' + @why + N'')'';
            ELSE
            BEGIN
                SELECT @cols = STRING_AGG(CAST(QUOTENAME(name) AS nvarchar(max)), N'', '') WITHIN GROUP (ORDER BY column_id)
                FROM sys.columns WHERE object_id = @oid AND is_computed = 0;
                SET @ident = OBJECTPROPERTY(@oid, ''TableHasIdentity'');
                SET @stage = N''[dbo].'' + QUOTENAME(N''QCI_Reclaim_'' + CAST(@oid AS nvarchar(12)));
                SET @sql = N''SET XACT_ABORT ON; BEGIN TRAN;
SELECT '' + @cols + N'' INTO '' + @stage + N'' FROM '' + @name + N'' WITH (TABLOCKX, HOLDLOCK);
DECLARE @n bigint = @@ROWCOUNT, @id numeric(38, 0) = IDENT_CURRENT(N'''''' + REPLACE(@name, N'''''''', N'''''''''''') + N'''''');
TRUNCATE TABLE '' + @name + N'';''
                    + CASE WHEN @ident = 1 THEN N''
SET IDENTITY_INSERT '' + @name + N'' ON;'' ELSE N'''' END + N''
INSERT INTO '' + @name + N'' WITH (TABLOCK) ('' + @cols + N'') SELECT '' + @cols + N'' FROM '' + @stage + N'';
IF @@ROWCOUNT <> @n THROW 50001, N''''row count changed during copy back; rolled back'''', 1;''
                    + CASE WHEN @ident = 1 THEN N''
SET IDENTITY_INSERT '' + @name + N'' OFF;
IF @id IS NOT NULL DBCC CHECKIDENT (N'''''' + REPLACE(@name, N'''''''', N'''''''''''') + N'''''', RESEED, @id) WITH NO_INFOMSGS;'' ELSE N'''' END + N''
DROP TABLE '' + @stage + N'';
COMMIT;'';
                SET @msg = N''copy out, truncate, copy back '' + @name;
            END;
        END
        ELSE
        BEGIN
            SET @sql = CASE WHEN @heap = 1 THEN N''ALTER TABLE '' + @name + N'' REBUILD''
                            ELSE N''ALTER INDEX ALL ON '' + @name + N'' REBUILD'' END
                     + CASE WHEN @online = 1 THEN N'' WITH (ONLINE = ON (WAIT_AT_LOW_PRIORITY (MAX_DURATION = 1 MINUTES, ABORT_AFTER_WAIT = SELF)))''
                            ELSE N'''' END;
            SET @msg = N''rebuild '' + @name;
        END;
        SET @msg = CONVERT(nvarchar(19), GETDATE(), 120) + N'' '' + @msg + N'' ['' + CAST(@above / 128 AS nvarchar(12))
                 + N'' of '' + CAST(@tot / 128 AS nvarchar(12)) + N'' MB above '' + CAST(@next AS nvarchar(12)) + N'' MB]'';
        RAISERROR(@msg, 0, 1) WITH NOWAIT;
        IF @dryrun = 0 AND @sql IS NOT NULL
        BEGIN TRY
            EXEC (@sql);
        END TRY
        BEGIN CATCH
            IF @@TRANCOUNT > 0 ROLLBACK;
            SET @msg = N''  failed: '' + ERROR_MESSAGE();
            RAISERROR(@msg, 0, 1) WITH NOWAIT;
        END CATCH;
        FETCH NEXT FROM c INTO @oid, @name, @above, @tot, @lob, @cci, @heap, @why;
    END;
    CLOSE c; DEALLOCATE c;
    IF @dryrun = 1 BREAK;
END;
';
SET @cmd = REPLACE(REPLACE(@cmd, N'{dryrun}', N'0'), N'{job}', REPLACE(@job, N'''', N''''''));

IF EXISTS (SELECT 1 FROM msdb.dbo.sysjobactivity a JOIN msdb.dbo.sysjobs j ON j.job_id = a.job_id
           WHERE j.name = @job AND a.session_id = (SELECT MAX(session_id) FROM msdb.dbo.syssessions)
             AND a.start_execution_date IS NOT NULL AND a.stop_execution_date IS NULL)
BEGIN
    RAISERROR(N'Job "%s" is running; stop it first (EXEC msdb.dbo.sp_stop_job N''%s''), then re-run. Nothing changed.', 16, 1, @job, @job);
    RETURN;
END;
DECLARE @old sysname = N'QCI - Shrink QCIDB (one-time)', @oldNote nvarchar(200) = N'';
IF EXISTS (SELECT 1 FROM msdb.dbo.sysjobs WHERE name = @old AND enabled = 1)
BEGIN
    EXEC msdb.dbo.sp_update_job @job_name = @old, @enabled = 0;
    SET @oldNote = N'; disabled older job "' + @old + N'"';
END;
DECLARE @owner sysname = SUSER_SNAME(0x01), @desc nvarchar(512) = N'Shrink the ' + @db
    + N' data file to used + 15%, moving the tables that block it. Nightly 22:00-06:00 Pacific until done. '
    + N'Managed by QCI Infrastructure repo (sql/create-reclaim-space-job.sql).';
IF EXISTS (SELECT 1 FROM msdb.dbo.sysjobs WHERE name = @job) EXEC msdb.dbo.sp_delete_job @job_name = @job;
EXEC msdb.dbo.sp_add_job @job_name = @job, @owner_login_name = @owner, @description = @desc;
EXEC msdb.dbo.sp_add_jobstep @job_name = @job, @step_id = 1, @step_name = N'Move blocking tables and shrink',
     @subsystem = N'TSQL', @database_name = @db, @command = @cmd, @on_success_action = 1, @on_fail_action = 2,
     @output_file_name = N'$(ESCAPE_SQUOTE(SQLLOGDIR))\QCI_ReclaimSpace.txt', @flags = 2;
EXEC msdb.dbo.sp_add_jobschedule @job_name = @job, @name = N'Nightly 22:00 Pacific (06:00 UTC)',
     @freq_type = 4, @freq_interval = 1, @active_start_time = 060000;
EXEC msdb.dbo.sp_add_jobserver @job_name = @job, @server_name = N'(local)';
SELECT N'Created job "' + @job + N'" on ' + @@SERVERNAME + N' for ' + @db + N', nightly 06:00 UTC' + @oldNote AS result;
