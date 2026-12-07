using System.Text;
using Microsoft.EntityFrameworkCore;
using MiniErp.Api.Data;
using MiniErp.Api.Documents;

namespace MiniErp.Api.Endpoints;

public static class InvoiceEndpoints
{
    public static IEndpointRouteBuilder MapInvoiceEndpoints(this IEndpointRouteBuilder app)
    {
        app.MapPost("/orders/{orderNumber}/invoice", InvoiceOrder);
        app.MapGet("/invoices/{invoiceNumber}/document", GetInvoiceDocument);
        return app;
    }

    static async Task<IResult> InvoiceOrder(string orderNumber, ErpDbContext db, DocumentStore docs)
    {
        var strategy = db.Database.CreateExecutionStrategy();
        try
        {
            return await strategy.ExecuteAsync(async () =>
            {
                db.ChangeTracker.Clear();   // a retry must start from fresh data, not a failed attempt's leftovers
                await using var tx = await db.Database.BeginTransactionAsync();

                var order = await db.SalesOrders
                    .Include(o => o.Lines).ThenInclude(l => l.StockItem)
                    .SingleOrDefaultAsync(o => o.OrderNumber == orderNumber);

                if (order is null) return Results.NotFound();
                if (order.Status != OrderStatus.Open)
                    return Results.Conflict(new { error = $"Only open orders can be invoiced (status: {order.Status})." });

                // Ship the goods: stock leaves the building, allocation is released.
                foreach (var line in order.Lines)
                {
                    line.StockItem.QtyOnHand -= line.Quantity;
                    line.StockItem.QtyAllocated -= line.Quantity;
                }
                order.Status = OrderStatus.Invoiced;

                var next = (await db.Database
                    .SqlQuery<int>($"SELECT NEXT VALUE FOR dbo.InvoiceNumbers AS [Value]")
                    .ToListAsync()).Single();

                var invoice = new Invoice
                {
                    InvoiceNumber = $"INV{next:D6}",
                    SalesOrder = order,
                    InvoiceDateUtc = DateTime.UtcNow,
                    Total = order.Lines.Sum(l => l.Quantity * l.UnitPrice)
                };
                invoice.DocumentPath = $"invoices/{invoice.InvoiceDateUtc:yyyy}/{invoice.InvoiceNumber}.txt";

                var content = Encoding.UTF8.GetBytes(RenderInvoice(order, invoice));
                invoice.DocumentSha256 = DocumentStore.Sha256(content);
                db.Invoices.Add(invoice);

                await db.SaveChangesAsync();                       // 1. DB changes (not yet committed)
                await docs.WriteAsync(invoice.DocumentPath, content); // 2. document on disk
                await tx.CommitAsync();                            // 3. commit

                return Results.Created($"/invoices/{invoice.InvoiceNumber}/document",
                    new { invoice.InvoiceNumber, order.OrderNumber, invoice.Total });
            });
        }
        catch (DbUpdateConcurrencyException)
        {
            return Results.Conflict(new { error = "Order or stock changed concurrently. Please retry." });
        }
        catch (Exception ex) when (ex is IOException or UnauthorizedAccessException)
        {
            // Transaction is disposed without commit -> rolled back. Nothing was invoiced.
            return Results.Problem($"Invoice document could not be written; nothing was invoiced. ({ex.Message})",
                                   statusCode: 503);
        }
    }

    static async Task<IResult> GetInvoiceDocument(string invoiceNumber, ErpDbContext db, DocumentStore docs)
    {
        var inv = await db.Invoices.AsNoTracking()
            .SingleOrDefaultAsync(i => i.InvoiceNumber == invoiceNumber);
        if (inv is null) return Results.NotFound();

        var full = docs.FullPath(inv.DocumentPath);
        return File.Exists(full)
            ? Results.File(full, "text/plain")
            : Results.Problem($"Document missing on disk: {inv.DocumentPath}", statusCode: 500);
    }

    static string RenderInvoice(SalesOrder order, Invoice inv)
    {
        var sb = new StringBuilder();
        sb.AppendLine($"INVOICE  {inv.InvoiceNumber}");
        sb.AppendLine($"Date:     {inv.InvoiceDateUtc:yyyy-MM-dd HH:mm} UTC");
        sb.AppendLine($"Order:    {order.OrderNumber}");
        sb.AppendLine($"Customer: {order.CustomerCode}");
        sb.AppendLine();
        sb.AppendLine($"{"Line",-5}{"SKU",-12}{"Qty",8}{"Price",12}{"Total",12}");
        foreach (var l in order.Lines.OrderBy(l => l.LineNumber))
            sb.AppendLine($"{l.LineNumber,-5}{l.StockItem.Sku,-12}{l.Quantity,8}{l.UnitPrice,12:N2}{l.Quantity * l.UnitPrice,12:N2}");
        sb.AppendLine();
        sb.AppendLine($"{"TOTAL",-37}{inv.Total,12:N2}");
        return sb.ToString();
    }
}