using Microsoft.EntityFrameworkCore;

namespace MiniErp.Api.Data;

public class ErpDbContext(DbContextOptions<ErpDbContext> options) : DbContext(options)
{
    public DbSet<StockItem> StockItems => Set<StockItem>();
    public DbSet<SalesOrder> SalesOrders => Set<SalesOrder>();
    public DbSet<SalesOrderLine> SalesOrderLines => Set<SalesOrderLine>();
    public DbSet<Invoice> Invoices => Set<Invoice>();
    public DbSet<PeriodEndRun> PeriodEndRuns => Set<PeriodEndRun>();

    protected override void OnModelCreating(ModelBuilder b)
    {
        b.HasSequence<int>("OrderNumbers").StartsAt(1).IncrementsBy(1);
        b.HasSequence<int>("InvoiceNumbers").StartsAt(1).IncrementsBy(1);
        b.Entity<StockItem>(e =>
        {
            e.HasIndex(x => x.Sku).IsUnique();
            e.Property(x => x.Sku).HasMaxLength(30);
            e.Property(x => x.Description).HasMaxLength(100);
            e.Property(x => x.UnitPrice).HasPrecision(18, 2);
            e.Property(x => x.RowVersion).IsRowVersion();
        });

        b.Entity<SalesOrder>(e =>
        {
            e.HasIndex(x => x.OrderNumber).IsUnique();
            e.Property(x => x.OrderNumber).HasMaxLength(20);
            e.Property(x => x.CustomerCode).HasMaxLength(20);
            e.Property(x => x.Status).HasConversion<string>().HasMaxLength(20);
            e.Property(x => x.CustomerReference).HasMaxLength(35);
            e.Property(x => x.CustomerPoNumber).HasMaxLength(35);
        });

        b.Entity<SalesOrderLine>(e =>
        {
            e.Property(x => x.UnitPrice).HasPrecision(18, 2);
            e.HasIndex(x => new { x.SalesOrderId, x.LineNumber }).IsUnique();
            e.HasOne(x => x.StockItem).WithMany().OnDelete(DeleteBehavior.Restrict);
        });
        
        b.Entity<Invoice>(e =>
        {
            e.HasIndex(x => x.InvoiceNumber).IsUnique();
            e.HasIndex(x => x.SalesOrderId).IsUnique();   // one invoice per order, enforced by the DB
            e.Property(x => x.InvoiceNumber).HasMaxLength(20);
            e.Property(x => x.Total).HasPrecision(18, 2);
            e.Property(x => x.DocumentPath).HasMaxLength(260);
            e.Property(x => x.DocumentSha256).HasMaxLength(64);
            e.HasOne(x => x.SalesOrder).WithMany().OnDelete(DeleteBehavior.Restrict);
        });

        b.Entity<PeriodEndRun>(e =>
        {
            e.Property(x => x.Status).HasConversion<string>().HasMaxLength(20);
            e.Property(x => x.InvoiceTotal).HasPrecision(18, 2);
            e.Property(x => x.ExportPath).HasMaxLength(260);
            e.Property(x => x.ExportSha256).HasMaxLength(64);
            e.Property(x => x.Error).HasMaxLength(1000);
            // At most one *completed* run per day; failed attempts can pile up.
            e.HasIndex(x => x.PeriodDate).IsUnique().HasFilter("[Status] = 'Completed'");
        });
    }
}