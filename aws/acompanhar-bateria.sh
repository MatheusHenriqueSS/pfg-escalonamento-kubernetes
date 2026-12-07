#!/usr/bin/env bash
# Acompanha uma bateria ja lancada: copia os resultados a cada minuto para ~/pfg-aws/dados/<nome>,
# espera o cluster parar e reativa os alarmes de ociosidade. Pode ser rodado de novo a qualquer hora.
# Uso: acompanhar-bateria.sh <nome>
set -uo pipefail
source "$HOME/pfg-aws/comum.sh"
NOME=${1:?nome}
LOCAL=$DIR/dados/$NOME; mkdir -p "$LOCAL"
VISTAS=0
# O log acumula as partes da bateria: so conta um "desligando" que apareca depois de agora (26/11).
DESL0=$(grep -c '^desligando o cluster' "$LOCAL/bateria.log" 2>/dev/null || true); DESL0=${DESL0:-0}
PFG1=$(awk '$1=="pfg1"{print $2}' "$DIR/instancias.txt")
estado(){ aws ec2 describe-instances --instance-ids "$PFG1" --query 'Reservations[0].Instances[0].State.Name' --output text 2>/dev/null; }
# So encerra quando a AWS responder que o pfg1 esta parando ou parado. Uma consulta que falha
# volta vazia e nao conta (25/11: uma falha assim encerrou o acompanhamento e reativou os alarmes).
while :; do
  case "$(estado)" in stopping|stopped) break ;; esac
  /usr/bin/rsync -az -e "/usr/bin/ssh -F $SSHCFG -o LogLevel=ERROR" "aws1:pfg/resultados/$NOME/" "$LOCAL/" 2>/dev/null
  /usr/bin/scp -F "$SSHCFG" -q "aws1:pfg/resultados/$NOME.log" "$LOCAL/bateria.log" 2>/dev/null
  N=$(grep -c '^== \[' "$LOCAL/bateria.log" 2>/dev/null || echo 0)
  [ "$N" != "$VISTAS" ] && { grep -E '^== \[|SLO \(janela|makespan|PULADA|abortada' "$LOCAL/bateria.log" | tail -3; VISTAS=$N; }
  D=$(grep -c '^desligando o cluster' "$LOCAL/bateria.log" 2>/dev/null || true)
  [ "${D:-0}" -gt "$DESL0" ] && break
  sleep 60
done
echo "pfg1 desligou: $(date +%H:%M)"; tail -5 "$LOCAL/bateria.log"
# Alarmes so voltam depois de a AWS confirmar as 5 paradas; enquanto isso, insiste.
until aws ec2 wait instance-stopped --instance-ids $(ids) 2>/dev/null; do echo "ainda nao pararam; esperando"; done
echo "cluster desligado: $(date +%H:%M)"
retomar_alarmes && echo "alarmes de ociosidade reativados"
