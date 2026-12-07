#!/usr/bin/env bash
# Bateria do TC-1 (conserto 9). Roda INTEIRA no pfg1, sem depender do Mac:
#   cd ~/pfg && nohup bash bateria.sh <nome> <reps> <semente> [politicas] [definicoes] > bateria.log 2>&1 &
# Exemplo da validacao: bash bateria.sh validacao 2 20261113  (3 politicas x 3 definicoes x 2 = 18 rodadas)
# Lancada do Mac por ~/pfg-aws/rodar-bateria.sh, que liga o cluster e confere a chave antes.
# Cada rodada: aplica a definicao das requisicoes, roda o piloto, guarda saida e metadados.
# Armazenamento (plano de novembro): CSV completo nas repeticoes 1 e 2; das demais, so histograma.
set -uo pipefail
NOME=${1:?nome da bateria}; REPS=${2:?repeticoes}; SEMENTE=${3:?semente}
POLITICAS=${4:-"pfg-least pfg-most pfg-tlp"}
DEFINICOES=${5:-"padrao calibrada super vpa"}
DESLIGAR=${DESLIGAR:-1}
export REP_INICIO=${REP_INICIO:-1} CELULAS=${CELULAS:-}   # etapa 2: celulas escolhidas pela regra
HORAS=${HORAS:-0}   # >0: nao comeca rodada nova depois de HORAS horas (bateria em partes, uma por noite)
T_INICIO=$(date +%s)
DIR=~/pfg/resultados/$NOME; mkdir -p "$DIR"
cd ~/pfg

# --- camada 1: desliga o cluster ao sair, por fim normal ou por erro.
# Workers por SSH interno com a chave ~/.ssh/pfg-interno, que so roda o comando pfg-desligar
# (instalada por enviar_scripts, comum.sh); depois o pfg1.
desligar_cluster(){
  [ "$DESLIGAR" = 1 ] || return 0
  echo "desligando o cluster em 90 s: $(date -Is)"
  sleep 90   # tempo para o acompanhamento no Mac copiar a ultima rodada (perdida em 25/11 e 26/11)
  for w in $(kubectl get nodes -l '!node-role.kubernetes.io/control-plane' -o jsonpath='{.items[*].status.addresses[0].address}'); do
    ssh -n -i ~/.ssh/pfg-interno -o StrictHostKeyChecking=accept-new -o ConnectTimeout=5 ubuntu@$w desligar 2>/dev/null &
  done; wait
  sudo shutdown -h +1 "bateria $NOME terminou"
}
trap desligar_cluster EXIT

# --- ordem sorteada, registrada antes de rodar. Se ja existe (bateria em partes), e mantida:
# a mesma ordem continua de onde parou e as rodadas ja feitas sao puladas.
[ -s "$DIR/ordem.txt" ] || python3 - "$SEMENTE" "$REPS" "$POLITICAS" "$DEFINICOES" > "$DIR/ordem.txt" <<'PY'
import random, sys
semente, reps = int(sys.argv[1]), int(sys.argv[2])
import os
r0 = int(os.environ.get("REP_INICIO", "1"))   # etapa 2 do fatorial: repeticoes 11 a 20
lista = os.environ.get("CELULAS", "").split()    # "politica:definicao ...": so essas celulas
pares = [tuple(c.split(":")) for c in lista] or [(p, d) for p in sys.argv[3].split() for d in sys.argv[4].split()]
celulas = [(p, d, r) for p, d in pares for r in range(r0, r0 + reps)]
random.Random(semente).shuffle(celulas)
for i, (p, d, r) in enumerate(celulas, 1): print(i, p, d, r)
PY
# Confere a chave de desligamento antes de comecar: sem ela a camada 1 falha so no fim, horas depois.
if [ "$DESLIGAR" = 1 ]; then
  for w in $(kubectl get nodes -l '!node-role.kubernetes.io/control-plane' -o jsonpath='{.items[*].status.addresses[0].address}'); do
    ssh -i ~/.ssh/pfg-interno -o StrictHostKeyChecking=accept-new -o ConnectTimeout=5 ubuntu@$w teste 2>/dev/null | grep -q '^ok' \
      || { echo "chave de desligamento falhou em $w; bateria abortada"; exit 1; }
  done
fi
echo "bateria $NOME: $(wc -l < "$DIR/ordem.txt") rodadas, semente $SEMENTE, inicio $(date -Is)"

# --- definicao das requisicoes ---
# Arquivos ~/pfg/definicoes/<nivel>.txt com linhas "servico cpu" (ex.: "frontend 1600m").
# padrao: volta ao manifest do benchmark (sem limites de CPU, como em remover-limites.sh).
# vpa: restaurar-vpa.sh poe o VPA no estado salvo pelo treino (treinar-vpa.sh), para as rodadas
#      nao herdarem o aprendizado umas das outras. A cada rodada o VPA volta a ser apagado aqui.
aplicar_definicao(){
  local nivel=$1
  kubectl delete vpa -n boutique --all >/dev/null 2>&1 || true
  if [ "$nivel" = vpa ]; then bash ~/pfg/restaurar-vpa.sh; return; fi   # estado do treino (conserto 6)
  local arq=~/pfg/definicoes/$nivel.txt
  [ -f "$arq" ] || { echo "   falta $arq"; return 1; }
  while read -r svc cpu; do
    [ -z "$svc" ] || [ "${svc:0:1}" = "#" ] && continue
    kubectl -n boutique patch deploy/"$svc" --type=json \
      -p "[{\"op\":\"replace\",\"path\":\"/spec/template/spec/containers/0/resources/requests/cpu\",\"value\":\"$cpu\"}]" >/dev/null
  done < "$arq"
  kubectl -n boutique rollout status deploy --timeout=420s >/dev/null 2>&1
}

# --- TLP: o escalonador reinicia a cada religada e a primeira coleta pode vir vazia (A33).
# instalar-tlp.sh reaplica, espera a pontuacao usar a metrica e falha se nao usar.
if echo " $POLITICAS " | grep -q " pfg-tlp "; then
  bash instalar-tlp.sh > "$DIR/instalar-tlp.txt" 2>&1 || { echo "pfg-tlp sem metrica; bateria abortada"; exit 1; }
  echo "pfg-tlp pronto"
fi

# --- aquecimento descartado (A20: a primeira carga depois de religar sai fria) ---
A=$(kubectl -n boutique get svc frontend -o jsonpath='{.spec.clusterIP}')
export TAXA=${TAXA:-240}   # o piloto le a mesma taxa
echo "aquecimento: $TAXA it/s por 120 s"
ALVO=$A TAXA=$TAXA DUR=120s k6 run --no-color /tmp/boutique.js >/dev/null 2>&1

guardar(){  # tag rep: CSV completo nas reps 1-2; histograma nas demais
  local tag=$1 rep=$2 csv=/tmp/$1.csv
  [ -f "$csv" ] || return 0
  if [ "$rep" -le 2 ]; then gzip -c "$csv" > "$DIR/$tag.csv.gz"
  else python3 - "$csv" > "$DIR/$tag.hist.json" <<'PY'
import csv, json, sys, collections
# checkout por segundo de relogio, em caixas de 0,1 ms ate 100 ms e de 1 ms acima; falha = -1
h = collections.defaultdict(collections.Counter)
for r in csv.DictReader(open(sys.argv[1])):
    if r["metric_name"] != "checkout_ms": continue
    v = float(r["metric_value"]); t = int(float(r["timestamp"]))
    b = -1 if v <= 0 else (round(v, 1) if v < 100 else float(int(v)))
    h[t][b] += 1
json.dump({t: dict(c) for t, c in h.items()}, sys.stdout)
PY
  fi
  cp /tmp/$tag.nodes /tmp/$tag.execs "$DIR/" 2>/dev/null
  gzip -c /tmp/$tag.k6 > "$DIR/$tag.k6.gz" 2>/dev/null
  kubectl get events -A --sort-by=.lastTimestamp > "$DIR/$tag.eventos.txt" 2>/dev/null
  rm -f "$csv" /tmp/$tag.k6
}

while read -r i pol def rep; do
  out="$DIR/$i-$pol-$def-r$rep.txt"
  grep -q "SLO (janela" "$out" 2>/dev/null && continue          # ja feita numa parte anterior
  if [ "$HORAS" -gt 0 ] && [ $(( $(date +%s) - T_INICIO )) -ge $(( HORAS * 3600 )) ]; then
    echo "limite de $HORAS h: parando antes da rodada $i"; break; fi
  echo "== [$i] $pol / $def / rep $rep  $(date +%H:%M:%S)"
  if ! aplicar_definicao "$def"; then echo "   PULADA"; continue; fi
  bash piloto-tc1.sh "$pol" "$def$rep" > "$out" 2>&1
  tag=$(sed -n 's/^=== \(tc1-[^ ]*\) .*/\1/p' "$DIR/$i-$pol-$def-r$rep.txt")
  grep -E "SLO \(janela|makespan" "$DIR/$i-$pol-$def-r$rep.txt" | sed 's/^/   /'
  [ -n "$tag" ] && { guardar "$tag" "$rep"; mv ~/pfg/resultados/$tag.meta.json "$DIR/" 2>/dev/null; }
done < "$DIR/ordem.txt"
echo "fim: $(date -Is)"
