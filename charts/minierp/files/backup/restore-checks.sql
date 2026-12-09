SET NOCOUNT ON;
-- Row counts, for the job log (and evidence).
SELECT 'StockItems' AS [table], COUNT(*) AS [rows] FROM dbo.StockItems
UNION ALL SELECT 'SalesOrders',     COUNT(*) FROM dbo.SalesOrders
UNION ALL SELECT 'SalesOrderLines', COUNT(*) FROM dbo.SalesOrderLines
UNION ALL SELECT 'Invoices',        COUNT(*) FROM dbo.Invoices
UNION ALL SELECT 'PeriodEndRuns',   COUNT(*) FROM dbo.PeriodEndRuns;

-- The same business invariants as /verify.
DECLARE @violations int =
    (SELECT COUNT(*) FROM dbo.StockItems s
     WHERE s.QtyOnHand < 0
        OR s.QtyAllocated > s.QtyOnHand
        OR s.QtyAllocated <> ISNULL((SELECT SUM(l.Quantity)
                                     FROM dbo.SalesOrderLines l
                                     JOIN dbo.SalesOrders o ON o.Id = l.SalesOrderId
                                     WHERE o.Status = 'Open' AND l.StockItemId = s.Id), 0))
  + (SELECT COUNT(*) FROM dbo.SalesOrders o
     WHERE o.Status = 'Invoiced'
       AND NOT EXISTS (SELECT 1 FROM dbo.Invoices i WHERE i.SalesOrderId = o.Id));

IF (SELECT COUNT(*) FROM dbo.StockItems) = 0
    RAISERROR('Restored database has no stock items: empty backup or wrong database', 16, 1);

IF @violations > 0
    RAISERROR('Restored database has %d invariant violation(s)', 16, 1, @violations);
ELSE
    PRINT 'Invariants OK';