#!/usr/bin/env bash
#
# evidencias/rodar.sh — executa o experimento comparativo da Parte 3 do IMDTravel
# contra uma tag Git (BASELINE ou FAULT-TOLERANT), com todas as quatro falhas
# ligadas simultaneamente, mesmos parâmetros e limpeza completa de estado.
#
# Uso:
#   ./evidencias/rodar.sh BASELINE
#   ./evidencias/rodar.sh FAULT-TOLERANT
#
# Parâmetros configuráveis via variáveis de ambiente :
#   COMPRAS=200               número total de compras por execução (mínimo exigido: 100)
#   CONCORRENCIA=10           compras disparadas simultaneamente
#   INTERVALO_MS=250          intervalo entre disparos (ms) para atravessar múltiplos ciclos de falha/CB
#   CATALOG_SEATS=250         assentos iniciais do voo (deve comportar COMPRAS)
#   DEADLINE_LIMITE_MS=5000   prazo total da P1 para contabilizar estouros (ms)
#   CURL_MAX_TIME=60          tempo limite do curl (s) para não travar indefinidamente
#   BONUS_WAIT_SEC=90         espera máxima (s) para drenar pendingBonuses na FAULT-TOLERANT
#
#   FAULT_FLIGHT_P=0.2        FAULT_FLIGHT_TTL_SEC=3
#   FAULT_SELL_P=0.15         FAULT_SELL_TTL_SEC=3
#   FAULT_CONVERT_P=0.3       FAULT_CONVERT_TTL_SEC=0
#   FAULT_BONUS_P=0.25        FAULT_BONUS_TTL_SEC=5
#
# Saídas geradas em evidencias/<versao>/:
#   resumo.txt                parâmetros, máquina e Tabela 1 completa
#   compras.jsonl             resultado individual de cada compra (cid, status, ms, corpo)
#   sales.json                resposta de GET /sales ao fim da execução
#   points.json               resposta de GET /points do usuário ao fim da execução
#   status-durante.jsonl      snapshots de GET /status a cada 1s durante a carga
#   status-pos-carga.json     snapshot de GET /status logo após as compras
#   status-final.json         snapshot de GET /status após drenar bônus
#   logs.jsonl                logs JSON de todos os containers na janela do teste
#   evidencias-mecanismos.txt trechos filtrados por X-Correlation-Id para M1–M6
#
# Requer: git, docker (com docker compose), curl, jq, tar.

set -euo pipefail
export LC_ALL=C

# --- Argumentos e validação ---------------------------------------------------------------

uso() {
    sed -n '3,34p' "$0" | sed 's/^# \{0,1\}//'
    exit "${1:-0}"
}

VERSAO="${1:-}"
case "$VERSAO" in
    -h|--help|"") uso "$([ -z "$VERSAO" ] && echo 2 || echo 0)" ;;
esac

for dep in git docker curl jq tar; do
    command -v "$dep" >/dev/null 2>&1 || { echo "erro: comando obrigatório não encontrado: $dep" >&2; exit 2; }
done

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
cd "$REPO_ROOT"

if ! git rev-parse --verify "${VERSAO}^{commit}" >/dev/null 2>&1; then
    echo "erro: tag ou referência Git não encontrada: '${VERSAO}'" >&2
    echo "tags disponíveis:" >&2
    git tag -l | sed 's/^/  /' >&2
    exit 2
fi

COMMIT_HASH="$(git rev-parse --short "${VERSAO}^{commit}")"
VERSAO_SLUG="$(printf '%s' "$VERSAO" | tr '[:upper:]' '[:lower:]' | tr -cs 'a-z0-9._-' '-')"

# --- Parâmetros oficiais (Quadros 8 e 9 do relatório) -------------------------------------

IMDTRAVEL_HOST_PORT="${IMDTRAVEL_HOST_PORT:-8080}"
IMDTRAVEL="${IMDTRAVEL:-http://localhost:${IMDTRAVEL_HOST_PORT}}"

COMPRAS="${COMPRAS:-200}"
CONCORRENCIA="${CONCORRENCIA:-10}"
INTERVALO_MS="${INTERVALO_MS:-250}"
INTERVALO_S="$(awk -v ms="$INTERVALO_MS" 'BEGIN { printf "%.3f", ms / 1000 }')"
CATALOG_SEATS="${CATALOG_SEATS:-$(( COMPRAS + 50 ))}"
DEADLINE_LIMITE_MS="${DEADLINE_LIMITE_MS:-5000}"
CURL_MAX_TIME="${CURL_MAX_TIME:-60}"
BONUS_WAIT_SEC="${BONUS_WAIT_SEC:-90}"

VOO="${VOO:-IMD200}"
DIA="${DIA:-2026-12-05}"
IMAGE_TAG="parte2"

# Todas as 4 falhas ligadas simultaneamente (Quadro 9)
FAULT_FLIGHT_P="${FAULT_FLIGHT_P:-0.2}"
FAULT_FLIGHT_TTL_SEC="${FAULT_FLIGHT_TTL_SEC:-3}"
FAULT_SELL_P="${FAULT_SELL_P:-0.15}"
FAULT_SELL_TTL_SEC="${FAULT_SELL_TTL_SEC:-3}"
FAULT_CONVERT_P="${FAULT_CONVERT_P:-0.3}"
FAULT_CONVERT_TTL_SEC="${FAULT_CONVERT_TTL_SEC:-0}"
FAULT_BONUS_P="${FAULT_BONUS_P:-0.25}"
FAULT_BONUS_TTL_SEC="${FAULT_BONUS_TTL_SEC:-5}"

if [ "$CATALOG_SEATS" -lt "$COMPRAS" ]; then
    echo "aviso: CATALOG_SEATS ($CATALOG_SEATS) < COMPRAS ($COMPRAS); ajustando para $COMPRAS" >&2
    CATALOG_SEATS="$COMPRAS"
fi

# --- Diretórios de saída e temporários ----------------------------------------------------

OUT_DIR="$REPO_ROOT/evidencias/$VERSAO_SLUG"
mkdir -p "$OUT_DIR"
TMP="$(mktemp -d)"
STATUS_PID=""

limpar() {
    if [ -n "$STATUS_PID" ] && kill -0 "$STATUS_PID" 2>/dev/null; then
        kill "$STATUS_PID" 2>/dev/null || true
        wait "$STATUS_PID" 2>/dev/null || true
    fi
    rm -rf "$TMP"
}
trap limpar EXIT

EXEC_ID="$(date +%Y%m%d%H%M%S)"
USUARIO="exp_${VERSAO_SLUG}_${EXEC_ID}"
CID_PREFIXO="exp-${VERSAO_SLUG}-${EXEC_ID}"
IMAGEM_IMDTRAVEL="imdtravel-exp:${VERSAO_SLUG}"

titulo() { printf '\n\033[1m== %s\033[0m\n' "$*"; }
linha()  { printf '   %s\n' "$*"; }

# --- Informações da máquina (para o Quadro 8) ---------------------------------------------

coletar_maquina() {
    local os_info cpu_info mem_info docker_info
    os_info="$(uname -srm 2>/dev/null || echo 'desconhecido')"
    if [ -r /proc/cpuinfo ]; then
        cpu_info="$(grep -m1 'model name' /proc/cpuinfo | cut -d: -f2 | sed 's/^ //')"
    elif command -v sysctl >/dev/null 2>&1; then
        cpu_info="$(sysctl -n machdep.cpu.brand_string 2>/dev/null || echo 'desconhecido')"
    elif command -v wmic >/dev/null 2>&1; then
        cpu_info="$(wmic cpu get name 2>/dev/null | sed -n '2p' | tr -d '\r' | sed 's/[[:space:]]*$//')"
    else
        cpu_info="desconhecido"
    fi
    if [ -r /proc/meminfo ]; then
        mem_info="$(awk '/MemTotal/ {printf "%.1f GB", $2/1024/1024}' /proc/meminfo)"
    elif command -v sysctl >/dev/null 2>&1; then
        mem_info="$(sysctl -n hw.memsize 2>/dev/null | awk '{printf "%.1f GB", $1/1024/1024/1024}')"
    else
        mem_info="$(docker info --format '{{.MemTotal}}' 2>/dev/null | awk '{printf "%.1f GB (Docker)", $1/1024/1024/1024}' || echo 'desconhecido')"
    fi
    docker_info="$(docker --version 2>/dev/null | tr -d '\r')"
    printf '%s | CPU: %s | RAM: %s | %s' "$os_info" "${cpu_info:-desconhecido}" "${mem_info:-desconhecido}" "$docker_info"
}

MAQUINA_INFO="$(coletar_maquina)"

# --- 1. Compilar a imagem da tag escolhida sem alterar o repositório ----------------------

titulo "1. Preparando imagem da versão ${VERSAO} (commit ${COMMIT_HASH})"
mkdir -p "$TMP/src"
git archive "$VERSAO" imdtravel | tar -x -C "$TMP/src"
linha "construindo imagem ${IMAGEM_IMDTRAVEL} a partir da tag ${VERSAO}..."
docker build -q -t "$IMAGEM_IMDTRAVEL" "$TMP/src/imdtravel" >/dev/null
linha "imagem pronta: ${IMAGEM_IMDTRAVEL}"

# Override temporário para usar a imagem da tag mantendo o docker-compose.yml (deps parte2 + FAULT_*)
cat > "$TMP/override.yml" <<EOF
services:
  imdtravel:
    image: ${IMAGEM_IMDTRAVEL}
EOF

COMPOSE_CMD=(docker compose -f "$REPO_ROOT/docker-compose.yml" -f "$TMP/override.yml")

# --- 2. Limpeza de estado e subida com todas as 4 falhas ligadas --------------------------

titulo "2. Limpando estado (dependências, /sales e bônus pendentes) e ligando as 4 falhas"
"${COMPOSE_CMD[@]}" down -v --remove-orphans >/dev/null 2>&1 || true

export IMAGE_TAG CATALOG_SEATS
export FAULT_FLIGHT_P FAULT_FLIGHT_TTL_SEC
export FAULT_SELL_P FAULT_SELL_TTL_SEC
export FAULT_CONVERT_P FAULT_CONVERT_TTL_SEC
export FAULT_BONUS_P FAULT_BONUS_TTL_SEC

linha "IMAGE_TAG=${IMAGE_TAG}  CATALOG_SEATS=${CATALOG_SEATS}"
linha "Tempo (/flight):    FAULT_FLIGHT_P=${FAULT_FLIGHT_P}   FAULT_FLIGHT_TTL_SEC=${FAULT_FLIGHT_TTL_SEC}"
linha "Omissão (/sell):    FAULT_SELL_P=${FAULT_SELL_P}     FAULT_SELL_TTL_SEC=${FAULT_SELL_TTL_SEC}"
linha "Resposta (/convert): FAULT_CONVERT_P=${FAULT_CONVERT_P}  FAULT_CONVERT_TTL_SEC=${FAULT_CONVERT_TTL_SEC}"
linha "Crash (/bonus):     FAULT_BONUS_P=${FAULT_BONUS_P}    FAULT_BONUS_TTL_SEC=${FAULT_BONUS_TTL_SEC}"

"${COMPOSE_CMD[@]}" up -d --no-build --force-recreate --wait airlineshub exchange fidelity imdtravel >/dev/null

ASSENTOS_ANTES="$("${COMPOSE_CMD[@]}" exec -T airlineshub printenv CATALOG_SEATS | tr -d '\r')"
TAXA_MIN="$("${COMPOSE_CMD[@]}" exec -T exchange printenv EXCHANGE_MIN | tr -d '\r')"
TAXA_MAX="$("${COMPOSE_CMD[@]}" exec -T exchange printenv EXCHANGE_MAX | tr -d '\r')"

# Verifica se a versão atual expõe GET /status (FAULT-TOLERANT = 200, BASELINE = 404)
STATUS_HTTP="$(curl -s -o /dev/null -w '%{http_code}' "$IMDTRAVEL/status" || echo 000)"
TEM_STATUS=0
[ "$STATUS_HTTP" = "200" ] && TEM_STATUS=1

INICIO_UTC="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
linha "ambiente pronto (assentos=${ASSENTOS_ANTES}, taxa=[${TAXA_MIN}, ${TAXA_MAX}], /status=${STATUS_HTTP})"
sleep 1

# --- 3. Disparo concorrente das compras ---------------------------------------------------

titulo "3. Executando ${COMPRAS} compras (concorrência=${CONCORRENCIA}, intervalo=${INTERVALO_MS}ms) contra ${VERSAO}"

# Monitora GET /status a cada 1s em segundo plano durante a carga (para evidenciar M2 e M6)
: > "$OUT_DIR/status-durante.jsonl"
if [ "$TEM_STATUS" -eq 1 ]; then
    (
        while true; do
            ts="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
            body="$(curl -s --max-time 2 "$IMDTRAVEL/status" 2>/dev/null || true)"
            if [ -n "$body" ]; then
                printf '%s\n' "$body" | jq -c --arg ts "$ts" '{ts: $ts} + .' >> "$OUT_DIR/status-durante.jsonl" 2>/dev/null || true
            fi
            sleep 1
        done
    ) &
    STATUS_PID=$!
fi

disparar_compra() {
    local idx="$1"
    local cid="${CID_PREFIXO}-${idx}"
    local corpo_arq="$TMP/corpo_${idx}.json"
    local meta_arq="$TMP/meta_${idx}.txt"
    local out

    out="$(curl -s --max-time "$CURL_MAX_TIME" \
        -o "$corpo_arq" \
        -w '%{http_code} %{time_total}' \
        -X POST "$IMDTRAVEL/buyTicket" \
        -H 'Content-Type: application/json' \
        -H "X-Correlation-Id: ${cid}" \
        -d "{\"flight\":\"${VOO}\",\"day\":\"${DIA}\",\"user\":\"${USUARIO}\"}" \
        || echo "000 ${CURL_MAX_TIME}")"

    printf '%s %s %s\n' "$idx" "$cid" "$out" > "$meta_arq"
}

T_INICIO_CARGA="$(date +%s)"
ATIVOS=0
COMPRA_PIDS=()
for i in $(seq 1 "$COMPRAS"); do
    disparar_compra "$i" &
    COMPRA_PIDS+=($!)
    ATIVOS=$(( ATIVOS + 1 ))
    if [ "$ATIVOS" -ge "$CONCORRENCIA" ]; then
        if ! wait -n 2>/dev/null; then
            # Fallback para Bash < 4.3 (sem wait -n): aguarda o lote atual
            for pid in "${COMPRA_PIDS[@]}"; do
                wait "$pid" 2>/dev/null || true
            done
            COMPRA_PIDS=()
            ATIVOS=0
        else
            ATIVOS=$(( ATIVOS - 1 ))
        fi
    fi
    if [ $(( i % 50 )) -eq 0 ] || [ "$i" -eq "$COMPRAS" ]; then
        linha "disparadas ${i}/${COMPRAS} compras..."
    fi
    if [ "$INTERVALO_MS" -gt 0 ] && [ "$i" -lt "$COMPRAS" ]; then
        sleep "$INTERVALO_S"
    fi
done
# Aguarda somente os PIDs das compras (nunca o monitor de /status em background)
for pid in "${COMPRA_PIDS[@]}"; do
    wait "$pid" 2>/dev/null || true
done
T_FIM_CARGA="$(date +%s)"
DURACAO_CARGA=$(( T_FIM_CARGA - T_INICIO_CARGA ))

# Para o monitor de /status e tira snapshot imediato pós-carga
if [ -n "$STATUS_PID" ] && kill -0 "$STATUS_PID" 2>/dev/null; then
    kill "$STATUS_PID" 2>/dev/null || true
    wait "$STATUS_PID" 2>/dev/null || true
    STATUS_PID=""
fi

if [ "$TEM_STATUS" -eq 1 ]; then
    curl -s --max-time 5 "$IMDTRAVEL/status" | jq . > "$OUT_DIR/status-pos-carga.json" 2>/dev/null || true
fi

linha "todas as ${COMPRAS} requisições finalizaram em ${DURACAO_CARGA}s"

# --- 4. Espera pelo Fidelity e pelo reenvio dos bônus pendentes ---------------------------

titulo "4. Aguardando recuperação do Fidelity e reenvio de bônus"

espera=0
until "${COMPOSE_CMD[@]}" exec -T imdtravel curl -sf --max-time 2 http://fidelity:8080/health >/dev/null 2>&1; do
    sleep 1
    espera=$(( espera + 1 ))
    if [ "$espera" -ge 45 ]; then
        linha "aviso: Fidelity não respondeu /health em ${espera}s"
        break
    fi
done
linha "Fidelity saudável (espera=${espera}s)"

if [ "$TEM_STATUS" -eq 1 ]; then
    espera_bonus=0
    while [ "$espera_bonus" -lt "$BONUS_WAIT_SEC" ]; do
        pendentes="$(curl -s --max-time 3 "$IMDTRAVEL/status" | jq -r '.pendingBonuses // 0' 2>/dev/null || echo 0)"
        if [ "$pendentes" = "0" ]; then
            linha "fila de bônus pendentes zerada após ${espera_bonus}s"
            break
        fi
        [ $(( espera_bonus % 5 )) -eq 0 ] && linha "aguardando reenvio de bônus: ${pendentes} pendente(s) (${espera_bonus}s/${BONUS_WAIT_SEC}s)..."
        sleep 2
        espera_bonus=$(( espera_bonus + 2 ))
    done
    # Aguarda um ciclo extra de estabilidade para gravação de logs
    sleep 2
    curl -s --max-time 5 "$IMDTRAVEL/status" | jq . > "$OUT_DIR/status-final.json" 2>/dev/null || true
else
    linha "versão sem /status (BASELINE): aguardando 5s para estabilização"
    sleep 5
fi

# --- 5. Coleta das medidas e consolidação -------------------------------------------------

titulo "5. Coletando medidas, estado final e logs"

# Consolida compras.jsonl
: > "$OUT_DIR/compras.jsonl"
for i in $(seq 1 "$COMPRAS"); do
    read -r idx cid codigo tempo_s < "$TMP/meta_${i}.txt"
    corpo_raw="{}"
    if [ -s "$TMP/corpo_${i}.json" ] && jq -e . "$TMP/corpo_${i}.json" >/dev/null 2>&1; then
        corpo_raw="$(cat "$TMP/corpo_${i}.json")"
    fi
    jq -cn \
        --argjson n "$idx" \
        --arg cid "$cid" \
        --arg code "$codigo" \
        --arg time_s "$tempo_s" \
        --argjson body "$corpo_raw" \
        '{
            n: $n,
            cid: $cid,
            http_code: $code,
            time_ms: (($time_s | tonumber) * 1000 | round),
            degraded: ($body.degraded // false),
            degradations: ($body.degradations // []),
            valueBRL: ($body.valueBRL // null),
            rate: ($body.rate // null),
            status_body: ($body.status // $body.error // null)
        }' >> "$OUT_DIR/compras.jsonl"
done

# Lê estoque final no AirlinesHub (pode sofrer atraso da falha de Tempo; usa timeout generoso)
ASSENTOS_DEPOIS=""
for tentativa in 1 2 3; do
    ASSENTOS_DEPOIS="$("${COMPOSE_CMD[@]}" exec -T airlineshub curl -s --max-time 30 \
        -H "X-Correlation-Id: ${CID_PREFIXO}-leitura-estoque-${tentativa}" \
        "http://localhost:8080/flight?flight=${VOO}&day=${DIA}" \
        | jq -r '.seatsAvailable // empty' 2>/dev/null || true)"
    [ -n "$ASSENTOS_DEPOIS" ] && break
    sleep 2
done
[ -z "$ASSENTOS_DEPOIS" ] && ASSENTOS_DEPOIS=0

# Lê /sales no IMDTravel
curl -s --max-time 15 "$IMDTRAVEL/sales" | jq . > "$OUT_DIR/sales.json" 2>/dev/null || echo '[]' > "$OUT_DIR/sales.json"
VENDAS_USER_JSON="$(jq -c --arg u "$USUARIO" '[.. | objects | select(.user? == $u)]' "$OUT_DIR/sales.json")"
VENDAS_REGISTRADAS="$(printf '%s' "$VENDAS_USER_JSON" | jq 'length')"

# Vendas com valor inválido em /sales (taxa ausente/nula ou fora de [TAXA_MIN, TAXA_MAX], ou valueBRL <= 0)
VENDAS_INVALIDAS="$(printf '%s' "$VENDAS_USER_JSON" | jq \
    --argjson min "$TAXA_MIN" --argjson max "$TAXA_MAX" \
    '[.[] | select(
        (.valueBRL == null) or (.valueUSD == null) or
        (.valueBRL <= 0) or (.valueUSD <= 0) or
        ((.valueBRL / .valueUSD) < ($min - 0.01)) or
        ((.valueBRL / .valueUSD) > ($max + 0.01))
    )] | length')"

# Lê /points no Fidelity (com retry caso ainda esteja se recuperando)
BONUS_CREDITADOS=""
for tentativa in 1 2 3 4 5; do
    if "${COMPOSE_CMD[@]}" exec -T imdtravel curl -sf --max-time 5 \
        "http://fidelity:8080/points?user=${USUARIO}" > "$OUT_DIR/points.json" 2>/dev/null; then
        BONUS_CREDITADOS="$(jq -r '(.entries // []) | length' "$OUT_DIR/points.json" 2>/dev/null || true)"
        [ -n "$BONUS_CREDITADOS" ] && break
    fi
    sleep 2
done
[ -z "$BONUS_CREDITADOS" ] && BONUS_CREDITADOS="?"

CONSUMIDOS=$(( ASSENTOS_ANTES - ASSENTOS_DEPOIS ))
SEM_REGISTRO=$(( CONSUMIDOS - VENDAS_REGISTRADAS ))

# Métricas agregadas de compras.jsonl via jq
METRICS_JSON="$(jq -s --argjson lim "$DEADLINE_LIMITE_MS" '
    def p95:
        sort | if length == 0 then 0 else .[((length * 95 / 100) | ceil) - 1] end;
    {
        total: length,
        c201: ([.[] | select(.http_code == "201")] | length),
        c200: ([.[] | select(.http_code == "200")] | length),
        c409: ([.[] | select(.http_code == "409")] | length),
        c500: ([.[] | select(.http_code == "500")] | length),
        c502: ([.[] | select(.http_code == "502")] | length),
        c503: ([.[] | select(.http_code == "503")] | length),
        c504: ([.[] | select(.http_code == "504")] | length),
        c000: ([.[] | select(.http_code == "000")] | length),
        coutros: ([.[] | select(.http_code | IN("201","200","409","500","502","503","504","000") | not)] | length),
        avg_ms: (if length == 0 then 0 else (([.[].time_ms] | add) / length | round) end),
        p95_ms: ([.[].time_ms] | p95),
        max_ms: (if length == 0 then 0 else ([.[].time_ms] | max) end),
        acima_prazo: ([.[] | select(.time_ms > $lim)] | length),
        degradadas: ([.[] | select(.http_code == "201" and .degraded == true)] | length),
        deg_price_cached: ([.[] | select(.degradations | index("price-cached"))] | length),
        deg_rate_cached: ([.[] | select(.degradations | index("rate-cached"))] | length),
        deg_bonus_pending: ([.[] | select(.degradations | index("bonus-pending"))] | length)
    }
' "$OUT_DIR/compras.jsonl")"

m() { printf '%s' "$METRICS_JSON" | jq -r ".$1"; }

# Coleta logs estruturados JSON de todos os containers desde o início
"${COMPOSE_CMD[@]}" logs --no-log-prefix --since "$INICIO_UTC" 2>/dev/null \
    | jq -cR 'fromjson? // empty' > "$OUT_DIR/logs.jsonl" || true

# --- 6. Extração automática de evidências dos mecanismos (Quadro 10) ----------------------

{
    echo "=== EVIDÊNCIAS POR MECANISMO (${VERSAO} / ${COMMIT_HASH}) ==="
    echo "Prefixo X-Correlation-Id: ${CID_PREFIXO}-*"
    echo

    echo "--- M1: Tempo limite / prazo total (evento prazo.excedido ou resposta 504) ---"
    jq -nc 'limit(5; inputs | select(.event == "prazo.excedido"))' "$OUT_DIR/logs.jsonl"
    echo "(amostra de compras 504 em compras.jsonl):"
    jq -nc 'limit(3; inputs | select(.http_code == "504"))' "$OUT_DIR/compras.jsonl"
    echo

    echo "--- M2: Disjuntor (eventos cb.transicao e cb.rejeitada) ---"
    jq -nc 'limit(10; inputs | select(.event == "cb.transicao"))' "$OUT_DIR/logs.jsonl"
    jq -nc 'limit(5; inputs | select(.event == "cb.rejeitada"))' "$OUT_DIR/logs.jsonl"
    if [ -s "$OUT_DIR/status-durante.jsonl" ]; then
        echo "(snapshot de GET /status com algum circuito != CLOSED):"
        jq -nc 'limit(2; inputs | select(.circuits | to_entries | any(.value.state != "CLOSED")))' "$OUT_DIR/status-durante.jsonl"
    fi
    echo

    echo "--- M3: Validação da taxa de câmbio (falha.resposta no Exchange) ---"
    jq -nc 'limit(5; inputs | select(.svc == "exchange" and (.event | test("falha"))))' "$OUT_DIR/logs.jsonl"
    echo "(vendas com valor inválido em /sales: ${VENDAS_INVALIDAS}):"
    printf '%s' "$VENDAS_USER_JSON" | jq -c --argjson min "$TAXA_MIN" --argjson max "$TAXA_MAX" \
        'limit(3; .[] | select((.valueBRL == null) or (.valueUSD == null) or (.valueBRL <= 0) or (.valueUSD <= 0) or ((.valueBRL / .valueUSD) < ($min - 0.01)) or ((.valueBRL / .valueUSD) > ($max + 0.01))))'
    echo

    echo "--- M4: Reutilização do último valor válido (evento cache.usado + degradations) ---"
    jq -nc 'limit(5; inputs | select(.event == "cache.usado"))' "$OUT_DIR/logs.jsonl"
    echo "(amostra de compras com price-cached ou rate-cached):"
    jq -nc 'limit(3; inputs | select((.degradations | index("price-cached")) or (.degradations | index("rate-cached"))))' "$OUT_DIR/compras.jsonl"
    echo

    echo "--- M5: Venda sem repetição e resposta honesta (evento venda.desconhecida) ---"
    CID_M5="$(jq -nr 'limit(1; inputs | select(.event == "venda.desconhecida") | .cid // empty)' "$OUT_DIR/logs.jsonl")"
    jq -nc 'limit(5; inputs | select(.event == "venda.desconhecida"))' "$OUT_DIR/logs.jsonl"
    if [ -n "$CID_M5" ]; then
        echo "(trilha completa do ${CID_M5} em todos os serviços):"
        jq -c --arg cid "$CID_M5" 'select(.cid == $cid)' "$OUT_DIR/logs.jsonl"
    fi
    echo

    echo "--- M6: Compra degradada e fila persistente de bônus ---"
    CID_M6="$(jq -nr 'limit(1; inputs | select(.event == "bonus.pendente") | .cid // empty)' "$OUT_DIR/logs.jsonl")"
    jq -nc 'limit(10; inputs | select(.event | IN("bonus.pendente","bonus.reenviado","bonus.ja_creditado")))' "$OUT_DIR/logs.jsonl"
    if [ -n "$CID_M6" ]; then
        echo "(trilha completa do ${CID_M6} incluindo reenvio):"
        jq -c --arg cid "$CID_M6" 'select(.cid == $cid)' "$OUT_DIR/logs.jsonl"
    fi
} > "$OUT_DIR/evidencias-mecanismos.txt"

# --- 7. Relatório final (terminal + evidencias/<versao>/resumo.txt) -----------------------

{
    echo "================================================================================"
    echo "EXECUÇÃO COMPARATIVA — IMDTRAVEL (${VERSAO} @ ${COMMIT_HASH})"
    echo "================================================================================"
    echo "Data/Hora (UTC):    ${INICIO_UTC}"
    echo "Usuário do teste:   ${USUARIO}"
    echo "Correlation IDs:    ${CID_PREFIXO}-1 .. ${CID_PREFIXO}-${COMPRAS}"
    echo "Máquina:            ${MAQUINA_INFO}"
    echo
    echo "--- Parâmetros (Quadros 8 e 9) ---"
    echo "Versão:             ${VERSAO} (${COMMIT_HASH})"
    echo "Imagens deps:       ${IMAGE_TAG}"
    echo "Compras:            ${COMPRAS} (concorrência: ${CONCORRENCIA}, intervalo: ${INTERVALO_MS}ms, duração carga: ${DURACAO_CARGA}s)"
    echo "Voo / Dia:          ${VOO} / ${DIA} (CATALOG_SEATS=${ASSENTOS_ANTES})"
    echo "Prazo total (P1):   ${DEADLINE_LIMITE_MS} ms"
    echo "Falha Tempo:        FAULT_FLIGHT_P=${FAULT_FLIGHT_P}, FAULT_FLIGHT_TTL_SEC=${FAULT_FLIGHT_TTL_SEC}"
    echo "Falha Omissão:      FAULT_SELL_P=${FAULT_SELL_P}, FAULT_SELL_TTL_SEC=${FAULT_SELL_TTL_SEC}"
    echo "Falha Resposta:     FAULT_CONVERT_P=${FAULT_CONVERT_P}, FAULT_CONVERT_TTL_SEC=${FAULT_CONVERT_TTL_SEC}"
    echo "Falha Crash:        FAULT_BONUS_P=${FAULT_BONUS_P}, FAULT_BONUS_TTL_SEC=${FAULT_BONUS_TTL_SEC}"
    echo
    echo "--- Tabela 1: Medidas coletadas ---"
    printf "%-44s %s\n" "Compras tentadas:" "$(m total)"
    printf "%-44s %s\n" "Compras concluídas (201):" "$(m c201)"
    printf "%-44s %s\n" "Respostas por código:" \
        "201=$(m c201), 409=$(m c409), 500=$(m c500), 502=$(m c502), 503=$(m c503), 504=$(m c504), outros=$(m coutros), sem_resp=$(m c000)"
    printf "%-44s %s\n" "Tempo de resposta (médio / p95 / máximo):" "$(m avg_ms) ms / $(m p95_ms) ms / $(m max_ms) ms"
    printf "%-44s %s\n" "Compras acima do prazo total (> ${DEADLINE_LIMITE_MS} ms):" "$(m acima_prazo)"
    printf "%-44s %s\n" "Vendas com valor inválido em /sales:" "${VENDAS_INVALIDAS}"
    printf "%-44s %s\n" "Assentos consumidos no AirlinesHub:" "${CONSUMIDOS} (estoque ${ASSENTOS_ANTES} -> ${ASSENTOS_DEPOIS})"
    printf "%-44s %s\n" "Vendas registradas em /sales:" "${VENDAS_REGISTRADAS}"
    printf "%-44s %s\n" "Assentos consumidos sem venda registrada:" "${SEM_REGISTRO}"
    printf "%-44s %s\n" "Bônus devidos (/sales) x creditados:" "${VENDAS_REGISTRADAS} x ${BONUS_CREDITADOS} (assentos consumidos: ${CONSUMIDOS})"
    echo
    echo "--- Detalhes de degradação (FAULT-TOLERANT) ---"
    printf "%-44s %s\n" "Compras 201 degradadas:" "$(m degradadas) (price-cached=$(m deg_price_cached), rate-cached=$(m deg_rate_cached), bonus-pending=$(m deg_bonus_pending))"
    echo
    echo "--- Arquivos salvos em ${OUT_DIR} ---"
    echo "  resumo.txt | compras.jsonl | sales.json | points.json | logs.jsonl | evidencias-mecanismos.txt"
    [ "$TEM_STATUS" -eq 1 ] && echo "  status-durante.jsonl | status-pos-carga.json | status-final.json"
    echo "================================================================================"
} | tee "$OUT_DIR/resumo.txt"
