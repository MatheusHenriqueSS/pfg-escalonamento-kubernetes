#!/usr/bin/env bash
# Aplica um nivel da definicao das requisicoes ao online: ~/pfg/definicoes/<nivel>.txt ("servico cpu").
# Uso no control-plane: bash aplicar-definicao.sh calibrada
set -uo pipefail
ARQ=~/pfg/definicoes/${1:?nivel}.txt
[ -f "$ARQ" ] || { echo "falta $ARQ"; exit 1; }
while read -r svc cpu; do
  [ -z "$svc" ] || [ "${svc:0:1}" = "#" ] && continue
  kubectl -n boutique patch deploy/"$svc" --type=json \
    -p "[{\"op\":\"replace\",\"path\":\"/spec/template/spec/containers/0/resources/requests/cpu\",\"value\":\"$cpu\"}]" >/dev/null
done < "$ARQ"
kubectl -n boutique rollout status deploy --timeout=420s >/dev/null 2>&1
echo "nivel $1 aplicado: $(kubectl -n boutique get deploy -o jsonpath='{range .items[*]}{.spec.template.spec.containers[0].resources.requests.cpu}{" "}{end}')"
