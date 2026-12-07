# Amostrador usado pelo piloto-tc1.sh. Reescrito em 11/11/2026 para o cluster da AWS:
# o original so existia em /tmp no pfg1 do IC e nao estava no pacote.
#
# Enquanto o k6 roda, a cada 10 s grava:
#   /tmp/$TAG.nodes  "epoch 1=<cpu> 2=<cpu> ... 5=<cpu>"  uso de CPU por no (nucleos, rate de 30 s)
#   /tmp/$TAG.execs  um nome de no por linha, para cada executor do Spark em execucao
# O numero do no e o ultimo digito do nome (pfg-aws-3 -> 3), como no formato do IC.
# Variaveis: PROM (IP do Prometheus), TAG (rotulo pfg-tag da rodada).
import json, os, re, subprocess, time, urllib.parse, urllib.request

PROM, TAG = os.environ["PROM"], os.environ["TAG"]
PERIODO, LIMITE_S = 10, 1200          # para sozinho em 20 min se o k6 nunca aparecer/sumir
QUERY = 'sum by (instance) (rate(node_cpu_seconds_total{mode!="idle"}[30s]))'

def kubectl_json(*args):
    out = subprocess.run(["kubectl", *args, "-o", "json"], capture_output=True, text=True)
    return json.loads(out.stdout) if out.returncode == 0 and out.stdout else {"items": []}

def ip_para_numero():
    m = {}
    for n in kubectl_json("get", "nodes")["items"]:
        ip = next(a["address"] for a in n["status"]["addresses"] if a["type"] == "InternalIP")
        m[ip] = re.search(r"(\d+)$", n["metadata"]["name"]).group(1)
    return m

def k6_rodando():
    return subprocess.run(["pgrep", "-x", "k6"], capture_output=True).returncode == 0

mapa, inicio = ip_para_numero(), time.time()
while time.time() - inicio < 30 and not k6_rodando():   # o piloto sobe o k6 logo antes
    time.sleep(1)

with open(f"/tmp/{TAG}.nodes", "a") as fn, open(f"/tmp/{TAG}.execs", "a") as fe:
    while k6_rodando() and time.time() - inicio < LIMITE_S:
        agora = int(time.time())
        try:
            url = f"http://{PROM}:9090/api/v1/query?" + urllib.parse.urlencode({"query": QUERY})
            res = json.load(urllib.request.urlopen(url, timeout=5))["data"]["result"]
            uso = {mapa.get(r["metric"]["instance"].split(":")[0], "?"): float(r["value"][1]) for r in res}
            fn.write(str(agora) + " " + " ".join(f"{k}={v:.2f}" for k, v in sorted(uso.items())) + "\n")
        except Exception as e:
            fn.write(f"# {agora} erro prometheus: {e}\n")
        for p in kubectl_json("-n", "spark", "get", "pods", "-l", f"pfg-tag={TAG}")["items"]:
            if "exec" in p["metadata"]["name"] and p["status"].get("phase") == "Running":
                fe.write(p["spec"].get("nodeName", "?") + "\n")
        fn.flush(); fe.flush()
        time.sleep(PERIODO)
