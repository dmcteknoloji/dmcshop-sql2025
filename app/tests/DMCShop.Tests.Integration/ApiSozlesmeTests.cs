using System.Diagnostics;
using System.Net;
using System.Text.Json;
using DMCShop.Data;
using DMCShop.Domain.Abstractions;
using DMCShop.Web;
using FluentAssertions;
using Microsoft.AspNetCore.Hosting;
using Microsoft.AspNetCore.Mvc.Testing;
using Microsoft.AspNetCore.TestHost;
using Microsoft.Data.SqlClient;
using Microsoft.EntityFrameworkCore;
using Microsoft.Extensions.DependencyInjection;
using Microsoft.Extensions.DependencyInjection.Extensions;

namespace DMCShop.Tests.Integration;

/// <summary>
/// Workshop API'lerinin sozlesmesi: girdi dogrulama (400), sure butcesi (504),
/// eszamanlilik butcesi (429) ve iptalin model saglayicisina ve SQL'e ulasmasi.
/// Uygulama gercek haliyle (Program.cs) ve gercek SQL Server 2025 ile ayaga kalkar,
/// yalniz Ollama yerine kontrollu sahte saglayicilar konur.
/// </summary>
[Collection(nameof(SqlServer2025Collection))]
public sealed class ApiSozlesmeTests(SqlServer2025Fixture db) : IAsyncLifetime
{
    private ApiFabrikasi fabrika = default!;
    private KontrollEmbedding embed = default!;

    public async Task InitializeAsync()
    {
        await db.ExecuteAsync(AramaSemasi.Sema);
        await db.ExecuteAsync("""
            IF OBJECT_ID('vector.query_log')         IS NOT NULL DROP TABLE vector.query_log;
            IF OBJECT_ID('vector.product_embedding') IS NOT NULL DROP TABLE vector.product_embedding;
            IF OBJECT_ID('shop.product')             IS NOT NULL DROP TABLE shop.product;
            IF OBJECT_ID('shop.product_category')    IS NOT NULL DROP TABLE shop.product_category;
            """);
        await db.ExecuteAsync(AramaSemasi.Tablolar);
        await db.ExecuteAsync("""
            CREATE TABLE vector.query_log (
                query_id         BIGINT        NOT NULL IDENTITY PRIMARY KEY,
                query_text       NVARCHAR(MAX) NOT NULL,
                provider         VARCHAR(20)   NOT NULL,
                scenario         VARCHAR(40)   NOT NULL,
                top_k            INT           NULL,
                used_product_ids NVARCHAR(MAX) NULL,
                llm_response     NVARCHAR(MAX) NULL,
                latency_ms       INT           NULL,
                created_at       DATETIME2(0)  NOT NULL DEFAULT SYSUTCDATETIME());
            INSERT INTO shop.product_category (category_id, name) VALUES (1, N'Giyim'), (2, N'Ev');
            """);
        await AramaSemasi.UrunEkleAsync(db.ConnectionString, 1, "GY-001", "Kazak Yün Boğazlı",
            "Merinos yünü boğazlı kazak", 920m, 1, SahteEmbeddingProvider.Eksen(10), "Kazak Yün Boğazlı. Giyim.");
        await AramaSemasi.UrunEkleAsync(db.ConnectionString, 2, "EV-001", "French Press Cam",
            "600 ml cam french press", 450m, 2, SahteEmbeddingProvider.Eksen(20), "French Press Cam. Ev.");
        await db.ExecuteAsync(AramaSemasi.Indeks);

        embed = new KontrollEmbedding();
        fabrika = new ApiFabrikasi(db.ConnectionString, embed);
    }

    public Task DisposeAsync()
    {
        embed.Birak();
        fabrika.Dispose();
        return Task.CompletedTask;
    }

    // ---- girdi dogrulama --------------------------------------------------------

    [Theory]
    [InlineData("/api/retrieve?q=&mode=hybrid&k=3", "q")]
    [InlineData("/api/retrieve?mode=hybrid&k=3", "q")]
    [InlineData("/api/retrieve?q=%20%20&k=3", "q")]
    [InlineData("/api/retrieve?q=kazak&mode=foo", "mode")]
    [InlineData("/api/retrieve?q=kazak&k=0", "k")]
    [InlineData("/api/retrieve?q=kazak&k=-1", "k")]
    [InlineData("/api/retrieve?q=kazak&k=51", "k")]
    [InlineData("/api/retrieve?q=kazak&k=100000", "k")]
    [InlineData("/api/retrieve?q=kazak&k=abc", "k")]
    [InlineData("/api/retrieve?q=kazak&k=2147483648", "k")]
    [InlineData("/api/retrieve?q=kazak&pool=-5", "pool")]
    [InlineData("/api/retrieve?q=kazak&pool=5001", "pool")]
    [InlineData("/api/retrieve?q=kazak&k=10&pool=5", "pool")]
    [InlineData("/api/retrieve?q=kazak&mode=vector&k=-1", "k")]
    [InlineData("/api/rank-of?q=kazak", "productId")]
    [InlineData("/api/rank-of?q=kazak&productId=0", "productId")]
    [InlineData("/api/rank-of?q=kazak&productId=-7", "productId")]
    [InlineData("/api/rank-of?q=kazak&productId=x", "productId")]
    [InlineData("/api/rank-of?q=kazak&productId=1&pool=0", "pool")]
    [InlineData("/api/rank-of?q=kazak&productId=1&pool=-1", "pool")]
    [InlineData("/api/rank-of?q=kazak&productId=1&pool=1001", "pool")]
    [InlineData("/api/rank-of?q=&productId=1", "q")]
    [InlineData("/api/rag/ask?q=", "q")]
    [InlineData("/api/rag/ask", "q")]
    [InlineData("/api/rag/ask?q=kazak&k=0", "k")]
    [InlineData("/api/rag/ask?q=kazak&k=-3", "k")]
    [InlineData("/api/rag/ask?q=kazak&k=11", "k")]
    [InlineData("/api/rag/ask?q=kazak&k=500", "k")]
    public async Task Gecersiz_girdi_400_problem_json_doner_ve_servise_gidilmez(string url, string alan)
    {
        embed.Hazir = true;   // dogrulama atlanirsa istek hizla 200 doner ve test hemen duser
        var yanit = await fabrika.Istemci().GetAsync(url);

        yanit.StatusCode.Should().Be(HttpStatusCode.BadRequest, url);
        yanit.Content.Headers.ContentType!.MediaType.Should().Be("application/problem+json");
        var json = JsonDocument.Parse(await yanit.Content.ReadAsStringAsync());
        json.RootElement.GetProperty("errors").TryGetProperty(alan, out _)
            .Should().BeTrue($"{url} icin '{alan}' hatasi bekleniyor");
        embed.CagriSayisi.Should().Be(0, "dogrulama servise ve modele gitmeden 400 donmeli");
    }

    [Fact]
    public async Task Cok_uzun_sorgu_400_doner()
    {
        var uzun = new string('a', ApiLimits.MaxQueryLength + 1);
        embed.Hazir = true;

        var yanit = await fabrika.Istemci().GetAsync($"/api/retrieve?q={uzun}&mode=hybrid&k=3");

        yanit.StatusCode.Should().Be(HttpStatusCode.BadRequest);
        embed.CagriSayisi.Should().Be(0);
    }

    [Fact]
    public async Task Sinir_degerleri_gecerli_sayilir()
    {
        embed.Hazir = true;
        var enUzun = new string('a', ApiLimits.MaxQueryLength);
        var istemci = fabrika.Istemci();

        foreach (var url in new[]
        {
            $"/api/retrieve?q={enUzun}&k=1",
            "/api/retrieve?q=kazak&k=50&pool=5000",
            "/api/retrieve?q=kazak&k=5&pool=0",
            "/api/retrieve?q=kazak&k=5&pool=5",
            "/api/rank-of?q=kazak&productId=1&pool=1",
            "/api/rank-of?q=kazak&productId=2147483647&pool=1000",
        })
        {
            var yanit = await istemci.GetAsync(url);
            yanit.StatusCode.Should().Be(HttpStatusCode.OK, url[..Math.Min(url.Length, 60)]);
        }
    }

    // ---- gecerli workshop cagrilari ----------------------------------------------

    [Fact]
    public async Task Gecerli_retrieve_cagrilari_calisiyor()
    {
        embed.Hazir = true;
        embed.Vektor = SahteEmbeddingProvider.Eksen(10);
        var istemci = fabrika.Istemci();

        foreach (var mode in new[] { "hybrid", "vector", "HYBRID", "" })
        {
            var yanit = await istemci.GetAsync($"/api/retrieve?q=kazak&mode={mode}&k=2");
            yanit.StatusCode.Should().Be(HttpStatusCode.OK, $"mode='{mode}'");
            var json = JsonDocument.Parse(await yanit.Content.ReadAsStringAsync());
            json.RootElement.GetArrayLength().Should().BeGreaterThan(0);
            json.RootElement[0].GetProperty("productId").GetInt32().Should().Be(1);
        }

        var mode_yok = await istemci.GetAsync("/api/retrieve?q=kazak&k=2");
        mode_yok.StatusCode.Should().Be(HttpStatusCode.OK, "mode verilmezse hybrid varsayilir");
    }

    [Fact]
    public async Task Gecerli_rank_of_ve_rag_cagrilari_calisiyor()
    {
        embed.Hazir = true;
        embed.Vektor = SahteEmbeddingProvider.Eksen(10);
        var istemci = fabrika.Istemci();

        var rank = await istemci.GetAsync("/api/rank-of?q=kazak&productId=1&pool=10");
        rank.StatusCode.Should().Be(HttpStatusCode.OK);
        var r = JsonDocument.Parse(await rank.Content.ReadAsStringAsync()).RootElement;
        r.GetProperty("rank").GetInt32().Should().Be(0);

        var rag = await istemci.GetAsync("/api/rag/ask?q=kazak&k=2");
        rag.StatusCode.Should().Be(HttpStatusCode.OK);
        var a = JsonDocument.Parse(await rag.Content.ReadAsStringAsync()).RootElement;
        a.GetProperty("response").GetString().Should().Be("sahte yanit");
        a.GetProperty("usedProductIds").GetArrayLength().Should().BeGreaterThan(0);
    }

    // ---- iptal ve sure butcesi ---------------------------------------------------

    [Fact]
    public async Task Sure_butcesi_asilinca_504_doner_ve_model_saglayicisi_iptal_gorur()
    {
        fabrika.ButceAyarla(o => o.SearchTimeoutSeconds = 1);
        var sw = Stopwatch.StartNew();

        var yanit = await fabrika.Istemci().GetAsync("/api/retrieve?q=kazak&mode=hybrid&k=3");
        sw.Stop();

        yanit.StatusCode.Should().Be(HttpStatusCode.GatewayTimeout);
        sw.Elapsed.Should().BeLessThan(TimeSpan.FromSeconds(8), "butce 1 sn, sonsuza kadar beklememeli");
        (await embed.IptalGorduMuAsync(TimeSpan.FromSeconds(5))).Should().BeTrue("iptal belirteci embedding saglayicisina ulasmali");
    }

    [Fact]
    public async Task Istemci_baglantiyi_keserse_model_saglayicisi_iptal_gorur()
    {
        using var cts = new CancellationTokenSource();
        var istek = fabrika.Istemci().GetAsync("/api/rag/ask?q=kazak&k=2", cts.Token);
        await embed.BaslamayiBekleAsync(TimeSpan.FromSeconds(10));

        cts.Cancel();

        var biten = await Task.WhenAny(istek, Task.Delay(TimeSpan.FromSeconds(10)));
        biten.Should().BeSameAs(istek, "istemci iptali istegi 10 sn icinde sonlandirmali");
        await FluentActions.Awaiting(() => istek).Should().ThrowAsync<OperationCanceledException>();
        (await embed.IptalGorduMuAsync(TimeSpan.FromSeconds(5))).Should().BeTrue("istemci kopunca model cagrisi iptal olmali");
    }

    [Fact]
    public async Task Iptal_SQL_komutuna_ulasir_ve_sunucuda_bekleyen_istek_kalmaz()
    {
        // shop.product uzerinde tablo kilidi tutan ikinci baglanti: LIKE aramasi bekler.
        await using var kilit = new SqlConnection(db.ConnectionString);
        await kilit.OpenAsync();
        await using (var tx = (SqlTransaction)await kilit.BeginTransactionAsync())
        {
            await using (var cmd = kilit.CreateCommand())
            {
                cmd.Transaction = tx;
                cmd.CommandText = "SELECT TOP 1 product_id FROM shop.product WITH (TABLOCKX, HOLDLOCK)";
                await cmd.ExecuteScalarAsync();
            }

            var opts = new DbContextOptionsBuilder<DMCShopDbContext>().UseSqlServer(db.ConnectionString).Options;
            await using var ctx = new DMCShopDbContext(opts);
            var servis = new DMCShop.Search.VectorSearchService(ctx, embed);
            using var cts = new CancellationTokenSource();

            var sw = Stopwatch.StartNew();
            var arama = servis.LikeSearchAsync("kazak", 5, cts.Token);
            await BekleyenSqlIstegiBekleAsync(1, TimeSpan.FromSeconds(10));
            (await BekleyenSqlIstegiSayAsync()).Should().BeGreaterThan(0, "arama kilit yuzunden SQL'de bekliyor olmali");

            cts.Cancel();
            var hata = await Record.ExceptionAsync(() => arama);
            sw.Stop();
            // SqlClient bekleyen komutu iptal edince iptal istisnasi ya da "Operation cancelled by user" SqlException firlatir.
            (hata is OperationCanceledException
                || (hata is SqlException se && se.Message.Contains("cancel", StringComparison.OrdinalIgnoreCase)))
                .Should().BeTrue($"beklenen iptal, gelen: {hata?.GetType().Name}: {hata?.Message}");

            sw.Elapsed.Should().BeLessThan(TimeSpan.FromSeconds(15));
            await BekleyenSqlIstegiBekleAsync(0, TimeSpan.FromSeconds(10));
            (await BekleyenSqlIstegiSayAsync()).Should().Be(0, "iptal SQL Server'a ulasmali, bekleyen komut kalmamali");
            await tx.RollbackAsync();
        }
    }

    [Fact]
    public async Task Sure_butcesi_SQL_beklerken_asilirsa_504_doner_ve_SQL_komutu_iptal_edilir()
    {
        embed.Hazir = true;
        fabrika.ButceAyarla(o => o.SearchTimeoutSeconds = 2);
        await using var kilit = new SqlConnection(db.ConnectionString);
        await kilit.OpenAsync();
        await using var tx = (SqlTransaction)await kilit.BeginTransactionAsync();
        await using (var cmd = kilit.CreateCommand())
        {
            cmd.Transaction = tx;
            cmd.CommandText = "SELECT TOP 1 product_id FROM shop.product WITH (TABLOCKX, HOLDLOCK)";
            await cmd.ExecuteScalarAsync();
        }

        var sw = Stopwatch.StartNew();
        var yanit = await fabrika.Istemci().GetAsync("/api/retrieve?q=kazak&mode=hybrid&k=3");
        sw.Stop();

        yanit.StatusCode.Should().Be(HttpStatusCode.GatewayTimeout);
        yanit.Content.Headers.ContentType!.MediaType.Should().Be("application/problem+json");
        sw.Elapsed.Should().BeGreaterThan(TimeSpan.FromSeconds(1.5)).And.BeLessThan(TimeSpan.FromSeconds(10));
        await BekleyenSqlIstegiBekleAsync(0, TimeSpan.FromSeconds(10));
        (await BekleyenSqlIstegiSayAsync()).Should().Be(0, "butce dolunca SQL'de bekleyen komut kalmamali");
        await tx.RollbackAsync();
    }

    // ---- eszamanlilik butcesi ----------------------------------------------------

    [Fact]
    public async Task Rag_eszamanlilik_butcesi_asilinca_429_Retry_After_ile_doner()
    {
        fabrika.ButceAyarla(o => { o.RagConcurrency = 1; o.RagQueue = 1; });
        var istemci = fabrika.Istemci();

        var ilk = istemci.GetAsync("/api/rag/ask?q=kazak&k=2");
        await embed.BaslamayiBekleAsync(TimeSpan.FromSeconds(10));
        var ikinci = istemci.GetAsync("/api/rag/ask?q=kazak&k=2");     // kuyrukta bekler
        await Task.Delay(500);
        var ucuncu = await istemci.GetAsync("/api/rag/ask?q=kazak&k=2"); // kuyruk dolu

        ucuncu.StatusCode.Should().Be((HttpStatusCode)429);
        ucuncu.Headers.RetryAfter.Should().NotBeNull();
        ucuncu.Content.Headers.ContentType!.MediaType.Should().Be("application/json");
        ilk.IsCompleted.Should().BeFalse("ilk istek hala modelde");
        ikinci.IsCompleted.Should().BeFalse("ikinci istek kuyrukta");

        embed.Vektor = SahteEmbeddingProvider.Eksen(10);
        embed.Birak();
        (await ilk).StatusCode.Should().Be(HttpStatusCode.OK);
        (await ikinci).StatusCode.Should().Be(HttpStatusCode.OK);
    }

    [Fact]
    public async Task Web_sayfalarinin_not_found_davranisi_degismedi()
    {
        var sayfa = await fabrika.Istemci().GetAsync("/boyle-bir-sayfa-yok");

        sayfa.StatusCode.Should().Be(HttpStatusCode.NotFound);
        sayfa.Content.Headers.ContentType.Should().NotBeNull();
        sayfa.Content.Headers.ContentType!.MediaType.Should().Be("text/html");
    }

    // ---- yardimcilar -------------------------------------------------------------

    private async Task<int> BekleyenSqlIstegiSayAsync()
    {
        await using var conn = new SqlConnection(db.ConnectionString);
        await conn.OpenAsync();
        await using var cmd = conn.CreateCommand();
        cmd.CommandText = """
            SELECT COUNT(*) FROM sys.dm_exec_requests r
            CROSS APPLY sys.dm_exec_sql_text(r.sql_handle) t
            WHERE r.session_id <> @@SPID AND r.wait_type LIKE 'LCK%' AND t.text LIKE '%description_tr%';
            """;
        return Convert.ToInt32(await cmd.ExecuteScalarAsync());
    }

    private async Task BekleyenSqlIstegiBekleAsync(int hedef, TimeSpan sure)
    {
        var bitis = DateTime.UtcNow + sure;
        while (DateTime.UtcNow < bitis)
        {
            var n = await BekleyenSqlIstegiSayAsync();
            if (hedef == 0 ? n == 0 : n >= hedef) return;
            await Task.Delay(200);
        }
    }
}

/// <summary>Uygulamayi gercek Program.cs ile kurar, saglayicilari sahteyle degistirir.</summary>
internal sealed class ApiFabrikasi : WebApplicationFactory<Program>
{
    private readonly string baglanti;
    private readonly KontrollEmbedding embed;
    private Action<ApiBudgetOptions> butce = _ => { };

    public ApiFabrikasi(string baglanti, KontrollEmbedding embed)
    {
        this.baglanti = baglanti;
        this.embed = embed;
    }

    public void ButceAyarla(Action<ApiBudgetOptions> ayar) => butce = ayar;

    /// <summary>Takilan bir test sonsuza kadar beklemesin diye kisa zaman asimli istemci.</summary>
    public HttpClient Istemci()
    {
        var c = CreateClient();
        c.Timeout = TimeSpan.FromSeconds(25);
        return c;
    }

    protected override void ConfigureWebHost(IWebHostBuilder builder)
    {
        builder.UseEnvironment("Production");
        // AddDMCShopData baglanti dizesini Program.cs'de hemen okuyor.
        builder.UseSetting("ConnectionStrings:DMCShop", baglanti);
        builder.ConfigureTestServices(services =>
        {
            services.RemoveAll<IEmbeddingProvider>();
            services.RemoveAll<IChatProvider>();
            services.AddSingleton<IEmbeddingProvider>(embed);
            services.AddSingleton<IChatProvider, SahteSohbet>();
            services.PostConfigure<ApiBudgetOptions>(o => butce(o));
        });
    }
}

internal sealed class SahteSohbet : IChatProvider
{
    public string Name => "ollama";
    public string ModelName => "sahte";

    public Task<ChatResult> CompleteAsync(string systemPrompt, string userPrompt, IEnumerable<string> contextChunks,
        CancellationToken cancellationToken = default)
    {
        cancellationToken.ThrowIfCancellationRequested();
        return Task.FromResult(new ChatResult("sahte yanit", 1));
    }

    public async IAsyncEnumerable<string> StreamAsync(string systemPrompt, string userPrompt, IEnumerable<string> contextChunks,
        [System.Runtime.CompilerServices.EnumeratorCancellation] CancellationToken cancellationToken = default)
    {
        await Task.CompletedTask;
        yield return "sahte yanit";
    }
}

/// <summary>
/// Embedding cagrisini kontrol eden sahte saglayici. Hazir=false iken cagri bekler
/// (iptal gelirse kaydeder), Birak() ya da Hazir=true ile devam eder.
/// </summary>
public sealed class KontrollEmbedding : IEmbeddingProvider
{
    private readonly TaskCompletionSource kapi = new(TaskCreationOptions.RunContinuationsAsynchronously);
    private readonly TaskCompletionSource basladi = new(TaskCreationOptions.RunContinuationsAsynchronously);
    private readonly TaskCompletionSource iptal = new(TaskCreationOptions.RunContinuationsAsynchronously);
    private int cagri;

    public string Name => "ollama";
    public string ModelName => "sahte";
    public int Dimensions => 1024;
    public float[] Vektor { get; set; } = SahteEmbeddingProvider.Eksen(10);
    public int CagriSayisi => Volatile.Read(ref cagri);

    public bool Hazir { set { if (value) kapi.TrySetResult(); } }
    public void Birak() => kapi.TrySetResult();

    public async Task<float[]> EmbedAsync(string text, CancellationToken cancellationToken = default)
    {
        Interlocked.Increment(ref cagri);
        basladi.TrySetResult();
        try
        {
            await kapi.Task.WaitAsync(cancellationToken);
        }
        catch (OperationCanceledException)
        {
            iptal.TrySetResult();
            throw;
        }
        return Vektor;
    }

    public async Task<IReadOnlyList<float[]>> EmbedBatchAsync(IReadOnlyList<string> texts, CancellationToken cancellationToken = default)
    {
        var sonuc = new List<float[]>();
        foreach (var t in texts) sonuc.Add(await EmbedAsync(t, cancellationToken));
        return sonuc;
    }

    public async Task BaslamayiBekleAsync(TimeSpan sure) => await basladi.Task.WaitAsync(sure);

    public async Task<bool> IptalGorduMuAsync(TimeSpan sure)
    {
        try { await iptal.Task.WaitAsync(sure); return true; }
        catch (TimeoutException) { return false; }
    }
}
