SET NOCOUNT ON;
-- Fails (sqlcmd -b turns RAISERROR into a non-zero exit) until the database is ONLINE.
-- After a restart SQL accepts logins before recovery has finished, so "can connect" isn't enough.
-- DATABASEPROPERTYEX returns NULL if the database doesn't exist yet: treat that as not ready.
IF ISNULL(CONVERT(nvarchar(60), DATABASEPROPERTYEX(N'$(DB)', 'Status')), N'') <> N'ONLINE'
    RAISERROR('Database $(DB) is not online yet', 16, 1);