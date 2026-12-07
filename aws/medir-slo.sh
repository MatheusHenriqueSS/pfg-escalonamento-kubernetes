#!/usr/bin/env bash
# Mede a distribuicao da latencia do checkout, com o online isolado, nas taxas pedidas.
# Base para derivar o SLO no testbed da AWS. Uso: bash medir-slo.sh [rep] [dur] taxa...
set -uo pipefail
export PATH=$HOME/pfg-aws/bin:$PATH
REP=${1:-3}; DUR=${2:-120s}; shift 2; TAXAS="${*:-310 400}"
S(){ ssh -o LogLevel=ERROR pfg1 "$@"; }
A=$(S "kubectl -n boutique get svc frontend -o jsonpath='{.spec.clusterIP}'")
rodar(){  # taxa duracao -> "n p50 p95 p99 p99.9 max >20 >50 >100 >200 erro%"
  S "rm -f /tmp/k6slo.csv; ALVO=$A TAXA=$1 DUR=$2 k6 run --no-color --out csv=/tmp/k6slo.csv /tmp/boutique.js >/dev/null 2>&1
  python3 - /tmp/k6slo.csv <<'PY'
import csv,sys
v=[float(r['metric_value']) for r in csv.DictReader(open(sys.argv[1])) if r['metric_name']=='checkout_ms']
ok=sorted(x for x in v if x>0); n=len(v); f=sum(1 for x in v if x<=0)
p=lambda q: ok[min(int(q*len(ok)),len(ok)-1)]
acima=lambda t: (sum(1 for x in ok if x>t)+f)/n*100     # falha conta como violacao
print(n, *(f'{p(q):.1f}' for q in (.5,.95,.99,.999)), f'{ok[-1]:.0f}',
      *(f'{acima(t):.2f}' for t in (20,50,100,200)), f'{f/n*100:.2f}')
PY"
}
echo "aquecimento descartado: 300 it/s por 60s"; rodar 300 60s >/dev/null
printf "%-6s%-4s%8s%7s%7s%7s%8s%7s%8s%8s%8s%8s%7s\n" taxa rep n p50 p95 p99 p99.9 max '>20' '>50' '>100' '>200' 'erro%'
for t in $TAXAS; do for r in $(seq $REP); do
  printf "%-6s%-4s" "$t" "$r"; rodar "$t" "$DUR" | awk '{printf "%8s%7s%7s%7s%8s%7s%7s%%%7s%%%7s%%%7s%%%6s%%\n",$1,$2,$3,$4,$5,$6,$7,$8,$9,$10,$11}'
done; done
