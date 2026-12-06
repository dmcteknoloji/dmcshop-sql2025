# Güvenlik sıkılaştırma

Bu doküman, **demo amaçlı varsayılan ayarlardan** **production-benzeri sıkılaştırılmış**
bir kuruluma geçmek için yapılacak işleri listeler. Hepsi opsiyonel — workshop demosu
için varsayılanlar yeterlidir.

> Repo şu anda **private**. Public yapma kararı verilirse, aşağıdaki adımların 1-4 numarası
> *zorunlu* hale gelir.

---

## 1 — NSG: SSH'i kendi IP/32'e daralt

`infra/main.bicep` varsayılanı `allowedClientCidr = '*'` (dünyaya açık). SSH brute-force
riski içerir. Mevcut public IP'ni öğren ve daralt:

```bash
MY_IP="$(curl -s https://api.ipify.org)"
echo "${MY_IP}/32"

# Bicep parametresi olarak
DMCSHOP_ALLOWED_CIDR="${MY_IP}/32" ./infra/deploy.sh
```

Veya mevcut NSG'yi direkt güncelle:

```bash
az network nsg rule update \
    -g rg-dmcshop-demo \
    --nsg-name dmcshop-nsg \
    -n AllowSSH \
    --source-address-prefixes "${MY_IP}/32"
```

> HTTPS sertifikası eklendiğinde HTTP (80) kapatılabilir. Sertifika öncesi her ikisi açık.

---

## 2 — SA password rotation

Repo'da varsayılan parola **yok**. `scripts/sa-password.sh` ilk çalıştırmada
rastgele üretip `scripts/.env` içine (0600) yazar; Azure tarafında `infra/deploy.sh`
her dağıtımda yeni parola üretir.

```bash
# Yeni güçlü password
NEW_PW='$(openssl rand -base64 24 | tr -d "=+/" | head -c 20)A1!'
echo "${NEW_PW}"

# Container'da güncelle (down/up gerektirir — volume kalır)
docker compose -f scripts/docker-compose.yml down
# .env dosyasını güncelle: DMCSHOP_SA_PASSWORD=${NEW_PW}
docker compose -f scripts/docker-compose.yml up -d

# Hem mevcut SQL'de hem container env'inde güncel olmalı.
# İlk başlangıçtan sonra SA password kalıcı veritabanına yazılır;
# tekrar başlatma SP yeni değeri kullanır.
```

Azure VM'de: `.env` yerine `appsettings.Production.json` veya **Azure Key Vault**.

### 2.1 Web uygulaması için kısıtlı SQL kullanıcısı

Web uygulaması `sa` ile bağlanmaz. `infra/deploy.sh` dağıtım sırasında
`scripts/create-web-user.sh` ile `dmcshop_web` kullanıcısını kurar ve
`/etc/dmcshop/web.env` içine yalnız onun bağlantı dizesini yazar. `sa` kurulum, embedding
üretimi, yedek ve bakım için kalır.

| Kapsam | İzin | Neden |
| --- | --- | --- |
| `shop`, `graph`, `vector` şemaları | `SELECT` | katalog, arama, fraud, öneri, `VECTOR_SEARCH` |
| `vector.query_log` | `INSERT` | asistan ve arama denetim kaydı |
| Sunucu (login) | `VIEW SERVER PERFORMANCE STATE` | `/olcum` sürüm, CPU, bellek (`sys.dm_os_sys_info`) |

Sunucu kapsamlı iznin sınırı: salt okunur DMV iznidir, veri okutmaz ve ayar değiştirtmez,
ama sunucudaki tüm oturum ve sorgu istatistiklerini görür. `/olcum` sayfası gerekmiyorsa
`REVOKE VIEW SERVER PERFORMANCE STATE FROM dmcshop_web` ile geri alınır, sayfa o zaman hata verir.
`ops` şeması, DDL, `ALTER`, `sp_configure`, `UPDATE`, `DELETE`, `EXECUTE` verilmez.

Var olan bir VM'de geçiş:

```bash
ssh dmcshop@<vm> 'cd ~/dmcshop-sql2025 && \
  DMCSHOP_SA_PASSWORD="<sa parolası>" \
  DMCSHOP_WEB_PASSWORD="<yeni 16+ karakterli parola>" ./scripts/create-web-user.sh'
# sonra /etc/dmcshop/web.env içindeki iki bağlantı dizesini User Id=dmcshop_web ve
# yeni parola ile güncelle, ardından: sudo systemctl restart dmcshop-web
```

Doğrulama (sunucu, `dmcshop_web` ile): `scripts/tests/web-user.test.sh`.

---

## 3 — Azure Key Vault entegrasyonu

Connection string + SA password + Azure OpenAI API key:

```bash
KV_NAME="kv-dmcshop-$(uuidgen | cut -c1-8)"
az keyvault create -g rg-dmcshop-demo -n "${KV_NAME}" -l westeurope

az keyvault secret set --vault-name "${KV_NAME}" --name SAPassword     --value "<güçlü>"
az keyvault secret set --vault-name "${KV_NAME}" --name OpenAIApiKey   --value "<key>"
az keyvault secret set --vault-name "${KV_NAME}" --name OpenAIEndpoint --value "https://..."
```

.NET tarafı `Azure.Extensions.AspNetCore.Configuration.Secrets` paketi + `IConfiguration`:

```csharp
builder.Configuration.AddAzureKeyVault(
    new Uri($"https://{Environment.GetEnvironmentVariable("KV_NAME")}.vault.azure.net/"),
    new DefaultAzureCredential());
```

VM Managed Identity üzerinden erişim — IAM rolü: "Key Vault Secrets User".

---

## 4 — TLS / HTTPS

[infra/caddy/README.md](caddy/README.md) içinde Caddy reverse proxy + Let's Encrypt
talimatı. Domain ihtiyacı var (`demo.dmcshop.dmcteknoloji.com` gibi A-record).

Self-signed alternatif (workshop için yeterli, tarayıcı uyarısı verir):
```bash
# Container içinde Kestrel HTTPS endpoint
# appsettings.json: Kestrel.Endpoints.Https sertifika referansı
# Veya Caddy self-signed mode
```

---

## 5 — Log retention

`vector.query_log` ve `ops.rest_call_log` sürekli büyür. **`sql/40-retention.sql`**
`ops.sp_purge_logs` proc'unu kurar. Günlük cron:

```bash
# crontab -e
0 3 * * * /opt/mssql-tools18/bin/sqlcmd -C -S localhost -U sa -P "${DMCSHOP_SA_PASSWORD}" -d dmcshop -Q "EXEC ops.sp_purge_logs @days = 90"
```

---

## 6 — Cost optimization: scheduled stop

`scripts/vm-schedule.sh start|stop` ile manuel veya GitHub Actions cron:

```yaml
# .github/workflows/vm-schedule.yml
on:
  schedule:
    - cron: '0 6 * * 1-5'    # hafta içi 06:00 UTC start
    - cron: '0 18 * * 1-5'   # hafta içi 18:00 UTC stop
jobs:
  toggle:
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v4
      - uses: azure/login@v2
        with:
          creds: ${{ secrets.AZURE_CREDENTIALS }}
      - run: |
          if [ "$(date -u +%H)" = "06" ]; then ./scripts/vm-schedule.sh start
          else ./scripts/vm-schedule.sh stop; fi
```

Maliyet düşüşü: B4ms 16h × 5 gün/hafta ≈ 80h/ay → ~$25/ay (eskiden ~$130/ay).

---

## 7 — Yedek, doğrulama ve geri yükleme

### 7.1 Yedek alma

VM içinde `crontab -e`:

```cron
0 2 * * *  /home/dmcshop/dmcshop-sql2025/scripts/backup.sh
```

`scripts/backup.sh` sırayla şunları yapar ve herhangi biri başarısız olursa sıfırdan farklı
kodla çıkar, yarım dosyaları siler, eski yedeklere dokunmaz:

1. `BACKUP DATABASE ... WITH CHECKSUM` (`sqlcmd -b`, SQL hatası betiği durdurur)
2. `RESTORE VERIFYONLY ... WITH CHECKSUM`
3. VM'e kopyalama, konteynerdeki dosyayla SHA-256 karşılaştırması, `<dosya>.sha256` yazımı
4. Rotasyon: yalnız 1-3 başarılıysa `RETAIN_DAYS` günden eski `.bak` ve `.sha256` dosyaları silinir

Ortam değişkenleri: `BACKUP_DIR` (`/backups`), `RETAIN_DAYS` (7), `DMCSHOP_DB` (`dmcshop`),
`DMCSHOP_SQL_CONTAINER` (`dmcshop-mssql`).

`VERIFYONLY` yedeğin okunabildiğini gösterir, geri yüklenebildiğini göstermez. Bunun için 7.2.

### 7.2 Geri yükleme testi (ayrı SQL örneğinde)

```bash
scripts/restore-verify.sh                      # BACKUP_DIR içindeki en yeni yedek
scripts/restore-verify.sh /backups/dmcshop_20261206_020000.bak
```

Betik yedeği üretimden ayrı, geçici bir SQL Server konteynerine (aynı imaj etiketi, port yayınlamaz,
rastgele parola) geri yükler, işi bitince konteyneri siler. Üretim veritabanına dokunmaz.
Sırayla: SHA-256, `RESTORE ... WITH CHECKSUM`, `DBCC CHECKDB`, `shop.product`, `shop.customer`,
`shop.[order]` satır sayıları, vektör indeksi varsa `VECTOR_SEARCH` ile bir arama.

Çıkış kodları: 20 SHA-256 uyuşmuyor, 21 geri yükleme başarısız, 22 `CHECKDB` hata verdi,
23 anahtar tablo boş ya da arama sonuç vermedi, 24 geçici konteyner başlamadı.

Haftalık çalıştırma önerisi:

```cron
0 4 * * 0  /home/dmcshop/dmcshop-sql2025/scripts/restore-verify.sh >> /var/log/dmcshop-restore-verify.log 2>&1
```

Geçici örnek `MSSQL_MEMORY_LIMIT_MB=1536` ile sınırlanır (`VERIFY_MEMORY_MB`). 8 GB'lık demo VM'de
SQL Server (3 GB) ve Ollama (~2,5 GB) zaten çalışıyor. Bu betik o VM'de ölçülmedi, bellek sıkışırsa
yedeği başka bir makineye alıp orada çalıştırın (Docker yeterli).

### 7.3 Harici saklama ve saklama süresi

`/backups` VM diskindedir. VM ya da diski kaybolursa yedek de gider, bu yüzden tek başına yedek sayılmaz.
Aşağıdaki öneri denenmedi, Azure kaynağı gerektirir:

- Ayrı bir depolama hesabında (tercihen başka bölge) bir blob kapsayıcısı. VM'in yönetilen kimliğine
  yalnız o kapsayıcı için `Storage Blob Data Contributor` rolü.
- `backup.sh` bittikten sonra `.bak` ve `.sha256` dosyalarının yüklenmesi:
  `az storage blob upload --auth-mode login --account-name <hesap> --container-name dmcshop-yedek --file <dosya> --name <ad>`
- Saklama: VM'de 7 gün (`RETAIN_DAYS`), blob tarafında yaşam döngüsü kuralıyla 30 gün.
- Demo verisi `bootstrap.sh` + `embed-products.sh` ile yaklaşık 3 dakikada yeniden üretilebilir.
  Yedek asıl olarak `vector.query_log` geçmişi ve elle yapılan değişiklikler için anlamlıdır.

### 7.4 VM kaybında geri yükleme adımları

1. `infra/deploy.sh` ile yeni VM, ya da `docker compose -f scripts/docker-compose.yml up -d` ile yeni SQL Server.
2. Yedeği ve `.sha256` dosyasını harici depodan indirin.
3. Önce `scripts/restore-verify.sh <yedek>` ile ayrı örnekte doğrulayın. Başarısızsa bir önceki yedeği deneyin.
4. Üretim örneğine geri yükleme:

```bash
docker cp dmcshop_YYYYMMDD_HHMMSS.bak dmcshop-mssql:/var/opt/mssql/backup/
docker exec dmcshop-mssql /opt/mssql-tools18/bin/sqlcmd -b -C -S localhost -U sa -P "$DMCSHOP_SA_PASSWORD" -Q \
  "RESTORE DATABASE dmcshop FROM DISK = N'/var/opt/mssql/backup/dmcshop_YYYYMMDD_HHMMSS.bak' WITH REPLACE, CHECKSUM, RECOVERY"
docker exec dmcshop-mssql rm /var/opt/mssql/backup/dmcshop_YYYYMMDD_HHMMSS.bak
```

5. `scripts/embed-products.sh` ile embedding kapsamı ve vektör indeksi doğrulaması.
6. `sudo systemctl restart dmcshop-web`.

Not: Bu adımların geri yükleme çekirdeği (`RESTORE ... WITH CHECKSUM`, `CHECKDB`, vektör indeksiyle arama)
`scripts/tests/backup.test.sh` içinde denendi. Üretim örneğine doğrudan `REPLACE` ile yükleme ve Azure adımları
denenmedi.

Azure tarafı için **Azure Backup** de değerlendirilebilir. VM disk anlık görüntüsü ek önlemdir:

```bash
az snapshot create -g rg-dmcshop-demo -n dmcshop-vm-osdisk-snap-$(date +%Y%m%d) \
    --source $(az vm show -g rg-dmcshop-demo -n dmcshop-vm --query storageProfile.osDisk.managedDisk.id -o tsv)
```

---

## 8 — Container security

`scripts/docker-compose.yml`:
- ✅ `restart: unless-stopped` (eklendi)
- ⚠ Container root user — production için non-root user
- ⚠ `MSSQL_PID=Developer` — production için Enterprise lisansı

---

## 9 — Audit & monitoring

- **Application Insights** entegrasyonu: `services.AddApplicationInsightsTelemetry()`
- **Query Store**: `ALTER DATABASE dmcshop SET QUERY_STORE = ON` zaten açık — yavaş sorguları izle
- **vector.query_log** dashboard'u: hangi sorgular kaç kez geldi, ortalama latency

---

## 10 — Bağımlılık tarama

```bash
dotnet list package --outdated
dotnet list package --vulnerable
```

Azure Defender for Cloud → Container vulnerabilities.

## Sızmış varsayılan parola hakkında

Deponun ilk sürümlerinde kurulum betiklerinde sabit bir SA parolası vardı ve depo
herkese açık. Parola yedi commit'te, on dosyada geçti.

Durum ölçüldü ve şöyle kapatıldı:

- Parola **döndürüldü**. Kurulum artık her seferinde rastgele üretiyor
  (`scripts/sa-password.sh`, `infra/deploy.sh`), canlı sunucuda farklı bir değer
  kullanılıyor ve eski parolayla giriş denemesi reddediliyor. Ölçülerek doğrulandı.
- Bugünkü ağaçta parola metni **hiçbir dosyada geçmiyor**, açıklama satırlarında bile.
- Git **geçmişi yeniden yazılmadı**. Yazmak mevcut bütün klonları ve çatalları
  bozar, üstelik sızmış bir sırrı geçmişten silmek onu güvenli yapmaz: doğru
  karşılık döndürmektir ve döndürüldü.

Aynı durumla karşılaşırsanız sıra şudur: önce döndür, sonra ağaçtan temizle,
geçmişi yeniden yazmayı yalnızca sır hala geçerliyse ve döndürülemiyorsa düşün.
