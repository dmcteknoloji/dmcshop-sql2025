using Microsoft.AspNetCore.DataProtection;
using DMCShop.Web;
using DMCShop.Data;
using DMCShop.Providers;
using DMCShop.Search;
using DMCShop.Web.Components;
using Microsoft.FluentUI.AspNetCore.Components;

var builder = WebApplication.CreateBuilder(args);

// CLI `DMCSHOP_` onekli ortam degiskeni okuyor, Web okumuyordu: ayni baglanti
// dizesini iki farkli isimle vermek gerekiyordu ve dagitimda Web sessizce
// appsettings.json'daki (PUBLIC depodaki) varsayilan parolaya dusuyordu.
// Bu satir onekli ismi Web tarafinda da gecerli kilar; oneksiz olan
// CreateBuilder tarafindan zaten ekleniyor.
builder.Configuration.AddEnvironmentVariables(prefix: "DMCSHOP_");

builder.Services
    .AddDMCShopData(builder.Configuration)
    .AddDMCShopProviders(builder.Configuration)
    .AddDMCShopSearch()
    .AddFluentUIComponents();

builder.Services.AddRazorComponents()
    .AddInteractiveServerComponents();

builder.Services.AddDMCShopApiContract(builder.Configuration);

builder.Services.AddDMCShopHealth();

// Birden fazla replika (ornegin Container Apps) ayni anahtar halkasini paylasmali.
// Dizin verilmezse varsayilan davranis (yerel dosya sistemi) degismez.
var keysPath = builder.Configuration["DataProtection:KeysPath"];
if (!string.IsNullOrWhiteSpace(keysPath))
{
    builder.Services.AddDataProtection()
        .SetApplicationName("DMCShop")
        .PersistKeysToFileSystem(new DirectoryInfo(keysPath));
}

var app = builder.Build();

if (!app.Environment.IsDevelopment())
{
    app.UseExceptionHandler("/Error", createScopeForErrors: true);
    app.UseHsts();
}

app.UseStatusCodePagesWithReExecute("/not-found", createScopeForStatusCodePages: true);
app.UseHttpsRedirection();
app.UseRequestTimeouts();
app.UseRateLimiter();
app.UseAntiforgery();
app.MapStaticAssets();

// ---- Workshop API'leri -------------------------------------------------------
// Girdi araliklari, sure ve eszamanlilik butceleri ApiContract.cs'de.
// Tum sayisal parametreler string olarak alinip elle ayristirilir: boylece hatali
// deger (k=abc) de ayni application/problem+json bicimiyle 400 doner.

// Hybrid retrieval debug endpoint — workshop'ta vector vs hybrid karşılaştırması için.
// Çıktı: top-K {productId, name, score} JSON. Kullanım: /api/retrieve?q=...&mode=hybrid|vector
app.MapGet("/api/retrieve", async (string? q, string? mode, string? k, string? pool, VectorSearchService search, CancellationToken ct) =>
{
    var errors = new Dictionary<string, string[]>();
    var query = ApiContract.ValidateQuery(q, errors);
    var m = ApiContract.ValidateMode(mode, errors);
    var topK = ApiContract.ValidateInt("k", k, 1, ApiLimits.MaxTopK, ApiLimits.DefaultTopK, errors);
    var candidatePool = ApiContract.ValidateInt("pool", pool, 0, ApiLimits.MaxRetrievePool, 0, errors);
    if (candidatePool is > 0 && topK is { } kk && candidatePool < kk)
        errors["pool"] = [$"pool 0 (otomatik) ya da k'dan ({kk}) kucuk olmayan bir deger olmali (gelen: {candidatePool})."];
    if (errors.Count > 0) return Results.ValidationProblem(errors);

    var hits = m == "vector"
        ? await search.SearchAsync(query!, topK!.Value, ct)
        : await search.HybridSearchAsync(query!, topK!.Value, candidatePool!.Value, ct);
    return Results.Json(hits.Select(h => new { h.ProductId, h.Name, h.CategoryName, score = h.Distance }));
})
.WithRequestTimeout(ApiContract.SearchPolicy)
.AddEndpointFilter(ApiContract.IptalFiltresi)
.RequireRateLimiting(ApiContract.SearchPolicy);

// /asistan akışını HTTP üzerinden tetikler (SignalR olmadan), final response döner.
// Workshop'ta cURL ile retrieval+LLM zincirini canlı göstermek için.
app.MapGet("/api/rag/ask", async (string? q, string? k, RagAssistantService rag, CancellationToken ct) =>
{
    var errors = new Dictionary<string, string[]>();
    var query = ApiContract.ValidateQuery(q, errors);
    var topK = ApiContract.ValidateInt("k", k, 1, ApiLimits.MaxRagTopK, ApiLimits.DefaultTopK, errors);
    if (errors.Count > 0) return Results.ValidationProblem(errors);

    var ans = await rag.AskAsync(query!, topK!.Value, ct);
    return Results.Json(new
    {
        ans.Question,
        ans.Response,
        UsedProductIds = ans.UsedProducts.Select(h => h.ProductId).ToArray(),
        ans.RetrievalLatencyMs,
        ans.LlmLatencyMs,
        ans.TotalLatencyMs
    });
})
.WithRequestTimeout(ApiContract.RagPolicy)
.AddEndpointFilter(ApiContract.IptalFiltresi)
.RequireRateLimiting(ApiContract.RagPolicy);

// Belirli bir ürün vector pool'unun kaçıncı sırasında? — retrieval diagnostic.
app.MapGet("/api/rank-of", async (string? q, string? productId, string? pool, VectorSearchService search, CancellationToken ct) =>
{
    var errors = new Dictionary<string, string[]>();
    var query = ApiContract.ValidateQuery(q, errors);
    int? id = null;
    if (string.IsNullOrWhiteSpace(productId)) errors["productId"] = ["productId zorunlu."];
    else id = ApiContract.ValidateInt("productId", productId, 1, int.MaxValue, 1, errors);
    var poolSize = ApiContract.ValidateInt("pool", pool, 1, ApiLimits.MaxRankPool, ApiLimits.DefaultRankPool, errors);
    if (errors.Count > 0) return Results.ValidationProblem(errors);

    var hits = await search.SearchAsync(query!, poolSize!.Value, ct);
    int idx = -1;
    for (int i = 0; i < hits.Count; i++) if (hits[i].ProductId == id) { idx = i; break; }
    return Results.Json(new { productId = id, rank = idx, totalScanned = hits.Count, distance = idx >= 0 ? hits[idx].Distance : (double?)null });
})
.WithRequestTimeout(ApiContract.SearchPolicy)
.AddEndpointFilter(ApiContract.IptalFiltresi)
.RequireRateLimiting(ApiContract.SearchPolicy);

app.MapDMCShopHealth();

app.MapRazorComponents<App>()
    .AddInteractiveServerRenderMode();

app.Run();

// Entegrasyon testleri WebApplicationFactory<Program> ile uygulamayi ayaga kaldirir.
public partial class Program;
