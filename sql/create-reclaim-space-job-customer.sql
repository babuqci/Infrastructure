/*
  Customer-site version. Create (or replace) the SQL Agent job "QCI - Reclaim Space (nightly until done)" and its
  watchdog: give the free space inside one database's data file back to the disk.

  Edit the settings below (database name, hours), then run this whole script once as sysadmin. It needs SQL Server
  2017 or later, Standard, Enterprise or Developer edition (Express has no SQL Server Agent). The hours are server
  local time; the window may not cross midnight.

  Each night, only inside the window (default 01:00-06:00), in 5 GB steps toward used + 15%:
    1. Move the tables that own LOB or columnstore pages in the step, however few. DBCC SHRINKFILE stalls on
       those pages (one shrink ran 46 hours on our servers).
       - columnstore and other rowstore: rebuild. ONLINE on Enterprise/Developer, SQL 2019+; OFFLINE otherwise,
         which blocks the table for the length of its rebuild.
       - rowstore with LOB pages there (a rebuild does not move LOB pages): in ONE transaction copy the rows
         to dbo.QCI_Reclaim_<object_id>, TRUNCATE the table, copy the rows back (identity values kept),
         remove the copy. The table keeps its definition, indexes, constraints, permissions and
         dependencies; any error rolls it all back. The table is locked meanwhile.
         Skipped (reported) when the table is referenced by a foreign key, has triggers, schema-bound
         dependents, change tracking, row-level security, encrypted or masked columns, is
         temporal/replicated/CDC/memory-optimized/graph, or has rowversion columns.
       Tables over 80 GB (10 GB when the database is not in SIMPLE recovery, because every move is fully
       logged then) are reported, not touched. A move over 1 GB that would not finish before the end of the
       window waits for the next night.
    2. DBCC SHRINKFILE for the step. Without progress, retry after moving every user table in the step; after
       4 tries list what is still there and fail until the next scheduled run.
  While any backup runs on the server the job waits; no shrink may overlap a backup.

  Watchdog, "QCI - Reclaim Space watchdog": a batch cannot interrupt its own shrink, so every 5 minutes this
  job stops the reclaim job if it is inside a shrink while a backup runs, and stops it whatever it is doing
  outside the window. Both are safe: pages a shrink already moved stay moved, and a table move rolls back.
  A second start in the middle of the window picks up again after such a stop.

  Table moves and the extended-property marker run as database user dbo (EXEC ... AS USER), so code the database
  owner controls (DDL triggers, functions in check constraints or computed columns) never runs with this job's
  sysadmin rights. That holds only while the database has TRUSTWORTHY off, so the job refuses to install or run
  when it is on, and when dbo cannot be impersonated (database owner not a valid login). Each such call is a
  single EXEC ... AS USER, so if impersonation fails nothing runs.

  Both jobs are disabled once the target is reached. Safe to re-run: recreates the jobs (refuses while the
  reclaim job is running). Log: <SQL log dir>\QCI_ReclaimSpace.txt (appended each night).
  Managed by QCI Infrastructure repo (sql/create-reclaim-space-job-customer.sql).
*/
SET NOCOUNT ON;
-- ===== Settings =====
DECLARE @db sysname = N'QCIDB';                 -- database whose data file is shrunk
DECLARE @startHour int = 1, @endHour int = 6;   -- server local time: runs only from 01:00 to 06:00
-- ====================

IF CAST(SERVERPROPERTY('EngineEdition') AS int) NOT IN (2, 3)
BEGIN RAISERROR(N'This edition has no SQL Server Agent (Express?) or is not supported; nothing created.', 16, 1); RETURN; END;
IF CAST(SERVERPROPERTY('ProductMajorVersion') AS int) < 14
BEGIN RAISERROR(N'Needs SQL Server 2017 or later; nothing created.', 16, 1); RETURN; END;
IF DB_ID(@db) IS NULL
BEGIN RAISERROR(N'Database %s not found; nothing created.', 16, 1, @db); RETURN; END;
IF (SELECT is_trustworthy_on FROM sys.databases WHERE name = @db) = 1
BEGIN RAISERROR(N'Database %s has TRUSTWORTHY on, so table moves run as dbo could reach server scope. Turn it off (ALTER DATABASE ... SET TRUSTWORTHY OFF) or do not use this job; nothing created.', 16, 1, @db); RETURN; END;
DECLARE @probe nvarchar(300) = QUOTENAME(@db) + N'.sys.sp_executesql', @perr nvarchar(2048);
BEGIN TRY EXEC @probe N'EXEC (N''DECLARE @x int = 1;'') AS USER = N''dbo'';'; END TRY
BEGIN CATCH
    SET @perr = ERROR_MESSAGE();
    -- Usual cause: the database was restored from another server, so dbo maps to a login that does not exist here.
    RAISERROR(N'Cannot run as database user dbo in %s (%s). Usually the database came from another server; re-link dbo with ALTER AUTHORIZATION ON DATABASE::[%s] TO [sa], then re-run. Nothing created.', 16, 1, @db, @perr, @db);
    RETURN;
END CATCH;
IF @startHour NOT BETWEEN 0 AND 22 OR @endHour NOT BETWEEN 1 AND 23 OR @endHour <= @startHour
BEGIN RAISERROR(N'Window %d:00-%d:00 is not valid (0-23, start before end, not across midnight); nothing created.', 16, 1, @startHour, @endHour); RETURN; END;

DECLARE @ver int = CAST(SERVERPROPERTY('ProductMajorVersion') AS int);
DECLARE @st nvarchar(5) = RIGHT(N'0' + CAST(@startHour AS nvarchar(2)), 2) + N':00',
        @et nvarchar(5) = RIGHT(N'0' + CAST(@endHour AS nvarchar(2)), 2) + N':00';
DECLARE @restartHour int = @startHour + (@endHour - @startHour) / 2;
DECLARE @job sysname = N'QCI - Reclaim Space (nightly until done)', @watch sysname = N'QCI - Reclaim Space watchdog';
DECLARE @cmd nvarchar(max) = N'
SET NOCOUNT ON;
SET QUOTED_IDENTIFIER ON;  -- SQL Agent turns it off; rebuilding filtered or computed-column indexes needs it
SET LOCK_TIMEOUT 30000;  -- a table lock waits at most 30 s; that table is skipped this round
SET DEADLOCK_PRIORITY -10;  -- lowest: in a deadlock with the application this job is the one rolled back
DECLARE @dryrun bit = {dryrun};  -- 1: report the first step, change nothing
DECLARE @job sysname = N''{job}'', @watch sysname = N''{watch}'';
DECLARE @maxGB int = CASE WHEN (SELECT recovery_model FROM sys.databases WHERE database_id = DB_ID()) = 3 THEN 80 ELSE 10 END;
DECLARE @stepMB int = 5120, @maxPages bigint = CAST(@maxGB AS bigint) * 131072;  -- 5 GB shrink steps
DECLARE @fileId int = (SELECT file_id FROM sys.database_files WHERE type = 0);
DECLARE @online bit = {online};  -- Enterprise/Developer on SQL 2019+ (online columnstore rebuilds)
DECLARE @day datetime = CAST(CAST(GETDATE() AS date) AS datetime);
DECLARE @start datetime = DATEADD(hour, {startHour}, @day), @end datetime = DATEADD(hour, {endHour}, @day);
DECLARE @size int, @used int, @target int, @next int, @after int, @fails int = 0, @defer bit, @msg nvarchar(2048);
DECLARE @oid int, @name nvarchar(300), @above bigint, @lobAbove bigint, @tot bigint, @cci int, @heap int,
        @why nvarchar(200), @sql nvarchar(max), @cols nvarchar(max), @ident int, @stage nvarchar(300), @est int,
        @noLeave bit, @left bit;

IF @dryrun = 0 AND (GETDATE() < @start OR GETDATE() >= @end)
BEGIN PRINT N''Outside the {window} window; not starting.''; RETURN; END;
IF @dryrun = 1 SET @end = DATEADD(hour, 3, GETDATE());
IF (SELECT is_trustworthy_on FROM sys.databases WHERE database_id = DB_ID()) = 1
BEGIN RAISERROR(N''TRUSTWORTHY is on for this database, so table moves run as dbo could reach server scope; not starting.'', 16, 1); RETURN; END;
BEGIN TRY EXEC (N''DECLARE @x int = 1;'') AS USER = N''dbo''; END TRY
BEGIN CATCH
    SET @msg = N''Cannot run as database user dbo ('' + ERROR_MESSAGE() + N''); re-link it with ALTER AUTHORIZATION ON DATABASE::'' + QUOTENAME(DB_NAME()) + N'' TO [sa]. Not starting.'';
    RAISERROR(@msg, 16, 1); RETURN;
END CATCH;

SELECT @size = size / 128, @used = FILEPROPERTY(name, ''SpaceUsed'') / 128 FROM sys.database_files WHERE file_id = @fileId;
SET @target = CEILING(@used * 1.15 / 1024.0) * 1024;  -- used + 15%, whole GB
SET @msg = CONVERT(nvarchar(19), GETDATE(), 120) + N'' '' + DB_NAME() + N'': file '' + CAST(@size AS nvarchar(12))
         + N'' MB, used '' + CAST(@used AS nvarchar(12)) + N'' MB, target '' + CAST(@target AS nvarchar(12)) + N'' MB''
         + CASE WHEN @dryrun = 1 THEN N'' (DRY RUN)'' ELSE N'''' END;
RAISERROR(@msg, 0, 1) WITH NOWAIT;

WHILE 1 = 1
BEGIN
    IF GETDATE() >= @end BEGIN PRINT N''Window over ({window}); the next nightly run continues.''; BREAK; END;
    -- No shrink may overlap a backup: wait while any backup runs on the server.
    IF @dryrun = 0 AND EXISTS (SELECT 1 FROM sys.dm_exec_requests WHERE command LIKE N''BACKUP%'')
    BEGIN WAITFOR DELAY ''00:05:00''; CONTINUE; END;

    SELECT @size = size / 128 FROM sys.database_files WHERE file_id = @fileId;
    IF @size <= @target
    BEGIN
        SET @msg = N''Reached target: '' + CAST(@size AS nvarchar(12)) + N'' MB. Disabling job '' + @job + N''.'';
        RAISERROR(@msg, 0, 1) WITH NOWAIT;
        IF @dryrun = 0
        BEGIN
            -- database scope only (DDL triggers cannot use the server rights of this job); runs nothing if dbo cannot be impersonated
            EXEC (N''IF EXISTS (SELECT 1 FROM sys.extended_properties WHERE class = 0 AND name = N''''QCI_Reclaim_LeaveAt'''')
                EXEC sys.sp_dropextendedproperty @name = N''''QCI_Reclaim_LeaveAt'''';'') AS USER = N''dbo'';
            EXEC msdb.dbo.sp_update_job @job_name = @job, @enabled = 0;
            EXEC msdb.dbo.sp_update_job @job_name = @watch, @enabled = 0;
        END;
        BREAK;
    END;
    SET @next = CASE WHEN @size - @stepMB > @target THEN @size - @stepMB ELSE @target END;

    -- 1. Move tables first. DBCC SHRINKFILE stalls (or spins for days) on LOB and columnstore pages, however
    --    few, so every table owning such pages above @next is moved before shrinking. After a shrink without
    --    progress, move every user table owning any page up there.
    --    Columnstore: rebuild. Rowstore with LOB pages up there, which a rebuild does not move: copy out,
    --    truncate, copy back in one transaction. Other rowstore: rebuild.
    SET @defer = 0; SET @left = 0;
    -- Tables were left to the shrink at this cut before (this run or an earlier one, which the watchdog may have
    -- stopped mid-shrink): rebuild them this time instead.
    SET @noLeave = CASE WHEN EXISTS (SELECT 1 FROM sys.extended_properties WHERE class = 0
        AND name = N''QCI_Reclaim_LeaveAt'' AND CAST(value AS int) = @next) THEN 1 ELSE 0 END;
    DECLARE c CURSOR LOCAL STATIC FOR
        SELECT a.object_id, QUOTENAME(OBJECT_SCHEMA_NAME(a.object_id)) + N''.'' + QUOTENAME(OBJECT_NAME(a.object_id)),
               a.pages, a.lobPages, ps.tot, x.cci,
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
        FROM (SELECT p.object_id, COUNT_BIG(*) pages,
                     SUM(CASE WHEN p.allocation_unit_type_desc = ''LOB_DATA'' THEN CAST(1 AS bigint) ELSE 0 END) lobPages
              FROM sys.dm_db_database_page_allocations(DB_ID(), NULL, NULL, NULL, ''LIMITED'') p
              WHERE p.is_allocated = 1 AND p.allocated_page_file_id = @fileId
                AND p.allocated_page_page_id >= CAST(@next AS bigint) * 128
              GROUP BY p.object_id) a
        JOIN sys.tables t ON t.object_id = a.object_id AND t.is_ms_shipped = 0
        CROSS APPLY (SELECT SUM(reserved_page_count) tot FROM sys.dm_db_partition_stats WHERE object_id = a.object_id) ps
        CROSS APPLY (SELECT CASE WHEN EXISTS (SELECT 1 FROM sys.indexes i WHERE i.object_id = a.object_id AND i.type = 5)
                                 THEN 1 ELSE 0 END cci) x
        WHERE a.lobPages > 0 OR x.cci = 1 OR @fails > 0
        ORDER BY a.pages DESC;
    OPEN c; FETCH NEXT FROM c INTO @oid, @name, @above, @lobAbove, @tot, @cci, @heap, @why;
    WHILE @@FETCH_STATUS = 0
    BEGIN
        IF GETDATE() >= @end OR (@dryrun = 0 AND EXISTS (SELECT 1 FROM sys.dm_exec_requests WHERE command LIKE N''BACKUP%''))
        BEGIN SET @defer = 1; BREAK; END;
        SET @sql = NULL;
        -- Estimated minutes, from observed runs: columnstore rebuild 5 per GB, other moves 2 per GB.
        SET @est = 1 + CAST(@tot / 131072 AS int) * CASE WHEN @cci = 1 THEN 5 ELSE 2 END;
        IF @tot > @maxPages
            SET @msg = N''skip '' + @name + N'' (above the '' + CAST(@maxGB AS nvarchar(12)) + N'' GB limit)'';
        ELSE IF @cci = 1 AND @fails = 0 AND @noLeave = 0 AND @tot > 131072 AND @above * 10 < @tot AND @above <= 12800
        BEGIN
            -- A rebuild rewrites the whole table and part of the new copy can land at the end of the file again,
            -- so a table over 1 GB with at most 100 MB and under 10% of its pages up there is left to the shrink,
            -- once per cut: after a shrink without progress, or at the same cut again, it is rebuilt.
            SET @left = 1;
            SET @msg = N''leave '' + @name + N'' (few pages up there; the shrink moves them)'';
        END
        ELSE IF @est > {winMin}  -- would never finish inside the window
            SET @msg = N''skip '' + @name + N'' (about '' + CAST(@est AS nvarchar(12)) + N'' min; longer than the window)'';
        ELSE IF @dryrun = 0 AND @tot > 131072 AND DATEADD(minute, @est, GETDATE()) >= @end
        BEGIN
            SET @defer = 1;  -- over 1 GB and would not finish before the end of the window
            SET @msg = N''later '' + @name + N'' (about '' + CAST(@est AS nvarchar(12)) + N'' min; too long for the time left)'';
        END
        ELSE IF @cci = 0 AND @lobAbove > 0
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
SELECT '' + @cols + N'' INTO '' + @stage + N'' FROM '' + @name + N'' WITH (TABLOCKX, HOLDLOCK) OPTION (MAXDOP 1);
DECLARE @n bigint = @@ROWCOUNT, @id numeric(38, 0) = IDENT_CURRENT(N'''''' + REPLACE(@name, N'''''''', N'''''''''''') + N'''''');
TRUNCATE TABLE '' + @name + N'';''
                    + CASE WHEN @ident = 1 THEN N''
SET IDENTITY_INSERT '' + @name + N'' ON;'' ELSE N'''' END + N''
INSERT INTO '' + @name + N'' WITH (TABLOCK) ('' + @cols + N'') SELECT '' + @cols + N'' FROM '' + @stage + N'' OPTION (MAXDOP 1);  -- parallel copies deadlocked on their own threads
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
        SET @msg = CONVERT(nvarchar(19), GETDATE(), 120) + N'' '' + @msg + N'' ['' + CAST(@above AS nvarchar(12))
                 + N'' pages above '' + CAST(@next AS nvarchar(12)) + N'' MB, '' + CAST(@lobAbove AS nvarchar(12))
                 + N'' LOB; table '' + CAST(@tot / 128 AS nvarchar(12)) + N'' MB]'';
        RAISERROR(@msg, 0, 1) WITH NOWAIT;
        IF @dryrun = 0 AND @sql IS NOT NULL
        BEGIN TRY
            EXEC (@sql) AS USER = N''dbo'';  -- database scope only: triggers, UDFs and constraints cannot use the server rights of this job
        END TRY
        BEGIN CATCH
            IF @@TRANCOUNT > 0 ROLLBACK;
            SET @msg = N''  failed: '' + ERROR_MESSAGE();
            RAISERROR(@msg, 0, 1) WITH NOWAIT;
        END CATCH;
        FETCH NEXT FROM c INTO @oid, @name, @above, @lobAbove, @tot, @cci, @heap, @why;
    END;
    CLOSE c; DEALLOCATE c;
    IF @dryrun = 1 BREAK;
    IF @defer = 1 BEGIN WAITFOR DELAY ''00:05:00''; CONTINUE; END;  -- do not shrink onto tables not moved yet
    IF @left = 1  -- remember the cut, so the next attempt at it (even after the watchdog stops this run) rebuilds
    BEGIN
        SET @sql = N''IF EXISTS (SELECT 1 FROM sys.extended_properties WHERE class = 0 AND name = N''''QCI_Reclaim_LeaveAt'''')
    EXEC sys.sp_updateextendedproperty @name = N''''QCI_Reclaim_LeaveAt'''', @value = '' + CAST(@next AS nvarchar(12)) + N'';
ELSE
    EXEC sys.sp_addextendedproperty @name = N''''QCI_Reclaim_LeaveAt'''', @value = '' + CAST(@next AS nvarchar(12)) + N'';'';
        EXEC (@sql) AS USER = N''dbo'';  -- database scope only; runs nothing if dbo cannot be impersonated
    END;

    -- 2. Shrink one step. Nothing in this batch can interrupt a running shrink; the watchdog job does.
    IF GETDATE() >= @end OR EXISTS (SELECT 1 FROM sys.dm_exec_requests WHERE command LIKE N''BACKUP%'') CONTINUE;
    SET @msg = CONVERT(nvarchar(19), GETDATE(), 120) + N'' shrinking to '' + CAST(@next AS nvarchar(12)) + N'' MB'';
    RAISERROR(@msg, 0, 1) WITH NOWAIT;
    BEGIN TRY
        DBCC SHRINKFILE (@fileId, @next) WITH {shrinkWith};
    END TRY
    BEGIN CATCH
        SET @msg = N''  shrink failed: '' + ERROR_MESSAGE();
        RAISERROR(@msg, 0, 1) WITH NOWAIT;
    END CATCH;
    SELECT @after = size / 128 FROM sys.database_files WHERE file_id = @fileId;
    SET @msg = CONVERT(nvarchar(19), GETDATE(), 120) + N'' file is '' + CAST(@after AS nvarchar(12)) + N'' MB'';
    RAISERROR(@msg, 0, 1) WITH NOWAIT;
    IF @after < @size BEGIN SET @fails = 0; CONTINUE; END;
    SET @fails += 1;
    IF @fails >= 4
    BEGIN
        SELECT @msg = STRING_AGG(q.o, N''; '') FROM (
            SELECT TOP 8 ISNULL(OBJECT_SCHEMA_NAME(p.object_id) + N''.'' + OBJECT_NAME(p.object_id), CAST(p.object_id AS nvarchar(12)))
                   + N'' '' + p.allocation_unit_type_desc + N'' '' + CAST(COUNT_BIG(*) AS nvarchar(12)) + N'' pages'' o
            FROM sys.dm_db_database_page_allocations(DB_ID(), NULL, NULL, NULL, ''LIMITED'') p
            WHERE p.is_allocated = 1 AND p.allocated_page_file_id = @fileId
              AND p.allocated_page_page_id >= CAST(@next AS bigint) * 128
            GROUP BY p.object_id, p.allocation_unit_type_desc ORDER BY MAX(p.allocated_page_page_id) DESC) q;
        SET @msg = N''Still at the end of the file: '' + ISNULL(@msg, N''nothing'');
        RAISERROR(@msg, 0, 1) WITH NOWAIT;
        RAISERROR(N''No progress after 4 tries at %d MB; stopping until the next scheduled run.'', 16, 1, @size);
        RETURN;
    END;
END;
';
SET @cmd = REPLACE(REPLACE(REPLACE(@cmd, N'{dryrun}', N'0'), N'{job}', @job), N'{watch}', @watch);
SET @cmd = REPLACE(REPLACE(REPLACE(REPLACE(@cmd, N'{startHour}', CAST(@startHour AS nvarchar(2))),
               N'{endHour}', CAST(@endHour AS nvarchar(2))), N'{window}', @st + N'-' + @et),
               N'{winMin}', CAST((@endHour - @startHour) * 60 AS nvarchar(5)));
SET @cmd = REPLACE(REPLACE(@cmd, N'{online}',
               CASE WHEN CAST(SERVERPROPERTY('EngineEdition') AS int) = 3 AND @ver >= 15 THEN N'1' ELSE N'0' END),
               N'{shrinkWith}', CASE WHEN @ver >= 16 THEN N'WAIT_AT_LOW_PRIORITY, NO_INFOMSGS' ELSE N'NO_INFOMSGS' END);

IF EXISTS (SELECT 1 FROM msdb.dbo.sysjobactivity a JOIN msdb.dbo.sysjobs j ON j.job_id = a.job_id
           WHERE j.name = @job AND a.session_id = (SELECT MAX(session_id) FROM msdb.dbo.syssessions)
             AND a.start_execution_date IS NOT NULL AND a.stop_execution_date IS NULL)
BEGIN
    RAISERROR(N'Job "%s" is running; stop it first (EXEC msdb.dbo.sp_stop_job N''%s''), then re-run. Nothing changed.', 16, 1, @job, @job);
    RETURN;
END;
DECLARE @owner sysname = SUSER_SNAME(0x01), @id uniqueidentifier, @desc nvarchar(512) = N'Shrink the ' + @db
    + N' data file to used + 15%, moving the tables that block it. Nightly ' + @st + N'-' + @et
    + N' server time until done. Managed by QCI Infrastructure repo (sql/create-reclaim-space-job-customer.sql).';
IF EXISTS (SELECT 1 FROM msdb.dbo.sysjobs WHERE name = @watch) EXEC msdb.dbo.sp_delete_job @job_name = @watch;
IF EXISTS (SELECT 1 FROM msdb.dbo.sysjobs WHERE name = @job) EXEC msdb.dbo.sp_delete_job @job_name = @job;
EXEC msdb.dbo.sp_add_job @job_name = @job, @owner_login_name = @owner, @description = @desc, @job_id = @id OUTPUT;
EXEC msdb.dbo.sp_add_jobstep @job_name = @job, @step_id = 1, @step_name = N'Move blocking tables and shrink',
     @subsystem = N'TSQL', @database_name = @db, @command = @cmd, @on_success_action = 1, @on_fail_action = 2,
     @output_file_name = N'$(ESCAPE_SQUOTE(SQLLOGDIR))\QCI_ReclaimSpace.txt', @flags = 2;
DECLARE @s1 nvarchar(128) = N'Nightly ' + @st, @t1 int = @startHour * 10000,
        @s2 nvarchar(128) = N'Pick up again ' + RIGHT(N'0' + CAST(@restartHour AS nvarchar(2)), 2) + N':00', @t2 int = @restartHour * 10000;
EXEC msdb.dbo.sp_add_jobschedule @job_name = @job, @name = @s1, @freq_type = 4, @freq_interval = 1, @active_start_time = @t1;
IF @restartHour > @startHour
    EXEC msdb.dbo.sp_add_jobschedule @job_name = @job, @name = @s2, @freq_type = 4, @freq_interval = 1, @active_start_time = @t2;
EXEC msdb.dbo.sp_add_jobserver @job_name = @job, @server_name = N'(local)';

-- The shrink session is found by its Agent program name, which contains the job id in hex.
DECLARE @wcmd nvarchar(max) = N'SET NOCOUNT ON;
DECLARE @t time = CAST(GETDATE() AS time);
DECLARE @outside bit = CASE WHEN @t >= ''' + @et + N''' OR @t < ''' + @st + N''' THEN 1 ELSE 0 END;
IF (@outside = 1 OR EXISTS (SELECT 1 FROM sys.dm_exec_requests WHERE command LIKE N''BACKUP%''))
   AND EXISTS (SELECT 1 FROM sys.dm_exec_requests r JOIN sys.dm_exec_sessions s ON s.session_id = r.session_id
               WHERE s.program_name LIKE N''SQLAgent - TSQL JobStep (Job '
    + CONVERT(nvarchar(34), CAST(@id AS binary(16)), 1) + N'%''
                 AND (@outside = 1 OR r.command IN (N''DbccFilesCompact'', N''DbccLOBCompact'', N''DbccSpaceReclaim'')))
BEGIN
    PRINT N''Stopping the reclaim job: running outside its allowed time, or its shrink ran into a backup.'';
    EXEC msdb.dbo.sp_stop_job @job_name = N''' + @job + N''';
END;';
DECLARE @wdesc nvarchar(512) = N'Stops the reclaim-space job when its shrink runs into a backup, or when it runs outside '
    + @st + N'-' + @et + N' server time. Managed by QCI Infrastructure repo (sql/create-reclaim-space-job-customer.sql).';
EXEC msdb.dbo.sp_add_job @job_name = @watch, @owner_login_name = @owner, @description = @wdesc;
EXEC msdb.dbo.sp_add_jobstep @job_name = @watch, @step_id = 1, @step_name = N'Stop an overrunning shrink',
     @subsystem = N'TSQL', @database_name = N'master', @command = @wcmd, @on_success_action = 1, @on_fail_action = 2;
EXEC msdb.dbo.sp_add_jobschedule @job_name = @watch, @name = N'Every 5 minutes, all day',
     @freq_type = 4, @freq_interval = 1, @freq_subday_type = 4, @freq_subday_interval = 5,
     @active_start_time = 000000, @active_end_time = 235959;
EXEC msdb.dbo.sp_add_jobserver @job_name = @watch, @server_name = N'(local)';
SELECT N'Created job "' + @job + N'" (' + @st + N'-' + @et + N' server time) and its watchdog on ' + @@SERVERNAME
     + N' for ' + @db + CASE WHEN (SELECT recovery_model FROM sys.databases WHERE name = @db) <> 3
                             THEN N'. Note: not SIMPLE recovery, so table moves are fully logged and capped at 10 GB each.'
                             ELSE N'' END AS result;
