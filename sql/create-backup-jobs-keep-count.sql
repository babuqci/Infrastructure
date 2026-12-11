/*
  Create (or replace) one SQL Agent job "QCI - Backup <db>" per database in @targets.

  Each job, daily:
    1. Full backup of <db> to <dir><db>_yyyyMMdd_HHmmss.bak (COMPRESSION, CHECKSUM), then
       RESTORE VERIFYONLY. If this fails, the job stops and nothing is deleted. Targets with a
       `certThumb` are also encrypted (AES_256) with the master certificate of that thumbprint,
       whose private key must be protected by the master or service key, and which must not be
       expired; otherwise that job is not created.
    2. Keeps the newest @keepCount full backups of <db> in <dir> and deletes the rest. Only
       files named <db>_yyyyMMdd_HHmmss.bak that msdb history ALSO records as (non copy-only)
       full backups of <db> are counted or deleted, newest by backup_finish_date; any other
       file in the folder is left alone. If more than @keepCount such files remain (e.g. msdb
       history was purged), the step fails so the job shows up as failed. Runs as the SQL
       Server service (xp_delete_file), which owns the .bak files it wrote.

  Targets are chosen by @@SERVERNAME: GRQCISQL01 (QCIDB, QCIDB_BETGRW), LammesSQLServer
  (qcidb), LammesPlayerSQL (QCIDBDMZ, lammes, lammesdev) and QCILegalSQL (QCIDB, encrypted), all on K:. Add a branch below to use it on another server.
  Safe to re-run: it drops and recreates the jobs. Run as sysadmin.
*/
SET NOCOUNT ON;
DECLARE @keepCount int = 5;
DECLARE @targets TABLE (id int IDENTITY, db sysname, dir nvarchar(260), runAt int, certThumb varbinary(32) NULL);
-- dir: trailing \, runAt: HHMMSS server time, certThumb: encrypt with this master certificate
IF @@SERVERNAME = N'GRQCISQL01'
    INSERT @targets (db, dir, runAt) VALUES
        (N'QCIDB',        N'K:\MSSQL\Backup\QCIDB\',        10000),  -- 01:00
        (N'QCIDB_BETGRW', N'K:\MSSQL\Backup\QCIDB_BETGRW\', 13000);  -- 01:30
ELSE IF @@SERVERNAME = N'LammesSQLServer'
    INSERT @targets (db, dir, runAt) VALUES
        (N'qcidb', N'K:\MSSQL\Backup\QCIDB\', 13000);  -- 01:30, after the 01:00 LAMS_239_qcidb_backup table export
ELSE IF @@SERVERNAME = N'LammesPlayerSQL'
    INSERT @targets (db, dir, runAt) VALUES
        (N'QCIDBDMZ',  N'K:\MSSQL\Backup\QCIDBDMZ\',  13000),  -- 01:30
        (N'lammes',    N'K:\MSSQL\Backup\LAMMES\',    13500),  -- 01:35
        (N'lammesdev', N'K:\MSSQL\Backup\LAMMESDEV\', 14000);  -- 01:40
ELSE IF @@SERVERNAME = N'QCILegalSQL'
    -- TDE database whose weekly backups (K:\MSSQL\QCIDB_weekly, Sundays 11:00) are encrypted with
    -- this certificate (QCI_BackupCert, per msdb history 2026-11-28..12-06): encrypt these too.
    INSERT @targets (db, dir, runAt, certThumb) VALUES
        (N'QCIDB', N'K:\MSSQL\Backup\QCIDB\', 90000, 0x82D9CEC073745578A61D25B7626ADB44E373E64E);  -- 09:00 UTC = 01:00 Pacific
IF NOT EXISTS (SELECT 1 FROM @targets)
BEGIN
    RAISERROR(N'No backup targets defined for server %s; nothing created.', 16, 1, @@SERVERNAME);
    RETURN;
END;

DECLARE @backupTmpl nvarchar(max) = N'
DECLARE @file nvarchar(400) = N''{dir}{db}_'' + FORMAT(SYSDATETIME(), ''yyyyMMdd_HHmmss'') + N''.bak'';
BACKUP DATABASE {qdb} TO DISK = @file WITH COMPRESSION, CHECKSUM, INIT, STATS = 10{enc};
RESTORE VERIFYONLY FROM DISK = @file WITH CHECKSUM;';

DECLARE @trimTmpl nvarchar(max) = N'
DECLARE @db sysname = N''{db}'', @dir nvarchar(260) = N''{dir}'', @keep int = {keep};
IF @keep < 1 BEGIN RAISERROR(N''keep must be at least 1; nothing deleted.'', 16, 1); RETURN; END;
-- Only backups SQL Server itself recorded (msdb history) are counted or deleted, ordered by when
-- they finished, so files dropped into the folder by hand can never push real backups out.
-- Second gate: the file name must also be one step 1 writes (<db>_yyyyMMdd_HHmmss.bak).
DECLARE @pattern nvarchar(400) = REPLACE(REPLACE(@db, N''['', N''[[]''), N''_'', N''[_]'')
    + N''[_][0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9][_][0-9][0-9][0-9][0-9][0-9][0-9].bak'';
DECLARE @files TABLE (name nvarchar(260), depth int, isFile int);
INSERT @files EXEC master.sys.xp_dirtree @dir, 1, 1;
DELETE @files WHERE isFile = 0 OR name NOT LIKE @pattern;
DECLARE @onDisk TABLE (path nvarchar(260) PRIMARY KEY, finished datetime);
INSERT @onDisk (path, finished)
SELECT @dir + f.name, MAX(b.backup_finish_date)
FROM msdb.dbo.backupset b JOIN msdb.dbo.backupmediafamily m ON m.media_set_id = b.media_set_id
JOIN @files f ON (@dir + f.name) COLLATE Latin1_General_CI_AS = m.physical_device_name COLLATE Latin1_General_CI_AS
WHERE b.database_name = @db AND b.type = ''D'' AND b.is_copy_only = 0
GROUP BY f.name;
DECLARE @path nvarchar(260);
DECLARE c CURSOR LOCAL FAST_FORWARD FOR
    SELECT path FROM @onDisk ORDER BY finished DESC OFFSET @keep ROWS;  -- skip the newest @keep
OPEN c; FETCH NEXT FROM c INTO @path;
WHILE @@FETCH_STATUS = 0
BEGIN
    PRINT N''Deleting '' + @path;
    EXEC master.sys.xp_delete_file 0, @path;
    FETCH NEXT FROM c INTO @path;
END;
CLOSE c; DEALLOCATE c;
-- Fail loudly if more backups are left than kept (e.g. msdb history was purged), instead of
-- silently letting old files pile up.
DECLARE @left int;
DELETE @files;
INSERT @files EXEC master.sys.xp_dirtree @dir, 1, 1;
SELECT @left = COUNT(*) FROM @files WHERE isFile = 1 AND name LIKE @pattern;
IF @left > @keep
    RAISERROR(N''%d backups of %s remain in %s (keep %d): some are missing from msdb history; delete by hand.'',
              16, 1, @left, @db, @dir, @keep);';

DECLARE @owner sysname = SUSER_SNAME(0x01);  -- sa (works even if the sa login is disabled)
DECLARE @i int = 1, @n int = (SELECT MAX(id) FROM @targets);
DECLARE @db sysname, @dir nvarchar(260), @runAt int, @thumb varbinary(32), @cert sysname, @enc nvarchar(max),
        @job sysname, @cmd nvarchar(max), @trim nvarchar(max), @desc nvarchar(512);

WHILE @i <= @n
BEGIN
    SELECT @db = db, @dir = dir, @runAt = runAt, @thumb = certThumb FROM @targets WHERE id = @i;
    SET @job = N'QCI - Backup ' + @db;
    SELECT @cert = NULL, @enc = N'';
    IF @thumb IS NOT NULL
    BEGIN
        SELECT @cert = c.name FROM master.sys.certificates c
        WHERE c.thumbprint = @thumb
          AND c.pvt_key_encryption_type IN ('MK', 'SK')  -- private key BACKUP can open (not password-only or none)
          AND c.expiry_date > GETUTCDATE();
        SET @enc = N', ENCRYPTION (ALGORITHM = AES_256, SERVER CERTIFICATE = ' + QUOTENAME(@cert) + N')';  -- NULL if no cert
    END;

    IF DB_ID(@db) IS NULL
        RAISERROR(N'Database %s not found on this server; job not created.', 16, 1, @db);
    ELSE IF @thumb IS NOT NULL AND (@cert IS NULL OR @enc IS NULL)
        RAISERROR(N'Backup certificate for %s not found in master (or its private key is not usable by BACKUP, or it expired); job not created.', 16, 1, @db);
    ELSE
    BEGIN
        EXEC master.sys.xp_create_subdir @dir;

        SET @cmd  = REPLACE(REPLACE(REPLACE(REPLACE(@backupTmpl, N'{dir}', REPLACE(@dir, N'''', N'''''')),
                            N'{db}', REPLACE(@db, N'''', N'''''')), N'{qdb}', QUOTENAME(@db)), N'{enc}', @enc);
        IF @cmd IS NULL OR (@thumb IS NOT NULL AND CHARINDEX(N'ENCRYPTION (', @cmd) = 0)
        BEGIN
            RAISERROR(N'Could not build the backup step for %s; nothing created.', 16, 1, @db);
            RETURN;
        END;
        SET @trim = REPLACE(REPLACE(REPLACE(@trimTmpl, N'{dir}', REPLACE(@dir, N'''', N'''''')),
                            N'{db}', REPLACE(@db, N'''', N'''''')), N'{keep}', CAST(@keepCount AS nvarchar(5)));
        SET @desc = N'Daily full backup to ' + @dir + CASE WHEN @thumb IS NOT NULL THEN N' (encrypted with ' + @cert + N')' ELSE N'' END
                  + N', keep newest ' + CAST(@keepCount AS nvarchar(5))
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

        PRINT N'Created job "' + @job + N'" -> ' + @dir + CASE WHEN @thumb IS NOT NULL THEN N' encrypted with ' + @cert ELSE N'' END;
    END;
    SET @i += 1;
END;
