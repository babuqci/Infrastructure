/*
  Safe performance settings for DevSQLServer (Jarvis, database QCIDB-Develop). Applied 2026-12-11.
  None of these change query results or app behavior. Re-runnable.

  Server:  cost threshold for parallelism 5 -> 50 (CXPACKET/CXCONSUMER were the top real waits)
           optimize for ad hoc workloads 0 -> 1 (146k single-use plans held 4.1 GB of plan cache)
           backup compression default 0 -> 1, remote admin connections 0 -> 1 (DAC for a hung server)
  DB:      Query Store ON (needed before any compatibility-level change), indirect checkpoint 60 s,
           log autogrowth 10% -> 4096 MB
  tempdb:  data files and log pre-sized to 4096 MB, growth 1024 MB (were 64 MB / 8 MB),
           only if the tempdb drive keeps 60 GB free afterwards.

  Rollback: sp_configure the four options back to 5 / 0 / 0 / 0 + RECONFIGURE;
            ALTER DATABASE [QCIDB-Develop] SET QUERY_STORE = OFF, TARGET_RECOVERY_TIME = 0 SECONDS;
            log FILEGROWTH = 10%. tempdb: DBCC SHRINKFILE per file (or leave; harmless).
*/
SET NOCOUNT ON;
IF ISNULL(CONVERT(sysname, SERVERPROPERTY('MachineName')), N'') <> N'DevSQLServer'
   OR ISNULL(CONVERT(sysname, SERVERPROPERTY('ServerName')), N'') <> N'DevSQLServer'  -- default instance only
   OR SERVERPROPERTY('InstanceName') IS NOT NULL OR DB_ID(N'QCIDB-Develop') IS NULL
    THROW 50000, N'Meant for DevSQLServer (QCIDB-Develop) only; nothing changed.', 1;

EXEC sp_configure 'show advanced options', 1; RECONFIGURE;
EXEC sp_configure 'cost threshold for parallelism', 50;
EXEC sp_configure 'optimize for ad hoc workloads', 1;
EXEC sp_configure 'backup compression default', 1;
EXEC sp_configure 'remote admin connections', 1;
RECONFIGURE;

ALTER DATABASE [QCIDB-Develop] SET QUERY_STORE = ON;
ALTER DATABASE [QCIDB-Develop] SET QUERY_STORE (OPERATION_MODE = READ_WRITE, MAX_STORAGE_SIZE_MB = 2048,
    QUERY_CAPTURE_MODE = AUTO, SIZE_BASED_CLEANUP_MODE = AUTO);
ALTER DATABASE [QCIDB-Develop] SET TARGET_RECOVERY_TIME = 60 SECONDS;

DECLARE @log sysname = (SELECT name FROM sys.master_files WHERE database_id = DB_ID(N'QCIDB-Develop') AND type = 1);
DECLARE @sql nvarchar(max) = N'ALTER DATABASE [QCIDB-Develop] MODIFY FILE (NAME = ' + QUOTENAME(@log) + N', FILEGROWTH = 4096MB);';
EXEC (@sql);

-- tempdb: grow only (never makes a file smaller), and only with 60 GB to spare on its drive.
DECLARE @need bigint, @free bigint;
SELECT @need = SUM(CASE WHEN size / 128 < 4096 THEN 4096 - size / 128 ELSE 0 END) FROM tempdb.sys.database_files;
SELECT @free = MIN(vs.available_bytes) / 1048576
FROM tempdb.sys.database_files f CROSS APPLY sys.dm_os_volume_stats(2, f.file_id) vs;
IF @free - @need >= 61440
BEGIN
    SET @sql = N'';
    SELECT @sql += N'ALTER DATABASE tempdb MODIFY FILE (NAME = ' + QUOTENAME(name)
        + CASE WHEN size / 128 < 4096 THEN N', SIZE = 4096MB' ELSE N'' END + N', FILEGROWTH = 1024MB);' + CHAR(10)
    FROM tempdb.sys.database_files;
    EXEC (@sql);
    PRINT N'tempdb pre-sized (' + CAST(@need AS nvarchar(20)) + N' MB added, ' + CAST(@free - @need AS nvarchar(20)) + N' MB left free).';
END
ELSE PRINT N'tempdb skipped: drive has ' + CAST(@free AS nvarchar(20)) + N' MB free, needs ' + CAST(@need + 61440 AS nvarchar(20)) + N' MB.';
