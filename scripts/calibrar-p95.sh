#!/usr/bin/env bash
# Conserto 3/4: recalibra as requisicoes de CPU do online pelo p95 da serie temporal do uso,
# no ponto de operacao (240 it/s desde 16/11), com o online isolado (sem lote). Roda no pfg1.
# Saida: ~/pfg/definicoes/calibrada.txt ("servico cpu") e um relatorio com a conta.
#   requisicao = p95 do uso (janelas de 1 min, amostra a cada 15 s) x 1,2, arredondado para cima em 10m
set -uo pipefail
TAXA=${TAXA:-240}; AQUEC=120; MED=780; MARGEM=1.2
P=$(kubectl -n monitoring get svc prom-kube-prometheus-stack-prometheus -o jsonpath='{.spec.clusterIP}')
A=$(kubectl -n boutique get svc frontend -o jsonpath='{.spec.clusterIP}')
mkdir -p ~/pfg/definicoes ~/pfg/resultados
echo "calibragem: aquecimento ${AQUEC}s + medicao ${MED}s a $TAXA it/s, online isolado"
ALVO=$A TAXA=$TAXA DUR=$((AQUEC+MED+30))s k6 run --no-color /tmp/boutique.js >/dev/null 2>&1 &
sleep $((AQUEC+MED)); FIM=$(date +%s)
python3 - "$P" "$FIM" "$MED" "$MARGEM" "$TAXA" <<'PY' | tee ~/pfg/resultados/calibragem-$(date +%F-%H%M).txt
import json, math, sys, urllib.parse, urllib.request
P, FIM, MED, MARGEM, TAXA = sys.argv[1], int(sys.argv[2]), int(sys.argv[3]), float(sys.argv[4]), sys.argv[5]
def q(expr):
    url = f"http://{P}:9090/api/v1/query?" + urllib.parse.urlencode({"query": expr, "time": FIM})
    return {r["metric"]["pod"].rsplit("-", 2)[0]: float(r["value"][1])
            for r in json.load(urllib.request.urlopen(url, timeout=20))["data"]["result"]}
uso = 'sum by (pod) (rate(container_cpu_usage_seconds_total{namespace="boutique",container!=""}[1m]))'
p95 = q(f'quantile_over_time(0.95, ({uso})[{MED}s:15s])')
med = q(f'quantile_over_time(0.50, ({uso})[{MED}s:15s])')
mx  = q(f'max_over_time(({uso})[{MED}s:15s])')
req = {s: math.ceil(v * MARGEM * 100) * 10 for s, v in p95.items()}   # milicores, multiplo de 10
print(f"{'servico':<24}{'mediana':>9}{'p95':>8}{'max':>8}{'requisicao':>12}")
for s in sorted(req, key=lambda s: -p95[s]):
    print(f"{s:<24}{med[s]:>9.3f}{p95[s]:>8.3f}{mx[s]:>8.3f}{req[s]:>10}m")
print(f"{'TOTAL':<24}{sum(med.values()):>9.2f}{sum(p95.values()):>8.2f}{sum(mx.values()):>8.2f}{sum(req.values())/1000:>10.2f} CPU")
with open(__import__("os").path.expanduser("~/pfg/definicoes/calibrada.txt"), "w") as f:
    f.write(f"# p95 do uso a {TAXA} it/s x {MARGEM}, arredondado para cima em 10m. Total {sum(req.values())/1000:.2f} CPU\n")
    for s in sorted(req): f.write(f"{s} {req[s]}m\n")
PY
wait
echo "gravado em ~/pfg/definicoes/calibrada.txt"
