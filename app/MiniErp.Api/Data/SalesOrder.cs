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
    public string? CustomerReference { get; set; }   // the customer's own PO number (v2); null on older orders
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