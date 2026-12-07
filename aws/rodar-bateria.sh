#!/usr/bin/env bash
# Liga o cluster, confere a chave de desligamento, pausa os alarmes de ociosidade e lanca a
# bateria no pfg1. Depois acompanha: copia os resultados a cada minuto para ~/pfg-aws/dados/<nome>.
# A bateria desliga o cluster sozinha no fim (trap em bateria.sh); se o computador do operador dormir, ela segue.
# Uso: rodar-bateria.sh <nome> <reps> <semente> [politicas] [definicoes]
#   HORAS=10 rodar-bateria.sh ...: para de comecar rodadas apos 10 h; rodar de novo com o mesmo
#   nome continua a mesma ordem sorteada, pulando as rodadas ja feitas.
#   ex.: rodar-bateria.sh fatorial 10 20261126
set -uo pipefail
source "$HOME/pfg-aws/comum.sh"
NOME=${1:?nome}; REPS=${2:?reps}; SEMENTE=${3:?semente}; POL=${4:-}; DEF=${5:-}
R="/usr/bin/ssh -F $SSHCFG -o LogLevel=ERROR -o ConnectTimeout=10 aws1"
LOCAL=$DIR/dados/$NOME; mkdir -p "$LOCAL"

"$DIR/ligar-cluster.sh" | tail -3 || { echo "cluster nao ligou"; exit 1; }
$R 'kubectl wait --for=condition=Ready node --all --timeout=300s >/dev/null
    kubectl -n boutique wait --for=condition=available deploy --all --timeout=420s >/dev/null' \
  || { echo "cluster nao ficou pronto; desligando"; "$DIR/desligar-cluster.sh"; exit 1; }

# A chave precisa funcionar ANTES de pausar os alarmes: sem ela os workers ficariam ligados.
$R 'for w in $(kubectl get nodes -l "!node-role.kubernetes.io/control-plane" -o jsonpath="{.items[*].status.addresses[0].address}"); do
      ssh -n -i ~/.ssh/pfg-interno -o StrictHostKeyChecking=accept-new -o ConnectTimeout=5 -o LogLevel=ERROR ubuntu@$w teste | grep -q "^ok" || exit 1
    done' || { echo "chave de desligamento falhou; desligando"; "$DIR/desligar-cluster.sh"; exit 1; }
echo "chave de desligamento ok nos 4 workers"

pausar_alarmes && echo "alarmes de ociosidade pausados (voltam no proximo ligar-cluster.sh)"
$R "cd ~/pfg && (HORAS=${HORAS:-0} REP_INICIO=${REP_INICIO:-1} CELULAS='${CELULAS:-}' EXECS=${EXECS:-3} EXEC_CPU=${EXEC_CPU:-1} EXEC_MEM=${EXEC_MEM:-1500m} nohup bash bateria.sh $NOME $REPS $SEMENTE ${POL:+\"$POL\"} ${DEF:+\"$DEF\"} >> resultados/$NOME.log 2>&1 < /dev/null &)"
echo "bateria $NOME lancada $(date +%H:%M). Acompanhando (Ctrl-C para de acompanhar, a bateria continua)."

sleep 30
exec "$DIR/acompanhar-bateria.sh" "$NOME"
