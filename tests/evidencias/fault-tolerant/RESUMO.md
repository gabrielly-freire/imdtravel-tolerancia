# Evidências da FAULT-TOLERANT sob falha — Parte 2

Os mesmos cenários da [BASELINE](../baseline/RESUMO.md), com os mesmos comandos, agora contra a versão tolerante a falhas. Os cenários isolados usam `./cenario.sh`; o container pausado e as falhas combinadas seguem os comandos da seção "Como testar" do [README](../../../README.md).

## Comparação

Assentos / vendas / bônus = assentos consumidos no AirlinesHub / linhas em `/sales` / créditos no Fidelity.

| Cenário | BASELINE | FAULT-TOLERANT | Evidência |
|---|---|---|---|
| `normal` | 5 × `201`, 0,55–1,19 s, 5 / 5 / 5 | 5 × `201`, 0,53–1,28 s, 5 / 5 / 5 | [normal.txt](normal.txt) |
| `tempo` | 5 × `201`, 1,20–4,52 s, 5 / 5 / 5 | 2 × `504` e 3 × `201`, 0,56–1,69 s, 3 / 3 / 3 | [tempo.txt](tempo.txt) |
| `resposta` | 4 × `201` com taxa inválida e 1 × `500`, 4 / 4 / 4 | 5 × `503`, 0,01–0,29 s, 0 / 0 / 0 | [resposta.txt](resposta.txt) |
| `omissao` | 5 × `500`, 1,17–5,43 s, 5 / 0 / 0 | 4 × `504` `unknown` e 1 × `503`, 0,05–1,95 s, 4 / 0 / 0 | [omissao.txt](omissao.txt) |
| `crash` | 5 × `500`, 0,56–1,31 s, 5 / 0 / 0 | 5 × `201`, 0,56–1,31 s, 5 / 5 / `?` (bônus ainda pendentes na consulta) | [crash.txt](crash.txt) |
| AirlinesHub pausado | sem resposta em 15 s (`201` aos 16,85 s) | `504` em 1,57 s | [container-pausado.txt](container-pausado.txt) |
| Quatro falhas juntas (15 compras) | não medido | 6 × `201`, 4 × `504` `unknown`, 5 × `503`, 0,02–3,05 s, 10 / 6 / 6 | [combinadas.txt](combinadas.txt) |

## O que mudou

- **Prazo (P1):** nenhuma compra passou de 3,05 s em todos os cenários, e com o AirlinesHub pausado a resposta veio em 1,57 s. Na `BASELINE` houve 5,43 s e mais de 15 s.
- **Valor inválido (P2):** a `BASELINE` aceitou taxa negativa e zero. A versão tolerante recusa a taxa antes do `/sell`: em `resposta`, nenhuma venda foi gravada e nenhum assento foi consumido.
- **Um assento por compra (P3) e resposta honesta (P4):** em `omissao`, a resposta diz que não se sabe se houve venda (`504` com `"status":"unknown"`) e o `/sell` não é repetido. Foram 4 assentos consumidos para 4 compras, um por compra. Com o circuito aberto, a 5ª compra respondeu `503` em 46 ms e não consumiu assento.
- **Fidelity (P5):** em `crash`, a queda não derrubou nenhuma compra: 5 × `201`, 5 assentos e 5 vendas registradas, com o bônus de cada uma pendente até o Fidelity voltar. O crédito depois da volta aparece em [combinadas.txt](combinadas.txt): 6 vendas e 6 créditos.
- **Compra possível sob Tempo e Resposta (P6):** nas falhas combinadas, 4 das 6 compras concluídas usaram dado guardado (`price-cached` em 3, `rate-cached` em 1) e declararam isso em `degradations`.
- **Falhas combinadas (P1 a P6):** com as quatro falhas ligadas ao mesmo tempo, os assentos batem (10 consumidos = 6 confirmadas + 4 desconhecidas), há 6 vendas em `/sales` e 6 créditos no Fidelity.

## Limites observados

- O `cenario.sh` reinicia o IMDTravel, que fica **sem cache**. Por isso as 2 primeiras compras de `tempo` falham por prazo e todas as de `resposta` falham antes do `/sell`, sem consumir assento. Com preço e taxa recentes no cache, a compra continua (`price-cached`, `rate-cached`), como aparece em [combinadas.txt](combinadas.txt).
- Em `omissao` e nas falhas combinadas, os assentos vendidos sem resposta continuam existindo: o AirlinesHub vende, não responde e não oferece chave de idempotência. A resposta `unknown` e o evento `venda.desconhecida` no log servem para a conferência posterior.
- Em `crash`, o balanço do `cenario.sh` mostra o bônus como `?`, porque o Fidelity ainda está fora no momento da consulta. O crédito depois da volta só está verificado em [combinadas.txt](combinadas.txt).
- Em `combinadas`, o resultado varia de uma execução para outra, porque as falhas são sorteadas com `p=0,3`. As conferências de assentos, vendas e bônus se mantêm em todas as execuções.

## Testes unitários

Os testes que demonstram cada propriedade estão na tabela de rastreabilidade do [README](../../../README.md) e rodam com `./mvnw test`.
