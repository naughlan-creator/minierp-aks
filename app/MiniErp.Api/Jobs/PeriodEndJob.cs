using System.Globalization;
using System.Runtime.InteropServices;
using System.Text;
using Microsoft.EntityFrameworkCore;
using MiniErp.Api.Data;
using MiniErp.Api.Documents;

namespace MiniErp.Api.Jobs;

public static class PeriodEndJob
{
    public static async Task<int> RunAsync(IServiceProvider services, IConfiguration config, ILogger log)
    {
        // Kubernetes sends SIGTERM before killing a pod. Turn it into a cancellation we can react to.
        using var cts = new CancellationTokenSource();
        using var sigterm = PosixSignalRegistration.Create(PosixSignal.SIGTERM, ctx =>
        {
            ctx.Cancel = true;   // don't exit immediately; let us record the failure first
            log.LogWarning("SIGTERM received, cancelling period-end");
            cts.Cancel();
        });
        var ct = cts.Token;

        var periodDate = config["date"] is { } s
            ? DateOnly.ParseExact(s, "yyyy-MM-dd", CultureInfo.InvariantCulture)
            : DateOnly.FromDateTime(DateTime.UtcNow).AddDays(-1);   // default: yesterday (UTC)
        var delaySeconds = config.GetValue("delaySeconds", 0);      // test hook only

        using var scope = services.CreateScope();
        var db = scope.ServiceProvider.GetRequiredService<ErpDbContext>();
        var docs = scope.ServiceProvider.GetRequiredService<DocumentStore>();

        // One SQL session for the whole run: the app lock lives exactly as long as this connection.
        await db.Database.OpenConnectionAsync(ct);
        var lockResult = (await db.Database.SqlQuery<int>($"""
            DECLARE @r int;
            EXEC @r = sp_getapplock @Resource = N'period-end', @LockMode = 'Exclusive',
                                    @LockOwner = 'Session', @LockTimeout = 0;
            SELECT @r AS [Value];
            """).ToListAsync(ct)).Single();

        if (lockResult < 0)
        {
            log.LogWarning("Another period-end run holds the lock; exiting without doing anything");
            return 0;
        }

        // We hold the lock, so any 'Running' row is a run that died without finishing.
        var abandoned = await db.PeriodEndRuns
            .Where(r => r.Status == PeriodEndStatus.Running)
            .ExecuteUpdateAsync(u => u
                .SetProperty(r => r.Status, PeriodEndStatus.Failed)
                .SetProperty(r => r.Error, "Abandoned: process died without finishing"), ct);
        if (abandoned > 0)
            log.LogWarning("Marked {Count} abandoned run(s) as Failed", abandoned);

        if (await db.PeriodEndRuns.AnyAsync(
                r => r.PeriodDate == periodDate && r.Status == PeriodEndStatus.Completed, ct))
        {
            log.LogInformation("Period {Date} already completed; nothing to do", periodDate);
            return 0;
        }

        var run = new PeriodEndRun
        {
            PeriodDate = periodDate,
            Status = PeriodEndStatus.Running,
            StartedUtc = DateTime.UtcNow
        };
        db.PeriodEndRuns.Add(run);
        await db.SaveChangesAsync(ct);
        log.LogInformation("Period-end {Date} started (run {RunId})", periodDate, run.Id);

        try
        {
            var from = periodDate.ToDateTime(TimeOnly.MinValue, DateTimeKind.Utc);
            var to = from.AddDays(1);

            var invoices = await db.Invoices
                .AsNoTracking()
                .Where(i => i.InvoiceDateUtc >= from && i.InvoiceDateUtc < to)
                .OrderBy(i => i.InvoiceNumber)
                .Select(i => new
                {
                    i.InvoiceNumber, i.SalesOrder.OrderNumber, i.SalesOrder.CustomerCode,
                    i.InvoiceDateUtc, i.Total
                })
                .ToListAsync(ct);

            if (delaySeconds > 0)
            {
                log.LogInformation("Test delay: sleeping {Seconds}s", delaySeconds);
                await Task.Delay(TimeSpan.FromSeconds(delaySeconds), ct);
            }

            var csv = new StringBuilder("InvoiceNumber,OrderNumber,CustomerCode,InvoiceDateUtc,Total\n");
            foreach (var i in invoices)
                csv.Append(CultureInfo.InvariantCulture,
                    $"{i.InvoiceNumber},{i.OrderNumber},{i.CustomerCode},{i.InvoiceDateUtc:yyyy-MM-ddTHH:mm:ssZ},{i.Total:0.00}\n");

            var bytes = Encoding.UTF8.GetBytes(csv.ToString());
            var path = $"exports/period-end/{periodDate:yyyy-MM-dd}.csv";
            await docs.WriteAsync(path, bytes, ct);

            run.Status = PeriodEndStatus.Completed;
            run.CompletedUtc = DateTime.UtcNow;
            run.InvoiceCount = invoices.Count;
            run.InvoiceTotal = invoices.Sum(i => i.Total);
            run.ExportPath = path;
            run.ExportSha256 = DocumentStore.Sha256(bytes);
            await db.SaveChangesAsync(CancellationToken.None);

            log.LogInformation("Period-end {Date} completed: {Count} invoices, total {Total}",
                periodDate, run.InvoiceCount, run.InvoiceTotal);
            return 0;
        }
        catch (Exception ex)
        {
            run.Status = PeriodEndStatus.Failed;
            run.CompletedUtc = DateTime.UtcNow;
            run.Error = ex is OperationCanceledException
                ? "Cancelled (SIGTERM)"
                : ex.Message[..Math.Min(ex.Message.Length, 1000)];
            await db.SaveChangesAsync(CancellationToken.None);   // record it even though we were cancelled
            log.LogError(ex, "Period-end {Date} failed", periodDate);
            return 1;
        }
    }
}