# Workshop API sözleşmesi

`/api/retrieve`, `/api/rank-of` ve `/api/rag/ask` uçlarının girdi aralıkları, süre ve eşzamanlılık bütçeleri. Kod: `app/src/DMCShop.Web/ApiContract.cs` ve `Program.cs`. Testler: `app/tests/DMCShop.Tests.Integration/ApiSozlesmeTests.cs`.

## Girdi aralıkları

| Parametre | Uçlar | Kural | Varsayılan |
| --- | --- | --- | --- |
| `q` | üçü de | zorunlu, boşluklar kırpılır, 1 ile 500 karakter | yok |
| `mode` | `/api/retrieve` | `hybrid` ya da `vector` (büyük küçük harf fark etmez) | `hybrid` |
| `k` | `/api/retrieve`, `/api/rank-of` kullanmaz | 1 ile 50 | 5 |
| `k` | `/api/rag/ask` | 1 ile 10 | 5 |
| `pool` | `/api/retrieve` | 0 (otomatik) ya da `k` ile 5000 arası | 0 |
| `pool` | `/api/rank-of` | 1 ile 1000 | 200 |
| `productId` | `/api/rank-of` | zorunlu, 1 ve üstü | yok |

Geçersiz girdi `400` ve `application/problem+json` döner. Hata alan adıyla gelir:

```json
{"title":"One or more validation errors occurred.","status":400,
 "errors":{"k":["k 1 ile 50 arasinda olmali (gelen: -1)."]}}
```

Sayı olmayan değer (`k=abc`) ve `int` aralığını aşan değer de aynı biçimde `400` döner. Doğrulama servise ve modele gitmeden önce yapılır, geçersiz istek embedding ya da SQL harcamaz.

## Bütçeler

| Bütçe | Uçlar | Varsayılan | Aşılınca |
| --- | --- | --- | --- |
| Toplam süre | `/api/retrieve`, `/api/rank-of` | 30 sn | `504` + `application/problem+json` |
| Toplam süre | `/api/rag/ask` | 100 sn | `504` + `application/problem+json` |
| Eşzamanlı istek | `/api/retrieve`, `/api/rank-of` | 8 çalışan, 8 kuyruk | `429` + `Retry-After: 5` |
| Eşzamanlı istek | `/api/rag/ask` | 2 çalışan, 2 kuyruk | `429` + `Retry-After: 5` |

Varsayılanların gerekçesi: Ollama soğuk model yüklemesi yaklaşık 18 sn ölçüldü (`scripts/docker-compose.yml`), Ollama sohbet istemcisinin zaman aşımı 120 sn. RAG bütçesi bunun altında tutuldu ki kullanıcı belirsiz bir `500` yerine `504` görsün. Ollama bu VM'de CPU üzerinde tek model çalıştırıyor, bu yüzden aynı anda 2 RAG isteğinin ötesi kuyrukta bekler.

Ayarlar `appsettings.json` içindeki `Api` bölümünde ya da ortam değişkeniyle (`Api__RagConcurrency=4`) değiştirilir:

```json
"Api": {
  "SearchTimeoutSeconds": 30, "RagTimeoutSeconds": 100,
  "SearchConcurrency": 8, "SearchQueue": 8,
  "RagConcurrency": 2, "RagQueue": 2
}
```

Eşzamanlılık sınırı süreç başınadır. Birden fazla replika çalışıyorsa toplam sınır replika sayısıyla çarpılır.

## İptal

İstemci bağlantıyı keserse ya da süre bütçesi dolarsa iptal belirteci `VectorSearchService` ve `RagAssistantService` üzerinden SQL komutuna ve Ollama/OpenAI isteğine ulaşır:

- SQL tarafında bekleyen komut iptal edilir (kilitte bekleyen sorguyla ölçüldü, sunucuda bekleyen istek kalmıyor).
- Model sağlayıcısına giden HTTP isteği iptal edilir.
- Süre dolduysa yanıt `504`. İstemci kopmuşsa yanıt yazılmaz.

## Örnekler

```bash
curl 'https://demo.dmcteknoloji.com/api/retrieve?q=kahve&mode=hybrid&k=3'          # 200
curl -i 'https://demo.dmcteknoloji.com/api/retrieve?q=kahve&k=100000'              # 400
curl -i 'https://demo.dmcteknoloji.com/api/rank-of?q=kahve&productId=-7'           # 400
curl -i 'https://demo.dmcteknoloji.com/api/rag/ask?q='                             # 400
```

## Davranış değişikliği

Önceki sürümde `q` boş olduğunda `200 []`, `mode` tanınmadığında sessizce `hybrid`, `k` negatif olduğunda boş liste ya da `500`, `/api/rag/ask` boş soruda modele gidip `200` dönüyordu. Bunlar artık `400`. `mode` verilmediğinde `400` yerine `hybrid` varsayılıyor. `izleme.yml` ve `haftalik.yml` (`q=kahve&mode=hybrid&k=3`) etkilenmez.
