/*
  Exports every user certificate in master, with its private key, so encrypted (TDE or
  WITH ENCRYPTION) backups can be restored on another server. Written for QCILegalSQL.

  Run as sysadmin in SSMS, on the server itself:
    1. Set @pwd to a new password (16+ characters) and save it in a password manager.
       Do not save this file with the password in it.
    2. Run. Every row should say "OK". Each certificate gives a .cer and a .pvk file in @dir.
    3. Copy both files off the server. Keep them apart from the backups.

  Each export is checked by loading the files into tempdb with the password, comparing
  thumbprints, then dropping that copy. The certificates in master are not changed.
  The SQL Server service account needs write access to @dir.

  To restore elsewhere, in master on the new server (create a master key first if none):
    CREATE CERTIFICATE [<name>] FROM FILE = '<file>.cer'
      WITH PRIVATE KEY (FILE = '<file>.pvk', DECRYPTION BY PASSWORD = '<password>');
*/
USE master;
SET NOCOUNT ON;
DECLARE @pwd nvarchar(128) = N'PUT-NEW-PASSWORD-HERE';
DECLARE @dir nvarchar(200) = N'K:\MSSQL\CertExport\';

IF @pwd LIKE N'PUT-%' OR LEN(@pwd) < 16
BEGIN RAISERROR(N'Set @pwd to a new password of at least 16 characters.', 16, 1); RETURN; END;
IF IS_SRVROLEMEMBER('sysadmin') <> 1
BEGIN RAISERROR(N'Run this as sysadmin.', 16, 1); RETURN; END;

DECLARE @p nvarchar(300) = REPLACE(@pwd, N'''', N'''''');
DECLARE @stamp nvarchar(20) = FORMAT(SYSDATETIME(), 'yyyyMMdd_HHmmss');
DECLARE @name sysname, @thumb varbinary(32), @key char(2), @base nvarchar(500), @sql nvarchar(max), @res nvarchar(2000);
DECLARE @r table (certificate sysname, used_for_tde bit, used_for_backups bit, files nvarchar(500), result nvarchar(2000));

DECLARE c CURSOR LOCAL STATIC FOR
    SELECT name, thumbprint, pvt_key_encryption_type FROM sys.certificates WHERE name NOT LIKE N'##%';
OPEN c;
FETCH NEXT FROM c INTO @name, @thumb, @key;
WHILE @@FETCH_STATUS = 0
BEGIN
    SET @base = REPLACE(@dir + @@SERVERNAME + N'_' + @name + N'_' + @stamp, N'''', N'''''');
    IF @key <> 'MK'
        SET @res = N'NOT EXPORTED: private key is missing or has its own password (' + @key + N')';
    ELSE
    BEGIN TRY
        SET @sql = N'BACKUP CERTIFICATE ' + QUOTENAME(@name) + N' TO FILE = N''' + @base + N'.cer'''
            + N' WITH PRIVATE KEY (FILE = N''' + @base + N'.pvk'', ENCRYPTION BY PASSWORD = N''' + @p + N''');';
        EXEC (@sql);
        SET @sql = N'CREATE CERTIFICATE qci_export_check FROM FILE = N''' + @base + N'.cer'''
            + N' WITH PRIVATE KEY (FILE = N''' + @base + N'.pvk'', DECRYPTION BY PASSWORD = N''' + @p
            + N''', ENCRYPTION BY PASSWORD = N''' + @p + N''');';
        EXEC tempdb.sys.sp_executesql @sql;
        SET @res = CASE WHEN EXISTS (SELECT 1 FROM tempdb.sys.certificates
                                     WHERE name = N'qci_export_check' AND thumbprint = @thumb)
                        THEN N'OK: exported and checked' ELSE N'FAILED: exported files do not match' END;
    END TRY
    BEGIN CATCH
        SET @res = N'FAILED: ' + ERROR_MESSAGE();
    END CATCH;
    IF EXISTS (SELECT 1 FROM tempdb.sys.certificates WHERE name = N'qci_export_check')
        EXEC tempdb.sys.sp_executesql N'DROP CERTIFICATE qci_export_check;';
    INSERT @r SELECT @name,
        CASE WHEN EXISTS (SELECT 1 FROM sys.dm_database_encryption_keys WHERE encryptor_thumbprint = @thumb) THEN 1 ELSE 0 END,
        CASE WHEN EXISTS (SELECT 1 FROM msdb.dbo.backupset WHERE encryptor_thumbprint = @thumb) THEN 1 ELSE 0 END,
        @base + N'.cer / .pvk', @res;
    FETCH NEXT FROM c INTO @name, @thumb, @key;
END;
CLOSE c; DEALLOCATE c;

SELECT * FROM @r ORDER BY certificate;
-- Any row here is a TDE database whose certificate is not in the list above.
SELECT DB_NAME(k.database_id) AS tde_database_without_certificate, k.encryptor_type
FROM sys.dm_database_encryption_keys k
WHERE k.database_id <> 2 AND NOT EXISTS (SELECT 1 FROM sys.certificates s WHERE s.thumbprint = k.encryptor_thumbprint);
