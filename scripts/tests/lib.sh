#!/usr/bin/env bash
# Ortak test yardimcilari: gecici SQL Server 2025 konteyneri + sayaclar.
# Parola her kosuda rastgele uretilir, hicbir yere yazilmaz/basilmaz.

TESTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPTS_DIR="$(cd "${TESTS_DIR}/.." && pwd)"
REPO_ROOT="$(cd "${SCRIPTS_DIR}/.." && pwd)"
SQL_IMAGE="${SQL_IMAGE:-mcr.microsoft.com/mssql/server:2025-CU8-ubuntu-24.04}"

PASS=0
FAIL=0
CONTAINER=""
WORK="$(mktemp -d "${TMPDIR:-/tmp}/dmcshop-test.XXXXXX")"
BG_PIDS=()

cleanup() {
    local p
    for p in "${BG_PIDS[@]:-}"; do [[ -n "${p}" ]] && kill "${p}" 2>/dev/null || true; done
    [[ -n "${CONTAINER}" ]] && docker rm -f "${CONTAINER}" >/dev/null 2>&1 || true
    rm -rf "${WORK}"
}
trap cleanup EXIT

ok()   { PASS=$((PASS + 1)); printf '  \033[32mGECTI\033[0m  %s\n' "$1"; }
bad()  { FAIL=$((FAIL + 1)); printf '  \033[31mDUSTU\033[0m  %s\n' "$1"; }
check() { # check "aciklama" beklenen gerceklesen
    if [[ "$2" == "$3" ]]; then ok "$1 ($3)"; else bad "$1 (beklenen '$2', gelen '$3')"; fi
}

start_sql() {
    command -v docker >/dev/null || { echo "docker gerekli" >&2; exit 2; }
    DMCSHOP_SA_PASSWORD="T$(LC_ALL=C tr -dc 'A-Za-z0-9' < <(head -c 512 /dev/urandom) | head -c 20)a1!"
    export DMCSHOP_SA_PASSWORD
    CONTAINER="dmcshop-test-$$"
    docker run -d --name "${CONTAINER}" -p 127.0.0.1:0:1433 \
        -v "${REPO_ROOT}:${REPO_ROOT}:ro" \
        -e ACCEPT_EULA=Y -e MSSQL_PID=Developer -e MSSQL_SA_PASSWORD="${DMCSHOP_SA_PASSWORD}" \
        "${SQL_IMAGE}" >/dev/null
    local port i
    port="$(docker port "${CONTAINER}" 1433/tcp | head -1 | sed 's/.*://')"
    export DMCSHOP_HOST="127.0.0.1,${port}"
    for i in $(seq 1 90); do
        if docker exec "${CONTAINER}" /opt/mssql-tools18/bin/sqlcmd -C -S localhost -U sa \
               -P "${DMCSHOP_SA_PASSWORD}" -Q "SELECT 1" >/dev/null 2>&1; then
            break
        fi
        sleep 2
        [[ "${i}" -eq 90 ]] && { echo "SQL Server acilamadi" >&2; exit 2; }
    done
    use_host_sqlcmd_or_shim
}

# Bazi makinelerde (ornegin Homebrew msodbcsql18 + openssl@4) ana makinedeki
# sqlcmd TLS kutuphanesini yukleyemez. Bu durumda ayni komutlari konteynerin
# kendi sqlcmd'sine yonlendiren bir sarmalayici PATH'in basina konur.
use_host_sqlcmd_or_shim() {
    if command -v sqlcmd >/dev/null \
       && sqlcmd -C -I -S "${DMCSHOP_HOST}" -U sa -P "${DMCSHOP_SA_PASSWORD}" -Q "SELECT 1" >/dev/null 2>&1; then
        return 0
    fi
    echo "  ana makinedeki sqlcmd baglanamadi, konteyner icindeki sqlcmd kullaniliyor"
    mkdir -p "${WORK}/shim"
    cat >"${WORK}/shim/sqlcmd" <<SHIM
#!/usr/bin/env bash
args=()
while [[ \$# -gt 0 ]]; do
    if [[ "\$1" == "-S" ]]; then args+=("-S" "localhost"); shift 2; continue; fi
    args+=("\$1"); shift
done
exec docker exec -i ${CONTAINER} /opt/mssql-tools18/bin/sqlcmd "\${args[@]}"
SHIM
    chmod +x "${WORK}/shim/sqlcmd"
    export PATH="${WORK}/shim:${PATH}"
}

sqlq() { # tek deger doner
    local out
    out="$(sqlcmd -C -I -S "${DMCSHOP_HOST}" -U sa -P "${DMCSHOP_SA_PASSWORD}" -d dmcshop \
                  -b -h -1 -W -Q "SET NOCOUNT ON; $1")" || return 1
    out="${out%%$'\n'*}"
    printf '%s' "${out//[[:space:]]/}"
}

free_port() { python3 -c 'import socket;s=socket.socket();s.bind(("127.0.0.1",0));print(s.getsockname()[1])'; }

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

summary() {
    echo
    echo "Toplam: $((PASS + FAIL)), gecen: ${PASS}, dusen: ${FAIL}"
    [[ "${FAIL}" -eq 0 ]]
}
