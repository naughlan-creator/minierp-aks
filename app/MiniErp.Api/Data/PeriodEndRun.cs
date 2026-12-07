namespace MiniErp.Api.Data;

public enum PeriodEndStatus { Running, Completed, Failed }

public class PeriodEndRun
{
    public int Id { get; set; }
    public DateOnly PeriodDate { get; set; }
    public PeriodEndStatus Status { get; set; }
    public DateTime StartedUtc { get; set; }
    public DateTime? CompletedUtc { get; set; }
    public int InvoiceCount { get; set; }
    public decimal InvoiceTotal { get; set; }
    public string? ExportPath { get; set; }
    public string? ExportSha256 { get; set; }
    public string? Error { get; set; }
}