# Evidências — Experimento Comparativo (Parte 3)

Esta pasta contém o script de execução reprodutível ([`rodar.sh`](rodar.sh)) e as saídas coletadas para a comparação entre as tags **`BASELINE`** (sem mecanismos de tolerância a falhas) e **`FAULT-TOLERANT`** (com os mecanismos M1–M6) do IMDTravel, ambas sob **todas as quatro falhas ligadas simultaneamente**.

---

## 1. Pré-requisitos

- **Git** (com as tags `BASELINE` e `FAULT-TOLERANT` disponíveis no repositório)
- **Docker** com **Docker Compose** (`docker compose`)
- **Bash** (Linux, macOS ou Git Bash no Windows)
- **`curl`**, **`jq`** e **`tar`**

> **Atenção:** para que a comparação seja válida, execute as duas versões **na mesma máquina**, com os mesmos parâmetros e sem alterar o código das tags.

---

## 2. Como executar

A partir da **raiz do repositório**, execute os dois comandos abaixo (um de cada vez):

```bash
./evidencias/rodar.sh BASELINE
./evidencias/rodar.sh FAULT-TOLERANT
```

> **Windows:** execute pelo **Git Bash** (não pelo PowerShell/CMD).

### Teste rápido (opcional)

Para validar o ambiente antes da rodada oficial de 200 compras, você pode sobrescrever os parâmetros via variáveis de ambiente:

```bash
COMPRAS=20 CONCORRENCIA=5 ./evidencias/rodar.sh FAULT-TOLERANT
```

---

## 3. O que o script faz em cada execução

1. **Compila a versão da tag sem alterar sua branch:** extrai `imdtravel/` da tag informada via `git archive` e gera a imagem Docker `imdtravel-exp:<versao>`.
2. **Limpa completamente o estado:** executa `docker compose down -v`, recriando as dependências e removendo registros de vendas (`/data`) e bônus pendentes.
3. **Liga todas as 4 falhas simultaneamente:** sobe `airlineshub`, `exchange` e `fidelity` usando a imagem `parte2` e todas as variáveis `FAULT_*` configuradas.
4. **Dispara as compras concorrentemente:** envia `COMPRAS` requisições `POST /buyTicket` com concorrência controlada (`CONCORRENCIA`) e cadência (`INTERVALO_MS`), atribuindo um `X-Correlation-Id` único a cada compra. Na `FAULT-TOLERANT`, coleta snapshots de `GET /status` a cada 1 s durante a carga.
5. **Aguarda a recuperação:** espera o Fidelity voltar (`/health`) e, na `FAULT-TOLERANT`, aguarda a fila `pendingBonuses` zerar (até `BONUS_WAIT_SEC`) antes de contabilizar `/points`.
6. **Calcula as métricas e extrai evidências:** consolida todas as medidas da tabela comparativa, grava os logs JSON dos containers e gera amostras filtradas por `X-Correlation-Id` para os mecanismos M1–M6.

Ao final da execução, os containers permanecem de pé para permitir inspeção manual de `GET /sales` e `GET /status` (por exemplo, durante a gravação do vídeo). Para encerrá-los manualmente depois, execute `docker compose down -v`.

---

## 4. Parâmetros padrão

Os valores abaixo correspondem aos **Quadros 8 e 9** do relatório e podem ser sobrescritos via variáveis de ambiente:

### Carga e ambiente

| Variável | Padrão | Descrição |
|---|---|---|
| `COMPRAS` | `200` | Número total de compras por execução (mínimo exigido: 100) |
| `CONCORRENCIA` | `10` | Número máximo de compras em andamento simultaneamente |
| `INTERVALO_MS` | `250` | Intervalo entre disparos (ms) para atravessar múltiplos ciclos de falha e disjuntor |
| `CATALOG_SEATS` | `COMPRAS + 50` (`250`) | Estoque inicial do voo `IMD200` em `2026-12-05` |
| `DEADLINE_LIMITE_MS` | `5000` | Prazo total da P1 (ms) usado para contar estouros |
| `CURL_MAX_TIME` | `60` | Tempo limite do `curl` (s) para evitar bloqueio infinito |
| `BONUS_WAIT_SEC` | `90` | Tempo máximo (s) aguardando `pendingBonuses == 0` na `FAULT-TOLERANT` |
| `IMDTRAVEL_HOST_PORT` | `8080` | Porta local exposta pelo IMDTravel |

### Injeção de falhas (`IMAGE_TAG=parte2`)

| Falha | Endpoint | Variáveis | `p` padrão | `ttlSec` padrão |
|---|---|---|---|---|
| Tempo | `GET /flight` | `FAULT_FLIGHT_P`, `FAULT_FLIGHT_TTL_SEC` | `0.2` | `3` |
| Omissão | `POST /sell` | `FAULT_SELL_P`, `FAULT_SELL_TTL_SEC` | `0.15` | `3` |
| Resposta | `GET /convert` | `FAULT_CONVERT_P`, `FAULT_CONVERT_TTL_SEC` | `0.3` | `0` |
| Crash | `POST /bonus` | `FAULT_BONUS_P`, `FAULT_BONUS_TTL_SEC` | `0.25` | `5` |

---

## 5. Arquivos gerados

Cada execução grava seus resultados em `evidencias/<versao>/` (`evidencias/baseline/` e `evidencias/fault-tolerant/`):

| Arquivo | Conteúdo |
|---|---|
| `resumo.txt` | Informações da máquina, parâmetros usados e tabela completa de medidas |
| `compras.jsonl` | Resultado individual de cada compra (`cid`, código HTTP, duração em ms, `degraded`, `degradations`, `valueBRL`, `rate`) |
| `sales.json` | Resposta completa de `GET /sales` ao final da execução |
| `points.json` | Resposta de `GET /points` no Fidelity para o usuário do teste |
| `logs.jsonl` | Logs JSON estruturados de todos os containers durante a janela da execução |
| `evidencias-mecanismos.txt` | Trechos de log e amostras filtrados por `X-Correlation-Id` para cada mecanismo M1–M6 |
| `status-durante.jsonl` | Snapshots de `GET /status` coletados a cada 1 s durante a carga *(apenas `FAULT-TOLERANT`)* |
| `status-pos-carga.json` | Snapshot de `GET /status` logo após o fim das compras *(apenas `FAULT-TOLERANT`)* |
| `status-final.json` | Snapshot de `GET /status` após a drenagem da fila de bônus *(apenas `FAULT-TOLERANT`)* |
