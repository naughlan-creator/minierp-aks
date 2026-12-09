SET NOCOUNT ON;
-- No log chain yet (new database, or just switched to FULL): BACKUP LOG would fail with Msg 4214.
-- Start the chain with a full backup instead of failing every 15 minutes until tonight.
IF (SELECT last_log_backup_lsn FROM sys.database_recovery_status WHERE database_id = DB_ID(N'$(DB)')) IS NULL
BEGIN
    PRINT 'WARNING: no log chain; taking a full backup first';
    IF (SELECT recovery_model_desc FROM sys.databases WHERE name = N'$(DB)') <> 'FULL'
        ALTER DATABASE [$(DB)] SET RECOVERY FULL;
    BACKUP DATABASE [$(DB)]
        TO URL = N'$(BACKUP_URL)/full/$(DB)_$(TS).bak'
        WITH COMPRESSION, CHECKSUM, MAXTRANSFERSIZE = 4194304, BLOCKSIZE = 65536;
    RETURN;
END

BACKUP LOG [$(DB)]
    TO URL = N'$(BACKUP_URL)/log/$(DB)_$(TS).trn'
    WITH COMPRESSION, CHECKSUM, MAXTRANSFERSIZE = 4194304, BLOCKSIZE = 65536;