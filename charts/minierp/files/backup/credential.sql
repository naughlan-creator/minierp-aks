-- $(BACKUP_URL) and $(BACKUP_SAS) are sqlcmd variables, filled from environment variables.
-- SQL Server picks the credential whose name matches the start of the backup URL.
SET NOCOUNT ON;
IF EXISTS (SELECT 1 FROM sys.credentials WHERE name = N'$(BACKUP_URL)')
    ALTER CREDENTIAL [$(BACKUP_URL)] WITH IDENTITY = 'SHARED ACCESS SIGNATURE', SECRET = '$(BACKUP_SAS)';
ELSE
    CREATE CREDENTIAL [$(BACKUP_URL)] WITH IDENTITY = 'SHARED ACCESS SIGNATURE', SECRET = '$(BACKUP_SAS)';