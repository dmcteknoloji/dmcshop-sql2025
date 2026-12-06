#!/usr/bin/env bash
# ============================================================================
# scripts/backup.sh
# dmcshop veritabanini .bak dosyasina yedekler, yedegi dogrular ve ancak ondan
# sonra eski yedekleri siler. VM uzerinde calismak icindir.
#
# Adimlar:
#   1) BACKUP DATABASE ... WITH CHECKSUM (sqlcmd -b: SQL hatasi betigi durdurur)
#   2) RESTORE VERIFYONLY ... WITH CHECKSUM (ayni konteynerde, dosya okunabilir mi)
#   3) VM dosya sistemine kopyala, SHA-256 karsilastir, <dosya>.sha256 yaz
#   4) Rotasyon: yalniz 1-3 basariliysa RETAIN_DAYS'ten eski .bak ve .sha256 silinir
# Herhangi bir adim basarisiz olursa yarim kalan dosyalar silinir, cikis kodu
# sifirdan farklidir ve eski yedeklere dokunulmaz.
#
# Bu betik gercek bir geri yukleme TESTI degildir. Dosyanin ayri bir SQL
# orneginde acildigini gosteren adim: scripts/restore-verify.sh
#
# BACKUP_DIR VM diskidir. VM kaybinda yedek de gider: harici saklama icin
# infra/security-hardening.md bolum 7.
#
# Cron: 0 2 * * *  /home/dmcshop/dmcshop-sql2025/scripts/backup.sh
#
# Ortam: BACKUP_DIR (/backups), RETAIN_DAYS (7), DMCSHOP_DB (dmcshop),
#        DMCSHOP_SQL_CONTAINER (dmcshop-mssql)
# ============================================================================

set -euo pipefail

# SA parolasi: ortam -> scripts/.env -> rastgele uret (varsayilan parola YOK).
# shellcheck source=scripts/sa-password.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/sa-password.sh"

: "${DMCSHOP_SA_PASSWORD:?sa-password.sh source edin veya parolayi verin}"
: "${BACKUP_DIR:=/backups}"
: "${RETAIN_DAYS:=7}"
: "${DMCSHOP_DB:=dmcshop}"
: "${DMCSHOP_SQL_CONTAINER:=dmcshop-mssql}"

[[ "${RETAIN_DAYS}" =~ ^[0-9]+$ && "${RETAIN_DAYS}" -ge 1 ]] \
    || { echo "HATA: RETAIN_DAYS en az 1 olan bir tamsayi olmali (verilen: '${RETAIN_DAYS}')" >&2; exit 2; }
[[ "${DMCSHOP_DB}" =~ ^[A-Za-z0-9_]+$ ]] \
    || { echo "HATA: DMCSHOP_DB yalniz harf, rakam ve alt cizgi icermeli" >&2; exit 2; }

mkdir -p "${BACKUP_DIR}"

STAMP="$(date -u +%Y%m%d_%H%M%S)"
NAME="${DMCSHOP_DB}_${STAMP}.bak"
BAK_FILE="${BACKUP_DIR}/${NAME}"
CONTAINER_FILE="/var/opt/mssql/backup/${NAME}"

sql() {
    docker exec "${DMCSHOP_SQL_CONTAINER}" /opt/mssql-tools18/bin/sqlcmd \
        -b -C -S localhost -U sa -P "${DMCSHOP_SA_PASSWORD}" -Q "$1"
}

sha_of() {
    if command -v sha256sum >/dev/null 2>&1; then sha256sum "$1" | cut -d' ' -f1
    else shasum -a 256 "$1" | cut -d' ' -f1
    fi
}

DONE=0
cleanup() {
    docker exec "${DMCSHOP_SQL_CONTAINER}" rm -f "${CONTAINER_FILE}" >/dev/null 2>&1 || true
    if [[ "${DONE}" -ne 1 ]]; then
        rm -f "${BAK_FILE}" "${BAK_FILE}.sha256"
        echo "HATA: yedek alinamadi ya da dogrulanamadi. Yarim dosyalar silindi, eski yedeklere dokunulmadi." >&2
    fi
}
trap cleanup EXIT

echo "==> Backup: ${BAK_FILE}"

sql "BACKUP DATABASE [${DMCSHOP_DB}]
TO DISK = '${CONTAINER_FILE}'
WITH FORMAT, INIT, COMPRESSION, CHECKSUM, STATS = 10;"

echo "==> RESTORE VERIFYONLY (CHECKSUM)"
sql "RESTORE VERIFYONLY FROM DISK = '${CONTAINER_FILE}' WITH CHECKSUM;"

echo "==> VM'e kopyalaniyor"
docker cp "${DMCSHOP_SQL_CONTAINER}:${CONTAINER_FILE}" "${BAK_FILE}"

SRC_SHA="$(docker exec "${DMCSHOP_SQL_CONTAINER}" sha256sum "${CONTAINER_FILE}" | cut -d' ' -f1)"
DST_SHA="$(sha_of "${BAK_FILE}")"
if [[ -z "${SRC_SHA}" || "${SRC_SHA}" != "${DST_SHA}" ]]; then
    echo "HATA: kopya SHA-256 degeri konteynerdeki dosyayla ayni degil" >&2
    exit 1
fi
printf '%s  %s\n' "${DST_SHA}" "${NAME}" > "${BAK_FILE}.sha256"

DONE=1
echo "==> Boyut: $(du -h "${BAK_FILE}" | cut -f1), SHA-256: ${DST_SHA}"

echo "==> Rotation: ${RETAIN_DAYS} gunden eski yedekler siliniyor (yeni yedek dogrulandi)"
find "${BACKUP_DIR}" \( -name "${DMCSHOP_DB}_*.bak" -o -name "${DMCSHOP_DB}_*.bak.sha256" \) \
     -mtime "+${RETAIN_DAYS}" -delete

echo "==> Backup tamam"
ls -lh "${BACKUP_DIR}" | tail -5
