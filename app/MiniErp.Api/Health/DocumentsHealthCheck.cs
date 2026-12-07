using Microsoft.Extensions.Diagnostics.HealthChecks;
using MiniErp.Api.Documents;

namespace MiniErp.Api.Health;

public class DocumentsHealthCheck(DocumentStore docs) : IHealthCheck
{
    public async Task<HealthCheckResult> CheckHealthAsync(HealthCheckContext context, CancellationToken ct = default)
    {
        // Write and delete a real file: catches unmounted, read-only, full or wrongly-owned volumes.
        var probe = docs.FullPath($".health/probe-{Guid.NewGuid():N}");
        try
        {
            Directory.CreateDirectory(Path.GetDirectoryName(probe)!);
            await File.WriteAllTextAsync(probe, DateTime.UtcNow.ToString("O"), ct);
            File.Delete(probe);
            return HealthCheckResult.Healthy("Document store writable");
        }
        catch (Exception ex)
        {
            return HealthCheckResult.Unhealthy("Document store not writable", ex);
        }
    }
}