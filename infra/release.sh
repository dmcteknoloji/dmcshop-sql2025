#!/usr/bin/env bash
# ============================================================================
# infra/release.sh   (VM uzerinde, repo kokunden calisir; infra/sync.sh cagirir)
# Yeni surumu calisan surume dokunmadan hazirlar, hazirsa gecirir, saglik ve
# arama kontrolunden gecerse tutar, gecmezse onceki surume doner.
#
#   1) Yeni paket SURUME OZEL dizine yayinlanir: ${RELEASES_DIR}/<zaman>.
#      Yayin yarida kesilirse calisan surume dokunulmaz (cikis 1).
#   2) ${CURRENT_LINK} sembolik baglantisi yeni dizine cevrilir, servis yeniden baslar.
#   3) Hazirlik: /health/live, sonra /health/ready (SQL), en gec READY_TIMEOUT sn.
#   4) Arama: /api/retrieve en az bir urun donmeli.
#   5) 3 ya da 4 basarisizsa baglanti onceki surume geri cevrilir, servis yeniden
#      baslar, hazir olmasi beklenir ve betik hata koduyla cikar.
#   6) Basarida en yeni KEEP_RELEASES surum tutulur, gerisi silinir.
#
# Cikis kodlari: 0 tamam, 1 yayin basarisiz (hicbir sey degismedi),
#                2 yeni surum saglikli degil, onceki surume donuldu ve saglikli,
#                3 yeni surum saglikli degil ve geri donus de basarisiz (mudahale gerekir)
#
# Ortam (varsayilan):
#   DMCSHOP_RELEASES_DIR   ~/dmcshop-releases
#   DMCSHOP_CURRENT_LINK   ~/dmcshop-publish     (systemd WorkingDirectory bu yol)
#   DMCSHOP_KEEP_RELEASES  3
#   DMCSHOP_READY_TIMEOUT  90
#   DMCSHOP_RESTART_CMD    sudo systemctl restart dmcshop-web
#   DMCSHOP_LOG_CMD        sudo journalctl -u dmcshop-web -n 40 --no-pager
#   DMCSHOP_PUBLISH_CMD    bos: dotnet publish. Verilirse son arguman cikis dizinidir (test icin).
#   DMCSHOP_BASE_URL       bos: servisin ASPNETCORE_URLS degerinden bulunur
# ============================================================================

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

: "${DMCSHOP_RELEASES_DIR:=${HOME}/dmcshop-releases}"
: "${DMCSHOP_CURRENT_LINK:=${HOME}/dmcshop-publish}"
: "${DMCSHOP_KEEP_RELEASES:=3}"
: "${DMCSHOP_READY_TIMEOUT:=90}"
: "${DMCSHOP_RESTART_CMD:=sudo systemctl restart dmcshop-web}"
: "${DMCSHOP_LOG_CMD:=sudo journalctl -u dmcshop-web -n 40 --no-pager}"
: "${DMCSHOP_PUBLISH_CMD:=}"
: "${DMCSHOP_BASE_URL:=}"

say() { printf '==> %s\n' "$*"; }
err() { printf 'HATA: %s\n' "$*" >&2; }

base_url() {
    if [[ -n "${DMCSHOP_BASE_URL}" ]]; then printf '%s' "${DMCSHOP_BASE_URL}"; return; fi
    local urls
    urls="$(systemctl show dmcshop-web -p Environment --value 2>/dev/null | tr ' ' '\n' | sed -n 's/^ASPNETCORE_URLS=//p' | head -1)"
    urls="${urls%%;*}"
    urls="${urls/0.0.0.0/127.0.0.1}"
    printf '%s' "${urls:-http://127.0.0.1:80}"
}
BASE="$(base_url)"

publish_to() { # publish_to <dizin>
    if [[ -n "${DMCSHOP_PUBLISH_CMD}" ]]; then
        # shellcheck disable=SC2086
        ${DMCSHOP_PUBLISH_CMD} "$1"
    else
        dotnet publish "${REPO_ROOT}/app/src/DMCShop.Web" -c Release -o "$1" --nologo
    fi
}

wait_ready() { # wait_ready <saniye> : once live, sonra ready
    local deadline=$((SECONDS + $1)) live=0
    while [[ "${SECONDS}" -lt "${deadline}" ]]; do
        if [[ "${live}" -eq 0 ]]; then
            curl -fsS --max-time 3 -o /dev/null "${BASE}/health/live" 2>/dev/null && live=1
        fi
        if [[ "${live}" -eq 1 ]] && curl -fsS --max-time 8 -o /dev/null "${BASE}/health/ready" 2>/dev/null; then
            return 0
        fi
        sleep 2
    done
    return 1
}

smoke_search() {
    local n
    n="$(curl -fsS --max-time 60 "${BASE}/api/retrieve?q=kahve&mode=hybrid&k=3" 2>/dev/null | grep -o '"productId"' | wc -l | tr -d ' ')"
    echo "    arama sonucu: ${n:-0} urun"
    [[ "${n:-0}" -ge 1 ]]
}

switch_to() { # switch_to <dizin>
    ln -sfn "$1" "${DMCSHOP_CURRENT_LINK}"
}

mkdir -p "${DMCSHOP_RELEASES_DIR}"
REL="${DMCSHOP_RELEASES_DIR}/$(date -u +%Y%m%d-%H%M%S)"

# ---- 1) Yeni paketi kenarda hazirla -----------------------------------------
say "Yayin: ${REL}"
rm -rf "${REL}.partial"
if ! publish_to "${REL}.partial"; then
    rm -rf "${REL}.partial"
    err "yayin basarisiz, calisan surume dokunulmadi"
    exit 1
fi
if [[ ! -f "${REL}.partial/DMCShop.Web.dll" ]]; then
    rm -rf "${REL}.partial"
    err "yayin ciktisinda DMCShop.Web.dll yok, calisan surume dokunulmadi"
    exit 1
fi
mv "${REL}.partial" "${REL}"

# ---- onceki surumu belirle (ilk gecis: duz dizini surum dizinine tasi) ------
PREV=""
if [[ -L "${DMCSHOP_CURRENT_LINK}" ]]; then
    PREV="$(readlink "${DMCSHOP_CURRENT_LINK}")"
elif [[ -d "${DMCSHOP_CURRENT_LINK}" ]]; then
    PREV="${DMCSHOP_RELEASES_DIR}/oncesi-$(date -u +%Y%m%d-%H%M%S)"
    say "Ilk gecis: ${DMCSHOP_CURRENT_LINK} duz dizin, ${PREV} olarak tasiniyor"
    mv "${DMCSHOP_CURRENT_LINK}" "${PREV}"
    ln -sfn "${PREV}" "${DMCSHOP_CURRENT_LINK}"
fi
[[ -n "${PREV}" ]] && say "Onceki surum: ${PREV}"

# ---- 2) gecir ------------------------------------------------------------
say "Yeni surume geciliyor"
switch_to "${REL}"
${DMCSHOP_RESTART_CMD} || err "yeniden baslatma komutu hata verdi"

# ---- 3, 4) saglik ve arama ---------------------------------------------------
fail_reason=""
if ! wait_ready "${DMCSHOP_READY_TIMEOUT}"; then
    fail_reason="/health/ready ${DMCSHOP_READY_TIMEOUT} sn icinde 200 dondurmedi"
elif ! smoke_search; then
    fail_reason="arama sonuc dondurmedi"
fi

if [[ -z "${fail_reason}" ]]; then
    say "Yeni surum saglikli (live, ready, arama)"
    # ---- 6) eski surumleri temizle
    keep="${DMCSHOP_KEEP_RELEASES}"
    # en yeni -> en eski (degistirme zamanina gore); calisan ve onceki hep korunur
    i=0
    while IFS= read -r d; do
        [[ -z "${d}" ]] && continue
        i=$((i + 1))
        [[ "${d}" == "${REL}" || "${d}" == "${PREV}" ]] && continue
        [[ "${i}" -le "${keep}" ]] && continue
        say "Eski surum siliniyor: ${d}"
        rm -rf "${d}"
    done < <(ls -1dt "${DMCSHOP_RELEASES_DIR}"/*/ 2>/dev/null | sed 's|/$||' | grep -v '\.partial$')
    exit 0
fi

# ---- 5) geri don --------------------------------------------------------------
err "yeni surum saglikli degil: ${fail_reason}"
${DMCSHOP_LOG_CMD} 2>/dev/null | tail -40 >&2 || true
mv "${REL}" "${REL}-basarisiz"
if [[ -z "${PREV}" || ! -d "${PREV}" ]]; then
    err "geri donulecek onceki surum yok"
    exit 3
fi
say "Onceki surume donuluyor: ${PREV}"
switch_to "${PREV}"
${DMCSHOP_RESTART_CMD} || err "yeniden baslatma komutu hata verdi"
if wait_ready "${DMCSHOP_READY_TIMEOUT}"; then
    say "Geri donus tamam, onceki surum saglikli. Basarisiz surum: ${REL}-basarisiz"
    exit 2
fi
err "geri donuldu ama onceki surum de saglikli degil, mudahale gerekir"
exit 3
