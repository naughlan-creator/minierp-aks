using Microsoft.EntityFrameworkCore;
using MiniErp.Api.Data;
using System.Text.Json.Serialization;
using MiniErp.Api.Endpoints;
using MiniErp.Api.Documents;
using MiniErp.Api.Jobs;
using Microsoft.AspNetCore.Diagnostics.HealthChecks;
using MiniErp.Api.Health;

var builder = WebApplication.CreateBuilder(args);

var tenantId = builder.Configuration["Tenant:Id"] ?? "local";

builder.Services.AddDbContext<ErpDbContext>(o =>
    o.UseSqlServer(
        builder.Configuration.GetConnectionString("Erp"),
        sql => sql.EnableRetryOnFailure()));

// Enums serialise as "Open" rather than 0.
builder.Services.ConfigureHttpJsonOptions(o =>
    o.SerializerOptions.Converters.Add(new JsonStringEnumConverter()));

builder.Services.AddSingleton<DocumentStore>();

builder.Services.AddHealthChecks()
    .AddCheck<DatabaseHealthCheck>("database", tags: ["ready"], timeout: TimeSpan.FromSeconds(5))
    .AddCheck<DocumentsHealthCheck>("documents", tags: ["ready"], timeout: TimeSpan.FromSeconds(5));

var app = builder.Build();

// One image, several modes. The first non-flag argument picks the mode; default is the web API.
var mode = args.FirstOrDefault(a => !a.StartsWith('-')) ?? "web";
switch (mode)
{
    case "migrate":
        return await MigrateJob.RunAsync(app.Services, app.Logger, tenantId);
    case "period-end":
        return await PeriodEndJob.RunAsync(app.Services, app.Configuration, app.Logger);
    case "web":
        break;
    default:
        app.Logger.LogError("Unknown mode {Mode}", mode);
        return 2;
}

app.MapGet("/", () => new { app = "MiniErp", tenant = tenantId });
// Liveness: runs no checks. If we can answer, we're alive.
app.MapHealthChecks("/healthz", new HealthCheckOptions
{
    Predicate = _ => false,
    ResponseWriter = HealthResponse.WriteAsync
});

// Readiness: dependencies we need to serve traffic. 200 if healthy, 503 if not.
app.MapHealthChecks("/readyz", new HealthCheckOptions
{
    Predicate = c => c.Tags.Contains("ready"),
    ResponseWriter = HealthResponse.WriteAsync
});

app.MapStockEndpoints();
app.MapOrderEndpoints();
app.MapInvoiceEndpoints();
app.MapVerifyEndpoints();

await app.RunAsync();
return 0;