SET NOCOUNT ON;
-- Taken by the Helm pre-upgrade hook, before migrations run. The file name carries the release
-- revision being installed, so a rollback knows which backup belongs to which upgrade.
-- COPY_ONLY: doesn't become the base for the nightly/15-minute chain, so routine backups are unaffected.
BACKUP DATABASE [$(DB)]
    TO URL = N'$(BACKUP_URL)/pre-upgrade/$(DB)_r$(REVISION)_$(TS).bak'
    WITH COPY_ONLY, COMPRESSION, CHECKSUM, STATS = 25,
         MAXTRANSFERSIZE = 4194304, BLOCKSIZE = 65536;

RESTORE VERIFYONLY
    FROM URL = N'$(BACKUP_URL)/pre-upgrade/$(DB)_r$(REVISION)_$(TS).bak'
    WITH CHECKSUM;