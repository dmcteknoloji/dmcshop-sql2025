#!/usr/bin/env bash
# ============================================================================
# scripts/embed-products.sh
# vector.product_embedding icin eksik satirlari ekler, eksik embedding'leri
# uretir ve DiskANN indeksini dogrular. setup.sh bunu cagirir; tek basina da
# calistirilabilir. Yeniden calistirilabilir:
#   - katalog ve indeks tamamsa hicbir sey yapmaz (indeks yeniden kurulmaz)
#   - yarim kalmis uretimde yalniz eksik satirlardan devam eder
#   - uretim hata verirse sifirdan farkli kodla cikar, nedeni logda gorunur
#
# Cikis kodlari:
#   0  katalog tam ve indeks kullanilabilir
#   10 SQL sorgusu basarisiz
#   11 embedding komutu basarisiz (log dosyasinin son satirlari basilir)
#   12 komut bitti ama eksik embedding kaldi
#   13 indeks olusmadi ya da arama yapilamiyor
#
# Ortam:
#   DMCSHOP_HOST, DMCSHOP_SA_PASSWORD   baglanti (sa-password.sh dolduruyor)
#   EMBED_BATCH                         varsayilan 32
#   DMCSHOP_EMBED_CMD                   embedding komutunu degistirir (test icin).
#                                       Bos birakilirsa dotnet CLI calisir.
#   DMCSHOP_EMBED_LOG                   komut ciktisinin yazilacagi dosya
# ============================================================================

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
# shellcheck source=scripts/sa-password.sh
source "${SCRIPT_DIR}/sa-password.sh"

: "${DMCSHOP_HOST:=127.0.0.1,1433}"
: "${EMBED_BATCH:=32}"
: "${DMCSHOP_EMBED_LOG:=${TMPDIR:-/tmp}/dmcshop-embed-$$.log}"

say()  { printf '\n\033[1;35m==>\033[0m %s\n' "$*"; }
fail() { local code="$1"; shift; printf '\033[1;31mHATA\033[0m %s\n' "$*" >&2; exit "${code}"; }

# Tek sayi donen sorgu. Hata olursa betik 10 ile durur.
sql_scalar() {
    local out
    out="$(sqlcmd -C -I -S "${DMCSHOP_HOST}" -U sa -P "${DMCSHOP_SA_PASSWORD}" \
                  -d dmcshop -b -h -1 -W -Q "SET NOCOUNT ON; $1")" \
        || fail 10 "SQL sorgusu basarisiz: $1"
    out="${out%%$'\n'*}"
    printf '%s' "${out//[[:space:]]/}"
}

sql_run() {
    local timeout="$1" query="$2"
    sqlcmd -C -I -t "${timeout}" -S "${DMCSHOP_HOST}" -U sa -P "${DMCSHOP_SA_PASSWORD}" \
           -d dmcshop -b -Q "${query}" >/dev/null \
        || fail 10 "SQL komutu basarisiz: ${query:0:80}"
}

# Kataloktaki urunlerden embedding'i olmayan ya da hic satiri olmayan sayisi.
missing_count() {
    sql_scalar "SELECT COUNT(*) FROM shop.product p
                LEFT JOIN vector.product_embedding pe ON pe.product_id = p.product_id
                WHERE pe.product_id IS NULL OR pe.embedding_bge_1024 IS NULL"
}

index_ready() {
    local n
    n="$(sql_scalar "SELECT COUNT(*) FROM sys.indexes
                     WHERE object_id = OBJECT_ID('vector.product_embedding')
                       AND name = 'vix_pe_bge' AND type = 8 AND is_disabled = 0")" \
        || exit 10   # if/|| icinde set -e calismaz; SQL hatasini "indeks yok" sanma
    [[ "${n}" == "1" ]]
}

run_embed_cmd() {
    if [[ -n "${DMCSHOP_EMBED_CMD:-}" ]]; then
        # shellcheck disable=SC2086
        ${DMCSHOP_EMBED_CMD} --only-missing --skip-index --batch "${EMBED_BATCH}"
    else
        dotnet run --project "${REPO_ROOT}/app/src/DMCShop.Cli" -c Release -- \
            embed-products --only-missing --skip-index --batch "${EMBED_BATCH}"
    fi
}

total="$(sql_scalar "SELECT COUNT(*) FROM shop.product")"
[[ "${total}" -gt 0 ]] || fail 12 "shop.product bos, embedding uretilecek katalog yok"

before="$(missing_count)"
echo "  katalog:   ${total} urun, ${before} eksik embedding"

if [[ "${before}" -eq 0 ]] && index_ready; then
    echo "  katalog ve indeks tam, atlaniyor (indeks yeniden olusturulmadi)"
else
    if [[ "${before}" -gt 0 ]]; then
        # DiskANN indeksi varken DML yasak: yalniz yazilacak is varsa kaldir.
        say "Eksik embedding satirlari (${before})"
        sql_run 60 "
IF EXISTS (SELECT 1 FROM sys.indexes WHERE name = 'vix_pe_bge'
           AND object_id = OBJECT_ID('vector.product_embedding'))
    DROP INDEX vix_pe_bge ON vector.product_embedding;"
        # Ayri toplu is: ayni batch'te DROP'tan sonraki DML bazen 42231 veriyor.
        sql_run 60 "
INSERT INTO vector.product_embedding (product_id, source_text)
SELECT p.product_id, CONCAT(p.name, N'. ', c.name, N'. ', p.description_tr)
FROM   shop.product p
JOIN   shop.product_category c ON c.category_id = p.category_id
WHERE  NOT EXISTS (SELECT 1 FROM vector.product_embedding pe WHERE pe.product_id = p.product_id);"

        say "Embedding uretimi (Ollama bge-m3), log: ${DMCSHOP_EMBED_LOG}"
        rc=0
        # Cikis kodunu yutma: log dosyasina yaz, kodu sakla, sonra karar ver.
        run_embed_cmd >"${DMCSHOP_EMBED_LOG}" 2>&1 || rc=$?
        grep -E '^[0-9]+:|[0-9]+/[0-9]+' "${DMCSHOP_EMBED_LOG}" | tail -5 || true
        if [[ "${rc}" -ne 0 ]]; then
            echo "--- komut ciktisinin son satirlari ---" >&2
            tail -20 "${DMCSHOP_EMBED_LOG}" >&2 || true
            fail 11 "embedding komutu ${rc} koduyla bitti (tam log: ${DMCSHOP_EMBED_LOG}). Tekrar calistirmak yalniz eksik satirlardan devam eder."
        fi
    fi

    after="$(missing_count)"
    echo "  bitis:     ${after} eksik embedding"
    [[ "${after}" -eq 0 ]] \
        || fail 12 "${after} urunun embedding'i eksik. Ollama ve model durumunu kontrol edip tekrar calistirin."

    if index_ready; then
        echo "  indeks zaten var"
    else
        say "DiskANN vector index (50K vector ~70 sn, 120 vector ~1 sn)"
        sql_run 600 "
IF EXISTS (SELECT 1 FROM sys.indexes WHERE name = 'vix_pe_bge'
           AND object_id = OBJECT_ID('vector.product_embedding'))
    DROP INDEX vix_pe_bge ON vector.product_embedding;
CREATE VECTOR INDEX vix_pe_bge
ON vector.product_embedding (embedding_bge_1024)
WITH (METRIC = 'cosine', TYPE = 'DiskANN', MAXDOP = 4);"
    fi
fi

# ---- dogrulama: kapsam + indeks + gercek arama ----------------------------
final="$(missing_count)"
[[ "${final}" -eq 0 ]] || fail 12 "dogrulama: ${final} eksik embedding var"
index_ready || fail 13 "dogrulama: vix_pe_bge yok ya da kullanilamiyor"

# Kayitli bir vektoru sorgu olarak kullanip indeks uzerinden 1 sonuc iste.
hit="$(sql_scalar "
DECLARE @v VECTOR(1024) = (SELECT TOP 1 embedding_bge_1024 FROM vector.product_embedding
                           WHERE embedding_bge_1024 IS NOT NULL ORDER BY product_id);
SELECT COUNT(*) FROM VECTOR_SEARCH(
    TABLE = vector.product_embedding, COLUMN = embedding_bge_1024,
    SIMILAR_TO = @v, METRIC = 'cosine', TOP_N = 1)")"
[[ "${hit}" == "1" ]] || fail 13 "dogrulama: VECTOR_SEARCH sonuc dondurmedi (${hit})"

echo "  dogrulandi: ${total} urun, 0 eksik embedding, indeks vix_pe_bge ile arama calisiyor"
