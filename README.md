# Políticas de escalonamento e definição das requisições no Kubernetes

Scripts, dados e verificação do Projeto Final de Graduação de Matheus Henrique de Sousa Silva
(UNICAMP, 2026/S2), orientado pelo Prof. Dr. Luiz Fernando Bittencourt.

O experimento mede como três políticas de escalonamento do Kubernetes (LeastAllocated,
MostAllocated e TargetLoadPacking) se comportam quando uma aplicação interativa (Online Boutique)
divide o cluster com um job Spark, variando quanto as requisições de CPU se aproximam do uso.
Cluster: 5 × c7a.xlarge na AWS (1 control-plane, 4 workers), Kubernetes 1.37.2.

## Conteúdo

| pasta | o que tem |
|---|---|
| `scripts/` | o que roda no control-plane: rodada (`piloto-tc1.sh`), bateria (`bateria.sh`), definições das requisições (`*.txt`), instalação do TargetLoadPacking e do VPA, gerador de carga (`boutique.js`), coleta de metadados |
| `aws/` | o que roda no computador do operador: criação, ligar/desligar e acompanhamento do cluster. Os identificadores da conta AWS estão como `SEU_...` e `SUA_...` em `aws/subir-cluster.sh` |
| `instalacao/` | instalação do Kubernetes, do Prometheus e do segundo escalonador |
| `dados/` | uma pasta por bateria; em cada rodada, a saída do piloto (`N-pfg-<política>-<definição>-r<rep>.txt`), metadados (`.meta.json`), colocação dos executores (`.execs`), uso por nó (`.nodes`) e eventos do Kubernetes (`.eventos.txt.gz`) |
| `analise/analisar.py` | tabelas por combinação, diferenças por bootstrap e figuras |
| `verificacao/verificar.py` | refaz o resumo de latência de cada rodada a partir das requisições registradas e confere cada número do relatório contra os dados |

As requisições das repetições a partir da 3ª estão no repositório como histograma por segundo
(`.hist.json`). As das repetições 1 e 2 foram guardadas como CSV completo do k6 (cerca de 2,2 GB) e não
estão no repositório; sem elas, o `verificar.py` refaz o resumo de 256 das 309 rodadas e conta as outras
53 como sem requisições.

## Baterias

| pasta | rodadas | o que varia |
|---|---|---|
| `dados/fatorial`, `dados/etapa2` | 120 + 40 | 3 políticas × 4 definições (padrão, calibrado, superdimensionado, VPA) |
| `dados/dose` | 90 | 3 políticas × requisições a 0,25, 0,5 e 0,75 do calibrado |
| `dados/grao` | 59 | 3 políticas × calibrado e superdimensionado, lote com 6 executores de 0,5 CPU |
| `dados/teste-*` | 4 | rodadas de teste citadas no relatório: escolha da taxa (310 e 240 it/s), VPA e o limite de memória do frontend |

## Reproduzir a verificação

```
python3 verificacao/verificar.py          # a partir de dados/
python3 verificacao/verificar.py --web    # confere também as referências externas
```

Duas verificações exigem acesso à conta AWS do experimento e uma exige o texto do artigo PARTIES;
fora desse ambiente elas aparecem como `PULADO`, com o motivo.

## Uso de inteligência artificial

O assistente Claude (Anthropic) foi usado nos scripts, na análise e na verificação.
