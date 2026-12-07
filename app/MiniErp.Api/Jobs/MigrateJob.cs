using Microsoft.EntityFrameworkCore;
using MiniErp.Api.Data;

namespace MiniErp.Api.Jobs;

public static class MigrateJob
{
    public static async Task<int> RunAsync(IServiceProvider services, ILogger log, string tenantId)
    {
        try
        {
            using var scope = services.CreateScope();
            var db = scope.ServiceProvider.GetRequiredService<ErpDbContext>();
            log.LogInformation("Applying migrations for tenant {Tenant}", tenantId);
            await db.Database.MigrateAsync();
            log.LogInformation("Migrations complete");
            return 0;
        }
        catch (Exception ex)
        {
            log.LogError(ex, "Migration failed for tenant {Tenant}", tenantId);
            return 1;
        }
    }
}