using System.Globalization;
using System.Threading.RateLimiting;
using Microsoft.AspNetCore.RateLimiting;
using Microsoft.AspNetCore.Http.Timeouts;
using Microsoft.Extensions.Options;

namespace DMCShop.Web;

/// <summary>
/// Workshop API'lerinin (/api/retrieve, /api/rank-of, /api/rag/ask) girdi araliklari,
/// sure ve eszamanlilik butceleri. Sinirlar burada, tek yerde.
///
///   q          1..500 karakter (bosluklar kirpilir)
///   k          retrieve ve rank-of icin 1..50, rag/ask icin 1..10 (varsayilan 5)
///   pool       retrieve: 0 (otomatik) ya da k..5000. rank-of: 1..1000 (varsayilan 200)
///   mode       hybrid (varsayilan) ya da vector
///   productId  1 ve ustu
///
/// Gecersiz girdi 400 + application/problem+json doner, servise hic gidilmez.
/// Butce asilirsa: sure 504, eszamanlilik/kuyruk 429 (Retry-After ile).
/// Istemci baglantiyi keserse ya da sure dolarsa iptal belirteci SQL komutuna ve
/// model saglayicisina ulasir.
/// </summary>
public static class ApiLimits
{
    public const int MaxQueryLength = 500;
    public const int DefaultTopK = 5;
    public const int MaxTopK = 50;
    public const int MaxRagTopK = 10;
    public const int MaxRetrievePool = 5000;
    public const int DefaultRankPool = 200;
    public const int MaxRankPool = 1000;
}

/// <summary>"Api" yapilandirma bolumu. Varsayilanlar 8 GB'lik demo VM'e gore (bkz. docs).</summary>
public sealed class ApiBudgetOptions
{
    public const string SectionName = "Api";

    /// <summary>/api/retrieve ve /api/rank-of toplam sure siniri. Ollama soguk model yuklemesi ~18 sn olculdu.</summary>
    public int SearchTimeoutSeconds { get; set; } = 30;

    /// <summary>/api/rag/ask toplam sure siniri. Ollama sohbet istemcisinin 120 sn zaman asiminin altinda.</summary>
    public int RagTimeoutSeconds { get; set; } = 100;

    /// <summary>Ayni anda calisan arama istegi sayisi (SQL + embedding).</summary>
    public int SearchConcurrency { get; set; } = 8;
    public int SearchQueue { get; set; } = 8;

    /// <summary>Ayni anda calisan rag istegi sayisi. Ollama CPU'da tek model calistiriyor, fazlasi kuyrukta bekler.</summary>
    public int RagConcurrency { get; set; } = 2;
    public int RagQueue { get; set; } = 2;
}

public static class ApiContract
{
    public const string SearchPolicy = "arama";
    public const string RagPolicy = "rag";

    public static IServiceCollection AddDMCShopApiContract(this IServiceCollection services, IConfiguration config)
    {
        services.Configure<ApiBudgetOptions>(config.GetSection(ApiBudgetOptions.SectionName));

        // Ayarlar IOptions uzerinden gec okunur: testler ve ortam degiskenleri host
        // kurulduktan sonra da gecerli olur.
        services.AddOptions<RequestTimeoutOptions>().Configure<IOptions<ApiBudgetOptions>>((o, b) =>
        {
            o.AddPolicy(SearchPolicy, TimeSpan.FromSeconds(Math.Max(1, b.Value.SearchTimeoutSeconds)));
            o.AddPolicy(RagPolicy, TimeSpan.FromSeconds(Math.Max(1, b.Value.RagTimeoutSeconds)));
        });
        services.AddRequestTimeouts();

        services.AddOptions<RateLimiterOptions>().Configure<IOptions<ApiBudgetOptions>>((o, b) =>
        {
            o.RejectionStatusCode = StatusCodes.Status429TooManyRequests;
            o.AddConcurrencyLimiter(SearchPolicy, c =>
            {
                c.PermitLimit = Math.Max(1, b.Value.SearchConcurrency);
                c.QueueLimit = Math.Max(0, b.Value.SearchQueue);
                c.QueueProcessingOrder = QueueProcessingOrder.OldestFirst;
            });
            o.AddConcurrencyLimiter(RagPolicy, c =>
            {
                c.PermitLimit = Math.Max(1, b.Value.RagConcurrency);
                c.QueueLimit = Math.Max(0, b.Value.RagQueue);
                c.QueueProcessingOrder = QueueProcessingOrder.OldestFirst;
            });
            o.OnRejected = async (ctx, ct) =>
            {
                ctx.HttpContext.Response.Headers.RetryAfter = "5";
                ctx.HttpContext.Response.StatusCode = StatusCodes.Status429TooManyRequests;
                await ctx.HttpContext.Response.WriteAsJsonAsync(new
                {
                    title = "Cok fazla es zamanli istek",
                    status = 429,
                    detail = "Bu uc ayni anda sinirli sayida istek isliyor, biraz sonra tekrar deneyin."
                }, ct);
            };
        });
        services.AddRateLimiter(_ => { });
        return services;
    }

    /// <summary>
    /// Sure butcesi dolunca ya da istemci kopunca SqlClient bazen OperationCanceledException
    /// yerine SqlException ("Operation cancelled by user") firlatiyor. Bu durumda:
    ///   - butce doldu: 504 + application/problem+json (govde yazilmazsa /not-found HTML sayfasi doner)
    ///   - istemci kopmus: iptal olarak yeniden firlatilir, yanit yazilmaz
    /// </summary>
    public static async ValueTask<object?> IptalFiltresi(EndpointFilterInvocationContext ctx, EndpointFilterDelegate next)
    {
        try
        {
            return await next(ctx);
        }
        catch (Exception ex) when (ctx.HttpContext.RequestAborted.IsCancellationRequested)
        {
            var sure = ctx.HttpContext.Features.Get<IHttpRequestTimeoutFeature>();
            if (sure?.RequestTimeoutToken.IsCancellationRequested == true)
            {
                return Results.Problem(
                    title: "Sure butcesi asildi",
                    detail: "Istek izin verilen sure icinde tamamlanamadi, SQL ve model cagrilari iptal edildi.",
                    statusCode: StatusCodes.Status504GatewayTimeout);
            }
            if (ex is OperationCanceledException) throw;
            throw new OperationCanceledException("Istemci istegi iptal etti.", ex, ctx.HttpContext.RequestAborted);
        }
    }

    // ---- girdi dogrulama -------------------------------------------------------

    /// <summary>Sorgu metnini dogrular, kirpilmis halini dondurur.</summary>
    public static string? ValidateQuery(string? q, IDictionary<string, string[]> errors)
    {
        var trimmed = q?.Trim();
        if (string.IsNullOrEmpty(trimmed))
        {
            errors["q"] = ["q zorunlu ve bos olamaz."];
            return null;
        }
        if (trimmed.Length > ApiLimits.MaxQueryLength)
        {
            errors["q"] = [$"q en fazla {ApiLimits.MaxQueryLength} karakter olabilir (gelen: {trimmed.Length})."];
            return null;
        }
        return trimmed;
    }

    /// <summary>Tam sayi parametresi: yoksa varsayilan, sayi degilse ya da aralik disindaysa hata.</summary>
    public static int? ValidateInt(string name, string? raw, int min, int max, int @default, IDictionary<string, string[]> errors)
    {
        if (string.IsNullOrWhiteSpace(raw)) return @default;
        if (!int.TryParse(raw, NumberStyles.Integer, CultureInfo.InvariantCulture, out var value))
        {
            errors[name] = [$"{name} tam sayi olmali (gelen: '{Truncate(raw)}')."];
            return null;
        }
        if (value < min || value > max)
        {
            errors[name] = [$"{name} {min} ile {max} arasinda olmali (gelen: {value})."];
            return null;
        }
        return value;
    }

    public static string? ValidateMode(string? raw, IDictionary<string, string[]> errors)
    {
        if (string.IsNullOrWhiteSpace(raw)) return "hybrid";
        var m = raw.Trim().ToLowerInvariant();
        if (m is "hybrid" or "vector") return m;
        errors["mode"] = [$"mode 'hybrid' ya da 'vector' olmali (gelen: '{Truncate(raw)}')."];
        return null;
    }

    private static string Truncate(string s) => s.Length <= 40 ? s : s[..40] + "...";
}
