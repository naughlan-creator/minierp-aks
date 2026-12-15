using System.Globalization;
using System.Text;
using Microsoft.EntityFrameworkCore;
using MiniErp.Api.Data;
using MiniErp.Api.Documents;

namespace MiniErp.Api.Endpoints;

public static class VerifyEndpoints
{
    public static IEndpointRouteBuilder MapVerifyEndpoints(this IEndpointRouteBuilder app)
    {
        app.MapGet("/verify", Verify);
        return app;
    }

    static async Task<IResult> Verify(ErpDbContext db, DocumentStore docs, IConfiguration config, CancellationToken ct)
    {
        // 1. Row counts
        var counts = new
        {
            stockItems = await db.StockItems.CountAsync(ct),
            salesOrders = await db.SalesOrders.CountAsync(ct),
            salesOrderLines = await db.SalesOrderLines.CountAsync(ct),
            invoices = await db.Invoices.CountAsync(ct),
            periodEndRunsCompleted = await db.PeriodEndRuns.CountAsync(r => r.Status == PeriodEndStatus.Completed, ct)
        };

        var ordersByStatus = (await db.SalesOrders
                .GroupBy(o => o.Status)
                .Select(g => new { Status = g.Key, Count = g.Count() })
                .ToListAsync(ct))
            .ToDictionary(x => x.Status.ToString(), x => x.Count);

        // 2. Business invariants
        var stock = await db.StockItems
            .AsNoTracking()
            .OrderBy(s => s.Sku)
            .Select(s => new
            {
                s.Sku,
                s.QtyOnHand,
                s.QtyAllocated,
                OpenDemand = db.SalesOrders
                    .Where(o => o.Status == OrderStatus.Open)
                    .SelectMany(o => o.Lines)
                    .Where(l => l.StockItemId == s.Id)
                    .Sum(l => (int?)l.Quantity) ?? 0
            })
            .ToListAsync(ct);

        var violations = new List<string>();
        foreach (var s in stock)
        {
            if (s.QtyOnHand < 0)
                violations.Add($"{s.Sku}: negative on-hand ({s.QtyOnHand})");
            if (s.QtyAllocated > s.QtyOnHand)
                violations.Add($"{s.Sku}: allocated {s.QtyAllocated} exceeds on-hand {s.QtyOnHand}");
            if (s.QtyAllocated != s.OpenDemand)
                violations.Add($"{s.Sku}: allocated {s.QtyAllocated} but open orders need {s.OpenDemand}");
        }

        var invoicedWithoutInvoice = await db.SalesOrders.CountAsync(
            o => o.Status == OrderStatus.Invoiced && !db.Invoices.Any(i => i.SalesOrderId == o.Id), ct);
        if (invoicedWithoutInvoice > 0)
            violations.Add($"{invoicedWithoutInvoice} order(s) marked Invoiced with no invoice row");

        // 3. Documents: every DB reference has a matching file; every file is referenced
        var expected = new Dictionary<string, string>(StringComparer.Ordinal);   // relative path -> sha256
        foreach (var i in await db.Invoices.AsNoTracking()
                     .Select(i => new { i.DocumentPath, i.DocumentSha256 }).ToListAsync(ct))
            expected[i.DocumentPath] = i.DocumentSha256;
        foreach (var r in await db.PeriodEndRuns.AsNoTracking()
                     .Where(r => r.Status == PeriodEndStatus.Completed)
                     .Select(r => new { r.ExportPath, r.ExportSha256 }).ToListAsync(ct))
            expected[r.ExportPath!] = r.ExportSha256!;

        var missing = new List<string>();
        var hashMismatch = new List<string>();
        foreach (var (path, sha) in expected.OrderBy(e => e.Key, StringComparer.Ordinal))
        {
            var full = docs.FullPath(path);
            if (!File.Exists(full)) { missing.Add(path); continue; }
            var actual = DocumentStore.Sha256(await File.ReadAllBytesAsync(full, ct));
            if (actual != sha) hashMismatch.Add(path);
        }

        var tenantRoot = docs.FullPath("");
        var orphans = Directory.Exists(tenantRoot)
            ? Directory.EnumerateFiles(tenantRoot, "*", SearchOption.AllDirectories)
                .Select(f => Path.GetRelativePath(tenantRoot, f).Replace('\\', '/'))
                .Where(p => !p.StartsWith(".health/", StringComparison.Ordinal))
                .Where(p => !expected.ContainsKey(p))   // only files the database doesn't reference
                .OrderBy(p => p, StringComparer.Ordinal)
                .ToList()
            : [];

        // 4. Fingerprint: one hash over the business data, in a fixed order
        var sb = new StringBuilder();
        foreach (var s in stock)
            sb.Append(CultureInfo.InvariantCulture, $"S|{s.Sku}|{s.QtyOnHand}|{s.QtyAllocated}\n");

        var orders = await db.SalesOrders
            .AsNoTracking()
            .OrderBy(o => o.OrderNumber)
            .Select(o => new
            {
                o.OrderNumber, o.CustomerCode, o.Status,
                Lines = o.Lines.Count,
                Value = o.Lines.Sum(l => l.Quantity * l.UnitPrice)
            })
            .ToListAsync(ct);
        foreach (var o in orders)
            sb.Append(CultureInfo.InvariantCulture, $"O|{o.OrderNumber}|{o.CustomerCode}|{o.Status}|{o.Lines}|{o.Value:0.00}\n");

        foreach (var (path, sha) in expected.OrderBy(e => e.Key, StringComparer.Ordinal))
            sb.Append($"D|{path}|{sha}\n");

        var fingerprint = DocumentStore.Sha256(Encoding.UTF8.GetBytes(sb.ToString()));

        // Orphans are reported but don't fail the check: they're the "acceptable" failure from step 4.
        var ok = violations.Count == 0 && missing.Count == 0 && hashMismatch.Count == 0;

        return Results.Ok(new
        {
            tenant = config["Tenant:Id"] ?? "local",
            checkedUtc = DateTime.UtcNow,
            ok,
            fingerprint,
            counts,
            ordersByStatus,
            invariantViolations = violations,
            documents = new { expected = expected.Count, missing, hashMismatch, orphans }
        });
    }
}