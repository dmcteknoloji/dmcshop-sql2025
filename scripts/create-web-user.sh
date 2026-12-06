#!/usr/bin/env bash
# ============================================================================
# scripts/create-web-user.sh
# Web uygulamasi icin kisitli SQL kullanicisini (dmcshop_web) olusturur ya da
# parolasini yeniler. Kurulum ve bakim sa ile, uygulama bu kullanici ile calisir.
#
#   DMCSHOP_WEB_PASSWORD=<parola> ./scripts/create-web-user.sh
#
# Parola en az 16 karakter olmali, harf+rakam+sembol icermeli ve tek tirnak,
# dolar isareti, ters bolu ile ters tirnak icermemeli (sqlcmd degiskeni olarak gecer).
# sa parolasi ortamdan ya da scripts/.env dosyasindan gelir (sa-password.sh).
# ============================================================================

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/sa-password.sh
source "${SCRIPT_DIR}/sa-password.sh"

: "${DMCSHOP_HOST:=127.0.0.1,1433}"
WEB_PW="${DMCSHOP_WEB_PASSWORD:?DMCSHOP_WEB_PASSWORD verilmedi}"

if [[ ${#WEB_PW} -lt 16 || "${WEB_PW}" =~ [\'\$\\\`\"] ]]; then
    echo "HATA: DMCSHOP_WEB_PASSWORD en az 16 karakter olmali ve ' \$ \\ \` \" icermemeli" >&2
    exit 1
fi

sqlcmd -C -I -S "${DMCSHOP_HOST}" -U sa -P "${DMCSHOP_SA_PASSWORD}" -d master -b \
       -v DMCSHOP_WEB_PASSWORD="${WEB_PW}" \
       -i "${SCRIPT_DIR}/../sql/45-web-user.sql"
