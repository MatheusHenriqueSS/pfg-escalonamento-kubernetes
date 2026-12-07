#!/usr/bin/env bash
# Conserto 5: perfil pfg-tlp (TargetLoadPacking, do Trimaran) num escalonador separado.
# Roda no pfg1. O pfg-scheduler (pfg-least, pfg-most) nao muda: imagem e configuracao ficam iguais.
#
# Decisoes:
# - Imagem do scheduler-plugins v0.35.7 (Kubernetes 1.35). O cluster esta em 1.37: dois minors de
#   diferenca, fora da politica de versoes (o kube-scheduler pode ficar um minor atras). Este script
#   e o teste de que funciona; se falhar, a alternativa e o cluster em 1.35.
# - Mesmos plugins desativados que os outros perfis. A unica troca e a pontuacao: sai o
#   NodeResourcesFit (que continua como filtro), entra o TargetLoadPacking.
# - O load-watcher embutido le do Prometheus a serie instance:node_cpu:ratio com instance igual ao
#   NOME do no. No kube-prometheus-stack o instance e IP:porta, entao a regra abaixo cria a serie
#   com o nome do no (via node_uname_info).
# - targetUtilization 40 e defaultRequestsMultiplier 1: valores do exemplo do projeto. Decidir.
set -uo pipefail
IMG=registry.k8s.io/scheduler-plugins/kube-scheduler:v0.35.7
PROM=http://prom-kube-prometheus-stack-prometheus.monitoring.svc:9090
ALVO=${ALVO:-40}

kubectl apply -f - <<EOF
apiVersion: monitoring.coreos.com/v1
kind: PrometheusRule
metadata: {name: pfg-tlp, namespace: monitoring, labels: {release: prom}}
spec:
  groups:
  - name: pfg-tlp
    interval: 15s
    rules:
    - record: instance:node_cpu:ratio
      expr: |
        label_replace(
          (1 - avg by (instance) (rate(node_cpu_seconds_total{mode="idle"}[1m])))
            * on (instance) group_left (nodename) node_uname_info,
          "instance", "\$1", "nodename", "(.*)")
---
apiVersion: v1
kind: ConfigMap
metadata: {name: pfg-tlp-config, namespace: kube-system}
data:
  config.yaml: |
    apiVersion: kubescheduler.config.k8s.io/v1
    kind: KubeSchedulerConfiguration
    leaderElection: {leaderElect: false}
    profiles:
      - schedulerName: pfg-tlp
        plugins:
          score:
            disabled: [{name: PodTopologySpread}, {name: ImageLocality}, {name: NodeResourcesFit}]
            enabled: [{name: TargetLoadPacking}]
        pluginConfig:
          - name: TargetLoadPacking
            args:
              defaultRequestsMultiplier: "1"
              targetUtilization: $ALVO
              metricProvider: {type: Prometheus, address: "$PROM"}
---
apiVersion: apps/v1
kind: Deployment
metadata: {name: pfg-tlp-scheduler, namespace: kube-system}
spec:
  replicas: 1
  selector: {matchLabels: {app: pfg-tlp-scheduler}}
  template:
    metadata: {labels: {app: pfg-tlp-scheduler}}
    spec:
      serviceAccountName: pfg-scheduler
      nodeSelector: {node-role.kubernetes.io/control-plane: ""}
      tolerations: [{key: node-role.kubernetes.io/control-plane, operator: Exists, effect: NoSchedule}]
      containers:
        - name: kube-scheduler
          image: $IMG
          command: [kube-scheduler, --config=/etc/kubernetes/config.yaml, --v=6]
          volumeMounts: [{name: cfg, mountPath: /etc/kubernetes}]
          resources: {requests: {cpu: 100m, memory: 128Mi}}
      volumes: [{name: cfg, configMap: {name: pfg-tlp-config}}]
EOF
kubectl -n kube-system rollout restart deploy/pfg-tlp-scheduler >/dev/null   # pega a configuracao nova
kubectl -n kube-system rollout status deploy/pfg-tlp-scheduler --timeout=240s || {
  echo "== escalonador nao subiu"; kubectl -n kube-system logs deploy/pfg-tlp-scheduler --tail=40; exit 1; }

echo "== 1. serie instance:node_cpu:ratio por no (espera a regra rodar)"
P=$(kubectl -n monitoring get svc prom-kube-prometheus-stack-prometheus -o jsonpath='{.spec.clusterIP}')
for i in $(seq 20); do
  R=$(curl -s "http://$P:9090/api/v1/query" --data-urlencode 'query=instance:node_cpu:ratio{instance=~"pfg-.*"}')
  echo "$R" | grep -q pfg-aws && break; sleep 15
done
echo "$R" | python3 -c "import json,sys; [print('  ',r['metric']['instance'],round(float(r['value'][1]),3)) for r in json.load(sys.stdin)['data']['result']]"

echo "== 2. pod de teste com schedulerName pfg-tlp, ate a pontuacao usar a metrica"
# O load-watcher coleta ao subir e depois a cada minuto. Se a regra acima e nova, a primeira coleta
# vem vazia e o plugin pontua todos os nos com o minimo (25/11). Espera ate ele achar a metrica.
OK=0
for i in $(seq 8); do
  kubectl delete pod tlp-teste --ignore-not-found >/dev/null
  kubectl run tlp-teste --image=registry.k8s.io/pause:3.10 --restart=Never \
    --overrides='{"spec":{"schedulerName":"pfg-tlp","containers":[{"name":"p","image":"registry.k8s.io/pause:3.10","resources":{"requests":{"cpu":"100m"}}}]}}' >/dev/null
  kubectl wait --for=condition=PodScheduled pod/tlp-teste --timeout=60s >/dev/null
  sleep 3
  L=$(kubectl -n kube-system logs deploy/pfg-tlp-scheduler --since=20s)
  if echo "$L" | grep -q cpuUtilMillis && ! echo "$L" | grep -q "Unable to find metrics"; then OK=1; break; fi
  echo "   tentativa $i: ainda sem metrica"; sleep 30
done
kubectl get pod tlp-teste -o wide --no-headers | cut -c1-90
echo "$L" | grep -E "cpuUtilMillis|core for host" | sed 's/.*nodeName=/   /' | head -8
kubectl delete pod tlp-teste --wait=false >/dev/null
[ $OK = 1 ] || { echo "== o TargetLoadPacking nao recebeu metrica; perfil pfg-tlp inutilizavel"; exit 1; }
echo "== pfg-tlp pronto"
