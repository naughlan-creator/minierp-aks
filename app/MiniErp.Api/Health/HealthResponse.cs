using Microsoft.Extensions.Diagnostics.HealthChecks;

namespace MiniErp.Api.Health;

public static class HealthResponse
{
    public static Task WriteAsync(HttpContext ctx, HealthReport report) =>
        ctx.Response.WriteAsJsonAsync(new
        {
            status = report.Status.ToString(),
            totalMs = Math.Round(report.TotalDuration.TotalMilliseconds),
            checks = report.Entries.ToDictionary(e => e.Key, e => new
            {
                status = e.Value.Status.ToString(),
                description = e.Value.Description,
                ms = Math.Round(e.Value.Duration.TotalMilliseconds),
                error = e.Value.Exception?.Message
            })
        });
}