namespace MiniErp.Api.Data;

public class StockItem
{
    public int Id { get; set; }
    public string Sku { get; set; } = "";
    public string Description { get; set; } = "";
    public decimal UnitPrice { get; set; }
    public int QtyOnHand { get; set; }
    public int QtyAllocated { get; set; }      // reserved by open orders
    public byte[] RowVersion { get; set; } = []; // optimistic concurrency
}