#!/usr/bin/env bash
# Liga as 5 maquinas, espera subirem e atualiza os atalhos SSH (o IP publico muda).
set -euo pipefail
source "$HOME/pfg-aws/comum.sh"
aws ec2 start-instances --instance-ids $(ids) --query 'StartingInstances[].[InstanceId,CurrentState.Name]' --output text
aws ec2 wait instance-running --instance-ids $(ids)
gerar_ssh_config
atualizar_meu_ip
retomar_alarmes
for i in $(seq 12); do /usr/bin/ssh -F "$SSHCFG" -o LogLevel=ERROR -o ConnectTimeout=8 aws1 true 2>/dev/null && break; sleep 10; done
enviar_scripts
echo "ligado (~US\$ 1,05/h). atalhos em $SSHCFG"
grep -E '^Host|HostName' "$SSHCFG" | paste - - | awk '{print "  "$2, $5}'
echo "teste: ssh -F $SSHCFG aws1 hostname"
