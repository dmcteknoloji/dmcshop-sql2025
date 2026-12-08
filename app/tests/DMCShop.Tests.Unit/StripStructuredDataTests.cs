using DMCShop.Search;
using FluentAssertions;

namespace DMCShop.Tests.Unit;

/// <summary>
/// Modelin cevabindan urun numarasi ve fiyat temizleniyor mu. Ornekler canli
/// demoda gercekten uretilmis cevaplardan alindi.
/// </summary>
public class StripStructuredDataTests
{
    [Theory]
    [InlineData("#1083 Kahve Demleme French Press — Bu ürün sıcak kahve için idealdir.",
                "Kahve Demleme French Press — Bu ürün sıcak kahve için idealdir.")]
    [InlineData("#1072 Kazak Yün Boğazlı — Giyim — 920,00 ₺.", "Kazak Yün Boğazlı — Giyim.")]
    [InlineData("#1022 Logitech MX Master 3S — 3.200,00 ₺.", "Logitech MX Master 3S.")]
    public void Urun_numarasi_ve_fiyat_temizleniyor(string input, string expected)
    {
        RagAssistantService.StripStructuredData(input).Should().Be(expected);
    }

    // 2026-12-08 canli demoda ve sunucuda ayni baglamla uretilen ham cevaplar.
    [Theory]
    [InlineData("#1072 Kazak Yün Boğazlı; 920,00 ₺. Kış için sıcak ve yumuşak.",
                "Kazak Yün Boğazlı. Kış için sıcak ve yumuşak.")]
    [InlineData("Logitech MX Master 3S (#1022)", "Logitech MX Master 3S")]
    [InlineData("[#1035] Akıllı Saat Garmin Fenix 7 — Elektronik — 21.500,00 ₺. GPS ve kalp ritmi ölçer.",
                "Akıllı Saat Garmin Fenix 7. GPS ve kalp ritmi ölçer.")]
    [InlineData("Logitech MX Master 3S — Elektronik — 3.200,00 ₺. Uzun kullanımda bilek yormaz.",
                "Logitech MX Master 3S. Uzun kullanımda bilek yormaz.")]
    [InlineData("French Press'yi kullanarak kahvaltıda啜饮 kahve hazırlayabilirsin.",
                "French Press'yi kullanarak kahvaltıda kahve hazırlayabilirsin.")]
    [InlineData("Gore-Tex ile su geçirmez. Bu yağmurluk,寒冷な天候下で快適に過ご할 수 있습니다.",
                "Gore-Tex ile su geçirmez. Bu yağmurluk.")]
    [InlineData("* Kazak Yün Boğazlı — 920,00 ₪. * Kazak Yün Boğazlı, kış için sıcak tutar.",
                "Kazak Yün Boğazlı. Kazak Yün Boğazlı, kış için sıcak tutar.")]
    [InlineData("Kış için 2.000 TL altında Yün Kazak Antrasit öneriyorum.",
                "Kış için 2.000 TL altında Yün Kazak Antrasit öneriyorum.")]
    [InlineData("Yün Kazak Antrasit — 890,00 TL. Sıcak tutar.", "Yün Kazak Antrasit. Sıcak tutar.")]
    public void Temizlikten_artik_kalmiyor(string input, string expected)
    {
        var hits = new[]
        {
            Hit("Elektronik"), Hit("Giyim"), Hit("Ev"),
        };
        RagAssistantService.StripStructuredData(input, hits).Should().Be(expected);
    }

    [Fact]
    public void Kategori_adi_cumle_icinde_kaliyor()
    {
        // Yalniz ayracla eklenmis kategori siliniyor, cumledeki kelime degil.
        const string text = "Bu ürün elektronik eşyalar arasında en hafifi. Giyim için değil.";
        RagAssistantService.StripStructuredData(text, new[] { Hit("Elektronik"), Hit("Giyim") }).Should().Be(text);
    }

    private static DMCShop.Domain.Dtos.ProductHit Hit(string category) =>
        new(1, "SKU", "Ad", category, 1m, "", 0.1);

    [Fact]
    public void Duz_cumleye_dokunmuyor()
    {
        const string text = "Logitech MX Master 3S öneriyorum. Ergonomik ve uzun kullanıma uygun.";
        RagAssistantService.StripStructuredData(text).Should().Be(text);
    }

    [Fact]
    public void Bos_metin_bos_kaliyor()
    {
        RagAssistantService.StripStructuredData("").Should().BeEmpty();
    }
}
