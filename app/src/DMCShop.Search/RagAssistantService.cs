using System.Globalization;
using System.Diagnostics;
using System.Runtime.CompilerServices;
using System.Text;
using System.Text.Json;
using DMCShop.Data;
using DMCShop.Domain.Abstractions;
using DMCShop.Domain.Dtos;
using DMCShop.Domain.Entities;
using Microsoft.EntityFrameworkCore;

namespace DMCShop.Search;

public sealed class RagAssistantService(
    DMCShopDbContext db,
    VectorSearchService vectorSearch,
    IChatProvider chat,
    IEmbeddingProvider embed)
{
    /// <summary>
    /// Fiyat baglamda duruyor ki model dogru urunu secebilsin, ama cevaba
    /// yazmasi yasak: 3B model numara ile adi karistirip fiyati kirpiyordu
    /// ("#1051 Kahve Demleme French Press", "920,0 ₺"). Dogru veriyi zaten
    /// sayfa "Kullanilan urunler" kartlarinda veritabanindan basiyor.
    ///
    /// Fiyati bilerek tr-TR ile bicimlendiriyoruz. Sunucunun kulturu en-US
    /// oldugu icin baglama "3,200.00" gidiyordu; model de onu oldugu gibi
    /// kopyaladigi icin Turkce cevapta Ingiliz ayraci gorunuyordu.
    /// </summary>
    /// <summary>
    /// Modelin cevabindan urun numarasi ve fiyat gibi yapilandirilmis veriyi
    /// siler.
    ///
    /// Neden kodda: prompt'ta "numara ve fiyat yazma" demek yetmedi. 3B model
    /// uc sorgunun ucunde farkli davrandi; birinde kurala uydu, ikisinde
    /// yazmaya devam etti. Once de numarayi yanlis urune baglamis
    /// ("#1051 Kahve Demleme French Press") ve fiyati kirpmisti ("920,0 ₺").
    /// Dogru veri zaten sayfadaki "Kullanilan urunler" kartlarinda,
    /// veritabanindan geliyor. Model bir cumle kursun, sayilari uygulama bassin.
    ///
    /// 2026-12-08 olcumu: numarayi baglamdan cikarmak da yetmedi. Model
    /// baglamdaki "ad — kategori — fiyat" satirini kopyaliyor, numara ve fiyat
    /// silinince geride "Kazak Yun Bogazli;." gibi noktalama birikintisi
    /// kaliyordu. Ayni olcumde bir cevaba Cince karakter de karisti. Kategori
    /// eki (hits verilirse), Cince/Japonca/Korece karakter, bos parantez ve
    /// noktalama birikintisi de burada toplaniyor.
    /// </summary>
    internal static string StripStructuredData(string text, IEnumerable<ProductHit>? hits = null)
    {
        if (string.IsNullOrWhiteSpace(text)) return text;

        var s = ProductRefPattern.Replace(text, string.Empty);   // "#1041"
        s = PricePattern.Replace(s, string.Empty);               // "1.234,56 ₺"
        s = CjkPattern.Replace(s, string.Empty);                 // "啜饮"
        s = BulletPattern.Replace(s, string.Empty);              // "* Kazak"

        // "Logitech MX Master 3S — Elektronik." -> kategori eki baglamdan
        // kopyalanmis, cumleye bir sey katmiyor.
        if (hits is not null)
        {
            foreach (var category in hits.Select(h => h.CategoryName).Where(c => !string.IsNullOrWhiteSpace(c)).Distinct())
            {
                s = System.Text.RegularExpressions.Regex.Replace(
                    s, @"\s*[—–-]\s*" + System.Text.RegularExpressions.Regex.Escape(category) + @"(?=\s*([—–.,;:!?]|$))",
                    string.Empty);
            }
        }

        // Silinen parcalarin arkasinda kalan ayraclari topla. Cumle icindeki
        // tire meşru (urun adi — kategori), yalniz basta kalan veya noktalama
        // ile bitisen tireler atiliyor.
        s = DanglingSeparator.Replace(s, string.Empty);
        s = LeadingSeparator.Replace(s, string.Empty);
        s = EmptyBrackets.Replace(s, string.Empty);              // "()" "[]"
        s = MultiSpace.Replace(s, " ");
        s = SpaceBeforePunctuation.Replace(s, "$1");
        s = PunctuationBeforeStop.Replace(s, string.Empty);      // ";." -> "."
        s = PunctuationAfterStop.Replace(s, "$1");               // ".;" -> "."
        s = LeadingPunctuation.Replace(s, string.Empty);

        return s.Trim();
    }

    private static readonly System.Text.RegularExpressions.Regex CjkPattern =
        new(@"[\u3040-\u30FF\u3400-\u4DBF\u4E00-\u9FFF\uAC00-\uD7AF\uF900-\uFAFF]+", System.Text.RegularExpressions.RegexOptions.Compiled);

    private static readonly System.Text.RegularExpressions.Regex EmptyBrackets =
        new(@"\s*[(\[]\s*[)\]]", System.Text.RegularExpressions.RegexOptions.Compiled);

    private static readonly System.Text.RegularExpressions.Regex PunctuationBeforeStop =
        new(@"[,;:]+(?=[.!?])", System.Text.RegularExpressions.RegexOptions.Compiled);

    private static readonly System.Text.RegularExpressions.Regex PunctuationAfterStop =
        new(@"([.!?])[,;:]+", System.Text.RegularExpressions.RegexOptions.Compiled);

    private static readonly System.Text.RegularExpressions.Regex LeadingPunctuation =
        new(@"^[\s.,;:!?]+", System.Text.RegularExpressions.RegexOptions.Compiled);

    private static readonly System.Text.RegularExpressions.Regex ProductRefPattern =
        new(@"#\d+\s*", System.Text.RegularExpressions.RegexOptions.Compiled);

    // Baglamdaki bicim "920,00 ₺". Model sembolu bazen ₪ ya da "TL" yaziyor
    // (2026-12-08 canlida "920,00 ₪"). "TL" yalniz kurusluyla siliniyor ki
    // kullanicinin sorudan tekrarladigi "2.000 TL altinda" bozulmasin.
    private static readonly System.Text.RegularExpressions.Regex PricePattern =
        new(@"\d[\d.,]*\s*[₺₪]|\d[\d.]*,\d{2}\s*TL\b", System.Text.RegularExpressions.RegexOptions.Compiled);

    // Madde isareti istemde yasak ama model yine "* Urun" yaziyor.
    private static readonly System.Text.RegularExpressions.Regex BulletPattern =
        new(@"(?<=^\s*|[.!?:]\s*)[*•]\s+", System.Text.RegularExpressions.RegexOptions.Compiled);

    private static readonly System.Text.RegularExpressions.Regex DanglingSeparator =
        new(@"\s*[—–-]\s*(?=[.,;:!?]|$)", System.Text.RegularExpressions.RegexOptions.Compiled);

    private static readonly System.Text.RegularExpressions.Regex LeadingSeparator =
        new(@"^\s*[—–-]\s*", System.Text.RegularExpressions.RegexOptions.Compiled);

    private static readonly System.Text.RegularExpressions.Regex MultiSpace =
        new(@"\s{2,}", System.Text.RegularExpressions.RegexOptions.Compiled);

    private static readonly System.Text.RegularExpressions.Regex SpaceBeforePunctuation =
        new(@"\s+([.,;:!?])", System.Text.RegularExpressions.RegexOptions.Compiled);

    private static readonly CultureInfo TrCulture = CultureInfo.GetCultureInfo("tr-TR");

    // 2026-12-08: dort soruda eski istem tek parca ad + yarim cumle uretti
    // ("Kazak Yun Bogazli;. Kis icin sicak ve yumusak."). Bu istem tam cumle
    // veriyor. Butce kurali bilerek "hic soyleme": 3B model 3.200 TL'lik
    // mouse'a "1500 TL altinda" dedi, butceye uygunluk iddiasi yaniltici.
    // "Iki kisa cumle": 2 vCPU'da token basina ~0,2 sn, uzun cevap 4-5 sn ekliyordu.
    private const string SystemPrompt = """
        Sen DMCShop'un ürün asistanısın. Kurallar:

        1. Yalnız sana verilen ürün listesinden öner. Listede olmayan ürünü uydurma.
        2. Yalnız Türkçe yaz.
        3. İki kısa ve tam cümle yaz. Madde işareti kullanma.
        4. Ürünü listede yazdığı gibi adıyla an. Ürün numarası, kategori ve fiyat yazma.
        5. Fiyat, bütçe ya da indirim hakkında hiçbir şey söyleme. Fiyatı uygulama kartta gösteriyor.
        6. Neden önerdiğini ürünün açıklamasına dayanarak söyle.
        7. Soru belirsizse bile listedeki en uygun ürünü öner. Liste gerçekten boşsa "Bu soru için uygun ürün bulamadım." de.
        """;

    // Urun numarasi baglama konmuyor: kartlar veritabanindan basiliyor, modelin
    // numaraya ihtiyaci yok, verilince cevaba kopyaliyordu ("#1072 ...").
    private static IEnumerable<string> BuildContext(IEnumerable<ProductHit> hits) =>
        hits.Select(h => $"{h.Name} — {h.CategoryName} — {h.Price.ToString("N2", TrCulture)} ₺. {h.Preview}");

    public async Task<RagAnswer> AskAsync(string question, int topK = 5, CancellationToken cancellationToken = default)
    {
        var total = Stopwatch.StartNew();

        var rSw = Stopwatch.StartNew();
        var hits = await vectorSearch.HybridSearchAsync(question, topK, cancellationToken: cancellationToken);
        rSw.Stop();

        var contextChunks = BuildContext(hits);

        var lSw = Stopwatch.StartNew();
        var chatResult = await chat.CompleteAsync(SystemPrompt, question, contextChunks, cancellationToken);
        lSw.Stop();
        total.Stop();

        // Audit
        db.QueryLogs.Add(new QueryLog
        {
            QueryText      = question,
            Provider       = embed.Name,
            Scenario       = "rag",
            TopK           = topK,
            UsedProductIds = JsonSerializer.Serialize(hits.Select(h => h.ProductId)),
            LlmResponse    = StripStructuredData(chatResult.Text, hits),
            LatencyMs      = (int)total.ElapsedMilliseconds,
            CreatedAt      = DateTime.UtcNow
        });
        await db.SaveChangesAsync(cancellationToken);

        return new RagAnswer(
            question,
            StripStructuredData(chatResult.Text, hits),
            hits,
            (int)rSw.ElapsedMilliseconds,
            (int)lSw.ElapsedMilliseconds,
            (int)total.ElapsedMilliseconds);
    }

    /// <summary>
    /// Streaming RAG: önce retrieval (UsedProducts dolu, Token=""),
    /// ardından model üretirken her token chunk'ı.
    /// </summary>
    public async IAsyncEnumerable<RagStreamChunk> StreamAsync(
        string question, int topK = 5,
        [EnumeratorCancellation] CancellationToken cancellationToken = default)
    {
        var total = Stopwatch.StartNew();

        var rSw = Stopwatch.StartNew();
        var hits = await vectorSearch.HybridSearchAsync(question, topK, cancellationToken: cancellationToken);
        rSw.Stop();

        // İlk chunk: retrieval bitti, henüz token yok.
        yield return new RagStreamChunk(
            UsedProducts: hits,
            TokenChunk:   string.Empty,
            RetrievalLatencyMs: (int)rSw.ElapsedMilliseconds,
            LlmLatencyMs: 0,
            TotalLatencyMs: (int)total.ElapsedMilliseconds,
            IsFinal: false);

        var contextChunks = BuildContext(hits);

        var accumulated = new StringBuilder();
        var lSw = Stopwatch.StartNew();
        await foreach (var token in chat.StreamAsync(SystemPrompt, question, contextChunks, cancellationToken))
        {
            accumulated.Append(token);
            yield return new RagStreamChunk(
                UsedProducts: hits,
                TokenChunk:   token,
                RetrievalLatencyMs: (int)rSw.ElapsedMilliseconds,
                LlmLatencyMs: (int)lSw.ElapsedMilliseconds,
                TotalLatencyMs: (int)total.ElapsedMilliseconds,
                IsFinal: false);
        }
        lSw.Stop();
        total.Stop();

        var finalText = StripStructuredData(accumulated.ToString(), hits);
        db.QueryLogs.Add(new QueryLog
        {
            QueryText      = question,
            Provider       = embed.Name,
            Scenario       = "rag-stream",
            TopK           = topK,
            UsedProductIds = JsonSerializer.Serialize(hits.Select(h => h.ProductId)),
            LlmResponse    = finalText,
            LatencyMs      = (int)total.ElapsedMilliseconds,
            CreatedAt      = DateTime.UtcNow
        });
        await db.SaveChangesAsync(cancellationToken);

        // Final marker
        yield return new RagStreamChunk(
            UsedProducts: hits,
            TokenChunk:   string.Empty,
            RetrievalLatencyMs: (int)rSw.ElapsedMilliseconds,
            LlmLatencyMs: (int)lSw.ElapsedMilliseconds,
            TotalLatencyMs: (int)total.ElapsedMilliseconds,
            IsFinal: true);
    }

    /// <summary>
    /// Geçmiş RAG kayıtları. /asistan açılışında geçmiş gösterimi için.
    /// vector.query_log'tan scenario IN ('rag','rag-stream') filtre.
    /// </summary>
    public async Task<List<RagHistoryEntry>> HistoryAsync(int limit = 10, CancellationToken cancellationToken = default)
    {
        var rows = await db.QueryLogs
            .AsNoTracking()
            .Where(q => q.Scenario == "rag" || q.Scenario == "rag-stream")
            .OrderByDescending(q => q.QueryId)
            .Take(limit)
            .Select(q => new
            {
                q.QueryId, q.CreatedAt, q.QueryText, q.LlmResponse,
                q.Provider, q.LatencyMs, q.UsedProductIds
            })
            .ToListAsync(cancellationToken);

        return rows.Select(r => new RagHistoryEntry(
            QueryId:        r.QueryId,
            CreatedAt:      r.CreatedAt,
            Question:       r.QueryText,
            Response:       r.LlmResponse ?? string.Empty,
            Provider:       r.Provider,
            LatencyMs:      r.LatencyMs ?? 0,
            UsedProductIds: ParseIdArray(r.UsedProductIds))).ToList();
    }

    private static IReadOnlyList<int> ParseIdArray(string? json)
    {
        if (string.IsNullOrWhiteSpace(json)) return Array.Empty<int>();
        try { return JsonSerializer.Deserialize<int[]>(json) ?? Array.Empty<int>(); }
        catch { return Array.Empty<int>(); }
    }
}

public sealed record RagStreamChunk(
    IReadOnlyList<ProductHit> UsedProducts,
    string TokenChunk,
    int RetrievalLatencyMs,
    int LlmLatencyMs,
    int TotalLatencyMs,
    bool IsFinal);

public sealed record RagHistoryEntry(
    long QueryId,
    DateTime CreatedAt,
    string Question,
    string Response,
    string Provider,
    int LatencyMs,
    IReadOnlyList<int> UsedProductIds);
