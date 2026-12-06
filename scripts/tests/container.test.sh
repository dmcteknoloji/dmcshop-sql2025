#!/usr/bin/env bash
# ============================================================================
# scripts/tests/container.test.sh
# Dockerfile'dan imaj uretir, iki web replikasini gercek SQL Server 2025 CU8
# konteynerine ve sahte Ollama ucuna baglar, replika davranisini dener:
#   - imaj root olmayan kullaniciyla calisiyor
#   - /health/live ve /health/ready, arama iki replikadan da sonuc donduruyor
#   - ortak anahtar halkasi: iki replika ayni Data Protection anahtarini kullaniyor
#     (DataProtection__KeysPath verilmeyince ayri anahtar uretiyorlar)
#   - SIGTERM ile temiz kapanis (cikis kodu 0)
#   - SQL duraklayinca readiness 503 (probe bunu gorur), live 200
#
# Test EDILMEYENLER (Azure ingress gerektirir): oturum yakinligi, WebSocket
# yeniden baglanma, replika kapanirken suren asistan akisi, 1-2-1 olcekleme.
# Bunlar docs/09-container-apps-pilot.md icindeki kabul olcutlerinde.
# ============================================================================
set -uo pipefail
# shellcheck source=scripts/tests/lib.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib.sh"

IMAGE="dmcshop-web:test-$$"
WEBS=()
webs_cleanup() {
    local c
    for c in "${WEBS[@]:-}"; do [[ -n "${c}" ]] && docker rm -f "${c}" >/dev/null 2>&1; done
    docker rmi -f "${IMAGE}" >/dev/null 2>&1
}
trap 'webs_cleanup; cleanup' EXIT

echo "Imaj uretiliyor"
docker build -q -t "${IMAGE}" "${REPO_ROOT}" >"${WORK}/build.out" 2>&1 \
    || { echo "docker build basarisiz"; tail -20 "${WORK}/build.out"; exit 2; }
echo "  imaj boyutu: $(docker image inspect "${IMAGE}" --format '{{.Size}}' | awk '{printf "%.0f MB", $1/1048576}')"

echo "SQL Server 2025 konteyneri baslatiliyor"
start_sql
"${SCRIPTS_DIR}/bootstrap.sh" >"${WORK}/bootstrap.log" 2>&1 \
    || { echo "bootstrap basarisiz"; tail -20 "${WORK}/bootstrap.log"; exit 2; }

echo "Embedding ve indeks (sahte Ollama)"
dotnet build "${REPO_ROOT}/app/src/DMCShop.Cli" -c Release -v q >"${WORK}/cli.log" 2>&1 \
    || { echo "CLI derleme basarisiz"; tail -20 "${WORK}/cli.log"; exit 2; }
export MOCK_BIND=0.0.0.0
start_mock
DMCSHOP_EMBED_CMD="dotnet ${REPO_ROOT}/app/src/DMCShop.Cli/bin/Release/net10.0/dmcshop.dll embed-products" \
DMCSHOP_EMBED_LOG="${WORK}/embed.log" EMBED_BATCH=40 \
    "${SCRIPTS_DIR}/embed-products.sh" >"${WORK}/embed.out" 2>&1 \
    || { echo "embedding basarisiz"; tail -20 "${WORK}/embed.out"; exit 2; }

SQL_IP="$(docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' "${CONTAINER}")"
CONN="Server=${SQL_IP},1433;Database=dmcshop;User Id=sa;Password=${DMCSHOP_SA_PASSWORD};TrustServerCertificate=true;Encrypt=true"
OLLAMA="http://host.docker.internal:${MOCK_PORT}"

# web_start <ad> [keys_dizini]  -> konteyner adini WEB_C, host portunu WEB_PORT'a yazar
web_start() {
    local name="$1" keys="${2:-}" args=()
    [[ -n "${keys}" ]] && args+=(-v "${keys}:/keys" -e DataProtection__KeysPath=/keys)
    WEB_C="dmcshop-web-test-$$-${name}"
    docker run -d --name "${WEB_C}" -p 127.0.0.1:0:8080 \
        --add-host host.docker.internal:host-gateway \
        -e ConnectionStrings__DMCShop="${CONN}" \
        -e Provider__Ollama__Endpoint="${OLLAMA}" \
        "${args[@]}" "${IMAGE}" >/dev/null
    WEBS+=("${WEB_C}")
    WEB_PORT="$(docker port "${WEB_C}" 8080/tcp | head -1 | sed 's/.*://')"
    local i
    for i in $(seq 1 60); do
        [[ "$(curl -s -o /dev/null -w '%{http_code}' --max-time 2 "http://127.0.0.1:${WEB_PORT}/health/live")" == "200" ]] && return 0
        sleep 1
    done
    echo "  ${WEB_C} acilmadi"; docker logs "${WEB_C}" 2>&1 | tail -15
    return 1
}
code_of() { curl -s -o "${WORK}/body" -w '%{http_code}' --max-time 20 "$1"; }
key_ids() { # key_ids <konteyner veya dizin>
    if [[ -d "$1" ]]; then
        grep -ho 'id="[0-9a-f-]*"' "$1"/key-*.xml 2>/dev/null | sort -u
    else
        docker exec "$1" sh -c 'grep -ho "id=\"[0-9a-f-]*\"" /home/app/.aspnet/DataProtection-Keys/key-*.xml 2>/dev/null' | sort -u
    fi
}

echo
echo "1) Imaj ve tek replika"
KEYS="${WORK}/keys"; mkdir -p "${KEYS}"; chmod 777 "${KEYS}"
web_start a "${KEYS}" || exit 2
A_C="${WEB_C}"; A_PORT="${WEB_PORT}"
check "imaj kullanicisi root degil (uid)" 1654 "$(docker exec "${A_C}" id -u)"
check "/health/live 200" 200 "$(code_of "http://127.0.0.1:${A_PORT}/health/live")"
check "/health/ready 200" 200 "$(code_of "http://127.0.0.1:${A_PORT}/health/ready")"
curl -s --max-time 60 "http://127.0.0.1:${A_PORT}/api/retrieve?q=kahve&mode=hybrid&k=3" | grep -q productId \
    && ok "arama replika A'dan sonuc donduruyor" || bad "arama replika A'dan bos"
check "ana sayfa 200 (anahtar halkasi olusur)" 200 "$(code_of "http://127.0.0.1:${A_PORT}/")"
check "Blazor /_blazor/negotiate erisilebilir (WebSocket icin on kosul)" 200 \
    "$(curl -s -o /dev/null -w '%{http_code}' --max-time 10 -X POST "http://127.0.0.1:${A_PORT}/_blazor/negotiate?negotiateVersion=1")"

echo
echo "2) Ikinci replika ortak anahtar halkasini kullanir"
web_start b "${KEYS}" || exit 2
B_C="${WEB_C}"; B_PORT="${WEB_PORT}"
check "replika B /health/ready 200" 200 "$(code_of "http://127.0.0.1:${B_PORT}/health/ready")"
curl -s --max-time 60 "http://127.0.0.1:${B_PORT}/api/retrieve?q=kahve&mode=hybrid&k=3" | grep -q productId \
    && ok "arama replika B'den sonuc donduruyor" || bad "arama replika B'den bos"
check "ana sayfa 200 (B)" 200 "$(code_of "http://127.0.0.1:${B_PORT}/")"
check "ortak dizinde tek anahtar" 1 "$(ls "${KEYS}"/key-*.xml 2>/dev/null | wc -l | tr -d ' ')"

echo
echo "3) Karsilastirma: ortak dizin verilmezse replikalar ayri anahtar uretir"
web_start c || exit 2; C_C="${WEB_C}"; C_PORT="${WEB_PORT}"
web_start d || exit 2; D_C="${WEB_C}"; D_PORT="${WEB_PORT}"
code_of "http://127.0.0.1:${C_PORT}/" >/dev/null
code_of "http://127.0.0.1:${D_PORT}/" >/dev/null
KC="$(key_ids "${C_C}")"; KD="$(key_ids "${D_C}")"
[[ -n "${KC}" && -n "${KD}" && "${KC}" != "${KD}" ]] \
    && ok "ortak dizin olmadan iki replikanin anahtari farkli (sorun gercek)" \
    || bad "anahtarlar ayni ya da okunamadi (C='${KC}' D='${KD}')"

echo
echo "4) SQL yanit vermezse readiness 503, liveness 200"
docker pause "${CONTAINER}" >/dev/null
check "SQL duraklatildi: A /health/ready" 503 "$(code_of "http://127.0.0.1:${A_PORT}/health/ready")"
check "SQL duraklatildi: A /health/live" 200 "$(code_of "http://127.0.0.1:${A_PORT}/health/live")"
docker unpause "${CONTAINER}" >/dev/null
for _ in $(seq 1 20); do [[ "$(code_of "http://127.0.0.1:${A_PORT}/health/ready")" == "200" ]] && break; sleep 1; done
check "SQL donunce A /health/ready" 200 "$(code_of "http://127.0.0.1:${A_PORT}/health/ready")"

echo
echo "5) SIGTERM ile temiz kapanis"
t0=$SECONDS
docker stop -t 30 "${B_C}" >/dev/null
dt=$((SECONDS - t0))
check "cikis kodu (SIGTERM, temiz kapanis)" 0 "$(docker inspect -f '{{.State.ExitCode}}' "${B_C}")"
[[ "${dt}" -lt 30 ]] && ok "SIGKILL'e gerek kalmadi (${dt} sn)" || bad "kapanis ${dt} sn surdu"
check "replika A hala hizmet veriyor" 200 "$(code_of "http://127.0.0.1:${A_PORT}/health/ready")"

summary
