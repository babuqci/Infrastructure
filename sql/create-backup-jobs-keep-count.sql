/*
  Create (or replace) one SQL Agent job "QCI - Backup <db>" per database in @targets.

  Each job, daily:
    1. Full backup of <db> to <dir><db>_yyyyMMdd_HHmmss.bak (COMPRESSION, CHECKSUM), then
       RESTORE VERIFYONLY. If this fails, the job stops and nothing is deleted.
    2. Keeps the newest @keepCount backups in <dir> and deletes the rest. Only files named
       <db>_yyyyMMdd_HHmmss.bak (made by step 1) are counted or deleted; anything else in
       the folder is left alone. Runs as the SQL Server service (xp_delete_file), which
       owns the .bak files it wrote.

  Written for GRQCISQL01 (QCIDB, QCIDB_BETGRW on K:). Set @targets before running elsewhere.
  Safe to re-run: it drops and recreates the jobs. Run as sysadmin.
*/
SET NOCOUNT ON;
DECLARE @keepCount int = 5;
DECLARE @targets TABLE (id int IDENTITY, db sysname, dir nvarchar(260), runAt int);  -- dir: trailing \, runAt: HHMMSS server time
INSERT @targets (db, dir, runAt) VALUES
    (N'QCIDB',        N'K:\MSSQL\Backup\QCIDB\',        10000),  -- 01:00
    (N'QCIDB_BETGRW', N'K:\MSSQL\Backup\QCIDB_BETGRW\', 13000);  -- 01:30

DECLARE @backupTmpl nvarchar(max) = N'
DECLARE @file nvarchar(400) = N''{dir}{db}_'' + FORMAT(SYSDATETIME(), ''yyyyMMdd_HHmmss'') + N''.bak'';
BACKUP DATABASE {qdb} TO DISK = @file WITH COMPRESSION, CHECKSUM, INIT, STATS = 10;
RESTORE VERIFYONLY FROM DISK = @file WITH CHECKSUM;';

DECLARE @trimTmpl nvarchar(max) = N'
DECLARE @db sysname = N''{db}'', @dir nvarchar(260) = N''{dir}'', @keep int = {keep};
DECLARE @files TABLE (name nvarchar(260), depth int, isFile int);
INSERT @files EXEC master.sys.xp_dirtree @dir, 1, 1;
DECLARE @pattern nvarchar(400) = REPLACE(@db, N''_'', N''[_]'')
    + N''[_][0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9][_][0-9][0-9][0-9][0-9][0-9][0-9].bak'';
DECLARE @old TABLE (name nvarchar(260));
INSERT @old SELECT name FROM @files WHERE isFile = 1 AND name LIKE @pattern
    ORDER BY name DESC OFFSET @keep ROWS;  -- timestamp in the name: newest first
DECLARE @name nvarchar(260), @path nvarchar(520);
DECLARE c CURSOR LOCAL FAST_FORWARD FOR SELECT name FROM @old ORDER BY name;
OPEN c; FETCH NEXT FROM c INTO @name;
WHILE @@FETCH_STATUS = 0
BEGIN
    SET @path = @dir + @name;
    PRINT N''Deleting '' + @path;
    EXEC master.sys.xp_delete_file 0, @path;
    FETCH NEXT FROM c INTO @name;
END;
CLOSE c; DEALLOCATE c;';

DECLARE @owner sysname = SUSER_SNAME(0x01);  -- sa (works even if the sa login is disabled)
DECLARE @i int = 1, @n int = (SELECT MAX(id) FROM @targets);
DECLARE @db sysname, @dir nvarchar(260), @runAt int, @job sysname, @cmd nvarchar(max), @trim nvarchar(max), @desc nvarchar(512);

WHILE @i <= @n
BEGIN
    SELECT @db = db, @dir = dir, @runAt = runAt FROM @targets WHERE id = @i;
    SET @job = N'QCI - Backup ' + @db;

    IF DB_ID(@db) IS NULL
        RAISERROR(N'Database %s not found on this server; job not created.', 16, 1, @db);
    ELSE
    BEGIN
        EXEC master.sys.xp_create_subdir @dir;

        SET @cmd  = REPLACE(REPLACE(REPLACE(@backupTmpl, N'{dir}', REPLACE(@dir, N'''', N'''''')),
                            N'{db}', REPLACE(@db, N'''', N'''''')), N'{qdb}', QUOTENAME(@db));
        SET @trim = REPLACE(REPLACE(REPLACE(@trimTmpl, N'{dir}', REPLACE(@dir, N'''', N'''''')),
                            N'{db}', REPLACE(@db, N'''', N'''''')), N'{keep}', CAST(@keepCount AS nvarchar(5)));
        SET @desc = N'Daily full backup to ' + @dir + N', keep newest ' + CAST(@keepCount AS nvarchar(5))
                  + N'. Managed by QCI Infrastructure repo (sql/create-backup-jobs-keep-count.sql).';

        IF EXISTS (SELECT 1 FROM msdb.dbo.sysjobs WHERE name = @job)
            EXEC msdb.dbo.sp_delete_job @job_name = @job;

        EXEC msdb.dbo.sp_add_job @job_name = @job, @owner_login_name = @owner, @description = @desc;

        EXEC msdb.dbo.sp_add_jobstep @job_name = @job, @step_id = 1, @step_name = N'Backup and verify',
             @subsystem = N'TSQL', @database_name = N'master', @command = @cmd,
             @on_success_action = 3,  -- go to next step (trim)
             @on_fail_action = 2;     -- quit reporting failure: nothing is deleted

        EXEC msdb.dbo.sp_add_jobstep @job_name = @job, @step_id = 2, @step_name = N'Keep newest backups, delete the rest',
             @subsystem = N'TSQL', @database_name = N'master', @command = @trim,
             @on_success_action = 1, @on_fail_action = 2;

        EXEC msdb.dbo.sp_add_jobschedule @job_name = @job, @name = N'Daily',
             @freq_type = 4, @freq_interval = 1, @active_start_time = @runAt;

        EXEC msdb.dbo.sp_add_jobserver @job_name = @job, @server_name = N'(local)';

        PRINT N'Created job "' + @job + N'" -> ' + @dir;
    END;
    SET @i += 1;
END;
