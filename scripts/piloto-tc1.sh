#!/usr/bin/env bash
# TC-1: colocacao de carga online e lote sob uma politica de escalonamento.
#   bash piloto-tc1.sh <perfil> [repeticao]
# Janela de 720s:  0-120 aquecimento | 120-240 online isolado | 240 submete lote
#                  lote roda ~370s com 3 executores (AWS) | resto = recuperacao
# Aquecimento de 120s (era 60): os pods sao reimplantados em toda rodada e saem frios (A24).
set -uo pipefail
CP=pfg1; PERFIL="${1:?informe o perfil: pfg-least|pfg-most|pfg-rtcr}"; REP="${2:-1}"
EXECS="${3:-${EXECS:-3}}"          # intensidade do lote (AWS, 16/11: 3; o IC usava 4)
# tamanho de cada executor (04/12: 6 x 500m testa se a fragmentacao explica a H1; padrao 1 CPU)
EXEC_CPU="${EXEC_CPU:-1}"; EXEC_MEM="${EXEC_MEM:-1500m}"
# AWS, 16/11: ponto de operacao 240 it/s (era 310, A29 e A30); SLO <=1% dos checkouts acima de 25 ms (PFG-log, decisoes)
TAXA="${TAXA:-240}"; LINHAS="${LINHAS:-3000000000}"; SLO_MS="${SLO_MS:-25}"
JFIX_INI=20; JFIX_DUR=240   # janela fixa do SLO: 240 s, iniciada 20 s apos a submissao do lote
JANELA=720; T_LOTE=240; AQUEC=120
# Rodando no proprio control-plane, os comandos sao locais: queda de rede do Mac nao derruba a rodada.
if [ "$(hostname)" = pfg-aws-1 ]; then S(){ shift; bash -c "$1"; }; else S(){ ssh -o LogLevel=ERROR "$@"; }; fi
TAG="tc1-$PERFIL-r$REP-$(date +%H%M%S)"
echo "=== $TAG  (taxa=$TAXA it/s, SLO=${SLO_MS}ms, executores=$EXECS x ${EXEC_CPU} CPU, ${EXEC_MEM}) ==="

ALVO=$(S $CP "kubectl -n boutique get svc frontend -o jsonpath='{.spec.clusterIP}'")
PROM=$(S $CP "kubectl -n monitoring get svc prom-kube-prometheus-stack-prometheus -o jsonpath='{.spec.clusterIP}'")
API=$(S $CP "kubectl config view -o jsonpath='{.clusters[0].cluster.server}'")

echo "-- 1. reimplantando o boutique sob o perfil $PERFIL --"
S $CP "for d in \$(kubectl -n boutique get deploy -o name); do
  kubectl -n boutique patch \$d -p '{\"spec\":{\"template\":{\"spec\":{\"schedulerName\":\"$PERFIL\"}}}}' >/dev/null
done
# Zera e recria em vez de rollout restart: na rolagem os pods antigos seguram as requisicoes,
# o cluster parece cheio e o MostAllocated espalha o online (A31). Guarda as replicas de cada
# deploy para nao ligar o loadgenerator, que fica em 0.
REPL=\$(kubectl -n boutique get deploy -o jsonpath='{range .items[*]}{.metadata.name}={.spec.replicas} {end}')
kubectl -n boutique scale deploy --all --replicas=0 >/dev/null
kubectl -n boutique wait --for=delete pod --all --timeout=300s >/dev/null 2>&1
for r in \$REPL; do kubectl -n boutique scale deploy/\${r%=*} --replicas=\${r#*=} >/dev/null; done
kubectl -n boutique rollout status deploy --timeout=420s >/dev/null 2>&1
sleep 20
kubectl -n boutique get pods -o json | python3 -c \"
import json,sys,collections
c=collections.Counter(p['spec']['nodeName'] for p in json.load(sys.stdin)['items'] if p['status']['phase']=='Running')
print('   online em', len(c), 'nos:', dict(c))\""

echo "-- 2. iniciando carga online por ${JANELA}s --"
T0=$(S $CP "date +%s")
S $CP "rm -f /tmp/$TAG.csv /tmp/$TAG.nodes /tmp/$TAG.execs
ALVO=$ALVO TAXA=$TAXA DUR=${JANELA}s nohup k6 run --no-color --out csv=/tmp/$TAG.csv /tmp/boutique.js >/tmp/$TAG.k6 2>&1 &
PROM=$PROM TAG=$TAG nohup python3 /tmp/amostrador.py > /dev/null 2>&1 &"

echo "   aguardando ${T_LOTE}s (aquecimento + linha de base isolada)..."
S $CP "sleep $T_LOTE"

echo "-- 3. submetendo o lote --"
LOTE_INI=$(S $CP "date +%s")
S $CP "/opt/spark/bin/spark-submit --master k8s://$API --deploy-mode cluster --name $TAG \
  --conf spark.kubernetes.namespace=spark \
  --conf spark.kubernetes.authenticate.driver.serviceAccountName=spark \
  --conf spark.kubernetes.container.image=apache/spark:4.1.3-java21-python3 \
  --conf spark.kubernetes.container.image.pullPolicy=IfNotPresent \
  --conf spark.kubernetes.driver.podTemplateFile=/tmp/driver-template.yaml \
  --conf spark.kubernetes.driver.scheduler.name=$PERFIL \
  --conf spark.kubernetes.executor.scheduler.name=$PERFIL \
  --conf spark.kubernetes.driver.label.pfg-tag=$TAG \
  --conf spark.kubernetes.executor.label.pfg-tag=$TAG \
  --conf spark.executor.instances=$EXECS --conf spark.executor.cores=1 \
  --conf spark.kubernetes.executor.request.cores=$EXEC_CPU --conf spark.kubernetes.executor.limit.cores=$EXEC_CPU \
  --conf spark.kubernetes.driver.limit.cores=1 \
  --conf spark.executor.memory=$EXEC_MEM --conf spark.kubernetes.memoryOverheadFactor=0.1 \
  --conf spark.driver.cores=1 --conf spark.driver.memory=1g \
  --conf spark.kubernetes.driver.request.cores=500m \
  --conf spark.sql.shuffle.partitions=48 \
  --conf spark.kubernetes.submission.waitAppCompletion=true \
  local:///opt/job/job.py $LINHAS 48" >/dev/null 2>&1
LOTE_FIM=$(S $CP "date +%s")

D=$(S $CP "kubectl -n spark get pods -l pfg-tag=$TAG -o name 2>/dev/null | grep driver | head -1")
MK=$(S $CP "kubectl -n spark logs $D 2>/dev/null | grep -oE 'PFG_MAKESPAN_S=[0-9.]+' | cut -d= -f2")
NOS=$(S $CP "sort -u /tmp/$TAG.execs 2>/dev/null | grep -c . || echo 0")
echo "   makespan=${MK:-?}s  executores em ${NOS:-?} nos"

echo "-- 4. aguardando fim da janela --"
S $CP "while pgrep -x k6 >/dev/null; do sleep 5; done" 2>/dev/null

echo "-- 5. analise por fase --"
S $CP "AQ=$AQUEC T0=$T0 LI=$LOTE_INI LF=$LOTE_FIM SLO=$SLO_MS JI=$JFIX_INI JD=$JFIX_DUR python3 - /tmp/$TAG.csv" <<'PY'
import csv,sys,os,statistics as st
AQ,T0,LI,LF,SLO,JI,JD = (int(os.environ[k]) for k in ("AQ","T0","LI","LF","SLO","JI","JD"))
LIMIARES=(25,50,100,200)
# Violacao = falhou OU passou do limiar (conserto 1). Falha = duracao <= 0: o boutique.js
# grava -1 quando o checkout volta com status >= 400 ou 0, e o k6 grava 0 em erro de conexao.
viola=lambda x,t: x<=0 or x>t
fases={"aquecimento":[], "isolado":[], "colocado":[], "recuperacao":[]}
with open(sys.argv[1]) as f:
    for r in csv.DictReader(f):
        if r.get("metric_name")!="checkout_ms": continue
        t=int(float(r["timestamp"])); v=float(r["metric_value"])
        if LI+JI <= t < LI+JI+JD: fases.setdefault("JANELA_SLO",[]).append(v)
        if   t < T0+AQ: fases["aquecimento"].append(v)
        elif t < LI:    fases["isolado"].append(v)
        elif t <= LF:   fases["colocado"].append(v)
        else:           fases["recuperacao"].append(v)
def p(v,q):   # percentil so das requisicoes que deram certo
    v=sorted(x for x in v if x>0); return v[min(int(q*len(v)),len(v)-1)] if v else float("nan")
cab="".join(f"{'>'+str(t):>9}" for t in LIMIARES)
print(f"   {'fase':<14}{'n':>8}{'p50':>8}{'p95':>8}{'p99':>8}{cab}{'falhas':>9}")
print("   "+"-"*(55+9*len(LIMIARES)))
for k in ("isolado","colocado","recuperacao","JANELA_SLO"):
    v=fases.get(k,[])
    if not v: continue
    viols="".join(f"{sum(1 for x in v if viola(x,t))/len(v)*100:>8.2f}%" for t in LIMIARES)
    falhas=sum(1 for x in v if x<=0)/len(v)*100
    print(f"   {k:<14}{len(v):>8}{p(v,.5):>8.1f}{p(v,.95):>8.1f}{p(v,.99):>8.1f}{viols}{falhas:>8.1f}%")
j=fases.get("JANELA_SLO",[])
if j:
    vj=sum(1 for x in j if viola(x,SLO))/len(j)*100
    print(f"\n   SLO (janela fixa {JD}s a partir de lote+{JI}s): violacao {vj:.2f}% "
          f"-> {'CUMPRE' if vj<=1 else 'VIOLA'} (limite 1%, limiar {SLO} ms)")
for k,v in fases.items():
    if v: print(f"   [{k}] min={min(v):.1f} max={max(v):.1f} ms")
iso,col=fases["isolado"],fases["colocado"]
if iso and col and p(iso,.99) > 0:
    print(f"\n   degradacao do p99 sob colocacao: {(p(col,.99)/p(iso,.99)-1)*100:+.0f}%")
elif iso and p(iso,.99) <= 0:
    print("\n   AVISO: latencias zeradas -> as requisicoes falharam; verifique o boutique")
PY
echo "-- uso medio por no DURANTE a colocacao --"
S $CP "LI=$LOTE_INI LF=$LOTE_FIM python3 - /tmp/$TAG.nodes" <<'PY'
import sys,os,collections,statistics as st
LI,LF=int(os.environ["LI"]),int(os.environ["LF"])
acc=collections.defaultdict(list)
try: linhas=open(sys.argv[1]).read().splitlines()
except Exception: linhas=[]
for ln in linhas:
    p=ln.split()
    if not p or not p[0].isdigit(): continue
    if not (LI <= int(p[0]) <= LF): continue
    for kv in p[1:]:
        k,_,v=kv.partition("=")
        try: acc[k].append(float(v))
        except ValueError: pass
if not acc: print("   sem amostras na janela de colocacao")
else:
    tot=0
    for k in sorted(acc):
        if k=="1": continue
        m=st.mean(acc[k]); tot+=m
        print("   no %-3s %5.2f CPU de 4  %s" % (k, m, "#"*int(m/4*20)))
    print("   cluster: %.2f de 16 CPU (%.0f%%)  desequilibrio: %.1fx"
          % (tot, tot/16*100,
             max(st.mean(v) for k,v in acc.items() if k!="1")
             / max(0.01, min(st.mean(v) for k,v in acc.items() if k!="1"))))
PY
S $CP "kubectl -n boutique get pods -o json | python3 -c \"
import json,sys
r=sum(c.get('restartCount',0) for p in json.load(sys.stdin)['items'] for c in p['status'].get('containerStatuses',[]))
print('   reinicios de pods online na janela:', r)\""
echo "-- metadados da fase colocada (colocacao, throttling, PSI, steal) --"
S $CP "mkdir -p ~/pfg/resultados; PROM=$PROM TAG=$TAG INI=$LOTE_INI FIM=$LOTE_FIM python3 ~/pfg/metadados.py \
  > ~/pfg/resultados/$TAG.meta.json 2>&1 && echo '   ~/pfg/resultados/$TAG.meta.json' || echo '   FALHA nos metadados'"
S $CP "kubectl -n spark delete pods -l pfg-tag=$TAG >/dev/null 2>&1"
