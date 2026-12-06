#!/usr/bin/env bash
# ============================================================================
# scripts/tests/web-user.test.sh
# dmcshop_web kullanicisinin (sql/45-web-user.sql) yetkilerini gercek SQL Server
# 2025 CU8 konteynerinde sinar:
#   1) Web uygulamasi yalniz bu kullanici ile baglanip sayfalari ve API'leri sunar
#   2) Olagan web baglantisi DDL, veri degisikligi ve sunucu ayari yapamaz
#   3) Sunucu kapsamli izin geri alinirsa yalniz /olcum etkilenir
#
# Onkosul: docker, dotnet, python3, curl. Calistirma:
#   scripts/tests/web-user.test.sh
# ============================================================================
set -uo pipefail
# shellcheck source=scripts/tests/lib.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib.sh"

# IZIN_CIKAR=<desen>: desenle eslesen SQL satirlarini cikarip testin dustugunu gostermek icin.
SQL_FILE="${REPO_ROOT}/sql/45-web-user.sql"
# IZIN_EKLE=<sql>: fazladan izin vererek reddetme kontrollerinin yakaladigini gostermek icin.
if [[ -n "${IZIN_CIKAR:-}" || -n "${IZIN_EKLE:-}" ]]; then
    grep -v "${IZIN_CIKAR:-^$}" "${SQL_FILE}" >"${WORK}/45-web-user.sql"
    printf 'USE dmcshop;\nGO\n%s\nGO\n' "${IZIN_EKLE:-}" >>"${WORK}/45-web-user.sql"
    SQL_FILE="${WORK}/45-web-user.sql"
fi

echo "SQL Server 2025 konteyneri baslatiliyor"
start_sql
"${SCRIPTS_DIR}/bootstrap.sh" >"${WORK}/bootstrap.log" 2>&1 \
    || { echo "bootstrap basarisiz"; tail -20 "${WORK}/bootstrap.log"; exit 2; }

echo "CLI ve web derleniyor"
dotnet build "${REPO_ROOT}/app/src/DMCShop.Cli" -c Release -v q >"${WORK}/build.log" 2>&1 \
    || { echo "CLI derleme basarisiz"; tail -20 "${WORK}/build.log"; exit 2; }
dotnet publish "${REPO_ROOT}/app/src/DMCShop.Web" -c Release -o "${WORK}/web" --nologo -v q >"${WORK}/publish.log" 2>&1 \
    || { echo "web publish basarisiz"; tail -20 "${WORK}/publish.log"; exit 2; }

echo "Embedding ve indeks (sa ile, sahte Ollama)"
start_mock
DMCSHOP_EMBED_CMD="dotnet ${REPO_ROOT}/app/src/DMCShop.Cli/bin/Release/net10.0/dmcshop.dll embed-products" \
DMCSHOP_EMBED_LOG="${WORK}/embed.log" EMBED_BATCH=40 \
    "${SCRIPTS_DIR}/embed-products.sh" >"${WORK}/embed.out" 2>&1 \
    || { echo "embedding basarisiz"; tail -20 "${WORK}/embed.out"; exit 2; }

# ---- kullaniciyi kur --------------------------------------------------------
WEB_PW="W$(LC_ALL=C tr -dc 'A-Za-z0-9' < <(head -c 512 /dev/urandom) | head -c 22)b2!"
if [[ "${SQL_FILE}" == "${REPO_ROOT}/sql/45-web-user.sql" ]]; then
    DMCSHOP_WEB_PASSWORD="${WEB_PW}" "${SCRIPTS_DIR}/create-web-user.sh" >"${WORK}/user.log" 2>&1 \
        || { echo "kullanici kurulumu basarisiz"; tail -10 "${WORK}/user.log"; exit 2; }
else
    # Negatif dogrulama kipi: degistirilmis SQL stdin ile verilir.
    sqlcmd -C -I -S "${DMCSHOP_HOST}" -U sa -P "${DMCSHOP_SA_PASSWORD}" -d master -b \
           -v DMCSHOP_WEB_PASSWORD="${WEB_PW}" <"${SQL_FILE}" >"${WORK}/user.log" 2>&1 \
        || { echo "kullanici kurulumu basarisiz"; tail -10 "${WORK}/user.log"; exit 2; }
fi

webq() { # dmcshop_web ile SQL; cikis kodunu dondurur, ciktiyi ${WORK}/webq.out icine yazar
    sqlcmd -C -I -S "${DMCSHOP_HOST}" -U dmcshop_web -P "${WEB_PW}" -d dmcshop -b -h -1 -W \
           -Q "SET NOCOUNT ON; $1" >"${WORK}/webq.out" 2>&1
}
denied() { # denied "aciklama" "sql": basarisiz olmali
    if webq "$2"; then bad "$1 (izin verildi, olmamali)"; else ok "$1 (reddedildi)"; fi
}

echo
echo "1) Kimlik ve izin sinirlari"
check "sysadmin degil" 0 "$(webq "SELECT IS_SRVROLEMEMBER('sysadmin')"; head -1 "${WORK}/webq.out" | tr -d '[:space:]')"
check "db_owner degil" 0 "$(webq "SELECT IS_MEMBER('db_owner')"; head -1 "${WORK}/webq.out" | tr -d '[:space:]')"
webq "SELECT COUNT(*) FROM shop.product" && ok "shop okunuyor ($(head -1 "${WORK}/webq.out" | tr -d '[:space:]'))" || bad "shop okunamadi"
webq "SELECT COUNT(*) FROM graph.product_node" && ok "graph okunuyor" || bad "graph okunamadi"
webq "SELECT COUNT(*) FROM vector.product_embedding" && ok "vector okunuyor" || bad "vector okunamadi"
webq "INSERT vector.query_log (query_text, provider, scenario) VALUES (N'izin testi', 'ollama', 'rag')" \
    && ok "query_log yazilabiliyor" || bad "query_log yazilamadi"
denied "DDL: CREATE TABLE" "CREATE TABLE shop.izin_testi (a INT)"
denied "DDL: ALTER TABLE" "ALTER TABLE shop.product ADD izin_testi INT"
denied "DDL: DROP TABLE" "DROP TABLE vector.query_log"
denied "DDL: DROP INDEX" "DROP INDEX vix_pe_bge ON vector.product_embedding"
denied "veri: UPDATE shop.product" "UPDATE shop.product SET price = 0"
denied "veri: INSERT shop.customer" "INSERT shop.customer DEFAULT VALUES"
denied "veri: DELETE query_log" "DELETE vector.query_log"
denied "veri: UPDATE query_log" "UPDATE vector.query_log SET provider = 'x'"
denied "ops semasi okuma" "SELECT COUNT(*) FROM ops.rest_call_log"
denied "bakim proseduru" "EXEC ops.sp_purge_logs @days = 1"
denied "sunucu ayari: sp_configure" "EXEC sys.sp_configure N'show advanced options', 1; RECONFIGURE"
denied "veritabani ayari: ALTER DATABASE" "ALTER DATABASE dmcshop SET RECOVERY FULL"
denied "BACKUP DATABASE" "BACKUP DATABASE dmcshop TO DISK = N'/tmp/izin.bak'"
denied "CREATE LOGIN" "CREATE LOGIN izin_testi WITH PASSWORD = N'Aa1!izin_testi_123456'"   # parola-kapisi: sahte
check "query_log satiri DELETE ile silinmedi" 1 "$(sqlq "SELECT COUNT(*) FROM vector.query_log WHERE query_text = N'izin testi'")"

echo
echo "2) Web uygulamasi yalniz dmcshop_web ile calisir"
PORT="$(free_port)"
(
    cd "${WORK}/web" || exit 1
    ASPNETCORE_ENVIRONMENT=Production ASPNETCORE_URLS="http://127.0.0.1:${PORT}" \
    ConnectionStrings__DMCShop="Server=${DMCSHOP_HOST};Database=dmcshop;User Id=dmcshop_web;Password=${WEB_PW};TrustServerCertificate=true;Encrypt=true" \
        dotnet DMCShop.Web.dll >"${WORK}/web.log" 2>&1
) &
BG_PIDS+=("$!")
for _ in $(seq 1 60); do
    curl -s -o /dev/null "http://127.0.0.1:${PORT}/" && break
    sleep 1
done

get() { # get ad yol [beklenen_metin]
    local code
    code="$(curl -s -o "${WORK}/page.out" -w '%{http_code}' --max-time 60 "http://127.0.0.1:${PORT}$2")"
    if [[ "${code}" == "200" ]] && { [[ -z "${3:-}" ]] || grep -q "$3" "${WORK}/page.out"; }; then
        ok "$1 (200)"
    else
        bad "$1 (kod ${code}, beklenen metin '${3:-}')"
    fi
}
sig="$(sqlq "SELECT TOP 1 d.ip_address FROM shop.device d JOIN shop.customer_device cd ON cd.device_id=d.device_id GROUP BY d.ip_address HAVING COUNT(DISTINCT cd.customer_id) > 1")"
first_sku="$(sqlq "SELECT TOP 1 sku FROM shop.product ORDER BY name")"

get "anasayfa"                     "/"
get "katalog"                      "/katalog" "${first_sku}"
get "urun detayi + co-purchase"    "/urun/1"
get "fraud listesi"                "/fraud"
[[ -n "${sig}" ]] && get "fraud ring detayi (IP)" "/fraud/shared_ip/${sig}" || bad "fraud ring icin IP bulunamadi"
get "bana ozel"                    "/bana-ozel"
get "olcum sayfasi (sorgu suresi)" "/olcum" "VECTOR_SEARCH"
grep -q "vector.product_embedding" "${WORK}/page.out" && ok "olcum sayfasi tablo boyutlarini listeliyor (dm_db_partition_stats)" || bad "olcum sayfasi tablo boyutlarini listelemiyor"
grep -q "vix_pe_bge" "${WORK}/page.out" && ok "olcum sayfasi vektor indeksini listeliyor" || bad "olcum sayfasi vektor indeksini listelemiyor"
grep -q "permission was denied" "${WORK}/page.out" && bad "olcum sayfasi izin hatasi gosteriyor" || ok "olcum sayfasinda izin hatasi yok"
get "asistan sayfasi"              "/asistan"
get "arama API (vector)"           "/api/retrieve?q=klavye&mode=vector&k=3" "productId"
get "arama API (hybrid)"           "/api/retrieve?q=klavye&mode=hybrid&k=3" "productId"
get "rank-of API"                  "/api/rank-of?q=klavye&productId=1&pool=20" "rank"

log_before="$(sqlq "SELECT COUNT(*) FROM vector.query_log")"
get "asistan API (RAG, query_log yazar)" "/api/rag/ask?q=klavye&k=3" "question"
check "asistan sorgu kaydi query_log icine yazildi" "$((log_before + 1))" "$(sqlq "SELECT COUNT(*) FROM vector.query_log")"

check "web oturumlari dmcshop_web ile acilmis" 1 \
    "$(sqlq "SELECT CASE WHEN COUNT(*) > 0 THEN 1 ELSE 0 END FROM sys.dm_exec_sessions WHERE login_name = N'dmcshop_web' AND program_name LIKE N'EFCore%'")"
check "web sa ile baglanmamis" 0 \
    "$(sqlq "SELECT COUNT(*) FROM sys.dm_exec_sessions WHERE login_name = N'sa' AND program_name LIKE N'EFCore%'")"
check "web gunlugunde izin hatasi yok" 0 "$(grep -ci 'permission was denied\|SqlException' "${WORK}/web.log")"

echo
echo "3) Sunucu kapsamli izin geri alinirsa yalniz /olcum etkilenir"
sqlcmd -C -I -S "${DMCSHOP_HOST}" -U sa -P "${DMCSHOP_SA_PASSWORD}" -d master -b \
    -Q "REVOKE VIEW SERVER PERFORMANCE STATE FROM dmcshop_web" >/dev/null 2>&1
code="$(curl -s -o "${WORK}/page.out" -w '%{http_code}' --max-time 60 "http://127.0.0.1:${PORT}/olcum")"
if [[ "${code}" == "200" ]] && grep -q "permission was denied" "${WORK}/page.out"; then
    ok "olcum sayfasi izin olmadan 'permission was denied' gosteriyor (kod ${code})"
else
    bad "olcum sayfasi izin olmadan beklenen hatayi gostermedi (kod ${code})"
fi
get "katalog etkilenmedi" "/katalog" "${first_sku}"
get "fraud etkilenmedi"   "/fraud"

echo
echo "4) Betik tekrar calistirilabilir ve parolayi doner"
NEW_PW="N$(LC_ALL=C tr -dc 'A-Za-z0-9' < <(head -c 512 /dev/urandom) | head -c 22)c3!"
DMCSHOP_WEB_PASSWORD="${NEW_PW}" "${SCRIPTS_DIR}/create-web-user.sh" >"${WORK}/user2.log" 2>&1
check "ikinci calisma basarili" 0 "$?"
OLD_PW="${WEB_PW}"; WEB_PW="${NEW_PW}"
webq "SELECT 1" && ok "yeni parola ile baglanti" || bad "yeni parola ile baglanamadi"
WEB_PW="${OLD_PW}"
webq "SELECT 1" && bad "eski parola hala gecerli" || ok "eski parola gecersiz"
WEB_PW="${NEW_PW}"
check "izinler tekrar calistirmada cogalmadi (role uyesi 1)" 1 "$(sqlq "SELECT COUNT(*) FROM sys.database_role_members rm JOIN sys.database_principals r ON r.principal_id=rm.role_principal_id JOIN sys.database_principals m ON m.principal_id=rm.member_principal_id WHERE r.name=N'dmcshop_web_role' AND m.name=N'dmcshop_web'")"
DMCSHOP_WEB_PASSWORD="kisa1!" "${SCRIPTS_DIR}/create-web-user.sh" >"${WORK}/user3.log" 2>&1   # parola-kapisi: sahte
check "kisa parola reddedilir (cikis 1)" 1 "$?"
DMCSHOP_WEB_PASSWORD="" "${SCRIPTS_DIR}/create-web-user.sh" >"${WORK}/user4.log" 2>&1
[[ "$?" -ne 0 ]] && ok "parola verilmezse betik durur" || bad "parolasiz calisti"

stop_mock
summary
