using DMCShop.Data;
using DMCShop.Domain.Dtos;
using DMCShop.Search;
using FluentAssertions;
using Microsoft.EntityFrameworkCore;

namespace DMCShop.Tests.Integration;

/// <summary>
/// Fraud listesi ile detay servisinin ayni gruba baktigini gercek SQL Server 2025
/// uzerinde dogrular. Liste her grup icin kararli bir SignalKey tasir, detay
/// sayfasi yalniz bu anahtari kullanir; aciklama metni (Evidence) ayristirilmaz.
/// Kurgu depodaki 01-schema-shop.sql tablolarinin kullanilan kolonlarini aynen alir.
/// </summary>
[Collection(nameof(SqlServer2025Collection))]
public sealed class FraudRingServiceTests(SqlServer2025Fixture db) : IAsyncLifetime
{
    private const string Fp12Ortak = "abcdefabcdef";
    private static string Fp(string onek) => (onek + new string('0', 64)).Substring(0, 64);

    private DMCShopDbContext ctx = default!;
    private FraudRingService liste = default!;
    private FraudRingDetailService detay = default!;

    public async Task InitializeAsync()
    {
        await db.ExecuteAsync("IF SCHEMA_ID('shop') IS NULL EXEC('CREATE SCHEMA shop');");
        await db.ExecuteAsync("""
            DROP TABLE IF EXISTS shop.[order];
            DROP TABLE IF EXISTS shop.customer_device;
            DROP TABLE IF EXISTS shop.payment_method;
            DROP TABLE IF EXISTS shop.device;
            DROP TABLE IF EXISTS shop.customer;

            CREATE TABLE shop.customer (
                customer_id INT NOT NULL PRIMARY KEY, full_name NVARCHAR(160) NOT NULL,
                email VARCHAR(254) NOT NULL, city NVARCHAR(80) NULL);
            CREATE TABLE shop.device (
                device_id BIGINT NOT NULL PRIMARY KEY, fingerprint CHAR(64) NOT NULL UNIQUE,
                ip_address NVARCHAR(45) NOT NULL);
            CREATE TABLE shop.customer_device (
                customer_id INT NOT NULL, device_id BIGINT NOT NULL,
                PRIMARY KEY (customer_id, device_id));
            CREATE TABLE shop.payment_method (
                payment_method_id BIGINT NOT NULL PRIMARY KEY, customer_id INT NOT NULL,
                card_fingerprint CHAR(64) NULL);
            CREATE TABLE shop.[order] (
                order_id BIGINT NOT NULL PRIMARY KEY, customer_id INT NOT NULL);
            """);

        // 20 musteri
        await db.ExecuteAsync("""
            INSERT INTO shop.customer (customer_id, full_name, email, city)
            SELECT n, CONCAT(N'Musteri ', n), CONCAT('m', n, '@example.test'), N'Ankara'
            FROM (SELECT TOP (20) ROW_NUMBER() OVER (ORDER BY (SELECT 1)) AS n FROM sys.all_objects) t;
            """);

        // Cihaz halkalari
        //   D1: musteri 1-4 (4 kisi, HIGH)       D2: musteri 5-6 (2 kisi, MEDIUM)
        //   D3,D4,D5 ayni IP: musteri 7-8, 8-10, 11 (IP'de 5 kisi, HIGH)
        //   D6,D7: ayni 12 karakterli onek, farkli cihaz: musteri 17-18 ve 19-20
        await db.ExecuteAsync($"""
            INSERT INTO shop.device (device_id, fingerprint, ip_address) VALUES
              (1, '{Fp("1111aaaa1111")}', N'10.1.0.1'),
              (2, '{Fp("2222bbbb2222")}', N'10.1.0.2'),
              (3, '{Fp("3333cccc3333")}', N'10.9.9.9'),
              (4, '{Fp("4444dddd4444")}', N'10.9.9.9'),
              (5, '{Fp("5555eeee5555")}', N'10.9.9.9'),
              (6, '{Fp(Fp12Ortak + "1")}', N'10.1.0.6'),
              (7, '{Fp(Fp12Ortak + "2")}', N'10.1.0.7');

            INSERT INTO shop.customer_device (customer_id, device_id) VALUES
              (1,1),(2,1),(3,1),(4,1),
              (5,2),(6,2),
              (7,3),(8,3),
              (8,4),(9,4),(10,4),
              (11,5),
              (17,6),(18,6),
              (19,7),(20,7);
            """);

        // Kart halkalari
        //   F1: musteri 12 (iki odeme yontemi, ayni kart) ve 13 -> 2 musteri, MEDIUM
        //   F2: musteri 14, 15, 16 -> 3 musteri, HIGH
        await db.ExecuteAsync($"""
            INSERT INTO shop.payment_method (payment_method_id, customer_id, card_fingerprint) VALUES
              (1, 12, '{Fp("f1f1f1f1f1f1f1f1aa")}'),
              (2, 12, '{Fp("f1f1f1f1f1f1f1f1aa")}'),
              (3, 13, '{Fp("f1f1f1f1f1f1f1f1aa")}'),
              (4, 14, '{Fp("f2f2f2f2f2f2f2f2bb")}'),
              (5, 15, '{Fp("f2f2f2f2f2f2f2f2bb")}'),
              (6, 16, '{Fp("f2f2f2f2f2f2f2f2bb")}');

            INSERT INTO shop.[order] (order_id, customer_id) VALUES (1,1),(2,1),(3,12),(4,14);
            """);

        var opts = new DbContextOptionsBuilder<DMCShopDbContext>().UseSqlServer(db.ConnectionString).Options;
        ctx = new DMCShopDbContext(opts);
        liste = new FraudRingService(ctx);
        detay = new FraudRingDetailService(ctx);
    }

    public Task DisposeAsync() { ctx.Dispose(); return Task.CompletedTask; }

    private async Task<List<FraudRing>> TumHalkalarAsync() => await liste.DetectAsync(take: 100);

    [Fact]
    public async Task Uc_turde_de_halka_bulunuyor()
    {
        var halkalar = await TumHalkalarAsync();

        halkalar.Select(h => h.Pattern).Distinct().Should()
            .BeEquivalentTo("shared_device", "shared_ip", "shared_card");
    }

    [Fact]
    public async Task Her_halkanin_anahtari_var_ve_detay_ayni_musteri_sayisini_ve_riski_veriyor()
    {
        var halkalar = await TumHalkalarAsync();
        halkalar.Should().NotBeEmpty();

        foreach (var h in halkalar)
        {
            h.SignalKey.Should().NotBeNullOrWhiteSpace($"{h.Pattern} grubu icin anahtar gerekli");

            var d = await detay.GetAsync(h.Pattern, h.SignalKey);

            d.Should().NotBeNull($"{h.Pattern} / {h.SignalKey} detay sayfasina acilmali");
            d!.Customers.Select(c => c.CustomerId).Should().OnlyHaveUniqueItems(
                $"{h.Pattern} detayinda ayni musteri iki kez listelenmemeli");
            d.Customers.Count.Should().Be(h.CustomerCount, $"{h.Pattern} / {h.SignalKey} musteri sayisi");
            d.RiskLevel.Should().Be(h.RiskLevel, $"{h.Pattern} / {h.SignalKey} risk seviyesi");
        }
    }

    [Fact]
    public async Task Kart_halkasi_acilir_ve_ayni_kartin_iki_odeme_yontemi_musteriyi_ikilemez()
    {
        var kartlar = (await TumHalkalarAsync()).Where(h => h.Pattern == "shared_card").ToList();
        kartlar.Should().HaveCount(2);

        var f1 = kartlar.Single(h => h.CustomerCount == 2);
        var d = await detay.GetAsync(f1.Pattern, f1.SignalKey);

        d!.Customers.Select(c => c.CustomerId).Should().BeEquivalentTo(new[] { 12, 13 });
        d.Customers.Single(c => c.CustomerId == 12).OrderCount.Should().Be(1);
    }

    [Fact]
    public async Task Kart_anahtari_tam_parmak_izini_tasimiyor_ve_detay_etiketi_maskeli()
    {
        var kart = (await TumHalkalarAsync()).First(h => h.Pattern == "shared_card");

        kart.SignalKey.Length.Should().Be(FraudRingService.CardKeyLength);
        kart.Evidence.Should().NotContain(kart.SignalKey);

        var d = await detay.GetAsync(kart.Pattern, kart.SignalKey);
        d!.SignalLabel.Should().MatchRegex("^card:[0-9a-f]{8}…$");
    }

    [Fact]
    public async Task Ayni_12_karakterli_onekli_iki_cihaz_ayri_halka_olarak_acilir()
    {
        var halkalar = (await TumHalkalarAsync())
            .Where(h => h.Pattern == "shared_device"
                        && (h.CustomerList.Contains("Musteri 17") || h.CustomerList.Contains("Musteri 19")))
            .ToList();

        halkalar.Should().HaveCount(2, "iki farkli cihaz iki ayri halka");
        halkalar.Select(h => h.SignalKey).Should().OnlyHaveUniqueItems();

        foreach (var h in halkalar)
        {
            var d = await detay.GetAsync(h.Pattern, h.SignalKey);
            d!.Customers.Count.Should().Be(2, "baska cihazin musterileri karismamali");
        }
    }

    [Fact]
    public async Task IP_halkasinin_anahtari_adresin_kendisi()
    {
        var ip = (await TumHalkalarAsync())
            .Single(h => h.Pattern == "shared_ip" && h.SignalKey == "10.9.9.9");

        ip.Evidence.Should().Contain("10.9.9.9");
        ip.CustomerCount.Should().Be(5);
        ip.RiskLevel.Should().Be("HIGH");
    }

    [Fact]
    public async Task Eski_kisa_onekli_baglantilar_calisir_cok_kisa_deger_reddedilir()
    {
        (await detay.GetAsync("shared_device", Fp12Ortak)).Should().NotBeNull();
        (await detay.GetAsync("shared_card", "f1f1f1f1")).Should().NotBeNull();

        (await detay.GetAsync("shared_device", "a")).Should().BeNull("tek karakter butun cihazlari eslestirirdi");
        (await detay.GetAsync("shared_card", "f")).Should().BeNull();
    }
}
