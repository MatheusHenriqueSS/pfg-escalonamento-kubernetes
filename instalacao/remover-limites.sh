#!/usr/bin/env bash
# Remove limits de CPU do Online Boutique, mantendo requests e limits de memoria.
# Justificativa: com limite de CPU, o CFS estrangula o processo independentemente
# de quem mais esta no no, o que mascara o efeito da politica de colocacao.
set -uo pipefail
CP=pfg1
S(){ ssh -o LogLevel=ERROR "$@"; }
S $CP 'for d in $(kubectl -n boutique get deploy -o name); do
  n=$(kubectl -n boutique get $d -o jsonpath="{.spec.template.spec.containers[0].resources.limits.cpu}" 2>/dev/null)
  if [ -n "$n" ]; then
    kubectl -n boutique patch $d --type=json \
      -p "[{\"op\":\"remove\",\"path\":\"/spec/template/spec/containers/0/resources/limits/cpu\"}]" >/dev/null \
      && echo "  $(basename $d): limite de CPU $n removido"
  fi
done
echo "aguardando rollout..."
kubectl -n boutique rollout status deploy --timeout=300s 2>&1 | tail -1
echo
echo "--- configuracao resultante ---"
kubectl -n boutique get deploy -o custom-columns="SERVICO:.metadata.name,REQ_CPU:.spec.template.spec.containers[0].resources.requests.cpu,LIM_CPU:.spec.template.spec.containers[0].resources.limits.cpu,LIM_MEM:.spec.template.spec.containers[0].resources.limits.memory" --no-headers | grep -v loadgenerator'
