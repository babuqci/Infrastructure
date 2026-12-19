/*
  Let NT AUTHORITY\SYSTEM back up QCIDBDMZ on StockyardsAppServer\SQLEXPRESS, so the scheduled
  task "QCI - Backup QCIDBDMZ" (scripts/backup-express-db.ps1) can run. Express has no SQL Agent.

  Grants db_backupoperator in QCIDBDMZ only: no other database, no server role.
  Run once as sysadmin (e.g. sa) on StockyardsAppServer\SQLEXPRESS. Safe to re-run.
  Undo: USE [QCIDBDMZ]; ALTER ROLE db_backupoperator DROP MEMBER [NT AUTHORITY\SYSTEM];
*/
SET NOCOUNT ON;
IF SUSER_ID(N'NT AUTHORITY\SYSTEM') IS NULL
    CREATE LOGIN [NT AUTHORITY\SYSTEM] FROM WINDOWS;
GO
USE [QCIDBDMZ];
IF USER_ID(N'NT AUTHORITY\SYSTEM') IS NULL
    CREATE USER [NT AUTHORITY\SYSTEM] FOR LOGIN [NT AUTHORITY\SYSTEM];
ALTER ROLE db_backupoperator ADD MEMBER [NT AUTHORITY\SYSTEM];
SELECT IS_ROLEMEMBER(N'db_backupoperator', N'NT AUTHORITY\SYSTEM') AS system_is_backup_operator;  -- expect 1
