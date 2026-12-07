#!/usr/bin/env bash
# Conserto 6, parte 2: treina o VPA UMA vez e salva o estado, para todas as rodadas do nivel vpa
# partirem do mesmo historico (sem herdar o aprendizado umas das outras). Roda no pfg1.
# Saida: ~/pfg/definicoes/vpa-checkpoints.json (estado do recommender), vpa-objetos.yaml e um relatorio com as
# recomendacoes por servico.
# Decisoes:
# - Treino com o online isolado no ponto de operacao, como a calibragem (mesma regra, A28).
# - Requisicoes do nivel calibrado durante o treino: o uso nao depende da requisicao (sem limites
#   de CPU), mas a colocacao depende, e o calibrado e o nivel que nao satura nenhum no.
# - So CPU (controlledResources): a memoria fica igual em todos os niveis.
# - updateMode Off no treino: o VPA so observa.
set -uo pipefail
TAXA=${TAXA:-240}; TREINO=${TREINO:-1800}
cd ~/pfg
bash aplicar-definicao.sh calibrada
SVCS=$(kubectl -n boutique get deploy -o name | grep -v loadgenerator | cut -d/ -f2)

vpas(){  # modo: Off no treino, InPlaceOrRecreate nas rodadas
  for s in $SVCS; do cat <<EOF
---
apiVersion: autoscaling.k8s.io/v1
kind: VerticalPodAutoscaler
metadata: {name: $s, namespace: boutique}
spec:
  targetRef: {apiVersion: apps/v1, kind: Deployment, name: $s}
  updatePolicy: {updateMode: "$1"}
  resourcePolicy:
    containerPolicies: [{containerName: "*", controlledResources: ["cpu"]}]
EOF
  done
}
kubectl -n boutique delete vpa --all >/dev/null 2>&1
kubectl -n boutique delete verticalpodautoscalercheckpoint --all >/dev/null 2>&1
vpas Off | kubectl apply -f - >/dev/null
vpas InPlaceOrRecreate > ~/pfg/definicoes/vpa-objetos.yaml

A=$(kubectl -n boutique get svc frontend -o jsonpath='{.spec.clusterIP}')
echo "treino do VPA: ${TREINO}s a $TAXA it/s, online isolado, inicio $(date -Is)"
ALVO=$A TAXA=$TAXA DUR=${TREINO}s k6 run --no-color /tmp/boutique.js >/dev/null 2>&1

sleep 90   # o recommender grava checkpoints a cada ciclo de 1 min
kubectl -n boutique get verticalpodautoscalercheckpoint -o json | python3 -c '
import json, sys
d = json.load(sys.stdin)
for it in d["items"]:   # tira o que amarra o objeto a esta instancia: assim pode ser reaplicado
    m = it["metadata"]
    for k in ("resourceVersion", "uid", "creationTimestamp", "generation", "managedFields", "ownerReferences"):
        m.pop(k, None)
json.dump(d, sys.stdout)' > ~/pfg/definicoes/vpa-checkpoints.json
N=$(python3 -c "import json;print(len(json.load(open('$HOME/pfg/definicoes/vpa-checkpoints.json'))['items']))")
echo "checkpoints salvos: $N (esperado: $(echo $SVCS | wc -w))"

echo "-- recomendacoes de CPU (milicores) --"
kubectl -n boutique get vpa -o json > /tmp/vpa-status.json
python3 - <<'PY2' | tee ~/pfg/resultados/vpa-treino-$(date +%F-%H%M).txt
import json
def m(v): return int(float(v[:-1])) if v.endswith("m") else int(float(v) * 1000)
print(f"{'servico':<24}{'inferior':>9}{'alvo':>7}{'superior':>9}")
tot = 0
for v in sorted(json.load(open("/tmp/vpa-status.json"))["items"], key=lambda v: v["metadata"]["name"]):
    for c in v.get("status", {}).get("recommendation", {}).get("containerRecommendations", []):
        lo, al, up = (m(c[k]["cpu"]) for k in ("lowerBound", "target", "upperBound")); tot += al
        print(f"{v['metadata']['name']:<24}{lo:>9}{al:>7}{up:>9}")
print(f"{'TOTAL do alvo':<24}{'':>9}{tot:>7}")
PY2
[ "$N" -gt 0 ] || { echo "== nenhum checkpoint; treino falhou"; exit 1; }
