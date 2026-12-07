#!/usr/bin/env bash
# Liga o cluster, roda UMA rodada do piloto no pfg1, salva tudo no computador do operador e desliga.
# Uso: rodada-teste.sh <nome> <perfil> [comando de preparo no pfg1]
set -uo pipefail
source "$HOME/pfg-aws/comum.sh"
NOME=${1:?nome}; PERFIL=${2:?perfil}; PREPARO=${3:-true}
R="ssh -F $SSHCFG -o LogLevel=ERROR aws1"
trap '"$DIR/desligar-cluster.sh"' EXIT          # desliga mesmo se algo falhar no meio
"$DIR/ligar-cluster.sh" | tail -3 || { echo "cluster nao ligou, rodada abortada"; exit 1; }
$R 'kubectl wait --for=condition=Ready node --all --timeout=300s >/dev/null
    kubectl -n boutique wait --for=condition=available deploy --all --timeout=420s >/dev/null && echo "cluster pronto"'
# Preparo desacoplado no pfg1: uma queda de rede do computador do operador nao mata um treino de 30 min.
# O operador so consulta o arquivo de status, tentando de novo ate o preparo terminar.
echo "== preparo: $PREPARO"
$R "cd ~/pfg && rm -f /tmp/preparo.fim && (nohup bash -c '$PREPARO; echo \$? > /tmp/preparo.fim' > resultados/$NOME-preparo.txt 2>&1 < /dev/null &)"
T=0   # no maximo 90 min; depois disso desliga (trap) em vez de ficar ligado esperando
until ST=$($R 'cat /tmp/preparo.fim 2>/dev/null' 2>/dev/null) && [ -n "$ST" ]; do
  T=$((T+30)); [ $T -gt 5400 ] && { echo "preparo passou de 90 min, rodada abortada"; exit 1; }; sleep 30; done
$R "cat ~/pfg/resultados/$NOME-preparo.txt"
[ "$ST" = 0 ] || { echo "preparo falhou (saida $ST), rodada abortada"; exit 1; }
echo "== rodada $NOME ($PERFIL)"
$R "cd ~/pfg && (TAXA=${TAXA:-240} nohup bash piloto-tc1.sh $PERFIL $NOME > resultados/$NOME.txt 2>&1 < /dev/null &)"
sleep 20; esperar_no_pfg1 "bash piloto-tc1.sh"
$R "cd ~/pfg/resultados && T=\$(sed -n 's/^=== \(tc1-[^ ]*\) .*/\1/p' $NOME.txt) && mkdir -p $NOME && cd $NOME
    cp ../$NOME.txt piloto.txt; mv ../\$T.meta.json . 2>/dev/null; cp /tmp/\$T.nodes /tmp/\$T.execs . 2>/dev/null
    gzip -c /tmp/\$T.csv > \$T.csv.gz; gzip -c /tmp/\$T.k6 > \$T.k6.gz
    kubectl -n boutique get pods -o wide > pods.txt; kubectl get events -A --sort-by=.lastTimestamp > eventos.txt"
mkdir -p "$DIR/dados/$NOME"; scp -F "$SSHCFG" -q -r "aws1:pfg/resultados/$NOME/*" "$DIR/dados/$NOME/"
scp -F "$SSHCFG" -q "aws1:pfg/definicoes/*" "aws1:pfg/resultados/calibragem-*" "$DIR/dados/$NOME/" 2>/dev/null
echo "== salvo em $DIR/dados/$NOME"; sed -n '/analise por fase/,$p' "$DIR/dados/$NOME/piloto.txt"
