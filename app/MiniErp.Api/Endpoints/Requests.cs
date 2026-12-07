using Microsoft.EntityFrameworkCore;
using MiniErp.Api.Contracts;
using MiniErp.Api.Data;

namespace MiniErp.Api.Endpoints;

public static class StockEndpoints
{
    public static IEndpointRouteBuilder MapStockEndpoints(this IEndpointRouteBuilder app)
    {
        var group = app.MapGroup("/stock");

        group.MapGet("/", async (ErpDbContext db) =>
            await db.StockItems
                .AsNoTracking()
                .OrderBy(s => s.Sku)
                .Select(s => new { s.Sku, s.Description, s.UnitPrice, s.QtyOnHand, s.QtyAllocated,
                                   Free = s.QtyOnHand - s.QtyAllocated })
                .ToListAsync());

        group.MapPost("/", async (CreateStockItemRequest req, ErpDbContext db) =>
        {
            if (string.IsNullOrWhiteSpace(req.Sku) || req.UnitPrice < 0 || req.QtyOnHand < 0)
                return Results.BadRequest(new { error = "Sku is required; price and quantity must be >= 0." });

            var sku = req.Sku.Trim().ToUpperInvariant();
            if (await db.StockItems.AnyAsync(s => s.Sku == sku))
                return Results.Conflict(new { error = $"SKU {sku} already exists." });

            var item = new StockItem
            {
                Sku = sku,
                Description = req.Description,
                UnitPrice = req.UnitPrice,
                QtyOnHand = req.QtyOnHand
            };
            db.StockItems.Add(item);
            await db.SaveChangesAsync();

            return Results.Created($"/stock/{sku}", new { item.Sku, item.QtyOnHand });
        });

        return app;
    }
}