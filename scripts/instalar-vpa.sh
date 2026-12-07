#!/usr/bin/env bash
# Conserto 6, parte 1: metrics-server e VPA 1.8.1 (InPlaceOrRecreate e GA desde a 1.6). Roda no pfg1.
# Decisoes:
# - metrics-server com --kubelet-insecure-tls: os certificados do kubelet no kubeadm sao autoassinados.
# - updater com --min-replicas=1: o padrao (2) nunca atualiza deployments de uma replica, que sao
#   todos os do Online Boutique.
# - Instalacao pelo hack/vpa-up.sh da propria tag, o caminho documentado do projeto.
set -uo pipefail
VPA_TAG=vertical-pod-autoscaler-1.8.1
MS_VER=v0.9.1

echo "== 1. metrics-server $MS_VER"
kubectl apply -f https://github.com/kubernetes-sigs/metrics-server/releases/download/$MS_VER/components.yaml >/dev/null
kubectl -n kube-system get deploy metrics-server -o jsonpath='{.spec.template.spec.containers[0].args}' | grep -q kubelet-insecure-tls || \
  kubectl -n kube-system patch deploy metrics-server --type=json \
    -p '[{"op":"add","path":"/spec/template/spec/containers/0/args/-","value":"--kubelet-insecure-tls"}]' >/dev/null
kubectl -n kube-system rollout status deploy/metrics-server --timeout=180s | tail -1
for i in $(seq 12); do kubectl top nodes >/dev/null 2>&1 && break; sleep 10; done
kubectl top nodes || { echo "== metrics-server sem dados"; exit 1; }

echo "== 2. VPA ($VPA_TAG)"
if ! kubectl -n kube-system get deploy vpa-recommender >/dev/null 2>&1; then
  rm -rf /tmp/autoscaler
  git clone -q --depth 1 --branch $VPA_TAG https://github.com/kubernetes/autoscaler.git /tmp/autoscaler || exit 1
  (cd /tmp/autoscaler/vertical-pod-autoscaler && ./hack/vpa-up.sh) 2>&1 | tail -3
fi
kubectl -n kube-system get deploy vpa-updater -o jsonpath='{.spec.template.spec.containers[0].args}' | grep -q min-replicas || \
  kubectl -n kube-system patch deploy vpa-updater --type=json \
    -p '[{"op":"add","path":"/spec/template/spec/containers/0/args","value":["--min-replicas=1"]}]' >/dev/null
for d in vpa-recommender vpa-updater vpa-admission-controller; do
  kubectl -n kube-system rollout status deploy/$d --timeout=180s | tail -1
done
kubectl -n kube-system get deploy vpa-updater -o jsonpath='{.spec.template.spec.containers[0].image}{"  "}{.spec.template.spec.containers[0].args}{"\n"}'
echo "== VPA pronto"
