SET NOCOUNT ON;
-- Log backups (and point-in-time restore) need the FULL recovery model.
IF (SELECT recovery_model_desc FROM sys.databases WHERE name = N'$(DB)') <> 'FULL'
    ALTER DATABASE [$(DB)] SET RECOVERY FULL;

BACKUP DATABASE [$(DB)]
    TO URL = N'$(BACKUP_URL)/full/$(DB)_$(TS).bak'
    WITH COMPRESSION, CHECKSUM, STATS = 25,
         MAXTRANSFERSIZE = 4194304, BLOCKSIZE = 65536;   -- recommended for block blobs

-- Prove the file is readable and its checksums are valid (doesn't restore anything).
RESTORE VERIFYONLY
    FROM URL = N'$(BACKUP_URL)/full/$(DB)_$(TS).bak'
    WITH CHECKSUM;