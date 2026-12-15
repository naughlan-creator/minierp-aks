SET NOCOUNT ON;
-- One line per file: FULL|<url> first, then LOG|<url> in the order they must be restored.
WITH lastfull AS (
    SELECT TOP (1) b.last_lsn, b.backup_finish_date, m.physical_device_name
    FROM msdb.dbo.backupset b
    JOIN msdb.dbo.backupmediafamily m ON m.media_set_id = b.media_set_id
    WHERE b.database_name = N'$(DB)'
      AND b.type = 'D'
      AND b.is_copy_only = 0           -- pre-upgrade backups aren't part of the routine chain
      AND m.physical_device_name LIKE N'$(BACKUP_URL)/%'
    ORDER BY b.backup_finish_date DESC
)
SELECT line FROM (
    SELECT 0 AS seq, f.backup_finish_date AS finished, N'FULL|' + f.physical_device_name AS line
    FROM lastfull f
    UNION ALL
    SELECT 1, b.backup_finish_date, N'LOG|' + m.physical_device_name
    FROM msdb.dbo.backupset b
    JOIN msdb.dbo.backupmediafamily m ON m.media_set_id = b.media_set_id
    CROSS JOIN lastfull f
    WHERE b.database_name = N'$(DB)'
      AND b.type = 'L'
      AND m.physical_device_name LIKE N'$(BACKUP_URL)/%'
      AND b.last_lsn > f.last_lsn          -- only logs taken after that full backup
) x
ORDER BY seq, finished;