using Microsoft.Data.SqlClient;
using Microsoft.EntityFrameworkCore;
using Microsoft.Extensions.Diagnostics.HealthChecks;
using MiniErp.Api.Data;

namespace MiniErp.Api.Health;

public class DatabaseHealthCheck(IConfiguration config, ErpDbContext db) : IHealthCheck
{
    public async Task<HealthCheckResult> CheckHealthAsync(HealthCheckContext context, CancellationToken ct = default)
    {
        // Newest migration compiled into this build. No database call needed.
        var expected = db.Database.GetMigrations().LastOrDefault();

        // Own connection, short timeouts, no EF retry: a probe must fail fast.
        var csb = new SqlConnectionStringBuilder(config.GetConnectionString("Erp")) { ConnectTimeout = 3 };
        try
        {
            await using var conn = new SqlConnection(csb.ConnectionString);
            await conn.OpenAsync(ct);

            await using var cmd = conn.CreateCommand();
            cmd.CommandTimeout = 3;
            cmd.CommandText = "SELECT COUNT(*) FROM __EFMigrationsHistory WHERE MigrationId = @id";
            cmd.Parameters.AddWithValue("@id", (object?)expected ?? DBNull.Value);
            var found = (int)(await cmd.ExecuteScalarAsync(ct))!;

            // "At least" my schema, not "exactly": newer schema is fine, so app rollbacks work.
            return found > 0
                ? HealthCheckResult.Healthy($"Schema includes {expected}")
                : HealthCheckResult.Unhealthy($"Database reachable but missing migration {expected}");
        }
        catch (SqlException ex) when (ex.Number == 208)   // invalid object name: no history table yet
        {
            return HealthCheckResult.Unhealthy("Database reachable but schema not created (migrations never ran)", ex);
        }
        catch (Exception ex)
        {
            return HealthCheckResult.Unhealthy("Database unreachable", ex);
        }
    }
}