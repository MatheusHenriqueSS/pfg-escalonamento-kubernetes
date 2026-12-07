#!/usr/bin/env bash
# Prometheus + Online Boutique + perfis de escalonador. Roda no computador do operador.
set -uo pipefail
CP=pfg1
S(){ ssh -o LogLevel=ERROR "$@"; }
titulo(){ printf "\n\033[1m== %s\033[0m\n" "$1"; }
KVER=$(S $CP "kubectl version -o json 2>/dev/null | python3 -c 'import sys,json;print(json.load(sys.stdin)[\"serverVersion\"][\"gitVersion\"])'")
echo "versao do servidor: $KVER"

titulo "1. Helm no control-plane"
S $CP 'command -v helm >/dev/null || (curl -fsSL https://raw.githubusercontent.com/helm/helm/main/scripts/get-helm-3 | sudo bash >/dev/null 2>&1); helm version --short'

titulo "2. kube-prometheus-stack (no control-plane, com tolerancia ao taint)"
S $CP 'cat > /tmp/prom-values.yaml' <<'VALS'
# O monitoramento roda no control-plane para nao competir por recurso
# com os workers, que sao o sistema sob medicao.
defaultRules: {enabled: false}
alertmanager: {enabled: false}
grafana: {enabled: false}
prometheusOperator:
  nodeSelector: {node-role.kubernetes.io/control-plane: ""}
  tolerations: [{key: node-role.kubernetes.io/control-plane, operator: Exists, effect: NoSchedule}]
kube-state-metrics:
  nodeSelector: {node-role.kubernetes.io/control-plane: ""}
  tolerations: [{key: node-role.kubernetes.io/control-plane, operator: Exists, effect: NoSchedule}]
prometheus:
  prometheusSpec:
    retention: 15d
    scrapeInterval: 10s
    nodeSelector: {node-role.kubernetes.io/control-plane: ""}
    tolerations: [{key: node-role.kubernetes.io/control-plane, operator: Exists, effect: NoSchedule}]
    serviceMonitorSelectorNilUsesHelmValues: false
    podMonitorSelectorNilUsesHelmValues: false
    resources: {requests: {cpu: 300m, memory: 1Gi}}
VALS
S $CP 'kubectl create ns monitoring --dry-run=client -o yaml | kubectl apply -f - >/dev/null
helm repo add prometheus-community https://prometheus-community.github.io/helm-charts >/dev/null 2>&1
helm repo update >/dev/null 2>&1
helm upgrade --install prom prometheus-community/kube-prometheus-stack -n monitoring \
  -f /tmp/prom-values.yaml --wait --timeout 15m 2>&1 | tail -2'

titulo "3. Online Boutique (sem o gerador de carga embutido)"
S $CP 'kubectl create ns boutique --dry-run=client -o yaml | kubectl apply -f - >/dev/null
kubectl apply -n boutique -f https://raw.githubusercontent.com/GoogleCloudPlatform/microservices-demo/main/release/kubernetes-manifests.yaml 2>&1 | tail -2
kubectl -n boutique scale deploy/loadgenerator --replicas=0 >/dev/null 2>&1
kubectl -n boutique wait --for=condition=available deploy --all --timeout=600s 2>&1 | tail -2'

titulo "4. Escalonador com os 3 perfis de pontuacao"
S $CP 'cat > /tmp/sched.yaml' <<'SCHED'
apiVersion: v1
kind: ServiceAccount
metadata: {name: pfg-scheduler, namespace: kube-system}
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRoleBinding
metadata: {name: pfg-sched-kube}
roleRef: {apiGroup: rbac.authorization.k8s.io, kind: ClusterRole, name: system:kube-scheduler}
subjects: [{kind: ServiceAccount, name: pfg-scheduler, namespace: kube-system}]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRoleBinding
metadata: {name: pfg-sched-volume}
roleRef: {apiGroup: rbac.authorization.k8s.io, kind: ClusterRole, name: system:volume-scheduler}
subjects: [{kind: ServiceAccount, name: pfg-scheduler, namespace: kube-system}]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: RoleBinding
metadata: {name: pfg-sched-extauth, namespace: kube-system}
roleRef: {apiGroup: rbac.authorization.k8s.io, kind: Role, name: extension-apiserver-authentication-reader}
subjects: [{kind: ServiceAccount, name: pfg-scheduler, namespace: kube-system}]
---
apiVersion: v1
kind: ConfigMap
metadata: {name: pfg-scheduler-config, namespace: kube-system}
data:
  config.yaml: |
    apiVersion: kubescheduler.config.k8s.io/v1
    kind: KubeSchedulerConfiguration
    leaderElection: {leaderElect: false}
    profiles:
      # Linha de base. MESMOS plugins desativados que os demais perfis:
      # so a estrategia de pontuacao muda entre os tres.
      - schedulerName: pfg-least
        plugins:
          score:
            disabled: [{name: PodTopologySpread}, {name: ImageLocality}]
        pluginConfig:
          - name: NodeResourcesFit
            args:
              scoringStrategy:
                type: LeastAllocated
                resources: [{name: cpu, weight: 1}, {name: memory, weight: 1}]
      - schedulerName: pfg-most
        plugins:
          score:
            disabled: [{name: PodTopologySpread}, {name: ImageLocality}]
        pluginConfig:
          - name: NodeResourcesFit
            args:
              scoringStrategy:
                type: MostAllocated
                resources: [{name: cpu, weight: 1}, {name: memory, weight: 1}]
      - schedulerName: pfg-rtcr
        plugins:
          score:
            disabled: [{name: PodTopologySpread}, {name: ImageLocality}]
        pluginConfig:
          - name: NodeResourcesFit
            args:
              scoringStrategy:
                type: RequestedToCapacityRatio
                requestedToCapacityRatio:
                  shape: [{utilization: 0, score: 0}, {utilization: 100, score: 10}]
                resources: [{name: cpu, weight: 1}, {name: memory, weight: 1}]
---
apiVersion: apps/v1
kind: Deployment
metadata: {name: pfg-scheduler, namespace: kube-system}
spec:
  replicas: 1
  selector: {matchLabels: {app: pfg-scheduler}}
  template:
    metadata: {labels: {app: pfg-scheduler}}
    spec:
      serviceAccountName: pfg-scheduler
      nodeSelector: {node-role.kubernetes.io/control-plane: ""}
      tolerations: [{key: node-role.kubernetes.io/control-plane, operator: Exists, effect: NoSchedule}]
      containers:
        - name: kube-scheduler
          image: registry.k8s.io/kube-scheduler:__KVER__
          command: [kube-scheduler, --config=/etc/kubernetes/config.yaml, --v=2]
          volumeMounts: [{name: cfg, mountPath: /etc/kubernetes}]
          resources: {requests: {cpu: 100m, memory: 128Mi}}
      volumes: [{name: cfg, configMap: {name: pfg-scheduler-config}}]
SCHED
S $CP "sed -i 's|__KVER__|$KVER|' /tmp/sched.yaml && kubectl apply -f /tmp/sched.yaml 2>&1 | tail -3
kubectl -n kube-system rollout status deploy/pfg-scheduler --timeout=180s 2>&1 | tail -1"

titulo "5. Verificacao"
S $CP 'echo "--- capacidade alocavel dos workers ---"
kubectl get nodes -l "!node-role.kubernetes.io/control-plane" -o custom-columns="NO:.metadata.name,CPU:.status.allocatable.cpu,MEM:.status.allocatable.memory" --no-headers
echo "--- pods por namespace ---"
for ns in monitoring boutique kube-system; do printf "  %-12s %s\n" "$ns" "$(kubectl get pods -n $ns --no-headers | awk "{print \$3}" | sort | uniq -c | tr "\n" " ")"; done
echo "--- perfis de escalonador disponiveis ---"
kubectl -n kube-system logs deploy/pfg-scheduler 2>/dev/null | grep -oE "pfg-(least|most|rtcr)" | sort -u | sed "s/^/  /"'
