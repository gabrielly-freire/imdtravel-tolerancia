# IMDTravel — Tolerância a Falhas (DIMAp/UFRN)

Projeto da disciplina de Tolerância a Falhas do DIMAp/UFRN: um sistema didático de venda
de passagens aéreas, construído para ser derrubado de propósito e medido.

## O sistema

Um cliente pede uma compra ao **IMDTravel**, que orquestra quatro chamadas síncronas, em
ordem obrigatória, a três serviços de dependência:

```
cliente ──POST /buyTicket──▶ IMDTravel ──1. GET  /flight ──▶ AirlinesHub   preço e assentos
                                │      ──2. GET  /convert──▶ Exchange      taxa de câmbio
                                │      ──3. POST /sell   ──▶ AirlinesHub   consome o assento
                                │      ──4. POST /bonus  ──▶ Fidelity      credita os pontos
                                ▼
                     registro local de vendas (GET /sales)
```

| Serviço | Papel | Onde fica / Imagem |
|---|---|---|
| **IMDTravel** | Orquestrador: recebe a compra, faz as 4 chamadas e registra a venda. | [`./imdtravel/`](imdtravel/) (construído localmente via Dockerfile) |
| **AirlinesHub** | Mantém o estoque de assentos por voo e dia. | Imagem oficial: `gibeonufrn/imdtravel-airlineshub:baseline` |
| **Exchange** | Fornece a taxa de câmbio, variando devagar ao longo do tempo. | Imagem oficial: `gibeonufrn/imdtravel-exchange:baseline` |
| **Fidelity** | Acumula pontos de fidelidade por usuário. | Imagem oficial: `gibeonufrn/imdtravel-fidelity:baseline` |

Cada serviço roda no seu próprio container, e todos sobem juntos com Docker Compose na rede interna `imdtravel-net`. Apenas o **IMDTravel** expõe a porta `8080` ao hospedeiro.

---

## Parte 1: Linha de Base (`BASELINE`)

O projeto é dividido em duas etapas. A primeira etapa corresponde à **Linha de Base (Baseline)** do sistema: uma versão funcional, instrumentada para ser observada e **sem nenhum mecanismo de tolerância a falhas**.

A ausência de proteção nesta fase é proposital e constitui o requisito:
- Sem timeouts configurados nas chamadas de saída (usa o padrão do cliente HTTP/sistema operacional).
- Sem repetição (retry) de chamadas que falharam.
- Sem caminhos alternativos, fallbacks, filas ou caches.
- Falhas de dependências resultam em **HTTP 500** imediatamente.

Esta versão servirá como base de comparação para a **Parte 2**, onde as estratégias e padrões de tolerância a falhas serão efetivamente projetados, implementados e medidos. A entrega desta etapa é registrada no repositório através da tag Git **`BASELINE`**.

---

## Parte 2: Tolerância a Falhas (`FAULT-TOLERANT`)

Na Parte 2, o `imdtravel` passa a aplicar estratégias de tolerância a falhas mantendo **1 container por serviço** (sem replicação) e sem alterar os serviços de dependência (imagens `:parte2` com injeção de falhas configurável via `FAULT_*`).

### Parâmetros de Resiliência (Variáveis de Ambiente)

Todos os parâmetros possuem valor padrão declarado no [`docker-compose.yml`](docker-compose.yml):

| Variável | Padrão | Justificativa |
|---|---|---|
| `TIMEOUT_FLIGHT_MS` | `1400` | Tolera picos de concorrência (25 requisições simultâneas) e cold start do `AirlinesHub` (`GET /flight`), mas corta rapidamente chamadas presas em falha de Tempo ou container pausado (`TTL >= 3 s`). |
| `TIMEOUT_CONVERT_MS` | `700` | Margem segura para cold start do `Exchange` (`GET /convert`, normalmente `< 150 ms`), falhando rápido se o serviço travar. |
| `TIMEOUT_SELL_MS` | `1600` | Cobre a latência nominal do `POST /sell` (`SELL_MAX_MS=900 ms`) com folga de `700 ms`, interrompendo bem antes da janela de Omissão (`5 s`). |
| `TIMEOUT_BONUS_MS` | `1100` | Acomoda o aquecimento inicial do `Fidelity` (`~980 ms` medidos na primeira chamada em container), evitando falso positivo de timeout na subida. |
| `DEADLINE_TOTAL_MS` | `4500` | Prazo interno global verificado antes de cada chamada externa (`RequestDeadline`), garantindo `500 ms` de margem abaixo do teto obrigatório de `5000 ms` (**P1**). |
| `CB_FAILURE_RATE_THRESHOLD` | `50` | Percentual de falhas na janela deslizante que dispara a abertura do Circuit Breaker (`CLOSED → OPEN`). |
| `CB_SLIDING_WINDOW_SIZE` | `6` | Janela baseada em contagem por endpoint (`flight`, `convert`, `sell`, `bonus`), evitando abertura por jitter pontual em rajadas concorrentes. |
| `CB_MINIMUM_NUMBER_OF_CALLS` | `3` | Número mínimo de chamadas antes de avaliar a taxa de falha: impede que 1–2 timeouts isolados abram o circuito, mas reage rápido sob falha persistente. |
| `CB_WAIT_DURATION_OPEN_MS` | `5000` | Tempo em estado `OPEN` rejeitando requisições localmente (fail-fast) antes de transicionar automaticamente para `HALF_OPEN`. |
| `CB_HALF_OPEN_PERMITTED_CALLS` | `1` | Quantidade de chamadas de sondagem permitidas em `HALF_OPEN` para confirmar recuperação sem sobrecarregar a dependência. |
| `RATE_MIN` / `RATE_MAX` | `5.0` / `6.0` | Faixa em que o Exchange sempre fica (`EXCHANGE_MIN` / `EXCHANGE_MAX`). Taxa fora dela, ausente ou não numérica é descartada e conta como falha no circuit breaker de `convert`. |
| `RATE_CACHE_MAX_AGE_MS` | `60000` | **Idade máxima da taxa guardada**, contada do recebimento. A taxa caminha devagar (até `0,3%` a cada `10 s`), então `60 s` limitam o desvio a cerca de `1,8%` e atravessam janelas de falha curtas. |
| `PRICE_CACHE_MAX_AGE_MS` | `600000` | **Idade máxima do preço guardado** por (voo, dia), contada do recebimento. O preço de um par é determinístico no contrato; os `10 min` são um limite de prudência. |
| `BONUS_RETRY_INTERVAL_MS` | `2000` | Intervalo de espera (`fixedDelay`) entre rodadas do worker que drena os bônus pendentes após a recuperação do `Fidelity`, garantindo entrega ágil sem sobrecarregar o serviço. |
| `BONUS_RETRY_ENABLED` | `true` | Liga o reenvio em segundo plano dos bônus pendentes, necessário para a **P5**. Com `false` (usado para observar a fila), o bônus continua gravado no volume, mas não é creditado. |

### Resposta da compra (`POST /buyTicket`)

O `201` mantém os 9 campos da Parte 1 e só sai quando o `/sell` confirmou a venda (`201` com `transactionId`). Dois campos foram acrescentados:

- `degraded`: `true` quando a compra foi concluída em condição degradada;
- `degradations`: lista do que foi degradado (vazia numa compra normal).

| Valor em `degradations` | Significado |
|---|---|
| `price-cached` | O `/flight` falhou (lento, fora do ar, com erro ou circuito aberto) e foi usado o último preço deste (voo, dia), com no máximo `PRICE_CACHE_MAX_AGE_MS`. |
| `rate-cached` | O `/convert` falhou ou devolveu taxa inválida e foi usada a última taxa válida, com no máximo `RATE_CACHE_MAX_AGE_MS`. `rate` e `rateAsOf` são os dessa taxa guardada. |
| `bonus-pending` | A venda está confirmada e registrada em `/sales`, mas o crédito do bônus não pôde ser concluído na hora (Fidelity fora do ar, lento, com erro, circuito aberto ou prazo interno esgotado). O bônus é gravado no volume (`/data/pending-bonuses.jsonl`) e reenviado em segundo plano com o `X-Correlation-Id` original; em caso de dúvida (timeout, conexão interrompida ou `5xx`), o worker confere `GET /points` antes de reenviar para creditar exatamente uma vez. |

Sem preço ou taxa dentro da idade máxima (por exemplo, logo após subir, antes da primeira resposta boa), a compra falha **antes do `/sell`**, sem consumir assento: `504` em timeout; `503` com taxa inválida, conexão recusada ou circuito aberto. O cache fica em memória e se perde ao reiniciar. O log registra `cache.usado` (com `idadeMs`) ou `cache.sem_dado`. Um `404` do `/flight` nunca é substituído pelo cache.

Quando o `/sell` sai mas não há confirmação (timeout, conexão fechada, `5xx` ou resposta inválida), não se sabe se o assento foi vendido. O IMDTravel **não repete a chamada**, não grava a venda e responde:

```
HTTP 504
{"status":"unknown","error":"sale-unknown"}
```

O log registra o evento `venda.desconhecida` (com `cid`, `flight`, `day`, `user` e `motivo`) para a conferência posterior. O cliente não deve repetir a compra às cegas: o assento pode já ter sido vendido. Falhas em que se sabe que não houve venda (conexão recusada, circuito aberto, prazo esgotado antes do `/sell`, `409`) continuam com as respostas de erro comuns.

**`GET /status`** devolve `status` (`ok`, ou `degraded` quando há circuito não fechado ou bônus pendente), `pendingBonuses`, o estado e as métricas dos 4 circuit breakers em `circuits` (`flight`, `convert`, `sell`, `bonus`) e os parâmetros ativos em `config`.

### Tabela de Rastreabilidade (Parte 2)

Os nomes em itálico são os padrões do catálogo de HANMER, *Patterns for Fault Tolerant Software* (2007), capítulos 5 a 7.

| Falha tolerada | Estratégia adotada (padrão do catálogo) | Onde está no código | Teste que demonstra |
|---|---|---|---|
| **P1** (Prazo total `<= 5000 ms`, inclusive com container pausado) | *Realistic Threshold*: **Timeout por chamada** (`connectTimeout` + `readTimeout` em HTTP/1.1 por endpoint) + **Prazo interno global (`RequestDeadline`)** antes de cada etapa | [`RestClientConfig.java`](imdtravel/src/main/java/br/ufrn/imd/imdtravel/config/RestClientConfig.java), [`ResilienceProperties.java`](imdtravel/src/main/java/br/ufrn/imd/imdtravel/config/ResilienceProperties.java), [`RequestDeadline.java`](imdtravel/src/main/java/br/ufrn/imd/imdtravel/services/RequestDeadline.java), [`BuyTicketService.java`](imdtravel/src/main/java/br/ufrn/imd/imdtravel/services/BuyTicketService.java) | `BuyTicketServiceTest#shouldStopBeforeCallingNextStageWhenDeadlineExceeded`, `ResilienceTest#requestDeadlineTracksElapsedAndThrowsWhenExpired`, `docker compose pause airlineshub` (`~1.4s` → `504`). Evidência: [container-pausado](tests/evidencias/fault-tolerant/container-pausado.txt), [combinadas](tests/evidencias/fault-tolerant/combinadas.txt) |
| **P2** (Nenhum valor inválido, sob Resposta) | *Complete Parameter Checking*: **Validação da resposta** (faixa e formato da taxa) antes de qualquer cálculo; só taxa válida entra no cache | [`ExchangeHttpClient.java`](imdtravel/src/main/java/br/ufrn/imd/imdtravel/client/ExchangeHttpClient.java) | `ExchangeHttpClientTest`, `./cenario.sh resposta`. Evidência: [resposta](tests/evidencias/fault-tolerant/resposta.txt), [combinadas](tests/evidencias/fault-tolerant/combinadas.txt) |
| **P3** (No máximo um assento por compra, sob Omissão) | *Limit Retries*: **Sem repetição do `POST /sell`** (não há chave de idempotência no AirlinesHub) | [`AirlinesHttpClient.java`](imdtravel/src/main/java/br/ufrn/imd/imdtravel/client/AirlinesHttpClient.java) | `AirlinesHttpClientSellTest#shouldReportUnknownWithoutRetryingWhenSellTimesOut`, `#shouldReportUnknownWithoutRetryingWhenConnectionClosesWithoutResponse`. Evidência: [omissao](tests/evidencias/fault-tolerant/omissao.txt), [combinadas](tests/evidencias/fault-tolerant/combinadas.txt) |
| **P4** (Resposta honesta) | *Marked Data*: `201` só com venda confirmada; `504` `unknown` quando não se sabe; `degraded`/`degradations` quando a compra conclui degradada | [`AirlinesHttpClient.java`](imdtravel/src/main/java/br/ufrn/imd/imdtravel/client/AirlinesHttpClient.java), [`ApiExceptionHandler.java`](imdtravel/src/main/java/br/ufrn/imd/imdtravel/config/ApiExceptionHandler.java), [`BuyTicketService.java`](imdtravel/src/main/java/br/ufrn/imd/imdtravel/services/BuyTicketService.java) | `AirlinesHttpClientSellTest`, `BuyTicketServiceTest#shouldSellOnceAndRecordNothingWhenSaleResultIsUnknown`, `#shouldRecordSaleEnqueueDirectRetryAndDeclareDegradationWhenFidelityConnectionRefused`, `./cenario.sh omissao`. Evidência: [omissao](tests/evidencias/fault-tolerant/omissao.txt), [combinadas](tests/evidencias/fault-tolerant/combinadas.txt) |
| **P5** (O Fidelity não é essencial; bônus creditado exatamente uma vez) | *Deferrable Work* e *Queue for Resources*: **Degradação graciosa + Fila persistente em volume + Reconciliação (`GET /points`)** em segundo plano mantendo o `X-Correlation-Id` original | [`PendingBonus.java`](imdtravel/src/main/java/br/ufrn/imd/imdtravel/models/PendingBonus.java), [`FilePendingBonusRepository.java`](imdtravel/src/main/java/br/ufrn/imd/imdtravel/repositories/FilePendingBonusRepository.java), [`FidelityHttpClient.java`](imdtravel/src/main/java/br/ufrn/imd/imdtravel/client/FidelityHttpClient.java), [`BuyTicketService.java`](imdtravel/src/main/java/br/ufrn/imd/imdtravel/services/BuyTicketService.java), [`BonusRetryWorker.java`](imdtravel/src/main/java/br/ufrn/imd/imdtravel/services/BonusRetryWorker.java) | `FilePendingBonusRepositoryTest`, `FidelityHttpClientTest`, `BonusRetryWorkerTest`, `BuyTicketServiceTest#shouldEnqueueWithVerifyBeforeRetryWhenFidelityTimesOut`, `./testes.sh --com-falhas`, `./cenario.sh crash`. Evidência: [crash](tests/evidencias/fault-tolerant/crash.txt), [combinadas](tests/evidencias/fault-tolerant/combinadas.txt) |
| **P6** (Compra possível sob Tempo e Resposta) | *Riding Over Transients*: **Último valor bom com idade máxima** (preço por voo e dia; taxa) quando a chamada falha, declarando `price-cached` / `rate-cached` | [`QuoteCache.java`](imdtravel/src/main/java/br/ufrn/imd/imdtravel/services/QuoteCache.java), [`BuyTicketService.java`](imdtravel/src/main/java/br/ufrn/imd/imdtravel/services/BuyTicketService.java) | `QuoteCacheTest`, `BuyTicketServiceTest#shouldUseCachedPriceAndRateWhenBothDependenciesFail`, `#shouldFailBeforeSellingWhenThereIsNoCachedData`. Evidência: [combinadas](tests/evidencias/fault-tolerant/combinadas.txt) |
| **P7** (Falha rápida sob falha persistente, proteção contra sobrecarga e volta automática) | *Leaky Bucket Counter* e *Shed Load*: **Circuit Breaker isolado por endpoint** (`Resilience4j`, `COUNT_BASED`, ignora `404`/`409`) + **`GET /status`** + logs `cb.transicao` / `cb.rejeitada` | [`ResilienceConfig.java`](imdtravel/src/main/java/br/ufrn/imd/imdtravel/config/ResilienceConfig.java), [`AirlinesHttpClient.java`](imdtravel/src/main/java/br/ufrn/imd/imdtravel/client/AirlinesHttpClient.java), [`ExchangeHttpClient.java`](imdtravel/src/main/java/br/ufrn/imd/imdtravel/client/ExchangeHttpClient.java), [`FidelityHttpClient.java`](imdtravel/src/main/java/br/ufrn/imd/imdtravel/client/FidelityHttpClient.java), [`StatusController.java`](imdtravel/src/main/java/br/ufrn/imd/imdtravel/controllers/StatusController.java), [`ApiExceptionHandler.java`](imdtravel/src/main/java/br/ufrn/imd/imdtravel/config/ApiExceptionHandler.java) | `ResilienceTest#circuitBreakerOpensAtThresholdRejectsFastAndRecoversAutomatically`, `ResilienceTest#businessExceptionsDoNotOpenCircuitBreaker`, `./cenario.sh omissao` (a 5ª compra respondeu `503` em `~46 ms` com o circuito aberto, sem consumir assento). Evidência: [omissao](tests/evidencias/fault-tolerant/omissao.txt), [combinadas](tests/evidencias/fault-tolerant/combinadas.txt) |

---

## Parte 3: Explicação e Demonstração da Tolerância a Falhas

Esta etapa documenta os mecanismos de tolerância a falhas implementados na Parte 2 e demonstra, por meio de execução comparativa com **todas as quatro falhas ligadas simultaneamente**, o comportamento das tags **`BASELINE`** e **`FAULT-TOLERANT`** sob o mesmo procedimento e os mesmos parâmetros.

### Entregáveis

- **Relatório (PDF):** [`relatorio-parte3.docx.pdf`](relatorio-parte3.docx.pdf)
- **Vídeo de apresentação (~20 min):** [https://www.youtube.com/watch?v=nUpP_CoOVII](https://www.youtube.com/watch?v=nUpP_CoOVII)
- **Script de execução comparativa:** [`evidencias/rodar.sh`](evidencias/rodar.sh) (guia detalhado em [`evidencias/README.md`](evidencias/README.md))
- **Saídas coletadas:**
  - `BASELINE`: [`evidencias/baseline/resumo.txt`](evidencias/baseline/resumo.txt), [`compras.jsonl`](evidencias/baseline/compras.jsonl), [`logs.jsonl`](evidencias/baseline/logs.jsonl) e [`evidencias-mecanismos.txt`](evidencias/baseline/evidencias-mecanismos.txt)
  - `FAULT-TOLERANT`: [`evidencias/fault-tolerant/resumo.txt`](evidencias/fault-tolerant/resumo.txt), [`compras.jsonl`](evidencias/fault-tolerant/compras.jsonl), [`logs.jsonl`](evidencias/fault-tolerant/logs.jsonl), [`status-durante.jsonl`](evidencias/fault-tolerant/status-durante.jsonl) e [`evidencias-mecanismos.txt`](evidencias/fault-tolerant/evidencias-mecanismos.txt)

### Como executar o teste de carga comparativo

**Pré-requisitos:** `git`, `docker` (com `docker compose`), `bash`, `curl`, `jq` e `tar`. No Windows, execute pelo **Git Bash**.

A partir da raiz do repositório, execute o mesmo script contra cada uma das duas tags (sem editar código):

```bash
# 1. Executa o experimento contra a tag BASELINE
./evidencias/rodar.sh BASELINE

# 2. Executa o mesmo experimento contra a tag FAULT-TOLERANT
./evidencias/rodar.sh FAULT-TOLERANT
```

Em cada execução, o script automaticamente:
1. Extrai `imdtravel/` diretamente da tag Git informada (`git archive`) e compila a imagem Docker correspondente, sem alterar a branch atual.
2. Limpa completamente o estado anterior (`docker compose down -v`), recriando as dependências e zerando `/sales` e a fila de bônus pendentes.
3. Sobe `airlineshub`, `exchange` e `fidelity` na imagem `parte2` com **todas as quatro falhas ligadas simultaneamente**.
4. Dispara as compras de forma concorrente com `X-Correlation-Id` único por compra e monitora `GET /status` durante a carga (na `FAULT-TOLERANT`).
5. Aguarda a recuperação do `Fidelity` e o reenvio dos bônus pendentes (`pendingBonuses == 0`), calcula todas as métricas e grava os arquivos de saída em `evidencias/<versao>/`.

Para sobrescrever parâmetros pontualmente (ex.: teste rápido), use variáveis de ambiente:
```bash
COMPRAS=20 CONCORRENCIA=5 ./evidencias/rodar.sh FAULT-TOLERANT
```

### Parâmetros utilizados nas execuções oficiais

- **Carga e ambiente:** `COMPRAS=200`, `CONCORRENCIA=10`, `INTERVALO_MS=250`, `VOO=IMD200`, `DIA=2026-12-05`, `CATALOG_SEATS=250`, `DEADLINE_LIMITE_MS=5000`, `IMAGE_TAG=parte2`.
- **Injeção de falhas (idêntica nas duas versões):**

| Falha | Endpoint | Serviço | Variáveis | `p` | `ttlSec` |
|---|---|---|---|---|---|
| Tempo | `GET /flight` | AirlinesHub | `FAULT_FLIGHT_P`, `FAULT_FLIGHT_TTL_SEC` | `0.2` | `3` |
| Omissão | `POST /sell` | AirlinesHub | `FAULT_SELL_P`, `FAULT_SELL_TTL_SEC` | `0.15` | `3` |
| Resposta | `GET /convert` | Exchange | `FAULT_CONVERT_P`, `FAULT_CONVERT_TTL_SEC` | `0.3` | `0` |
| Crash | `POST /bonus` | Fidelity | `FAULT_BONUS_P`, `FAULT_BONUS_TTL_SEC` | `0.25` | `5` |

### Resumo das execuções oficiais (`evidencias/`)

| Medida | `BASELINE` (`7ee8b98`) | `FAULT-TOLERANT` (`3c840b4`) |
|---|---|---|
| Compras tentadas | `200` | `200` |
| Compras concluídas (`201`) | `23` | `29` (`26` degradadas) |
| Respostas por código | `500=177` | `503=125`, `504=46` |
| Tempo de resposta (médio / p95 / máximo) | `2957 ms` / `5721 ms` / `6062 ms` | `837 ms` / `2932 ms` / `3033 ms` |
| Compras acima do prazo total (`> 5000 ms`) | `32` | `0` |
| Vendas com valor inválido em `/sales` | `1` | `0` |
| Assentos consumidos sem venda registrada | `160` (`183` consumidos, `23` em `/sales`) | `46` (`75` consumidos, `29` em `/sales`) |
| Bônus devidos (`/sales`) × creditados | `23 × 23` *(160 assentos sem registro)* | `29 × 29` *(19 via `bonus-pending`)* |

---

## Implementação da Equipe (`imdtravel`)

O serviço **IMDTravel** foi desenvolvido pela equipe em **Java 21** com **Spring Boot 4**:
- **Orquestração Síncrona:** Realizada pelo `BuyTicketService` consumindo os clientes HTTP (`AirlinesClient`, `ExchangeClient`, `FidelityClient`) via `RestClient` do Spring.
- **Rastreabilidade e Logs Estruturados:** Filtro Servlet intercepta requisições gerando/propagando `X-Correlation-Id` e imprimindo logs em JSON puro no `stdout` (`requisicao.recebida` e `resposta.enviada` com `ts`, `svc`, `cid`, `event`, `ms`, `path` e `status`).
- **Registro Local de Vendas:** Gravado em arquivo `sales.jsonl` dentro do volume nomeado `sales-data` (`/data`), thread-safe com `ReentrantReadWriteLock` e garantia de sincronização em disco (`StandardOpenOption.SYNC`).
- **Verificação de Saúde (`GET /health`):** Retorna `{"status":"ok","uptimeS":...}` validando ativamente a escrita no diretório do volume (`/data/.health`).

---

## Como executar

### 1. Subir o sistema completo (construindo a imagem local do IMDTravel)
```bash
docker compose up -d --build --wait
```
Para verificar o status dos containers:
```bash
docker compose ps
curl http://localhost:8080/health
```

### 2. Parar o sistema
- Para parar mantendo os dados de vendas gravados no volume:
  ```bash
  docker compose down
  ```
- Para parar apagando o volume e zerando as vendas ("começar do zero"):
  ```bash
  docker compose down -v
  ```

---

## Como testar

Requisitos: `docker compose`, `bash`, `curl` e `jq`. No Windows, use o Git Bash ou o WSL. Suba o sistema antes (`docker compose up -d --build --wait`).

### Testes unitários
```bash
cd imdtravel
./mvnw test
```

### Verificação funcional
Inclui concorrência e o Fidelity parado. **Apaga o volume de vendas.**
```bash
./testes.sh --reiniciar --com-falhas
```
O `testes.sh` é o roteiro da disciplina com a seção do Fidelity parado adaptada à Parte 2: em vez de `500`, espera `201` com `bonus-pending` e o crédito posterior do bônus (**P5**).

### Cenários de falha
Os mesmos medidos na `BASELINE` (veja [TESTES-FALHAS.md](TESTES-FALHAS.md)):
```bash
./cenario.sh normal      # linha de comparação
./cenario.sh tempo       # P1
./cenario.sh resposta    # P2
./cenario.sh omissao     # P3 e P4
./cenario.sh crash       # P5
```

### Container pausado e falha persistente (P1 e P7)
```bash
docker compose restart imdtravel && docker compose up -d --wait
docker compose pause airlineshub
for i in $(seq 8); do
  curl -s -m 15 -w ' status=%{http_code} tempo=%{time_total}s\n' -X POST localhost:8080/buyTicket \
    -H 'Content-Type: application/json' -d '{"flight":"IMD300","day":"2026-12-03","user":"persistente"}'
done
curl -s localhost:8080/status
docker compose unpause airlineshub
```
Todas respondem em menos de 5 s; a partir da 4ª, `503` imediato. Cerca de 10 s depois do `unpause`, a mesma compra volta a dar `201`.

### Falhas combinadas (P1 a P6)
```bash
FAULT_FLIGHT_P=0.3 FAULT_FLIGHT_TTL_SEC=3 FAULT_SELL_P=0.3 FAULT_SELL_TTL_SEC=5 \
FAULT_CONVERT_P=0.3 FAULT_BONUS_P=0.3 FAULT_BONUS_TTL_SEC=5 \
  docker compose up -d --force-recreate --wait airlineshub exchange fidelity
docker compose restart imdtravel && docker compose up -d --no-deps --wait imdtravel
for i in $(seq 15); do
  curl -s -m 15 -w ' status=%{http_code} tempo=%{time_total}s\n' -X POST localhost:8080/buyTicket \
    -H 'Content-Type: application/json' -d '{"flight":"IMD100","day":"2026-12-02","user":"combinada"}'
  sleep 1
done
# desligar as falhas
docker compose up -d --force-recreate --wait airlineshub exchange fidelity && docker compose restart imdtravel
```

Testes manuais com `curl` e comandos de observabilidade estão em [TESTES.md](TESTES.md).

---

## Catálogo de Voos e Configuração

O catálogo padrão do AirlinesHub é composto por 3 voos ao longo de 7 dias consecutivos (`2026-12-01` a `2026-12-07`), com 20 assentos por par (voo, dia):

| Voo | Preço base (2026-12-01) | Passo por dia | Preço final (2026-12-07) |
|---|---|---|---|
| **IMD100** | US$ 350,50 | +US$ 12,25 | US$ 424,00 |
| **IMD200** | US$ 420,50 | +US$ 12,25 | US$ 494,00 |
| **IMD300** | US$ 510,50 | +US$ 12,25 | US$ 584,00 |

Configurações e taxas de câmbio são injetadas via variáveis de ambiente no [`docker-compose.yml`](docker-compose.yml).

---

## Documentação do Projeto

| Documento | Conteúdo |
|---|---|
| [Especificação da Parte 1](docs/parte1-especificacao.md) | Requisitos formais da disciplina (fonte da verdade). |
| [Como executar](EXECUCAO.md) | Guia detalhado de ambiente, Docker e execução. |
| [Como testar](TESTES.md) | Procedimentos de testes manuais, scripts e validação de logs. |
| [Especificação da Parte 2](docs/parte2-especificacao.md) | Propriedades P1 a P7 e forma de entrega. |
| [Evidências da Parte 1](tests/evidencias/EVIDENCIAS.md) | Saídas e prints dos testes da `BASELINE` sem falhas injetadas. |
| [Evidências da BASELINE sob falha](tests/evidencias/baseline/RESUMO.md) | Medições antes da tolerância a falhas (Parte 2). |
| [Evidências da FAULT-TOLERANT](tests/evidencias/fault-tolerant/RESUMO.md) | Os mesmos cenários na versão tolerante, comparados (Parte 2). |
| [Relatório da Parte 3 (PDF)](relatorio-parte3.docx.pdf) | Explicação dos mecanismos, comparação `BASELINE` × `FAULT-TOLERANT` e avaliação. |
| [Experimento comparativo (Parte 3)](evidencias/README.md) | Guia do script `evidencias/rodar.sh`, parâmetros e arquivos de saída. |

---

## Equipe

- Francisca Gabrielly Lopes Freire - 20230034464 - [@gabrielly-freire](https://github.com/gabrielly-freire)
- Jadilson Igor de Campos Lopes - 20240034172 - [@Jahomme](https://github.com/Jahomme)
