#!/usr/bin/env bash
# ============================================================================
# scripts/tests/backup.test.sh
# backup.sh ve restore-verify.sh'i gercek SQL Server 2025 CU8 konteynerlerinde
# dener: uretim benzeri kaynak konteyner + restore icin ayri gecici konteyner.
#
# Onkosul: docker, dotnet, python3. Calistirma:
#   scripts/tests/backup.test.sh
# ============================================================================
set -uo pipefail
# shellcheck source=scripts/tests/lib.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib.sh"

sha_of() { if command -v sha256sum >/dev/null 2>&1; then sha256sum "$1" | cut -d' ' -f1; else shasum -a 256 "$1" | cut -d' ' -f1; fi; }

echo "Kaynak SQL Server 2025 konteyneri baslatiliyor"
start_sql
export DMCSHOP_SQL_CONTAINER="${CONTAINER}"
"${SCRIPTS_DIR}/bootstrap.sh" >"${WORK}/bootstrap.log" 2>&1 \
    || { echo "bootstrap basarisiz"; tail -20 "${WORK}/bootstrap.log"; exit 2; }

echo "Embedding ve vektor indeksi (sahte Ollama)"
dotnet build "${REPO_ROOT}/app/src/DMCShop.Cli" -c Release -v q >"${WORK}/build.log" 2>&1 \
    || { echo "CLI derleme basarisiz"; tail -20 "${WORK}/build.log"; exit 2; }
start_mock
DMCSHOP_EMBED_CMD="dotnet ${REPO_ROOT}/app/src/DMCShop.Cli/bin/Release/net10.0/dmcshop.dll embed-products" \
DMCSHOP_EMBED_LOG="${WORK}/embed.log" EMBED_BATCH=40 \
    "${SCRIPTS_DIR}/embed-products.sh" >"${WORK}/embed.out" 2>&1 \
    || { echo "embedding basarisiz"; tail -20 "${WORK}/embed.out"; exit 2; }
stop_mock

BK="${WORK}/backups"
mkdir -p "${BK}"
export BACKUP_DIR="${BK}"
products="$(sqlq "SELECT COUNT(*) FROM shop.product")"

echo
echo "1) Basarili yedek: CHECKSUM, dogrulama, SHA-256, rotasyon"
touch -t 202511010000 "${BK}/dmcshop_20251101_000000.bak" "${BK}/dmcshop_20251101_000000.bak.sha256"
recent_stamp="$(date -u -v-2d +%Y%m%d_%H%M%S 2>/dev/null || date -u -d '2 days ago' +%Y%m%d_%H%M%S)"
touch "${BK}/dmcshop_${recent_stamp}.bak"
touch -t "$(date -v-2d +%Y%m%d%H%M 2>/dev/null || date -d '2 days ago' +%Y%m%d%H%M)" "${BK}/dmcshop_${recent_stamp}.bak"
"${SCRIPTS_DIR}/backup.sh" >"${WORK}/b1.out" 2>&1
check "cikis kodu 0" 0 "$?"
newbak="$(ls -1 "${BK}"/dmcshop_2*.bak | grep -v 20251101 | grep -v "${recent_stamp}" | head -1)"
[[ -f "${newbak}" ]] && ok "yedek dosyasi olustu ($(basename "${newbak}"))" || bad "yedek dosyasi yok"
grep -q "RESTORE VERIFYONLY" "${WORK}/b1.out" && grep -qi "is valid" "${WORK}/b1.out" \
    && ok "RESTORE VERIFYONLY calisti ve gecerli dedi" || bad "RESTORE VERIFYONLY ciktisi yok"
check "SHA-256 dosyasi dosyayla eslesiyor" "$(sha_of "${newbak}")" "$(cut -d' ' -f1 "${newbak}.sha256")"
[[ ! -e "${BK}/dmcshop_20251101_000000.bak" && ! -e "${BK}/dmcshop_20251101_000000.bak.sha256" ]] \
    && ok "7 gunden eski yedek ve .sha256 dosyasi silindi" || bad "eski yedek silinmedi"
[[ -e "${BK}/dmcshop_${recent_stamp}.bak" ]] && ok "2 gunluk yedek duruyor" || bad "yeni yedek yanlislikla silindi"
check "konteynerde gecici yedek birakilmadi" 0 \
    "$(docker exec "${CONTAINER}" sh -c 'ls /var/opt/mssql/backup/*.bak 2>/dev/null | wc -l' | tr -d '[:space:]')"
check "BACKUP CHECKSUM ile alindi (backupset.has_backup_checksums)" 1 \
    "$(sqlcmd -C -I -S "${DMCSHOP_HOST}" -U sa -P "${DMCSHOP_SA_PASSWORD}" -d msdb -h -1 -W -Q "SET NOCOUNT ON; SELECT TOP 1 CAST(has_backup_checksums AS INT) FROM dbo.backupset WHERE database_name='dmcshop' ORDER BY backup_finish_date DESC" | head -1 | tr -d '[:space:]')"

echo
echo "2) BACKUP basarisiz olursa: hata kodu, yarim dosya yok, rotasyon calismaz"
touch -t 202511020000 "${BK}/dmcshop_20251102_000000.bak"
before="$(ls -1 "${BK}" | sort | tr '\n' ' ')"
DMCSHOP_DB=yok_veritabani "${SCRIPTS_DIR}/backup.sh" >"${WORK}/b2.out" 2>&1
rc=$?
[[ "${rc}" -ne 0 ]] && ok "cikis kodu sifirdan farkli (${rc})" || bad "basarisiz yedek 0 ile bitti"
grep -q "BACKUP DATABASE is terminating abnormally" "${WORK}/b2.out" && ok "SQL hata mesaji ciktida" || bad "SQL hata mesaji yok"
grep -q "Rotation" "${WORK}/b2.out" && bad "rotasyon calisti" || ok "rotasyon calismadi"
check "klasor ayni (yarim dosya yok, eski yedege dokunulmadi)" "${before}" "$(ls -1 "${BK}" | sort | tr '\n' ' ')"
[[ -e "${BK}/dmcshop_20251102_000000.bak" ]] && ok "eski tarihli yedek silinmedi" || bad "eski yedek silindi"
rm -f "${BK}/dmcshop_20251102_000000.bak"

echo
echo "3) Geri yukleme testi: ayri gecici SQL Server orneginde"
BEFORE_CONTAINERS="$(docker ps -a --format '{{.Names}}' | grep -c 'restore-verify' || true)"
"${SCRIPTS_DIR}/restore-verify.sh" "${newbak}" >"${WORK}/r1.out" 2>&1
check "cikis kodu 0" 0 "$?"
grep -q "SHA-256 eslesti" "${WORK}/r1.out" && ok "SHA-256 eslesmesi kontrol edildi" || bad "SHA-256 kontrolu yok"
grep -q "hata yok" "${WORK}/r1.out" && ok "DBCC CHECKDB hatasiz" || bad "CHECKDB sonucu yok"
grep -q "product|${products}" "${WORK}/r1.out" && ok "geri yuklenen urun sayisi kaynakla ayni (${products})" || bad "urun sayisi uyusmuyor"
grep -q "embedded|${products}" "${WORK}/r1.out" && ok "embedding sayisi kaynakla ayni" || bad "embedding sayisi uyusmuyor"
grep -q "VECTOR_SEARCH calisiyor" "${WORK}/r1.out" && ok "geri yuklenen vektor indeksi ile arama calisti" || bad "vektor aramasi dogrulanmadi"
check "gecici konteyner silindi" "${BEFORE_CONTAINERS}" "$(docker ps -a --format '{{.Names}}' | grep -c 'restore-verify' || true)"
check "uretim veritabani etkilenmedi (urun sayisi)" "${products}" "$(sqlq "SELECT COUNT(*) FROM shop.product")"
check "kaynak sunucuda _verify veritabani olusmadi" 0 "$(sqlq "SELECT COUNT(*) FROM sys.databases WHERE name LIKE 'dmcshop[_]verify'")"

echo
echo "4) Bozuk yedek yakalanir"
cp "${newbak}" "${WORK}/bozuk.bak"; cp "${newbak}.sha256" "${WORK}/bozuk.bak.sha256"
python3 - "${WORK}/bozuk.bak" <<'PY'
import sys
p=sys.argv[1]
b=bytearray(open(p,"rb").read())
for i in range(len(b)//2, len(b)//2+64): b[i]^=0xFF   # dosyanin ortasinda 64 bayt boz
open(p,"wb").write(b)
PY
"${SCRIPTS_DIR}/restore-verify.sh" "${WORK}/bozuk.bak" >"${WORK}/r2.out" 2>&1
check "SHA-256 uyusmazligi: cikis 20" 20 "$?"
# sha dosyasi yenilenmis bozuk dosya: yalniz SQL tarafi yakalayabilir
printf '%s  bozuk.bak\n' "$(sha_of "${WORK}/bozuk.bak")" > "${WORK}/bozuk.bak.sha256"
"${SCRIPTS_DIR}/restore-verify.sh" "${WORK}/bozuk.bak" >"${WORK}/r3.out" 2>&1
rc=$?
[[ "${rc}" == "21" || "${rc}" == "22" ]] && ok "SHA'si tutan bozuk dosyayi SQL yakaladi (cikis ${rc})" || bad "bozuk dosya gecti (cikis ${rc})"
head -c 100000 "${newbak}" > "${WORK}/kesik.bak"
"${SCRIPTS_DIR}/restore-verify.sh" "${WORK}/kesik.bak" >"${WORK}/r4.out" 2>&1
rc=$?
[[ "${rc}" == "21" ]] && ok "kesik dosya: cikis 21" || bad "kesik dosya cikis ${rc}"
check "bozuk denemelerden sonra gecici konteyner kalmadi" "${BEFORE_CONTAINERS}" "$(docker ps -a --format '{{.Names}}' | grep -c 'restore-verify' || true)"

summary
