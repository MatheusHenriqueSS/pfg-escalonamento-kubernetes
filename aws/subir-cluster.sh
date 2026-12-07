#!/usr/bin/env bash
# Sobe o cluster do PFG na AWS (us-east-2) com as tres camadas de desligamento:
#   1. desligar-cluster.sh, chamado pela bateria no fim (e a mao)
#   2. alarme de ociosidade: CPU baixa por 2 h -> a AWS para a maquina
#   3. acao do Budgets: gasto real acima de US$ 90 -> para as 5
# Custo a partir do passo 4: ~US$ 1,05/h com as 5 ligadas (+ ~US$ 0,50/dia de disco).
set -euo pipefail
source "$HOME/pfg-aws/comum.sh"
CONTA="SEU_ID_DE_CONTA_AWS"
EMAIL="SEU_EMAIL_PARA_ALERTAS"
MEU_IP=$(curl -s https://checkip.amazonaws.com)/32
AMI=ami-096d6538c463eb1db            # Ubuntu 24.04 LTS (Canonical), 2026-11-08
TIPO=c7a.xlarge                       # 4 vCPU = 4 nucleos fisicos (sem SMT), 8 GiB
SUBNET="SUA_SUBNET"       # us-east-2a: as 5 na mesma zona, trafego interno gratis
VPC="SUA_VPC"

if [ -s "$DIR/instancias.txt" ]; then
  echo "ja existe um cluster em $DIR/instancias.txt; nao vou criar outro."; exit 1
fi

echo "== 1. chave SSH"
[ -f "$CHAVE" ] || ssh-keygen -t ed25519 -N '' -C pfg-aws -f "$CHAVE" >/dev/null
aws ec2 describe-key-pairs --key-names pfg-aws >/dev/null 2>&1 || \
  aws ec2 import-key-pair --key-name pfg-aws --public-key-material fileb://$CHAVE.pub >/dev/null

echo "== 2. grupo de seguranca: SSH so do meu IP ($MEU_IP), tudo liberado entre as 5"
SG=$(aws ec2 describe-security-groups --filters Name=group-name,Values=pfg-cluster \
      --query 'SecurityGroups[0].GroupId' --output text)
if [ "$SG" = "None" ]; then
  SG=$(aws ec2 create-security-group --group-name pfg-cluster --vpc-id $VPC \
        --description "PFG cluster" --query GroupId --output text)
  aws ec2 authorize-security-group-ingress --group-id $SG --protocol tcp --port 22 --cidr $MEU_IP >/dev/null
  aws ec2 authorize-security-group-ingress --group-id $SG --protocol -1 --source-group $SG >/dev/null
fi

echo "== 3. spread placement group: cada VM num hardware diferente"
aws ec2 describe-placement-groups --group-names pfg-spread >/dev/null 2>&1 || \
  aws ec2 create-placement-group --group-name pfg-spread --strategy spread >/dev/null

echo "== 4. cinco c7a.xlarge (pfg1 = control-plane com 60 GB; pfg2..5 = workers com 30 GB)"
for i in 1 2 3 4 5; do
  DISCO=$([ $i = 1 ] && echo 60 || echo 30)
  ID=$(aws ec2 run-instances --image-id $AMI --instance-type $TIPO --key-name pfg-aws \
        --subnet-id $SUBNET --security-group-ids $SG --placement GroupName=pfg-spread \
        --metadata-options HttpTokens=required \
        --instance-initiated-shutdown-behavior stop \
        --block-device-mappings "DeviceName=/dev/sda1,Ebs={VolumeSize=$DISCO,VolumeType=gp3,DeleteOnTermination=true}" \
        --tag-specifications "ResourceType=instance,Tags=[{Key=Name,Value=pfg$i},{Key=projeto,Value=pfg}]" \
                             "ResourceType=volume,Tags=[{Key=Name,Value=pfg$i},{Key=projeto,Value=pfg}]" \
        --query 'Instances[0].InstanceId' --output text)
  echo "pfg$i $ID" | tee -a "$DIR/instancias.txt"
done
aws ec2 wait instance-running --instance-ids $(ids)

echo "== 5. camada 2: alarme de ociosidade (CPU media abaixo do limite por 2 h -> stop)"
#   pfg1 roda apiserver, etcd e Prometheus mesmo parado: limite 10%. Workers: 3%.
#   Sem dados (maquina ja desligada) nao dispara.
while read -r NOME ID; do
  LIM=$([ "$NOME" = pfg1 ] && echo 10 || echo 3)
  aws cloudwatch put-metric-alarm --alarm-name "pfg-ocioso-$NOME" \
    --alarm-description "PFG: para $NOME se ficar ociosa por 2 h" \
    --namespace AWS/EC2 --metric-name CPUUtilization --dimensions Name=InstanceId,Value=$ID \
    --statistic Average --period 300 --evaluation-periods 24 --datapoints-to-alarm 24 \
    --threshold $LIM --comparison-operator LessThanThreshold --treat-missing-data notBreaching \
    --alarm-actions arn:aws:automate:us-east-2:ec2:stop
  echo "  pfg-ocioso-$NOME: CPU < $LIM% por 2 h"
done < "$DIR/instancias.txt"

echo "== 6. camada 3: acao do Budgets, gasto real acima de US\$ 90 -> stop nas 5"
ROLE_ARN=$(aws iam get-role --role-name pfg-budget-action --query Role.Arn --output text 2>/dev/null || true)
if [ -z "$ROLE_ARN" ]; then
  ROLE_ARN=$(aws iam create-role --role-name pfg-budget-action --query Role.Arn --output text \
    --assume-role-policy-document '{"Version":"2012-10-17","Statement":[{"Effect":"Allow","Principal":{"Service":"budgets.amazonaws.com"},"Action":"sts:AssumeRole"}]}')
  aws iam attach-role-policy --role-name pfg-budget-action \
    --policy-arn arn:aws:iam::aws:policy/AWSBudgetsActions_RolePolicyForResourceAdministrationWithSSM
  sleep 15   # propagacao do IAM
fi
IDS_JSON=$(printf '"%s",' $(ids) | sed 's/,$//')
aws budgets create-budget-action --account-id $CONTA --budget-name pfg-limite-100 \
  --notification-type ACTUAL --action-type RUN_SSM_DOCUMENTS \
  --action-threshold ActionThresholdValue=90,ActionThresholdType=ABSOLUTE_VALUE \
  --definition "{\"SsmActionDefinition\":{\"ActionSubType\":\"STOP_EC2_INSTANCES\",\"Region\":\"us-east-2\",\"InstanceIds\":[$IDS_JSON]}}" \
  --execution-role-arn $ROLE_ARN --approval-model AUTOMATIC \
  --subscribers SubscriptionType=EMAIL,Address=$EMAIL --query ActionId --output text

echo "== 7. atalhos SSH aws1..aws5 em $SSHCFG (nao mexe no ~/.ssh/config)"
gerar_ssh_config
grep -E '^Host|HostName' "$SSHCFG" | paste - - | awk '{print "  "$2, $4}'
echo "pronto. teste: ssh -F $SSHCFG aws1 hostname"
echo "lembrete: desligue com ~/pfg-aws/desligar-cluster.sh quando nao estiver usando."
