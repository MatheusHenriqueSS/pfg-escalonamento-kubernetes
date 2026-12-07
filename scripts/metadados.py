# Metadados de uma rodada do TC-1 (conserto 8): colocacao, throttling, PSI e steal.
# Roda no pfg1 logo depois do piloto. Consulta o Prometheus na janela [INI, FIM] da rodada.
# Uso: PROM=<ip> TAG=<tag> INI=<epoch> FIM=<epoch> python3 metadados.py > <tag>.meta.json
import json, os, subprocess, urllib.parse, urllib.request

P, TAG = os.environ["PROM"], os.environ["TAG"]
INI, FIM = int(os.environ["INI"]), int(os.environ["FIM"])
DUR = max(FIM - INI, 60)

def q(expr):
    """Media de cada serie na janela da rodada: avalia a expressao no instante FIM sobre [DUR]s."""
    url = f"http://{P}:9090/api/v1/query?" + urllib.parse.urlencode({"query": expr, "time": FIM})
    return json.load(urllib.request.urlopen(url, timeout=15))["data"]["result"]

def kubectl(*a):
    r = subprocess.run(["kubectl", *a, "-o", "json"], capture_output=True, text=True)
    return json.loads(r.stdout) if r.returncode == 0 else {"items": []}

nos = kubectl("get", "nodes")["items"]
ip2n = {next(a["address"] for a in n["status"]["addresses"] if a["type"] == "InternalIP"): n["metadata"]["name"] for n in nos}
no_de = lambda m: m.get("node") or ip2n.get(m.get("instance", "").split(":")[0], m.get("instance", "?"))
serie = lambda res, chave: {chave(r["metric"]): round(float(r["value"][1]), 5) for r in res}

meta = {
    "tag": TAG, "ini": INI, "fim": FIM,
    # onde cada pod estava no fim da rodada (online) e onde os executores rodaram
    "colocacao_online": {p["metadata"]["labels"].get("app", p["metadata"]["name"]): p["spec"].get("nodeName")
                         for p in kubectl("-n", "boutique", "get", "pods")["items"]},
    "requisicoes_online_cpu": {p["metadata"]["labels"].get("app", "?"):
                               p["spec"]["containers"][0].get("resources", {}).get("requests", {}).get("cpu")
                               for p in kubectl("-n", "boutique", "get", "pods")["items"]},
    "reinicios_online": sum(c.get("restartCount", 0) for p in kubectl("-n", "boutique", "get", "pods")["items"]
                            for c in p["status"].get("containerStatuses", [])),
    "alocavel_cpu": {n["metadata"]["name"]: n["status"]["allocatable"]["cpu"] for n in nos},
    # uso de CPU por no e fracao de tempo em irq/softirq e steal
    "cpu_no": serie(q(f'sum by (instance) (rate(node_cpu_seconds_total{{mode!="idle"}}[{DUR}s]))'), no_de),
    "steal_no": serie(q(f'sum by (instance) (rate(node_cpu_seconds_total{{mode="steal"}}[{DUR}s]))'), no_de),
    # PSI: fracao do tempo com alguma tarefa esperando CPU (node-exporter, coletor pressure)
    "psi_cpu_no": serie(q(f'rate(node_pressure_cpu_waiting_seconds_total[{DUR}s])'), no_de),
    # throttling: fracao dos periodos CFS estrangulados, por pod (so tem limite o lote)
    "throttling_pod": serie(q(
        f'sum by (namespace, pod) (rate(container_cpu_cfs_throttled_periods_total{{container!=""}}[{DUR}s])) / '
        f'sum by (namespace, pod) (rate(container_cpu_cfs_periods_total{{container!=""}}[{DUR}s]))'),
        lambda m: f'{m.get("namespace")}/{m.get("pod")}'),
    # memoria (A23): pico do working set por servico na janela, e limite declarado
    "memoria_pico_mib_servico": {k: round(v / 2**20, 1) for k, v in serie(q(
        f'max by (pod) (max_over_time(container_memory_working_set_bytes{{namespace="boutique",container!=""}}[{DUR}s]))'),
        lambda m: m.get("pod", "?").rsplit("-", 2)[0]).items()},
    "memoria_limite_servico": {p["metadata"]["labels"].get("app", "?"):
                               p["spec"]["containers"][0].get("resources", {}).get("limits", {}).get("memory")
                               for p in kubectl("-n", "boutique", "get", "pods")["items"]},
    "memoria_livre_mib_no": {k: round(v / 2**20) for k, v in serie(q(
        f'min_over_time(node_memory_MemAvailable_bytes[{DUR}s])'), no_de).items()},
    # motivo do ultimo termino de cada container que reiniciou (OOMKilled, Error...)
    "reinicios_motivo": {p["metadata"]["labels"].get("app", "?"):
                         {"n": c.get("restartCount", 0),
                          "motivo": c.get("lastState", {}).get("terminated", {}).get("reason"),
                          "quando": c.get("lastState", {}).get("terminated", {}).get("finishedAt")}
                         for p in kubectl("-n", "boutique", "get", "pods")["items"]
                         for c in p["status"].get("containerStatuses", []) if c.get("restartCount", 0) > 0},
    # uso de CPU por servico do online
    "cpu_servico": serie(q(
        f'sum by (pod) (rate(container_cpu_usage_seconds_total{{namespace="boutique",container!=""}}[{DUR}s]))'),
        lambda m: m.get("pod", "?").rsplit("-", 2)[0]),
}
print(json.dumps(meta, indent=1, ensure_ascii=False))
