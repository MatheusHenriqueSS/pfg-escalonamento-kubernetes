#!/usr/bin/env bash
# Remove os limites de MEMORIA do Online Boutique, mantendo as requisicoes (A23, decisao de 12/11).
# Mesma justificativa da remocao dos limites de CPU: a 310 it/s o frontend passava de 128 MiB
# sob o lote e era OOMKilled, e o resultado media o limite, nao a politica.
# Roda no pfg1. O patch fica no Deployment, entao vale para todas as rodadas seguintes.
set -uo pipefail
for d in $(kubectl -n boutique get deploy -o name | grep -v loadgenerator); do
  lim=$(kubectl -n boutique get "$d" -o jsonpath='{.spec.template.spec.containers[0].resources.limits.memory}')
  [ -z "$lim" ] && continue
  kubectl -n boutique patch "$d" --type=json \
    -p '[{"op":"remove","path":"/spec/template/spec/containers/0/resources/limits/memory"}]' >/dev/null \
    && echo "  ${d#*/}: limite de memoria $lim removido"
done
kubectl -n boutique rollout status deploy --timeout=420s >/dev/null 2>&1
echo "--- resultado (requisicoes mantidas) ---"
kubectl -n boutique get deploy -o custom-columns="SERVICO:.metadata.name,REQ_CPU:.spec.template.spec.containers[0].resources.requests.cpu,REQ_MEM:.spec.template.spec.containers[0].resources.requests.memory,LIMITES:.spec.template.spec.containers[0].resources.limits" --no-headers | grep -v loadgenerator
