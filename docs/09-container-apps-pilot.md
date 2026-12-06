# Container Apps pilotu (taslak)

Durum: imaj, IaC taslağı ve replika testleri hazır. Azure'da hiçbir şey çalıştırılmadı, hiçbir Azure kaynağı oluşturulmadı. Bu belge neyin yapıldığını, neyin ölçüldüğünü ve pilotu Azure'da kimin neyi çalıştıracağını yazar.

Konu: web katmanını (Blazor Server, `DMCShop.Web`) Azure Container Apps üzerinde birden fazla replikayla çalıştırmak. SQL Server ve Ollama ilk pilotta yerinde kalır (aynı VM).

## 1. Depodaki parçalar

| Parça | Dosya | Durum |
| --- | --- | --- |
| Container imajı | `Dockerfile`, `.dockerignore` | Yerelde derlendi ve çalıştırıldı |
| Ortak anahtar halkası | `app/src/DMCShop.Web/Program.cs` (`DataProtection__KeysPath`) | Yerelde iki replikayla ölçüldü |
| Readiness ve liveness noktaları | `/health/live`, `/health/ready` (issue #8) | Yerelde ölçüldü |
| IaC taslağı | `infra/containerapps/main.bicep` | `az bicep build` ile derlendi, Azure'a gönderilmedi |
| Replika testi | `scripts/tests/container.test.sh` | 17/17 |

## 2. Bağımlılık analizi

Kod okunarak çıkarıldı. "Ölçüldü" yazmayan satır ölçülmedi.

| Bağımlılık | Bugünkü durum | Çoklu replikada ne olur | Pilotta yapılan |
| --- | --- | --- | --- |
| SQL Server | VM'de `127.0.0.1:1433`, `max server memory` 3 GB (`sql/09-server-memory.sql`) | Her replika kendi bağlantı havuzunu açar. Replika sayısı arttıkça toplam bağlantı ve eşzamanlı sorgu artar, SQL tarafı aynı kalır | `maxReplicas = 2`. Havuz ve worker thread doygunluğu ölçülecek (bölüm 6) |
| Ollama | VM'de `0.0.0.0:11434`, model bellekte kalıyor (`OLLAMA_KEEP_ALIVE=-1`, yaklaşık 2,5 GB), CPU ile çalışıyor | Replikalar aynı Ollama'ya gider. İstek paralelliği artar, Ollama kapasitesi artmaz. Sohbet çağrısı 120 sn, akış 5 dk zaman aşımıyla çalışıyor | Doygunluk ölçülecek, tavan replika sayısıyla belirlenecek |
| Blazor Server devre durumu | Bellekte, replikaya bağlı | İstemci başka replikaya düşerse devre bulunamaz, bağlantı kopar ve sayfa yenilenir | Oturum yakınlığı (`sticky`), tek revizyon modu |
| Data Protection anahtarları | Konteynerin yerel diski | Her replika kendi anahtarını üretir. Bir replikanın verdiği antiforgery belirteci ve çerezi diğerinde çözülemez | Ortak dizin (`DataProtection__KeysPath`), Azure Files. Ölçüldü: ortak dizinle iki replika tek anahtar kullanıyor, dizin verilmeyince farklı anahtar üretiyor |
| Ön uç ve TLS | VM'de Caddy | Container Apps ingress TLS'i sonlandırır, uygulama düz HTTP görür | Imajda `ASPNETCORE_FORWARDEDHEADERS_ENABLED=true` |
| Gizli bilgi | `/etc/dmcshop/web.env` | Container Apps `secret` | Bağlantı dizesi `secretRef` ile, `appsettings.json`'daki yer tutucu parolayla bağlanılamaz |
| Port | VM'de 80 | Kök olmayan kullanıcı 1024 altı portu açamaz | Imaj 8080 dinler |
| Statik dosyalar, `sql/2*.sql` | Yayın dizininde | Imajda | `Dockerfile` `sql/` klasörünü kopyalar |

## 3. Bağımlılık konumu ve kapasite sınırları

İlk pilotta SQL ve Ollama VM'de kalır. Sonuçları:

- VM'in SQL'i yalnız loopback'te dinliyor (`scripts/docker-compose.yml`) ve NSG'de yalnız 22, 80, 443 açık. Container Apps ortamının VM'e ulaşması için ya bir VNet bağlantısı ya da SQL ve Ollama'nın VM'in özel IP'sinde dinlemesi gerekir. **1433 ve 11434'ü genel internete açmak bu pilotun parçası değildir.** Bicep taslağında `infrastructureSubnetId` bu yüzden var. Boş bırakılırsa ortam genel ağda çalışır ve VM'e özel IP ile ulaşamaz.
- 8 GB'lık VM (B2ms) SQL (3 GB tavan) ve Ollama (yaklaşık 2,5 GB) ile zaten dolu. Replika eklemek VM'e yük bindirir ama VM belleğini artırmaz. Pilotun en çok sınanacak sorusu bu.
- Web replikasının kaynak boyutu taslakta 1 vCPU ve 2 GiB. Bu değer varsayımdır, ölçülmedi.
- `maxReplicas` ilk pilotta 2. Daha yükseği SQL ve Ollama ölçümleri çıkana kadar anlamsız.

Karar bekleyen konu: pilotta VM'e özel erişim mi kurulacak, yoksa SQL'in bir kopyası Azure'da mı (Azure SQL değil, motor SQL Server 2025 CU8 ve DiskANN gerektiriyor) çalışacak. Bu belge VM'e özel erişimi varsayıyor.

## 4. Imaj

```bash
docker build -t dmcshop-web:1.0.0 .
docker run --rm -p 8080:8080 \
  -e ConnectionStrings__DMCShop="Server=<sql>,1433;Database=dmcshop;User Id=<kullanici>;Password=<parola>;Encrypt=true" \
  -e Provider__Ollama__Endpoint="http://<ollama>:11434" \
  dmcshop-web:1.0.0
```

Imaj SQL ve Ollama içermez. `appsettings.json` public depoda ve yer tutucu parola taşıyor, bağlantı dizesi her zaman çalışma anında verilmeli. Yerelde ölçülen boyut 314 MB (arm64). Kök olmayan kullanıcı (`app`, uid 1654) ile çalışır.

Ortak anahtar halkası için `DataProtection__KeysPath=/keys` ve o dizine yazılabilir bir bağlama gerekir. Birden fazla replika varsa zorunludur.

## 5. Replika testi (yerelde, ölçüldü)

`scripts/tests/container.test.sh`: Dockerfile'dan imaj üretir, gerçek SQL Server 2025 CU8 ve sahte Ollama ucuna bağlı iki web replikası çalıştırır. 17 kontrol, 17 geçti.

- Imaj kök olmayan kullanıcıyla çalışıyor (uid 1654).
- Her iki replikada `/health/live` ve `/health/ready` 200, arama sonuç döndürüyor, `/_blazor/negotiate` yanıt veriyor.
- Ortak dizinle iki replika tek anahtar kullanıyor. Dizin verilmeyen iki replikanın anahtarı farklı. Negatif doğrulama: koddaki `PersistKeysToFileSystem` çıkarılınca test 17 kontrolden 1'inde düşüyor (ortak dizinde anahtar yok).
- SQL `docker pause` ile durdurulunca `/health/ready` 503, `/health/live` 200 kalıyor.
- `SIGTERM` ile replika çıkış kodu 0 ile kapanıyor.

Yerelde ölçülemeyenler, çünkü Azure ingress gerektiriyor: oturum yakınlığı, WebSocket yeniden bağlanma, replika kapanırken süren asistan akışı, KEDA ile 1, 2, 1 ölçekleme.

## 6. Kabul ölçütleri (öneri)

Eşikler öneridir. Önce mevcut VM üzerinde aynı yük ile taban değer ölçülmeli, eşikler o değere göre sabitlenmeli.

| Ölçüt | Nasıl ölçülür | Önerilen eşik |
| --- | --- | --- |
| Readiness | Yeni replika `Running` olduktan sonra `/health/ready` ilk 200'e kadar geçen süre | 60 sn içinde, yanlış pozitif yok |
| 1, 2, 1 ölçekleme | `minReplicas=1` ile sabit yük başlat, eşzamanlı istek eşiğini aş, replika sayısı 2'ye çıkmalı. Yük kalkınca 1'e dönmeli | Ölçekleme sırasında hata oranı 0, 2. replika hizmete girene kadar geçen süre kaydedilecek |
| Soğuk başlangıç | `minReplicas=0` ile ilk isteğin yanıt süresi | Kaydedilecek, `minReplicas=1` ile karşılaştırılacak. Eşik pilot sonunda belirlenir |
| p95 gecikme | `/api/retrieve?mode=hybrid`, `/api/rag/ask` ve ana sayfa için 5 dk sabit yük, VM'deki taban ile aynı betik | VM tabanının en çok %20 üstü |
| SQL doygunluğu | Yük sırasında `sys.dm_exec_requests`, `sys.dm_os_wait_stats`, worker thread ve bellek, SQL `max server memory` | Bellek baskısı ve `THREADPOOL` beklemesi yok |
| Ollama doygunluğu | Yük sırasında VM CPU ve bellek, `/api/chat` yanıt süresi | Sohbet çağrısı 120 sn zaman aşımına düşmüyor |
| Replika kaybı | Bir replika silinirken açık bir asistan akışı | Kullanıcı kesintiyi görüyor ve sayfayı yenileyince devam ediyor (akışın kendisi sürmez). Bu davranış kabul edilip edilmeyeceği ürün kararı |
| Oturum yakınlığı | Aynı tarayıcıdan 50 etkileşim, ikinci replikayı etkinleştirdikten sonra bağlantı kopuyor mu | Kopma yok. Yakınlık çerezi ve tek revizyon kısıtı kaydedilecek |
| VM'e geri dönüş | Bölüm 8 adımları | 15 dk içinde, kullanıcıya görünen kesinti 5 dk altında |

## 7. Pilot çalıştırma planı (Azure erişimi olan biri için, denenmedi)

1. Imajı Azure Container Registry'ye gönder. `AcrPull` yetkili user-assigned identity oluştur.
2. VM'e özel erişimi kur ve SQL ile Ollama'yı VM'in özel IP'sinde dinleyecek şekilde sınırla (genel IP'ye açma). Web için kısıtlı bir SQL kullanıcısı kullan, `sa` kullanma.
3. Taslağı önce derle ve `what-if` ile gözden geçir:
   ```bash
   az bicep build --file infra/containerapps/main.bicep
   az deployment group what-if -g <rg> --template-file infra/containerapps/main.bicep \
     --parameters containerImage=<acr>.azurecr.io/dmcshop-web:1.0.0 sqlConnectionString=<...> ollamaEndpoint=http://<vm-ozel-ip>:11434
   ```
4. Dağıt, `webUrl` çıktısını al, bölüm 6 ölçütlerini sırayla çalıştır, sonuçları bu belgeye tablo olarak ekle.
5. Pilot bitince `az group delete` ile temizle.

Yukarıdaki `az` komutları yazıldı, çalıştırılmadı.

## 8. VM'e geri dönüş

Pilot süresince VM'deki web (Caddy arkasında) çalışmaya devam eder ve DNS kaydı değiştirilmez. Pilot ayrı bir adresten (Container Apps FQDN) sınanır. Geri dönüş: Container App'i silmek ya da `minReplicas` ve `maxReplicas` değerlerini 0 yapmak yeterlidir, VM'de değişiklik gerekmez. DNS'i Container Apps'e çevirmek pilotun kapsamında değildir, ayrı karar ister.

## 9. Yapılmayanlar

- Azure'da kaynak oluşturulmadı, `az deployment` çalıştırılmadı, kayıt defterine imaj gönderilmedi. Gerekçe: ücretli ve geri alması maliyetli işlemler kurucunun onayı olmadan yapılmaz.
- Bicep taslağı yalnız derlendi. Yetkilendirme, VNet ve gerçek kaynak kısıtları (isim çakışması, bölge kotası) Azure'da doğrulanmadı.
- Oturum yakınlığı, WebSocket yeniden bağlanma, replika kapanırken devam eden akış, ölçekleme, soğuk başlangıç, p95 ve SQL ile Ollama doygunluğu ölçülmedi.
- SQL ve Ollama'nın VM'e özel erişimle sunulması tasarlanmadı, yalnız gereksinimi yazıldı.
