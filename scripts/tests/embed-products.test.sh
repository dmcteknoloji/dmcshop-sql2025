#!/usr/bin/env bash
# ============================================================================
# scripts/tests/embed-products.test.sh
# embed-products.sh ve embed-products CLI komutunu gercek SQL Server 2025 CU8
# konteynerinde, gercek sema ve seed betikleriyle dener. Ollama yerine
# mock_ollama.py kullanilir (hata ve kismi basari senaryolari icin).
#
# Onkosul: docker, sqlcmd, dotnet, python3. Calistirma:
#   scripts/tests/embed-products.test.sh
# ============================================================================
set -uo pipefail
# shellcheck source=scripts/tests/lib.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib.sh"

echo "SQL Server 2025 konteyneri baslatiliyor"
start_sql
"${SCRIPTS_DIR}/bootstrap.sh" >"${WORK}/bootstrap.log" 2>&1 \
    || { echo "bootstrap basarisiz"; tail -20 "${WORK}/bootstrap.log"; exit 2; }

echo "CLI derleniyor"
dotnet build "${REPO_ROOT}/app/src/DMCShop.Cli" -c Release -v q >"${WORK}/build.log" 2>&1 \
    || { echo "derleme basarisiz"; tail -20 "${WORK}/build.log"; exit 2; }
export DMCSHOP_EMBED_CMD="dotnet ${REPO_ROOT}/app/src/DMCShop.Cli/bin/Release/net10.0/dmcshop.dll embed-products"
export DMCSHOP_EMBED_LOG="${WORK}/embed.log"
export EMBED_BATCH=10

MOCK_PID=""
start_mock() { # start_mock [basarili_istek_sayisi]
    stop_mock
    MOCK_PORT="$(free_port)"
    rm -f "${WORK}/count"
    python3 "${TESTS_DIR}/mock_ollama.py" "${MOCK_PORT}" "${WORK}/count" "$@" &
    MOCK_PID=$!
    BG_PIDS+=("${MOCK_PID}")
    export DMCSHOP_Provider__Ollama__Endpoint="http://127.0.0.1:${MOCK_PORT}"
    sleep 1
}
stop_mock() { [[ -n "${MOCK_PID}" ]] && kill "${MOCK_PID}" 2>/dev/null; MOCK_PID=""; }
requests() { cat "${WORK}/count" 2>/dev/null || echo 0; }
run() { "${SCRIPTS_DIR}/embed-products.sh" >"${WORK}/run.out" 2>&1; local r=$?; [[ -n "${DEBUG_TEST:-}" ]] && cat "${WORK}/run.out" >&2; echo "${r}"; }

total="$(sqlq "SELECT COUNT(*) FROM shop.product")"
echo "katalog: ${total} urun"

echo
echo "1) Komut hata verirse betik sifirdan farkli kodla cikar ve neden gorunur"
start_mock 0
rc="$(run)"
check "cikis kodu 11" 11 "${rc}"
grep -q "Embedding uretimi basarisiz" "${WORK}/run.out" && grep -q "500 (Internal Server Error)" "${WORK}/run.out" \
    && ok "hata nedeni ciktida gorunuyor (HTTP 500)" || bad "hata nedeni ciktida yok"
check "eksik embedding degismedi" "${total}" "$(sqlq "SELECT COUNT(*) FROM vector.product_embedding WHERE embedding_bge_1024 IS NULL")"

echo
echo "2) Yarim kalan uretim: 25 istek basarili, sonrasi hata"
start_mock 25
rc="$(run)"
check "cikis kodu 11" 11 "${rc}"
written="$(sqlq "SELECT COUNT(*) FROM vector.product_embedding WHERE embedding_bge_1024 IS NOT NULL")"
check "yalniz tamamlanan 2 batch yazildi" 20 "${written}"

echo
echo "3) Tekrar calistirma yalniz eksik satirlardan devam eder, indeks kurulur"
start_mock
rc="$(run)"
check "cikis kodu 0" 0 "${rc}"
check "yalniz eksik $((total - written)) satir icin istek yapildi" "$((total - written))" "$(requests)"
check "eksik embedding" 0 "$(sqlq "SELECT COUNT(*) FROM vector.product_embedding WHERE embedding_bge_1024 IS NULL")"
check "indeks kullanilabilir" 1 "$(sqlq "SELECT COUNT(*) FROM sys.indexes WHERE object_id=OBJECT_ID('vector.product_embedding') AND name='vix_pe_bge' AND type=8 AND is_disabled=0")"

echo
echo "4) Hazir kurulumun ikinci calismasi indeksi yeniden olusturmaz"
# Vektor indeksine extended property konamiyor; indeks silme olaylarini
# veritabani DDL tetikleyicisiyle sayiyoruz (DROP_INDEX olayi dusuyor).
sqlcmd -C -I -S "${DMCSHOP_HOST}" -U sa -P "${DMCSHOP_SA_PASSWORD}" -d dmcshop -b -Q "
CREATE TABLE dbo.idxlog (ev NVARCHAR(100) NOT NULL);" >/dev/null 2>&1
sqlcmd -C -I -S "${DMCSHOP_HOST}" -U sa -P "${DMCSHOP_SA_PASSWORD}" -d dmcshop -b -Q "
CREATE TRIGGER trg_idxlog ON DATABASE FOR DDL_INDEX_EVENTS AS
    INSERT dbo.idxlog (ev) VALUES (EVENTDATA().value('(/EVENT_INSTANCE/EventType)[1]', 'nvarchar(100)'));" >/dev/null 2>&1
check "indeks olay izleyicisi kuruldu" 1 "$(sqlq "SELECT COUNT(*) FROM sys.triggers WHERE name='trg_idxlog'")"
drops_before="$(sqlq "SELECT COUNT(*) FROM dbo.idxlog WHERE ev='DROP_INDEX'")"
start_mock
rc="$(run)"
check "cikis kodu 0" 0 "${rc}"
check "embedding istegi yapilmadi" 0 "$(requests)"
check "indeks silinmedi, yeniden kurulmadi" "${drops_before}" "$(sqlq "SELECT COUNT(*) FROM dbo.idxlog WHERE ev='DROP_INDEX'")"
grep -q "atlaniyor" "${WORK}/run.out" && ok "cikti atlandigini soyluyor" || bad "cikti atlandigini soylemiyor"

echo
echo "5) Yeni urun eklenince yalniz o urun icin uretilir, indeks yeniden kurulur"
sqlcmd -C -I -S "${DMCSHOP_HOST}" -U sa -P "${DMCSHOP_SA_PASSWORD}" -d dmcshop -b -Q "
INSERT INTO shop.product (product_id, sku, name, category_id, price, description_tr, description_en)
SELECT (SELECT MAX(product_id) + 1 FROM shop.product), 'TEST-NEW-1', N'Test urunu', MIN(category_id), 10, N'Yeni urun', N'New product' FROM shop.product_category" >/dev/null 2>&1 \
  || echo "  (urun ekleme basarisiz, sema farkli olabilir)"
newcount="$(sqlq "SELECT COUNT(*) FROM shop.product")"
check "urun eklendi" "$((total + 1))" "${newcount}"
start_mock
rc="$(run)"
check "cikis kodu 0" 0 "${rc}"
check "tek istek yapildi" 1 "$(requests)"
check "yazilacak is varken indeks DML icin kaldirildi (1 DROP_INDEX)" "$((drops_before + 1))" "$(sqlq "SELECT COUNT(*) FROM dbo.idxlog WHERE ev='DROP_INDEX'")"
check "eksik embedding" 0 "$(sqlq "SELECT COUNT(*) FROM vector.product_embedding WHERE embedding_bge_1024 IS NULL")"

echo
echo "6) Komut 0 ile bitip hicbir sey yazmazsa betik yakalar (kapsam dogrulamasi)"
sqlcmd -C -I -S "${DMCSHOP_HOST}" -U sa -P "${DMCSHOP_SA_PASSWORD}" -d dmcshop -b -Q "DROP INDEX vix_pe_bge ON vector.product_embedding;" >/dev/null 2>&1
sqlcmd -C -I -S "${DMCSHOP_HOST}" -U sa -P "${DMCSHOP_SA_PASSWORD}" -d dmcshop -b -Q "UPDATE vector.product_embedding SET embedding_bge_1024 = NULL WHERE product_id = (SELECT MIN(product_id) FROM vector.product_embedding);" >/dev/null 2>&1
check "bir embedding bosaltildi" 1 "$(sqlq "SELECT COUNT(*) FROM vector.product_embedding WHERE embedding_bge_1024 IS NULL")"
rc="$(DMCSHOP_EMBED_CMD=true run)"
check "cikis kodu 12" 12 "${rc}"
grep -q "1 urunun embedding'i eksik" "${WORK}/run.out" && ok "eksik sayisi ciktida gorunuyor" || bad "eksik sayisi ciktida yok"

echo
echo "7) Duzelince ayni betik tamamlanir"
start_mock
rc="$(run)"
check "cikis kodu 0" 0 "${rc}"
check "arama dogrulamasi ciktida" 1 "$(grep -c 'arama calisiyor' "${WORK}/run.out")"

stop_mock
summary
