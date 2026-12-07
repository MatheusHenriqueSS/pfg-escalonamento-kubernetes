# Definicoes compartilhadas pelos scripts do cluster na AWS. Uso: source ~/pfg-aws/comum.sh
export AWS_PROFILE=pfg AWS_REGION=us-east-2
DIR=$HOME/pfg-aws
CHAVE=$HOME/.ssh/pfg-aws
SSHCFG=$DIR/ssh_config

ids(){ awk '{print $2}' "$DIR/instancias.txt"; }

# Reescreve os atalhos aws1..aws5 com os IPs publicos atuais (mudam a cada stop/start).
gerar_ssh_config(){
  : > "$SSHCFG"
  while read -r NOME ID; do
    IP=$(aws ec2 describe-instances --instance-ids "$ID" \
          --query 'Reservations[0].Instances[0].PublicIpAddress' --output text)
    # pfgN tambem, para os scripts do pacote rodarem sem edicao via ~/pfg-aws/bin/ssh
    printf 'Host aws%s pfg%s\n  HostName %s\n  User ubuntu\n  IdentityFile %s\n  StrictHostKeyChecking accept-new\n  ServerAliveInterval 15\n  ServerAliveCountMax 4\n  UserKnownHostsFile %s/known_hosts\n\n' \
      "${NOME#pfg}" "${NOME#pfg}" "$IP" "$CHAVE" "$DIR" >> "$SSHCFG"
  done < "$DIR/instancias.txt"
  # IP novo a cada religada: esquece as chaves de host antigas para nao dar conflito
  : > "$DIR/known_hosts"
}

# O IP de casa e dinamico: troca a regra de SSH do grupo pfg-cluster para o IP atual.
atualizar_meu_ip(){
  local SG NOVO VELHOS
  SG=$(aws ec2 describe-security-groups --group-names pfg-cluster --query 'SecurityGroups[0].GroupId' --output text)
  NOVO=$(curl -s https://checkip.amazonaws.com)/32
  VELHOS=$(aws ec2 describe-security-groups --group-ids "$SG" \
            --query 'SecurityGroups[0].IpPermissions[?FromPort==`22`].IpRanges[].CidrIp' --output text)
  for v in $VELHOS; do
    [ "$v" = "$NOVO" ] || aws ec2 revoke-security-group-ingress --group-id "$SG" --protocol tcp --port 22 --cidr "$v" >/dev/null
  done
  echo " $VELHOS " | grep -q " $NOVO " || \
    aws ec2 authorize-security-group-ingress --group-id "$SG" --protocol tcp --port 22 --cidr "$NOVO" >/dev/null
  echo "SSH liberado para $NOVO"
}

# Envia a versao atual dos scripts para o pfg1 (~/pfg e /tmp). Evita rodar copia antiga.
enviar_scripts(){
  /usr/bin/ssh -F "$SSHCFG" -o LogLevel=ERROR aws1 'mkdir -p ~/pfg/resultados ~/pfg/definicoes'
  /usr/bin/scp -F "$SSHCFG" -q "$DIR"/scripts/{piloto-tc1.sh,bateria.sh,metadados.py,boutique.js,cpu-fora-dos-pods.py,remover-limites-memoria.sh,calibrar-p95.sh,aplicar-definicao.sh,instalar-tlp.sh,instalar-vpa.sh,treinar-vpa.sh,restaurar-vpa.sh} \
      "$DIR/amostrador.py" aws1:pfg/
  /usr/bin/scp -F "$SSHCFG" -q "$DIR"/scripts/{padrao,calibrada,super,c025,c050,c075}.txt aws1:pfg/definicoes/
  /usr/bin/ssh -F "$SSHCFG" -o LogLevel=ERROR aws1 'cp ~/pfg/amostrador.py ~/pfg/boutique.js /tmp/'
  instalar_chave_interna
  echo "scripts enviados ao pfg1 ($(date +%H:%M))"
}

# Chave que o pfg1 usa para desligar os workers no fim da bateria (camada 1). Nos workers ela
# fica presa ao comando pfg-desligar, que so aceita "teste" e "desligar": nao abre shell.
instalar_chave_interna(){
  local PUB LINHA w
  PUB=$(cat "$DIR/pfg-interno.pub")
  LINHA="command=\"/usr/local/bin/pfg-desligar\",no-pty,no-port-forwarding,no-agent-forwarding,no-X11-forwarding $PUB"
  /usr/bin/scp -F "$SSHCFG" -q "$DIR/pfg-interno" aws1:.ssh/pfg-interno
  /usr/bin/ssh -F "$SSHCFG" -o LogLevel=ERROR aws1 'chmod 600 ~/.ssh/pfg-interno'
  for w in aws2 aws3 aws4 aws5; do
    /usr/bin/scp -F "$SSHCFG" -q "$DIR/scripts/pfg-desligar" $w:/tmp/pfg-desligar
    /usr/bin/ssh -F "$SSHCFG" -o LogLevel=ERROR $w "sudo install -m 755 /tmp/pfg-desligar /usr/local/bin/pfg-desligar
      grep -qF '$PUB' ~/.ssh/authorized_keys || echo '$LINHA' >> ~/.ssh/authorized_keys"
  done
}

# Espera um processo terminar no pfg1. O padrao entre colchetes ([b]ash) evita que o pgrep
# encontre o proprio comando de verificacao, o que fazia a espera nunca acabar (12/11).
esperar_no_pfg1(){ until /usr/bin/ssh -F "$SSHCFG" -o LogLevel=ERROR -o ConnectTimeout=10 aws1 \
                     "! pgrep -f '[${1:0:1}]${1:1}' >/dev/null" 2>/dev/null; do sleep 30; done; }

# Camada 2. A bateria pausa os alarmes de ociosidade enquanto roda: um worker pode ficar
# sem pods por mais de 2 h numa sequencia de rodadas com politica de empacotamento.
pausar_alarmes(){  aws cloudwatch disable-alarm-actions --alarm-names $(printf 'pfg-ocioso-pfg%s ' 1 2 3 4 5); }
retomar_alarmes(){ aws cloudwatch enable-alarm-actions  --alarm-names $(printf 'pfg-ocioso-pfg%s ' 1 2 3 4 5); }
