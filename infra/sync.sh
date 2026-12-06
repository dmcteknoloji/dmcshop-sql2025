#!/usr/bin/env bash
# ============================================================================
# infra/sync.sh
# Mevcut Azure VM'sine kod değişikliklerini gönderir, yeni sürümü ayrı dizinde
# yayınlar, geçirir, sağlık ve arama kontrolünden geçmezse önceki sürüme döner
# (ayrıntı: infra/release.sh). Başarısızsa hata koduyla çıkar. İdempotent.
# ============================================================================

set -euo pipefail

: "${DMCSHOP_RG:=rg-dmcshop-demo}"
: "${DMCSHOP_NAME_PREFIX:=dmcshop}"
: "${DMCSHOP_SSH_KEY:=$HOME/.ssh/dmcshop_ed25519}"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

FQDN="$(az network public-ip show -g "${DMCSHOP_RG}" -n "${DMCSHOP_NAME_PREFIX}-pip" --query dnsSettings.fqdn -o tsv)"
USER="dmcshop"
SSH_OPTS=(-i "${DMCSHOP_SSH_KEY}" -o StrictHostKeyChecking=accept-new -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR)

echo "==> rsync ${FQDN}"
rsync -azh --delete \
    --exclude '.git/' --exclude 'app/**/bin/' --exclude 'app/**/obj/' \
    --exclude '.vs/' --exclude 'appsettings.Local.json' \
    -e "ssh ${SSH_OPTS[*]}" \
    "${REPO_ROOT}/" "${USER}@${FQDN}:/home/${USER}/dmcshop-sql2025/"

echo "==> yayin + gecis + saglik kontrolu (infra/release.sh)"
# Yeni paket surume ozel dizinde hazirlanir, yalniz hazirsa gecirilir, /health/ready
# ve arama kontrolunden gecmezse onceki surume donulur. Cikis kodu:
#   0 tamam, 1 yayin basarisiz (hicbir sey degismedi),
#   2 yeni surum saglikli degil, onceki surume donuldu,
#   3 geri donus de basarisiz (mudahale gerekir)
rc=0
ssh "${SSH_OPTS[@]}" "${USER}@${FQDN}" 'cd ~/dmcshop-sql2025 && ./infra/release.sh' || rc=$?
if [[ "${rc}" -ne 0 ]]; then
    echo "==> DAGITIM BASARISIZ (cikis kodu ${rc})" >&2
    exit "${rc}"
fi

echo "==> tamam → http://${FQDN}"
