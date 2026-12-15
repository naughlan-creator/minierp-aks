-- Rehearsal 2: put MiniErp back to the pre-upgrade backup. Run in sql-0 with sqlcmd -b,
-- so an error stops the script (breakage-log: errors in one multi-statement batch don't stop it).
-- $(BACKUP): full URL of the pre-upgrade .bak. The SAS credential for the container already exists.
USE master;
GO
ALTER DATABASE [MiniErp] SET SINGLE_USER WITH ROLLBACK IMMEDIATE;   -- drop every connection
GO
RESTORE DATABASE [MiniErp] FROM URL = N'$(BACKUP)' WITH REPLACE, CHECKSUM, STATS = 25;
GO
ALTER DATABASE [MiniErp] SET MULTI_USER;   -- no-op if the backup was already multi-user; safe either way
GO
SELECT TOP (1) MigrationId FROM [MiniErp].dbo.__EFMigrationsHistory ORDER BY MigrationId DESC;
GO