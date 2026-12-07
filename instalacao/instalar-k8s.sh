#!/usr/bin/env bash
# Instala Kubernetes nos 5 nos: pfg1 = control-plane, pfg2..5 = workers.
# Roda no computador do operador, com SSH para pfg1..pfg5 (ver aws/comum.sh).
set -uo pipefail
CP=pfg1; WORKERS="pfg2 pfg3 pfg4 pfg5"; TODOS="$CP $WORKERS"
POD_CIDR=10.244.0.0/16
S(){ ssh -o LogLevel=ERROR "$@"; }
titulo(){ printf "\n\033[1m== %s\033[0m\n" "$1"; }

titulo "0. Conectividade e versao disponivel"
for n in $TODOS; do
  ip=$(S $n "ip -4 route get 1.1.1.1 | awk '{print \$7; exit}'") || { echo "FALHA ao conectar em $n"; exit 1; }
  printf "  %-6s %s\n" "$n" "$ip"
  [ "$n" = "$CP" ] && CP_IP="$ip"
done
KVER=""
for v in v1.37 v1.36 v1.35; do
  if curl -fsI "https://pkgs.k8s.io/core:/stable:/$v/deb/Release" >/dev/null 2>&1; then KVER=$v; break; fi
done
[ -z "$KVER" ] && { echo "nenhum repo do Kubernetes respondeu"; exit 1; }
echo "  versao do Kubernetes: $KVER   control-plane em $CP_IP"

titulo "1. Preparando os 5 nos (containerd, modulos, sysctl, kubeadm)"
PREP=$(cat <<R
set -e
sudo swapoff -a; sudo sed -i '/ swap / s/^/#/' /etc/fstab
printf 'overlay\nbr_netfilter\n' | sudo tee /etc/modules-load.d/k8s.conf >/dev/null
sudo modprobe overlay; sudo modprobe br_netfilter
printf 'net.bridge.bridge-nf-call-iptables=1\nnet.bridge.bridge-nf-call-ip6tables=1\nnet.ipv4.ip_forward=1\n' \
  | sudo tee /etc/sysctl.d/k8s.conf >/dev/null
sudo sysctl --system >/dev/null
export DEBIAN_FRONTEND=noninteractive
sudo apt-get update -qq
sudo apt-get install -y -qq containerd apt-transport-https ca-certificates curl gpg >/dev/null
sudo mkdir -p /etc/containerd
containerd config default | sudo tee /etc/containerd/config.toml >/dev/null
sudo sed -i 's/SystemdCgroup = false/SystemdCgroup = true/' /etc/containerd/config.toml
sudo systemctl restart containerd && sudo systemctl enable -q containerd
sudo mkdir -p /etc/apt/keyrings
curl -fsSL https://pkgs.k8s.io/core:/stable:/__KVER__/deb/Release.key \
  | sudo gpg --dearmor --yes -o /etc/apt/keyrings/kubernetes.gpg
echo "deb [signed-by=/etc/apt/keyrings/kubernetes.gpg] https://pkgs.k8s.io/core:/stable:/__KVER__/deb/ /" \
  | sudo tee /etc/apt/sources.list.d/kubernetes.list >/dev/null
sudo apt-get update -qq
sudo apt-get install -y -qq kubelet kubeadm kubectl >/dev/null
sudo apt-mark hold kubelet kubeadm kubectl >/dev/null
echo "   \$(hostname): \$(kubeadm version -o short), containerd \$(containerd --version | awk '{print \$3}')"
R
)
PREP=${PREP//__KVER__/$KVER}
for n in $TODOS; do S $n 'bash -s' <<< "$PREP" & done; wait

titulo "2. kubeadm init no $CP"
S $CP "sudo kubeadm init --pod-network-cidr=$POD_CIDR --apiserver-advertise-address=$CP_IP \
  --cri-socket=unix:///run/containerd/containerd.sock 2>&1 | tail -3"
S $CP 'mkdir -p ~/.kube && sudo cp /etc/kubernetes/admin.conf ~/.kube/config && sudo chown $(id -u):$(id -g) ~/.kube/config'

titulo "3. CNI (Flannel)"
S $CP "kubectl apply -f https://github.com/flannel-io/flannel/releases/latest/download/kube-flannel.yml 2>&1 | tail -2"

titulo "4. Entrando com os workers"
JOIN=$(S $CP "sudo kubeadm token create --print-join-command")
for n in $WORKERS; do
  ( S $n "sudo $JOIN --cri-socket=unix:///run/containerd/containerd.sock >/dev/null 2>&1 && echo '   $n entrou'" ) &
done; wait

titulo "5. Verificacao"
S $CP "kubectl wait --for=condition=Ready node --all --timeout=300s >/dev/null 2>&1; \
  kubectl get nodes -o custom-columns='NO:.metadata.name,STATUS:.status.conditions[-1].type,VERSAO:.status.nodeInfo.kubeletVersion,CPU:.status.allocatable.cpu,MEM:.status.allocatable.memory'"
echo
echo "Pronto. Para usar kubectl: ssh $CP e rode normalmente."
