#!/usr/bin/env bash
# Camada 1. Desliga (stop) as 5 maquinas. Desligadas, so o disco e cobrado (~US$ 0,50/dia).
# A bateria de rodadas chama este script na ultima linha; tambem serve para desligar na mao.
set -euo pipefail
source "$HOME/pfg-aws/comum.sh"
retomar_alarmes || true   # se a bateria pausou os alarmes e caiu antes, religa a protecao
aws ec2 stop-instances --instance-ids $(ids) --query 'StoppingInstances[].[InstanceId,CurrentState.Name]' --output text
aws ec2 wait instance-stopped --instance-ids $(ids)
echo "desligado."
