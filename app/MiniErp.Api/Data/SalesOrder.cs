namespace MiniErp.Api.Data;

public enum OrderStatus { Open, Invoiced, Cancelled }

public class SalesOrder
{
    public int Id { get; set; }
    public string OrderNumber { get; set; } = "";
    public string CustomerCode { get; set; } = "";
    public DateTime OrderDateUtc { get; set; }
    public OrderStatus Status { get; set; }
    public List<SalesOrderLine> Lines { get; set; } = [];
    // Rename CustomerReference -> CustomerPoNumber by expand/contract.
    // Expand (v3): both columns exist and both are written, so v2 still works if we roll back.
    // Contract (v4): CustomerReference is dropped once no release that reads it can come back.
    public string? CustomerReference { get; set; }
    public string? CustomerPoNumber { get; set; }   // read with CustomerReference as fallback: rows written by v2 after a rollback only have the old one
}

public class SalesOrderLine
{
    public int Id { get; set; }
    public int SalesOrderId { get; set; }
    public int LineNumber { get; set; }
    public int StockItemId { get; set; }
    public StockItem StockItem { get; set; } = null!;
    public int Quantity { get; set; }
    public decimal UnitPrice { get; set; }   // price snapshot at order time
}