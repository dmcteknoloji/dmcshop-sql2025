#!/usr/bin/env bash
# ============================================================================
# scripts/restore-verify.sh
# Bir .bak dosyasini URETIMDEN AYRI, gecici bir SQL Server konteynerinde gercekten
# geri yukler ve temel butunluk kontrollerini yapar. Uretim veritabanina ve
# uretim konteynerine dokunmaz. Is bitince gecici konteyneri siler.
#
#   scripts/restore-verify.sh [yedek.bak]     # verilmezse BACKUP_DIR'deki en yeni
#
# Kontroller:
#   1) <dosya>.sha256 varsa SHA-256 eslesmesi
#   2) RESTORE DATABASE ... WITH CHECKSUM
#   3) DBCC CHECKDB (hata mesaji varsa basarisiz)
#   4) Anahtar tablolarda satir sayisi (shop.product, shop.customer, shop.[order])
#   5) Vektor indeksi yedekte varsa VECTOR_SEARCH ile bir arama
#
# Cikis kodlari: 0 tamam, 20 SHA-256 uyusmuyor, 21 geri yukleme basarisiz,
#                22 CHECKDB hata verdi, 23 anahtar tablo bos ya da arama basarisiz,
#                24 gecici konteyner baslamadi, 2 kullanim hatasi.
#
# Bellek: gecici ornek MSSQL_MEMORY_LIMIT_MB ile sinirlanir (varsayilan 1536).
# Kucuk VM'de uretimle ayni makinede calistiracaksaniz bunu goz onunde tutun,
# tercihen yedegi baska bir makineye alip orada calistirin.
#
# Ortam: BACKUP_DIR (/backups), DMCSHOP_DB (dmcshop),
#        DMCSHOP_SQL_IMAGE (compose dosyasindaki etiket), VERIFY_MEMORY_MB (1536),
#        DMCSHOP_VERIFY_KEEP=1 (hata ayiklamak icin konteyneri silme)
# ============================================================================

set -euo pipefail

: "${BACKUP_DIR:=/backups}"
: "${DMCSHOP_DB:=dmcshop}"
: "${DMCSHOP_SQL_IMAGE:=mcr.microsoft.com/mssql/server:2025-CU8-ubuntu-24.04}"
: "${VERIFY_MEMORY_MB:=1536}"

[[ "${DMCSHOP_DB}" =~ ^[A-Za-z0-9_]+$ ]] || { echo "HATA: DMCSHOP_DB gecersiz" >&2; exit 2; }
command -v docker >/dev/null || { echo "HATA: docker gerekli" >&2; exit 2; }

BAK="${1:-}"
if [[ -z "${BAK}" ]]; then
    BAK="$(find "${BACKUP_DIR}" -maxdepth 1 -name "${DMCSHOP_DB}_*.bak" -print 2>/dev/null | sort | tail -1)"
fi
[[ -n "${BAK}" && -f "${BAK}" ]] || { echo "HATA: yedek dosyasi bulunamadi (${BACKUP_DIR})" >&2; exit 2; }
NAME="$(basename "${BAK}")"

fail() { local code="$1"; shift; echo "HATA: $*" >&2; exit "${code}"; }

sha_of() {
    if command -v sha256sum >/dev/null 2>&1; then sha256sum "$1" | cut -d' ' -f1
    else shasum -a 256 "$1" | cut -d' ' -f1
    fi
}

echo "==> Yedek: ${BAK}"
if [[ -f "${BAK}.sha256" ]]; then
    want="$(cut -d' ' -f1 "${BAK}.sha256")"
    got="$(sha_of "${BAK}")"
    [[ "${want}" == "${got}" ]] || fail 20 "SHA-256 uyusmuyor (dosya bozulmus ya da degismis)"
    echo "    SHA-256 eslesti"
else
    echo "    UYARI: ${NAME}.sha256 yok, SHA-256 karsilastirilamadi"
fi

# Gecici ornegin parolasi her calismada rastgele, ekrana ve diske yazilmaz.
VPW="V$(LC_ALL=C tr -dc 'A-Za-z0-9' < <(head -c 512 /dev/urandom) | head -c 22)a1!"
VC="dmcshop-restore-verify-$$"

cleanup() {
    if [[ "${DMCSHOP_VERIFY_KEEP:-0}" != "1" ]]; then
        docker rm -f "${VC}" >/dev/null 2>&1 || true
    else
        echo "    (DMCSHOP_VERIFY_KEEP=1: ${VC} konteyneri silinmedi)"
    fi
}
trap cleanup EXIT

vsql() { # vsql <sqlcmd argumanlari...>
    docker exec "${VC}" /opt/mssql-tools18/bin/sqlcmd -b -C -S localhost -U sa -P "${VPW}" "$@"
}

echo "==> Gecici SQL Server konteyneri (uretimden ayri, port yayinlanmaz)"
docker run -d --name "${VC}" \
    -e ACCEPT_EULA=Y -e MSSQL_PID=Developer -e MSSQL_MEMORY_LIMIT_MB="${VERIFY_MEMORY_MB}" \
    -e MSSQL_SA_PASSWORD="${VPW}" "${DMCSHOP_SQL_IMAGE}" >/dev/null \
    || fail 24 "gecici konteyner baslatilamadi"
ready=0
for _ in $(seq 1 90); do
    if vsql -Q "SELECT 1" >/dev/null 2>&1; then ready=1; break; fi
    sleep 2
done
[[ "${ready}" -eq 1 ]] || fail 24 "gecici SQL Server 3 dakikada hazir olmadi"

docker cp "${BAK}" "${VC}:/var/opt/mssql/data/${NAME}" || fail 24 "yedek konteynere kopyalanamadi"
docker exec -u 0 "${VC}" chown mssql:root "/var/opt/mssql/data/${NAME}" >/dev/null 2>&1 || true

echo "==> RESTORE"
files="$(vsql -h -1 -W -s '|' -Q "SET NOCOUNT ON; RESTORE FILELISTONLY FROM DISK = N'/var/opt/mssql/data/${NAME}' WITH CHECKSUM;" 2>&1)" \
    || { echo "${files}" >&2; fail 21 "yedek dosyasi okunamadi (RESTORE FILELISTONLY)"; }

moves=""
i=0
while IFS='|' read -r logical _physical type _rest; do
    [[ -z "${logical}" ]] && continue
    i=$((i + 1))
    ext="mdf"; [[ "${type}" == "L" ]] && ext="ldf"
    moves+=", MOVE N'${logical}' TO N'/var/opt/mssql/data/verify_${i}.${ext}'"
done <<<"${files}"
[[ "${i}" -ge 2 ]] || fail 21 "yedekteki dosya listesi anlasilamadi"

vsql -Q "RESTORE DATABASE [${DMCSHOP_DB}_verify] FROM DISK = N'/var/opt/mssql/data/${NAME}'
         WITH CHECKSUM, RECOVERY, STATS = 25${moves};" \
    || fail 21 "RESTORE DATABASE basarisiz"

echo "==> DBCC CHECKDB"
chk="$(vsql -Q "DBCC CHECKDB ([${DMCSHOP_DB}_verify]) WITH NO_INFOMSGS, ALL_ERRORMSGS;" 2>&1)" \
    || { echo "${chk}" >&2; fail 22 "DBCC CHECKDB hata verdi"; }
[[ -z "${chk//[[:space:]]/}" ]] || { echo "${chk}" >&2; fail 22 "DBCC CHECKDB cikti uretti (hata var)"; }
echo "    hata yok"

echo "==> Anahtar tablolar"
counts="$(vsql -h -1 -W -s '|' -d "${DMCSHOP_DB}_verify" -Q "SET NOCOUNT ON;
SELECT 'product', COUNT(*) FROM shop.product
UNION ALL SELECT 'customer', COUNT(*) FROM shop.customer
UNION ALL SELECT 'order', COUNT(*) FROM shop.[order]
UNION ALL SELECT 'embedded', COUNT(*) FROM vector.product_embedding WHERE embedding_bge_1024 IS NOT NULL;")" \
    || fail 23 "anahtar tablolar okunamadi"
echo "${counts}" | sed 's/^/    /'
for t in product customer order; do
    n="$(echo "${counts}" | awk -F'|' -v t="${t}" '$1==t {print $2}' | tr -d '[:space:]')"
    [[ -n "${n}" && "${n}" -gt 0 ]] || fail 23 "shop.${t} bos ya da okunamadi"
done

has_index="$(vsql -h -1 -W -d "${DMCSHOP_DB}_verify" -Q "SET NOCOUNT ON;
SELECT COUNT(*) FROM sys.indexes WHERE object_id = OBJECT_ID('vector.product_embedding') AND type = 8;" | head -1 | tr -d '[:space:]')"
if [[ "${has_index}" -ge 1 ]]; then
    hit="$(vsql -h -1 -W -d "${DMCSHOP_DB}_verify" -Q "SET NOCOUNT ON;
DECLARE @v VECTOR(1024) = (SELECT TOP 1 embedding_bge_1024 FROM vector.product_embedding
                           WHERE embedding_bge_1024 IS NOT NULL ORDER BY product_id);
SELECT COUNT(*) FROM VECTOR_SEARCH(TABLE = vector.product_embedding, COLUMN = embedding_bge_1024,
                                   SIMILAR_TO = @v, METRIC = 'cosine', TOP_N = 1);" | head -1 | tr -d '[:space:]')"
    [[ "${hit}" == "1" ]] || fail 23 "vektor indeksi geri yuklendi ama VECTOR_SEARCH sonuc vermedi (${hit})"
    echo "    vektor indeksi var, VECTOR_SEARCH calisiyor"
else
    echo "    vektor indeksi yedekte yok (embedding oncesi yedek), arama denenmedi"
fi

echo "==> Geri yukleme dogrulandi: ${NAME}"
