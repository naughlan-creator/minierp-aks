namespace MiniErp.Api.Data;

public class Invoice
{
    public int Id { get; set; }
    public string InvoiceNumber { get; set; } = "";
    public int SalesOrderId { get; set; }
    public SalesOrder SalesOrder { get; set; } = null!;
    public DateTime InvoiceDateUtc { get; set; }
    public decimal Total { get; set; }
    public string DocumentPath { get; set; } = "";    // relative to the tenant's document root
    public string DocumentSha256 { get; set; } = "";  // for restore verification
}