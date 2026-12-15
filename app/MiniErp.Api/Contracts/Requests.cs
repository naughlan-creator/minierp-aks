namespace MiniErp.Api.Contracts;

public record CreateStockItemRequest(string Sku, string Description, decimal UnitPrice, int QtyOnHand);
public record CreateOrderLineRequest(string Sku, int Quantity);
public record CreateOrderRequest(string CustomerCode, List<CreateOrderLineRequest> Lines,
                                 string? CustomerReference = null, string? CustomerPoNumber = null);