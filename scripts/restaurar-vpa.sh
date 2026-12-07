#!/usr/bin/env bash
# Conserto 6, parte 3: poe o VPA no estado salvo pelo treino antes de cada rodada do nivel vpa.
# Roda no pfg1, chamado por aplicar_definicao (bateria.sh). Depois dele o piloto recria os pods,
# e o admission controller do VPA aplica a recomendacao na criacao; durante a rodada o updater
# ajusta in-place quando a requisicao sai da faixa recomendada.
# Ordem: recommender parado -> checkpoints do treino -> objetos VPA -> recommender de volta.
# Com o recommender parado, ele nao sobrescreve os checkpoints antes de le-los ao subir.
set -uo pipefail
CK=~/pfg/definicoes/vpa-checkpoints.json; OBJ=~/pfg/definicoes/vpa-objetos.yaml
[ -f "$CK" ] && [ -f "$OBJ" ] || { echo "   falta o estado do treino (rode treinar-vpa.sh)"; exit 1; }
bash ~/pfg/aplicar-definicao.sh calibrada >/dev/null   # requisicoes do template iguais as do treino
kubectl -n kube-system scale deploy/vpa-recommender --replicas=0 >/dev/null
kubectl -n kube-system wait --for=delete pod -l app=vpa-recommender --timeout=120s >/dev/null 2>&1
kubectl -n boutique delete vpa --all >/dev/null 2>&1
kubectl -n boutique delete verticalpodautoscalercheckpoint --all >/dev/null 2>&1
kubectl apply -f "$CK" >/dev/null && kubectl apply -f "$OBJ" >/dev/null
kubectl -n kube-system scale deploy/vpa-recommender --replicas=1 >/dev/null
# espera todas as VPAs terem recomendacao (o recommender le os checkpoints no primeiro ciclo)
N=$(kubectl -n boutique get vpa --no-headers | wc -l)
for i in $(seq 30); do
  P=$(kubectl -n boutique get vpa -o json | python3 -c 'import json,sys; print(sum(1 for v in json.load(sys.stdin)["items"] if v.get("status",{}).get("recommendation")))')
  [ "$P" = "$N" ] && break; sleep 10
done
[ "$P" = "$N" ] || { echo "   so $P de $N VPAs com recomendacao"; exit 1; }
echo "   vpa restaurado: $N recomendacoes do treino"
