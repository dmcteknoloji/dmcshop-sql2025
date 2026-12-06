#!/usr/bin/env bash
# ============================================================================
# scripts/tests/release.test.sh
# Web saglik noktalarini ve infra/release.sh dagitim akisini gercek SQL Server
# 2025 CU8 konteyneri ve gercek web uygulamasiyla dener. systemd yerine kucuk bir
# sahte servis betigi kullanilir (baslat/durdur), gerisi gercek.
#
# Onkosul: docker, dotnet, python3, curl. Calistirma:
#   scripts/tests/release.test.sh
# ============================================================================
set -uo pipefail
# shellcheck source=scripts/tests/lib.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib.sh"

echo "SQL Server 2025 konteyneri baslatiliyor"
start_sql
"${SCRIPTS_DIR}/bootstrap.sh" >"${WORK}/bootstrap.log" 2>&1 \
    || { echo "bootstrap basarisiz"; tail -20 "${WORK}/bootstrap.log"; exit 2; }

echo "CLI derleniyor, embedding ve indeks (sahte Ollama)"
dotnet build "${REPO_ROOT}/app/src/DMCShop.Cli" -c Release -v q >"${WORK}/build.log" 2>&1 \
    || { echo "CLI derleme basarisiz"; tail -20 "${WORK}/build.log"; exit 2; }
start_mock
DMCSHOP_EMBED_CMD="dotnet ${REPO_ROOT}/app/src/DMCShop.Cli/bin/Release/net10.0/dmcshop.dll embed-products" \
DMCSHOP_EMBED_LOG="${WORK}/embed.log" EMBED_BATCH=40 \
    "${SCRIPTS_DIR}/embed-products.sh" >"${WORK}/embed.out" 2>&1 \
    || { echo "embedding basarisiz"; tail -20 "${WORK}/embed.out"; exit 2; }

echo "Web yayinlaniyor (referans paket)"
dotnet publish "${REPO_ROOT}/app/src/DMCShop.Web" -c Release -o "${WORK}/web-good" --nologo -v q >"${WORK}/publish.log" 2>&1 \
    || { echo "web publish basarisiz"; tail -20 "${WORK}/publish.log"; exit 2; }

PORT="$(free_port)"
BASE="http://127.0.0.1:${PORT}"
CUR="${WORK}/current"
REL="${WORK}/releases"
mkdir -p "${REL}"

# ---- sahte servis (systemd yerine) -----------------------------------------
cat >"${WORK}/svc.sh" <<SVC
#!/usr/bin/env bash
PIDF="${WORK}/svc.pid"
stop() { [[ -f "\${PIDF}" ]] && kill "\$(cat "\${PIDF}")" 2>/dev/null; rm -f "\${PIDF}"; for _ in 1 2 3 4 5 6 7 8 9 10; do curl -s -o /dev/null --max-time 1 "${BASE}/health/live" || break; sleep 0.5; done; }
start() {
    echo "baslat \$(readlink "${CUR}" || echo duz-dizin)" >>"${WORK}/restarts"
    cd "${CUR}" || exit 1
    # surum dizinindeki ENV dosyasi (KEY=VALUE satirlari) servisin ortamina eklenir
    envs=()
    [[ -f ENV ]] && while IFS= read -r l; do [[ -n "\$l" ]] && envs+=("\$l"); done < ENV
    env ASPNETCORE_ENVIRONMENT=Production ASPNETCORE_URLS="${BASE}" \
        ConnectionStrings__DMCShop="Server=${DMCSHOP_HOST};Database=dmcshop;User Id=sa;Password=${DMCSHOP_SA_PASSWORD};TrustServerCertificate=true;Encrypt=true" \
        "\${envs[@]}" dotnet DMCShop.Web.dll >>"${WORK}/svc.log" 2>&1 &
    echo \$! >"\${PIDF}"
}
case "\$1" in
    stop) stop ;;
    start) start ;;
    restart) stop; start ;;
esac
SVC
chmod +x "${WORK}/svc.sh"

# ---- sahte yayin komutu: referans paketi kopyalar, surume gore bozar ----------
cat >"${WORK}/pub.sh" <<PUB
#!/usr/bin/env bash
out="\$1"
variant="\$(cat "${WORK}/variant" 2>/dev/null || echo good)"
case "\${variant}" in
    fail) exit 1 ;;
esac
mkdir -p "\${out}"
cp -R "${WORK}/web-good/." "\${out}/"
case "\${variant}" in
    sqlbad)    echo "ConnectionStrings__DMCShop=Server=${DMCSHOP_HOST};Database=dmcshop;User Id=sa;Password=yanlis;TrustServerCertificate=true;Encrypt=true" >"\${out}/ENV" ;;
    searchbad) echo "DMCSHOP_Provider__Ollama__Endpoint=http://127.0.0.1:1" >"\${out}/ENV" ;;
    corrupt)   echo "bozuk" >"\${out}/DMCShop.Web.dll" ;;
esac
PUB
chmod +x "${WORK}/pub.sh"

rel() { # rel <varyant> : release.sh calistirir, cikis kodunu dondurur
    echo "$1" >"${WORK}/variant"
    DMCSHOP_RELEASES_DIR="${REL}" DMCSHOP_CURRENT_LINK="${CUR}" DMCSHOP_BASE_URL="${BASE}" \
    DMCSHOP_RESTART_CMD="${WORK}/svc.sh restart" DMCSHOP_LOG_CMD="tail -15 ${WORK}/svc.log" \
    DMCSHOP_READY_TIMEOUT=30 DMCSHOP_PUBLISH_CMD="${WORK}/pub.sh" \
        "${REPO_ROOT}/infra/release.sh" >"${WORK}/rel.out" 2>&1
    echo $?
}
code_of() { curl -s -o "${WORK}/body" -w '%{http_code}' --max-time 20 "$1"; }
current_target() { readlink "${CUR}" 2>/dev/null; }
n_releases() { find "${REL}" -mindepth 1 -maxdepth 1 -type d | wc -l | tr -d ' '; }

echo
echo "1) Eski usul duz dizinle calisan servis (gecis oncesi durum)"
cp -R "${WORK}/web-good" "${CUR}"
"${WORK}/svc.sh" start
for _ in $(seq 1 40); do [[ "$(code_of "${BASE}/health/live")" == "200" ]] && break; sleep 1; done
check "/health/live 200" 200 "$(code_of "${BASE}/health/live")"
check "/health/ready 200" 200 "$(code_of "${BASE}/health/ready")"
check "/health/ready govdesi" "Healthy" "$(cat "${WORK}/body")"

echo
echo "2) SQL yanit vermezse readiness sure sinirinda 503 doner, liveness etkilenmez"
docker pause "${CONTAINER}" >/dev/null
t0=$SECONDS
rc="$(code_of "${BASE}/health/ready")"
dt=$((SECONDS - t0))
check "SQL duraklatildi: /health/ready 503" 503 "${rc}"
[[ "${dt}" -le 8 ]] && ok "yanit ${dt} sn icinde geldi (sinir 3 sn + payi)" || bad "yanit ${dt} sn surdu"
check "govde" "Unhealthy" "$(cat "${WORK}/body")"
check "SQL duraklatiliyken /health/live 200" 200 "$(code_of "${BASE}/health/live")"
docker unpause "${CONTAINER}" >/dev/null
for _ in $(seq 1 20); do [[ "$(code_of "${BASE}/health/ready")" == "200" ]] && break; sleep 1; done
check "SQL donunce /health/ready tekrar 200" 200 "$(code_of "${BASE}/health/ready")"

echo
echo "3) Saglikli yeni surum: duz dizin surum dizinine tasinir, baglanti yeni surume cevrilir"
rc="$(rel good)"
check "cikis kodu 0" 0 "${rc}"
[[ -L "${CUR}" ]] && ok "${CUR} artik sembolik baglanti" || bad "sembolik baglanti degil"
ls "${REL}" | grep -q '^oncesi-' && ok "eski duz dizin oncesi-* olarak saklandi" || bad "eski dizin saklanmadi"
V1="$(current_target)"
check "servis yeni surumde calisiyor" 200 "$(code_of "${BASE}/health/ready")"
curl -s --max-time 60 "${BASE}/api/retrieve?q=kahve&mode=hybrid&k=3" | grep -q productId && ok "yukseltme sonrasi arama sonuc donduruyor" || bad "arama bos"

echo
echo "4) SQL'e baglanamayan surum: readiness basarisiz, onceki surume donulur, hata kodu 2"
rc="$(rel sqlbad)"
check "cikis kodu 2" 2 "${rc}"
check "baglanti onceki surumde" "${V1}" "$(current_target)"
check "geri donus sonrasi /health/ready 200" 200 "$(code_of "${BASE}/health/ready")"
ls "${REL}" | grep -q -- '-basarisiz$' && ok "basarisiz surum -basarisiz olarak saklandi" || bad "basarisiz surum isaretlenmedi"
grep -q "ready" "${WORK}/rel.out" && ok "neden ciktida" || bad "neden ciktida yok"

echo
echo "5) Hazir ama arama bozuk surum (model uclu yok): arama kontrolu yakalar, geri doner"
rc="$(rel searchbad)"
check "cikis kodu 2" 2 "${rc}"
check "baglanti onceki surumde" "${V1}" "$(current_target)"
grep -q "arama sonuc dondurmedi" "${WORK}/rel.out" && ok "neden: arama" || bad "neden arama degil"
check "geri donus sonrasi arama calisiyor" 1 "$(curl -s --max-time 60 "${BASE}/api/retrieve?q=kahve&mode=hybrid&k=3" | grep -c productId)"

echo
echo "6) Acilmayan (bozuk) surum: geri doner"
rc="$(rel corrupt)"
check "cikis kodu 2" 2 "${rc}"
check "baglanti onceki surumde" "${V1}" "$(current_target)"
check "geri donus sonrasi /health/ready 200" 200 "$(code_of "${BASE}/health/ready")"

echo
echo "7) Yayin basarisiz olursa calisan surume dokunulmaz, servis yeniden baslamaz"
before_restarts="$(wc -l <"${WORK}/restarts" | tr -d ' ')"
before_dirs="$(n_releases)"
rc="$(rel fail)"
check "cikis kodu 1" 1 "${rc}"
check "baglanti ayni" "${V1}" "$(current_target)"
check "servis yeniden baslatilmadi" "${before_restarts}" "$(wc -l <"${WORK}/restarts" | tr -d ' ')"
check "yeni dizin ya da .partial kalmadi" "${before_dirs}" "$(n_releases)"

echo
echo "8) Gercek 'dotnet publish' yolu (PUBLISH_CMD verilmeden)"
DMCSHOP_RELEASES_DIR="${REL}" DMCSHOP_CURRENT_LINK="${CUR}" DMCSHOP_BASE_URL="${BASE}" \
DMCSHOP_RESTART_CMD="${WORK}/svc.sh restart" DMCSHOP_LOG_CMD="tail -15 ${WORK}/svc.log" \
DMCSHOP_READY_TIMEOUT=30 "${REPO_ROOT}/infra/release.sh" >"${WORK}/rel.out" 2>&1
check "cikis kodu 0" 0 "$?"
V2="$(current_target)"
[[ "${V2}" != "${V1}" ]] && ok "baglanti yeni surume gecti" || bad "baglanti degismedi"

echo
echo "9) Eski surumler budanir (en yeni 3 kalir)"
for _ in 1 2 3; do sleep 1; rel good >/dev/null; done
check "surum dizini sayisi" 3 "$(n_releases)"
check "calisan surum duruyor" 200 "$(code_of "${BASE}/health/ready")"

echo
echo "10) Onceki surum de bozuksa geri donus basarisiz sayilir (cikis 3)"
PREV="$(ls -1d "${REL}"/* | sort | tail -1)"
echo "ConnectionStrings__DMCShop=Server=${DMCSHOP_HOST};Database=dmcshop;User Id=sa;Password=yanlis;TrustServerCertificate=true;Encrypt=true" >"$(current_target)/ENV"
rc="$(rel searchbad)"
check "cikis kodu 3" 3 "${rc}"
grep -q "mudahale gerekir" "${WORK}/rel.out" && ok "mudahale uyarisi ciktida" || bad "uyari yok"

"${WORK}/svc.sh" stop
stop_mock
summary
