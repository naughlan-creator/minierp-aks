using Microsoft.EntityFrameworkCore;
using MiniErp.Api.Contracts;
using MiniErp.Api.Data;

namespace MiniErp.Api.Endpoints;

public static class OrderEndpoints
{
    public static IEndpointRouteBuilder MapOrderEndpoints(this IEndpointRouteBuilder app)
    {
        var group = app.MapGroup("/orders");
        group.MapPost("/", CreateOrder);
        group.MapGet("/{orderNumber}", GetOrder);
        group.MapPost("/{orderNumber}/cancel", CancelOrder);
        return app;
    }

    static async Task<IResult> CreateOrder(CreateOrderRequest req, ErpDbContext db)
    {
        if (string.IsNullOrWhiteSpace(req.CustomerCode) || req.Lines is null || req.Lines.Count == 0)
            return Results.BadRequest(new { error = "CustomerCode and at least one line are required." });
        if (req.Lines.Any(l => string.IsNullOrWhiteSpace(l.Sku) || l.Quantity <= 0))
            return Results.BadRequest(new { error = "Each line needs a Sku and a positive quantity." });

        var po = req.CustomerPoNumber ?? req.CustomerReference;   // new name wins; old name still accepted
        var customerPo = string.IsNullOrWhiteSpace(po) ? null : po.Trim();
        if (customerPo is { Length: > 35 })
            return Results.BadRequest(new { error = "CustomerPoNumber can be at most 35 characters." });

        // Merge duplicate SKUs so each item is allocated once.
        var wanted = req.Lines
            .GroupBy(l => l.Sku.Trim().ToUpperInvariant())
            .ToDictionary(g => g.Key, g => g.Sum(l => l.Quantity));
        var skus = wanted.Keys.ToList();

        var items = await db.StockItems
            .Where(s => skus.Contains(s.Sku))
            .ToDictionaryAsync(s => s.Sku);

        var missing = skus.Except(items.Keys).ToList();
        if (missing.Count > 0)
            return Results.BadRequest(new { error = "Unknown SKUs", skus = missing });

        var shortages = wanted
            .Select(w => new { sku = w.Key, requested = w.Value,
                               free = items[w.Key].QtyOnHand - items[w.Key].QtyAllocated })
            .Where(x => x.free < x.requested)
            .ToList();
        if (shortages.Count > 0)
            return Results.Conflict(new { error = "Insufficient free stock", shortages });

        // NEXT VALUE FOR can't be wrapped in a subquery, so don't compose (no SingleAsync on the query).
        var next = (await db.Database
            .SqlQuery<int>($"SELECT NEXT VALUE FOR dbo.OrderNumbers AS [Value]")
            .ToListAsync()).Single();

        var order = new SalesOrder
        {
            OrderNumber = $"SO{next:D6}",
            CustomerCode = req.CustomerCode.Trim().ToUpperInvariant(),
            CustomerReference = customerPo,   // expand: write both until the contract release
            CustomerPoNumber = customerPo,
            OrderDateUtc = DateTime.UtcNow,
            Status = OrderStatus.Open
        };

        var lineNo = 1;
        foreach (var (sku, qty) in wanted)
        {
            var item = items[sku];
            item.QtyAllocated += qty;
            order.Lines.Add(new SalesOrderLine
            {
                LineNumber = lineNo++,
                StockItem = item,
                Quantity = qty,
                UnitPrice = item.UnitPrice   // price snapshot
            });
        }

        db.SalesOrders.Add(order);

        try
        {
            await db.SaveChangesAsync();   // one SaveChanges = one transaction
        }
        catch (DbUpdateConcurrencyException)
        {
            // Another request changed one of these stock rows since we read it.
            return Results.Conflict(new { error = "Stock changed while the order was being placed. Please retry." });
        }

        return Results.Created($"/orders/{order.OrderNumber}", new { order.OrderNumber, lines = order.Lines.Count });
    }

    static async Task<IResult> GetOrder(string orderNumber, ErpDbContext db)
    {
        var order = await db.SalesOrders
            .AsNoTracking()
            .Where(o => o.OrderNumber == orderNumber)
            .Select(o => new
            {
                o.OrderNumber,
                o.CustomerCode,
                CustomerPoNumber = o.CustomerPoNumber ?? o.CustomerReference,
                CustomerReference = o.CustomerPoNumber ?? o.CustomerReference,   // old field name, for v2-era clients
                o.OrderDateUtc,
                o.Status,
                Lines = o.Lines.OrderBy(l => l.LineNumber).Select(l => new
                {
                    l.LineNumber, l.StockItem.Sku, l.Quantity, l.UnitPrice,
                    LineTotal = l.Quantity * l.UnitPrice
                }),
                Total = o.Lines.Sum(l => l.Quantity * l.UnitPrice)
            })
            .SingleOrDefaultAsync();

        return order is null ? Results.NotFound() : Results.Ok(order);
    }

    static async Task<IResult> CancelOrder(string orderNumber, ErpDbContext db)
    {
        var order = await db.SalesOrders
            .Include(o => o.Lines).ThenInclude(l => l.StockItem)
            .SingleOrDefaultAsync(o => o.OrderNumber == orderNumber);

        if (order is null) return Results.NotFound();
        if (order.Status != OrderStatus.Open)
            return Results.Conflict(new { error = $"Only open orders can be cancelled (status: {order.Status})." });

        foreach (var line in order.Lines)
            line.StockItem.QtyAllocated -= line.Quantity;
        order.Status = OrderStatus.Cancelled;

        try
        {
            await db.SaveChangesAsync();
        }
        catch (DbUpdateConcurrencyException)
        {
            return Results.Conflict(new { error = "Order or stock changed concurrently. Please retry." });
        }

        return Results.Ok(new { order.OrderNumber, order.Status });
    }
}