using DMCShop.Data;
using Microsoft.EntityFrameworkCore;
using Microsoft.AspNetCore.Diagnostics.HealthChecks;
using Microsoft.Extensions.Diagnostics.HealthChecks;

namespace DMCShop.Web;

/// <summary>
/// Dagitim ve izleme icin iki ayri nokta:
///   /health/live   surec ayakta mi. Hicbir bagimliliga dokunmaz, hemen doner.
///   /health/ready  SQL Server'a baglanip katalogdan okuyabiliyor mu. Sure siniri
///                  vardir (3 sn), SQL yanit vermezse beklemez, 503 doner.
/// Readiness yalniz web'in kendi bagimliligini (SQL) sorar. Ollama'yi sormaz:
/// model cold-start'ta saniyelerce yavas olabilir ve bu web'i trafikten
/// cikarmamali. Arama ve yanit uretimi dagitim betigi tarafindan ayrica sinanir.
/// </summary>
public static class HealthEndpoints
{
    public const string ReadyTag = "ready";

    /// <summary>Readiness kontrolunun toplam sure siniri.</summary>
    public static readonly TimeSpan ReadyTimeout = TimeSpan.FromSeconds(5);

    public static IServiceCollection AddDMCShopHealth(this IServiceCollection services)
    {
        services.AddHealthChecks()
            .Add(new HealthCheckRegistration(
                "sql",
                sp => new SqlReadinessCheck(sp.GetRequiredService<IServiceScopeFactory>()),
                failureStatus: HealthStatus.Unhealthy,
                tags: [ReadyTag],
                timeout: ReadyTimeout));
        return services;
    }

    public static IEndpointRouteBuilder MapDMCShopHealth(this IEndpointRouteBuilder app)
    {
        app.MapHealthChecks("/health/live", new HealthCheckOptions { Predicate = _ => false });
        app.MapHealthChecks("/health/ready", new HealthCheckOptions
        {
            Predicate = r => r.Tags.Contains(ReadyTag),
            // Hata ayrintisini (baglanti dizesi parcasi, sunucu adi) dis dunyaya yazma.
            ResponseWriter = (ctx, report) =>
            {
                ctx.Response.ContentType = "text/plain; charset=utf-8";
                return ctx.Response.WriteAsync(report.Status.ToString());
            }
        });
        return app;
    }
}

internal sealed class SqlReadinessCheck(IServiceScopeFactory scopes) : IHealthCheck
{
    // SqlClient, sunucu yanit vermezken (ornegin ag kesintisi, duraklatilmis surec)
    // iptal belirtecine hemen uymayabiliyor. Bu yuzden sure siniri ayrica Task.WhenAny
    // ile uygulanir: is arkada bitmese de yanit sinirda doner.
    private static readonly TimeSpan HardLimit = TimeSpan.FromSeconds(3);

    public async Task<HealthCheckResult> CheckHealthAsync(HealthCheckContext context, CancellationToken cancellationToken = default)
    {
        using var cts = CancellationTokenSource.CreateLinkedTokenSource(cancellationToken);
        cts.CancelAfter(HardLimit);
        var work = ProbeAsync(cts.Token);
        var winner = await Task.WhenAny(work, Task.Delay(HardLimit, cancellationToken));
        if (winner != work)
        {
            cts.Cancel();
            _ = work.ContinueWith(t => _ = t.Exception, TaskContinuationOptions.OnlyOnFaulted);
            return HealthCheckResult.Unhealthy("zaman asimi");
        }
        return await work;
    }

    private async Task<HealthCheckResult> ProbeAsync(CancellationToken ct)
    {
        try
        {
            await using var scope = scopes.CreateAsyncScope();
            var db = scope.ServiceProvider.GetRequiredService<DMCShopDbContext>();
            var conn = db.Database.GetDbConnection();   // baglantiyi context (scope) kapatir
            await conn.OpenAsync(ct);
            await using var cmd = conn.CreateCommand();
            // Yalniz baglanti degil, uygulamanin okudugu semaya erisim de olculur.
            cmd.CommandText = "SELECT CASE WHEN EXISTS (SELECT 1 FROM shop.product) THEN 1 ELSE 0 END";
            cmd.CommandTimeout = 3;
            var ok = Convert.ToInt32(await cmd.ExecuteScalarAsync(ct)) == 1;
            return ok
                ? HealthCheckResult.Healthy()
                : HealthCheckResult.Unhealthy("shop.product bos");
        }
        catch (OperationCanceledException)
        {
            return HealthCheckResult.Unhealthy("zaman asimi");
        }
        catch (Exception ex)
        {
            return HealthCheckResult.Unhealthy(ex.GetType().Name);
        }
    }
}
