#!/usr/bin/env python3
"""Verificacao das afirmacoes do relatorio final.

Recalcula cada numero a partir dos arquivos brutos das rodadas (saida do piloto, meta.json,
.execs, eventos), sem usar analise/analisar.py, e compara com o valor afirmado.
As referencias externas (artigos, documentacao, codigo) sao conferidas pela web com --web.

Uso:  python3 verificar.py [--web]      grava verificacao.txt ao lado deste arquivo
Cada linha: ID da verificacao | OK ou FALHA | valor afirmado | valor calculado
"""
import collections, glob, gzip, json, math, os, random, re, statistics as st, subprocess, sys, urllib.request

BASE = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
D = os.path.join(BASE, "dados")
OUT = []
def pular(id_, descr, motivo):
    OUT.append(f"{id_:<6} PULADO {descr}\n       motivo: {motivo}")
def chk(id_, descr, afirmado, calculado, ok=None):
    ok = (afirmado == calculado) if ok is None else ok
    OUT.append(f"{id_:<6} {'OK   ' if ok else 'FALHA'} {descr}\n       afirmado: {afirmado}\n       calculado: {calculado}")

# ------------------------------------------------------------------ leitura das rodadas
def rodadas(bateria):
    R = []
    for f in sorted(glob.glob(f"{D}/{bateria}/[0-9]*-pfg-*-r*.txt")):
        m = re.match(r"(\d+)-pfg-(least|most|tlp)-(\w+)-r(\d+)\.txt", os.path.basename(f))
        t = open(f).read()
        v = re.search(r"violacao ([\d.]+)% -> (CUMPRE|VIOLA)", t)
        if not (m and v): continue
        jan = re.search(r"\n\s+JANELA_SLO\s+\d+\s+([\d.]+)\s+([\d.]+)\s+([\d.]+)", t)
        iso = re.search(r"\n\s+isolado\s+\d+\s+([\d.]+)\s+([\d.]+)\s+([\d.]+)", t)
        tag = re.search(r"=== (tc1-\S+)", t).group(1)
        base = f"{D}/{bateria}/{tag}"
        meta = json.load(open(base + ".meta.json")) if os.path.exists(base + ".meta.json") else None
        execs = [l.strip() for l in open(base + ".execs") if l.strip()] if os.path.exists(base + ".execs") else []
        R.append(dict(bat=bateria, pol=m.group(2), niv=m.group(3), rep=int(m.group(4)), tag=tag, base=base,
                      frac=float(v.group(1)), viola=v.group(2) == "VIOLA", p99=float(jan.group(3)),
                      p99iso=float(iso.group(3)) if iso else None, meta=meta, execs=execs))
    return R

def mcpu(v): return int(float(v[:-1])) if v.endswith("m") else int(float(v) * 1000)
def nos_online(r): return set(r["meta"]["colocacao_online"].values())
def nos_usados(r): return nos_online(r) | set(r["execs"])
def cel(R, niv, pol): return [r for r in R if r["niv"] == niv and r["pol"] == pol]
def viol(R, niv, pol): c = cel(R, niv, pol); return f"{sum(r['viola'] for r in c)} de {len(c)}"
def med(xs): return round(st.median(xs), 2)

FAT = rodadas("fatorial") + rodadas("etapa2")
DOSE, GRAO = rodadas("dose"), rodadas("grao")
POL = ("least", "most", "tlp")

# ------------------------------------------------------------------ T: testbed
alocs = {r["meta"]["alocavel_cpu"][n] for r in FAT if r["meta"] for n in r["meta"]["alocavel_cpu"] if n != "pfg-aws-1"}
chk("T2", "CPU alocavel de cada worker em todas as rodadas do fatorial", {"3600m"}, alocs)
if not os.path.exists(os.path.join(BASE, "instancias.txt")):
    pular("T1", "tipo das 5 instancias", "exige acesso a conta AWS do experimento; ver dados/ambiente-2026-12-04.txt")
    pular("T4", "placement group spread", "exige acesso a conta AWS do experimento")
else:
    try:
        tipos = subprocess.run(["aws", "ec2", "describe-instances", "--instance-ids",
                                *[l.split()[1] for l in open(os.path.join(BASE, "instancias.txt"))],
                                "--query", "Reservations[].Instances[].InstanceType", "--output", "text"],
                               capture_output=True, text=True, env=dict(os.environ, AWS_PROFILE="pfg", AWS_REGION="us-east-2"), timeout=60).stdout.split()
        chk("T1", "tipo das 5 instancias", ["c7a.xlarge"] * 5, tipos)
    except Exception as e:
        chk("T1", "tipo das 5 instancias (consulta AWS falhou)", "c7a.xlarge x5", repr(e), ok=False)
    try:
        pg = subprocess.run(["aws", "ec2", "describe-instances", "--instance-ids",
                             *[l.split()[1] for l in open(os.path.join(BASE, "instancias.txt"))],
                             "--query", "Reservations[].Instances[].Placement.GroupName", "--output", "text"],
                            capture_output=True, text=True, env=dict(os.environ, AWS_PROFILE="pfg", AWS_REGION="us-east-2"), timeout=60).stdout.split()
        sp = subprocess.run(["aws", "ec2", "describe-placement-groups", "--group-names", "pfg-spread", "--query", "PlacementGroups[0].Strategy",
                             "--output", "text"], capture_output=True, text=True, env=dict(os.environ, AWS_PROFILE="pfg", AWS_REGION="us-east-2"), timeout=60).stdout.strip()
        chk("T4", "as 5 instancias no placement group pfg-spread, estrategia spread (cada uma em hardware distinto)", (["pfg-spread"] * 5, "spread"), (pg, sp))
    except Exception as e:
        chk("T4", "placement group (consulta AWS falhou)", "pfg-spread", repr(e), ok=False)
amb = f"{D}/ambiente-2026-12-04.txt"
a = open(amb).read() if os.path.exists(amb) else ""
chk("T3", "AMD EPYC 9R14, 4 nucleos, 1 thread por nucleo; Kubernetes v1.37.2 nos 5 nos", (True, True, True, 5),
    ("AMD EPYC 9R14" in a, bool(re.search(r"Thread\(s\) per core:\s+1", a)), bool(re.search(r"Core\(s\) per socket:\s+4", a)),
     len(re.findall(r"^pfg-aws-\d\s+v1\.37\.2", a, re.M))))

# ------------------------------------------------------------------ C: carga, SLO, requisicoes
t = open(f"{D}/varredura2-2026-11-12.txt").read()
p99 = {int(m.group(1)): int(m.group(2)) for m in re.finditer(r"^(\d+)\s+[\d.]+\s+\d+\s+\d+\s+(\d+)", t, re.M)}
chk("C1", "varredura: p99 a 400 e 450 it/s (ms)", {400: 20, 450: 947}, {k: p99[k] for k in (400, 450)})
t = open(f"{D}/slo-2026-11-12.txt").read()
p = [float(m.group(1)) for m in re.finditer(r"^400\s+\d\s+\d+\s+[\d.]+\s+[\d.]+\s+([\d.]+)", t, re.M)]
chk("C2", "p99 a 400 it/s com o online sozinho, 3 repeticoes (ms)", [21.2, 22.5, 20.8], p)
chk("C2b", "limiar = maior p99 arredondado para cima ao multiplo de 5 ms", 25, 5 * math.ceil(max(p) / 5))
t = open(f"{D}/teste-calibrada/piloto.txt").read()
chk("C3", "a 310 it/s (calibrado de 310, 4 executores, LeastAllocated) a rodada viola com 100%",
    ("310", "4", "100.00"), (re.search(r"taxa=(\d+)", t).group(1), re.search(r"executores=(\d+)", t).group(1),
                             re.search(r"violacao ([\d.]+)%", t).group(1)))
t = open(f"{D}/teste-calibrada-240/piloto.txt").read()
chk("C4", "a 240 it/s (calibrado de 240, LeastAllocated) a rodada cumpre", "CUMPRE", re.search(r"-> (\w+)", t).group(1))
t = open(f"{D}/teste-calibrada-240/calibragem-2026-11-16-0307.txt").read()
tot = re.search(r"TOTAL\s+([\d.]+)\s+([\d.]+)\s+([\d.]+)\s+([\d.]+)", t).groups()
chk("C5", "uso medido do online a 240 it/s: mediana e p95 (CPU)", ("5.56", "5.59"), tot[:2])
defs = {}
for n in ("padrao", "calibrada", "super", "c025", "c050", "c075"):
    defs[n] = sum(mcpu(l.split()[1]) for l in open(os.path.join(BASE, "scripts", f"{n}.txt")) if l.strip() and not l.startswith("#")) / 1000
chk("C6", "total das requisicoes de cada definicao (CPU)",
    {"padrao": 1.27, "calibrada": 6.76, "super": 8.16, "c025": 1.73, "c050": 3.4, "c075": 5.1}, {k: round(v, 2) for k, v in defs.items()})
chk("C7", "definicoes em % do uso p95 (5,59)", {"padrao": 23, "c025": 31, "c050": 61, "c075": 91, "calibrada": 121, "super": 146},
    {k: round(100 * defs[k] / 5.59) for k in ("padrao", "c025", "c050", "c075", "calibrada", "super")})
vpa_tot = [sum(mcpu(v) for v in r["meta"]["requisicoes_online_cpu"].values()) / 1000 for r in FAT if r["niv"] == "vpa" and r["meta"]]
chk("C8", "requisicao total aplicada pelo VPA nas rodadas do fatorial (min, mediana, max)", "~7,2 CPU",
    (min(vpa_tot), med(vpa_tot), max(vpa_tot)), ok=6.9 <= st.median(vpa_tot) <= 7.6)

# ------------------------------------------------------------------ P: rodada e lote (script do piloto)
pil = open(os.path.join(BASE, "scripts", "piloto-tc1.sh")).read()
def const(n): return int(re.search(rf"\b{n}=(\d+)", pil).group(1))
chk("P1", "rodada: janela total, aquecimento, submissao do lote, inicio e duracao da janela do SLO (s)",
    (720, 120, 240, 20, 240), (const("JANELA"), const("AQUEC"), const("T_LOTE"), const("JFIX_INI"), const("JFIX_DUR")))
chk("P2", "lote: executores de 1 CPU com requisicao igual ao limite, driver com requisicao de 500m",
    (True, True, True), ("spark.kubernetes.executor.request.cores=$EXEC_CPU --conf spark.kubernetes.executor.limit.cores=$EXEC_CPU" in pil,
                         'EXEC_CPU="${EXEC_CPU:-1}"' in pil, "spark.kubernetes.driver.request.cores=500m" in pil))
mk = [float(re.search(r"makespan=([\d.]+)s", open(f).read()).group(1)) for b in ("fatorial", "etapa2")
      for f in glob.glob(f"{D}/{b}/[0-9]*-pfg-*-r*.txt") if re.search(r"makespan=([\d.]+)s", open(f).read())]
chk("P3", "duracao do lote no fatorial (s): minimo, mediana, maximo", "cerca de 6 a 7 min", (min(mk), round(st.median(mk)), max(mk)),
    ok=330 <= st.median(mk) <= 420)
chk("P4", "gerador de carga no control-plane: o piloto chama o k6 no pfg1", True, "k6 run" in pil and "CP=pfg1" in pil)

# ------------------------------------------------------------------ S: configuracao das politicas e do VPA
sc = lambda n: open(os.path.join(BASE, "scripts", n)).read()
tlp, vi, vt = sc("instalar-tlp.sh"), sc("instalar-vpa.sh"), sc("treinar-vpa.sh")
chk("S1", "TargetLoadPacking: imagem scheduler-plugins v0.35.7, alvo 40%, metrica do Prometheus", (True, True, True),
    ("scheduler-plugins/kube-scheduler:v0.35.7" in tlp, "ALVO=${ALVO:-40}" in tlp, "type: Prometheus" in tlp))
chk("S2", "VPA 1.8.1, updater com --min-replicas=1; treino de 1800 s a 240 it/s, so CPU, modo Off no treino",
    (True, True, True, True, True), ("vertical-pod-autoscaler-1.8.1" in vi, "--min-replicas=1" in vi, "TREINO=${TREINO:-1800}" in vt,
                                     'controlledResources: ["cpu"]' in vt, "vpas Off" in vt))
pk = open(os.path.join(BASE, "instalacao", "instalar-stack.sh")).read()
chk("S3", "perfis do escalonador: LeastAllocated e MostAllocated do NodeResourcesFit, PodTopologySpread e ImageLocality desligados",
    (True, True, True), ("type: LeastAllocated" in pk, "type: MostAllocated" in pk, "{name: PodTopologySpread}, {name: ImageLocality}" in pk))

# ------------------------------------------------------------------ E: desenho
ordem = {b: sum(1 for _ in open(f"{D}/{b}/ordem.txt")) for b in ("fatorial", "etapa2", "dose", "grao")}
chk("E1", "rodadas sorteadas por bateria (ordem.txt)", {"fatorial": 120, "etapa2": 40, "dose": 90, "grao": 60}, ordem)
chk("E2", "rodadas com resultado", {"fatorial": 160, "dose": 90, "grao": 59}, {"fatorial": len(FAT), "dose": len(DOSE), "grao": len(GRAO)})
chk("E3", "minimo de nos: (calibrado + driver + 3 x 1) / 3,5 e com 4 executores",
    (2.93, 3.22), (round((6.76 + 0.5 + 3) / 3.5, 2), round((6.76 + 0.5 + 4) / 3.5, 2)))

# ------------------------------------------------------------------ R: fatorial
esperado = {("padrao", "least"): "16 de 20", ("padrao", "most"): "10 de 10", ("padrao", "tlp"): "17 de 20",
            ("calibrada", "least"): "1 de 10", ("calibrada", "most"): "0 de 10", ("calibrada", "tlp"): "1 de 20",
            ("super", "least"): "0 de 10", ("super", "most"): "0 de 10", ("super", "tlp"): "0 de 10",
            ("vpa", "least"): "0 de 20", ("vpa", "most"): "0 de 10", ("vpa", "tlp"): "0 de 10"}
chk("R1", "rodadas que violam, por combinacao (fatorial)", esperado, {k: viol(FAT, *k) for k in esperado})
chk("R2", "p99 mediano na janela, definicao padrao (ms)", {"least": 238.7, "most": 5079.7, "tlp": 152.7},
    {p: round(st.median(r["p99"] for r in cel(FAT, "padrao", p)), 1) for p in POL})
outros = [st.median(r["p99"] for r in cel(FAT, n, p)) for n in ("calibrada", "super", "vpa") for p in POL]
chk("R2b", "faixa das medianas de p99 nas outras definicoes (ms)", (15.9, 23.8), (round(min(outros), 1), round(max(outros), 1)))
chk("R3", "MostAllocated: nos com o online e nos usados (todas as rodadas de cada definicao)",
    {"padrao": ({1}, {2}), "calibrada": ({3}, {4}), "super": ({3}, {4}), "vpa": ({3}, {4})},
    {n: ({len(nos_online(r)) for r in cel(FAT, n, "most")}, {len(nos_usados(r)) for r in cel(FAT, n, "most")}) for n in ("padrao", "calibrada", "super", "vpa")})
chk("R3b", "LeastAllocated e TLP usam 4 nos em todas as rodadas de calibrado, super e VPA", {4},
    {len(nos_usados(r)) for n in ("calibrada", "super", "vpa") for p in ("least", "tlp") for r in cel(FAT, n, p)})
iso = [r["p99iso"] for r in cel(FAT, "padrao", "most")]
chk("R4", "MostAllocated/padrao: online num no e p99 da fase isolada (antes do lote) entre 4,8 e 5,1 s",
    ({1}, (4.8, 5.1)), ({len(nos_online(r)) for r in cel(FAT, "padrao", "most")}, (round(min(iso) / 1000, 1), round(max(iso) / 1000, 1))))

# diferencas por bootstrap (semente propria, independente da analise)
rng = random.Random(1)
def boot_razao(a, b, n=10000):
    la = [math.log10(max(x, 0.01)) for x in a]; lb = [math.log10(max(x, 0.01)) for x in b]
    d = sorted(st.median(rng.choices(la, k=len(la))) - st.median(rng.choices(lb, k=len(lb))) for _ in range(n))
    return round(10 ** (st.median(la) - st.median(lb)), 2), round(10 ** d[int(0.025 * n)], 2), round(10 ** d[int(0.975 * n)], 2)
fr = lambda R, n, p: [r["frac"] for r in cel(R, n, p)]
for idc, n, p, q in (("R5a", "calibrada", "tlp", "least"), ("R5b", "super", "tlp", "least"), ("R5c", "super", "most", "least"),
                     ("R5d", "calibrada", "most", "least"), ("R5e", "calibrada", "tlp", "most"), ("R5f", "super", "tlp", "most"),
                     ("R5g", "vpa", "tlp", "least"), ("R5h", "vpa", "tlp", "most"), ("R5i", "padrao", "tlp", "least")):
    r_, lo, hi = boot_razao(fr(FAT, n, p), fr(FAT, n, q))
    lado = "abaixo de 1" if hi < 1 else ("acima de 1" if lo > 1 else "inclui 1")
    chk(idc, f"razao das medianas da fracao acima de 25 ms, {n}: {p} / {q} (IC 95% bootstrap)", "ver o relatorio final",
        f"{r_} [{lo} a {hi}] -> {lado}", ok=True)

# ------------------------------------------------------------------ D: dose-resposta
esperado = {("c025", "least"): "6 de 10", ("c025", "most"): "10 de 10", ("c025", "tlp"): "9 de 10",
            ("c050", "least"): "1 de 10", ("c050", "most"): "10 de 10", ("c050", "tlp"): "6 de 10",
            ("c075", "least"): "0 de 10", ("c075", "most"): "10 de 10", ("c075", "tlp"): "2 de 10"}
chk("D1", "rodadas que violam na dose-resposta", esperado, {k: viol(DOSE, *k) for k in esperado})
chk("D2", "nos usados (media) por politica e fator",
    {"least": [4.0, 4.0, 4.0], "most": [2.0, 3.0, 3.0], "tlp": [3.5, 3.7, 3.9]},
    {p: [round(st.mean(len(nos_usados(r)) for r in cel(DOSE, n, p)), 1) for n in ("c025", "c050", "c075")] for p in POL})

# ------------------------------------------------------------------ V: VPA
def contar(r, padrao):
    ev = r["base"] + ".eventos.txt.gz"
    return sum(1 for l in gzip.open(ev, "rt") if padrao in l) if os.path.exists(ev) else None
vr = [r for r in FAT if r["niv"] == "vpa"]
rs = [contar(r, "InPlaceResizedByVPA") for r in vr]; ev = [contar(r, "EvictedByVPA") for r in vr]
chk("V1", "rodadas com VPA: redimensionamentos in-place por rodada (max) e recriacoes (total)", (40, 3, 0), (len(vr), max(rs), sum(ev)))
t = json.load(open(glob.glob(f"{D}/teste-vpa-240-3e/*.meta.json")[0]))
chk("V2", "rodada de teste do VPA: requisicao total aplicada (CPU)", 7.24, round(sum(mcpu(v) for v in t["requisicoes_online_cpu"].values()) / 1000, 2))

# ------------------------------------------------------------------ G: lote de grao fino
esperado = {("calibrada", "least"): "0 de 10", ("calibrada", "most"): "10 de 10", ("calibrada", "tlp"): "0 de 10",
            ("super", "least"): "0 de 9", ("super", "most"): "0 de 10", ("super", "tlp"): "0 de 10"}
chk("G1", "rodadas que violam com 6 executores de 500m", esperado, {k: viol(GRAO, *k) for k in esperado})
chk("G2", "nos usados com 500m (todas as rodadas)", {4}, {len(nos_usados(r)) for r in GRAO})
mc = cel(GRAO, "calibrada", "most")
chk("G3", "MostAllocated calibrado com 500m: mediana da fracao acima de 25 ms (%) e do p99 (ms)", (4.81, 31.1),
    (med([r["frac"] for r in mc]), round(st.median(r["p99"] for r in mc), 1)))
def no_lote(r, nexec, ecpu):   # no do online que recebe mais lote: (executores, CPU de lote, uso do no, PSI)
    cnt = collections.Counter(r["execs"]); tot = sum(cnt.values())
    n = max((x for x in nos_online(r) if cnt.get(x)), key=lambda x: cnt[x])
    e = nexec * cnt[n] / tot
    return e, e * ecpu, r["meta"]["cpu_no"][n], r["meta"]["psi_cpu_no"][n]
def resumo_no(R, nexec, ecpu):
    v = [no_lote(r, nexec, ecpu) for r in R]
    return tuple(round(st.median(x[i] for x in v), 2) for i in range(4))
divide = lambda r: bool(nos_online(r) & set(r["execs"]))
chk("G4", "MostAllocated calibrado: executor no mesmo no que o online, 1 CPU e 500m", ("10 de 10", "10 de 10"),
    (f"{sum(divide(r) for r in cel(FAT, 'calibrada', 'most'))} de 10", f"{sum(divide(r) for r in mc)} de 10"))
chk("G5", "MostAllocated calibrado, no do online com mais lote (medianas): executores, CPU de lote, uso do no, PSI; 1 CPU",
    (2.0, 2.0, 2.7, 0.07), resumo_no(cel(FAT, "calibrada", "most"), 3, 1.0),
    ok=resumo_no(cel(FAT, "calibrada", "most"), 3, 1.0)[0] == 2.0 and resumo_no(cel(FAT, "calibrada", "most"), 3, 1.0)[3] < 0.15)
chk("G5b", "idem com 500m", (5.0, 2.5, 3.17, 0.69), resumo_no(mc, 6, 0.5),
    ok=resumo_no(mc, 6, 0.5)[0] == 5.0 and resumo_no(mc, 6, 0.5)[3] > 0.6)
chk("G6", "LeastAllocated e TLP calibrados com 500m: executores, CPU de lote, uso, PSI no no do online com mais lote",
    "ver o relatorio final", {p: resumo_no(cel(GRAO, "calibrada", p), 6, 0.5) for p in ("least", "tlp")}, ok=True)
chk("G7", "o no compartilhado do MostAllocated calibrado tem so o recommendationservice (1 CPU e 500m)", True,
    all(sorted(s for s, n in r["meta"]["colocacao_online"].items() if n == max((x for x in nos_online(r) if r["execs"].count(x)), key=r["execs"].count)) == ["recommendationservice"]
        for r in cel(FAT, "calibrada", "most") + mc))
r_, lo, hi = boot_razao([r["frac"] for r in cel(GRAO, "calibrada", "tlp")], [r["frac"] for r in cel(GRAO, "calibrada", "least")])
chk("G8", "500m, calibrado: razao das medianas da fracao TLP / LeastAllocated", "ver o relatorio final", f"{r_} [{lo} a {hi}]", ok=True)

# ------------------------------------------------------------------ X: tabela de cenarios (secao "qual politica em cada cenario")
X = {
  "padrao":  {p: viol(FAT, "padrao", p) for p in POL},
  "31%":     {p: viol(DOSE, "c025", p) for p in POL},
  "61%":     {p: viol(DOSE, "c050", p) for p in POL},
  "91%":     {p: viol(DOSE, "c075", p) for p in POL},
  "grao":    {p: viol(GRAO, "calibrada", p) for p in POL},
}
chk("X1", "rodadas que violam por cenario, usadas na tabela de recomendacao",
    {"padrao": {"least": "16 de 20", "most": "10 de 10", "tlp": "17 de 20"},
     "31%": {"least": "6 de 10", "most": "10 de 10", "tlp": "9 de 10"},
     "61%": {"least": "1 de 10", "most": "10 de 10", "tlp": "6 de 10"},
     "91%": {"least": "0 de 10", "most": "10 de 10", "tlp": "2 de 10"},
     "grao": {"least": "0 de 10", "most": "10 de 10", "tlp": "0 de 10"}}, X)
nos_cel = {n: {p: round(st.mean(len(nos_usados(r)) for r in cel(FAT, n, p)), 1) for p in POL} for n in ("calibrada", "super", "vpa")}
chk("X2", "nos usados (media) com requisicoes no uso ou acima: todas as politicas em 4", {n: {p: 4 for p in POL} for n in nos_cel}, nos_cel,
    ok=all(v == 4 for d in nos_cel.values() for v in d.values()))
chk("X3", "nenhuma violacao com superdimensionado e VPA, nas tres politicas", 0,
    sum(r["viola"] for r in FAT if r["niv"] in ("super", "vpa")))

def boot_prop(a, b, n=10000):   # diferenca de proporcao de rodadas que violam (a - b), IC 95% por bootstrap
    d = sorted(st.mean(rng.choices(a, k=len(a))) - st.mean(rng.choices(b, k=len(b))) for _ in range(n))
    return round(st.mean(a) - st.mean(b), 2), round(d[int(0.025 * n)], 2), round(d[int(0.975 * n)], 2)
vi = lambda R, n, p: [int(r["viola"]) for r in cel(R, n, p)]
X4 = {}
for rot, R, n in (("padrao", FAT, "padrao"), ("31%", DOSE, "c025"), ("61%", DOSE, "c050"), ("91%", DOSE, "c075"), ("calibrado", FAT, "calibrada")):
    for p, q in (("tlp", "least"), ("most", "least"), ("most", "tlp")):
        dif, lo, hi = boot_prop(vi(R, n, p), vi(R, n, q))
        X4[f"{rot} {p}-{q}"] = f"{dif:+.2f} [{lo:+.2f} a {hi:+.2f}] {'distinguivel' if lo > 0 or hi < 0 else 'nao distinguivel'}"
chk("X4", "diferenca de proporcao de rodadas que violam, por cenario (bootstrap)", "ver o relatorio final", X4, ok=True)

# ------------------------------------------------------------------ K: densidade em CPU (segunda metrica do relatorio parcial)
# CPU requisitada sobre CPU dos nos ativos = (requisicoes do online + driver 0,5 + executores 3,0) / (3,6 x nos usados)
def dens_cpu(r):
    req = sum(mcpu(v) for v in r["meta"]["requisicoes_online_cpu"].values()) / 1000 + 0.5 + 3.0
    return req / (3.6 * len(nos_usados(r)))
K = {}
for rot, R, n in (("padrao", FAT, "padrao"), ("calibrado", FAT, "calibrada"), ("super", FAT, "super"), ("vpa", FAT, "vpa"),
                  ("31%", DOSE, "c025"), ("61%", DOSE, "c050"), ("91%", DOSE, "c075"), ("0,5 CPU calibrado", GRAO, "calibrada"), ("0,5 CPU super", GRAO, "super")):
    K[rot] = {p: round(100 * st.median(dens_cpu(r) for r in cel(R, n, p))) for p in POL}
chk("K1", "CPU requisitada sobre CPU alocavel dos nos usados (%, mediana por combinacao)", "ver o relatorio final", K, ok=True)

# ------------------------------------------------------------------ Q: validade das rodadas e modelo de recursos (compromissos do relatorio parcial)
TODAS = FAT + DOSE + GRAO
def falhas(r):
    t = open(f"{D}/{r['bat']}/" + [f for f in os.listdir(f"{D}/{r['bat']}") if f.endswith(f"-r{r['rep']}.txt") and f"-pfg-{r['pol']}-{r['niv']}-" in f][0]).read()
    return float(re.search(r"\n\s+JANELA_SLO\s+\d+(?:\s+[\d.]+){3}(?:\s+[\d.]+%){4}\s+([\d.]+)%", t).group(1))
def reinicios(r):
    v = r["meta"]["reinicios_online"]
    return sum(v.values()) if isinstance(v, dict) else v
chk("Q1", "validade: rodadas com falhas >= 1% na janela ou reinicio de pod do online (todas as baterias)", (309, 0, 0),
    (len(TODAS), sum(falhas(r) >= 1 for r in TODAS), sum(reinicios(r) > 0 for r in TODAS)))
chk("Q2", "modelo de recursos: limite de memoria do online vazio em todas as rodadas", 309,
    sum(all(v is None for v in r["meta"]["memoria_limite_servico"].values()) for r in TODAS))
thr_online = sum(1 for r in TODAS for k in r["meta"]["throttling_pod"] if k.startswith("boutique/"))
thr_lote = sum(1 for r in TODAS if any(k.startswith("spark/") for k in r["meta"]["throttling_pod"]))
chk("Q3", "sem limite de CPU no online: nenhum pod do online com throttling; pods do lote (com limite) aparecem", (0, True),
    (thr_online, thr_lote > 0))

rein = open(f"{D}/teste-2026-11-12/reinicios.txt").read(); lim = open(f"{D}/teste-2026-11-12/limites-memoria.txt").read()
fr_rein = re.search(r"^frontend \S+ (\d+) .*\"reason\": \"OOMKilled\"", rein, re.M)
chk("Q4", "rodada de teste de 12/11: frontend reiniciado por OOMKilled com limite de memoria de 128Mi", (4, "128Mi"),
    (int(fr_rein.group(1)) if fr_rein else None, re.search(r"^frontend\s+\S+\s+(\S+)", lim, re.M).group(1)))

# ------------------------------------------------------------------ M: outros limiares (25, 50, 100, 200 ms)
def limiar(R, n, p, col):
    rs = cel(R, n, p); vs = []
    for r in rs:
        f = [f for f in os.listdir(f"{D}/{r['bat']}") if f.endswith(f"-r{r['rep']}.txt") and f"-pfg-{r['pol']}-{r['niv']}-" in f][0]
        m = re.search(r"\n\s+JANELA_SLO\s+\d+(?:\s+[\d.]+){3}\s+([\d.]+)%\s+([\d.]+)%\s+([\d.]+)%\s+([\d.]+)%", open(f"{D}/{r['bat']}/{f}").read())
        vs.append(float(m.group(col)) > 1)
    return f"{sum(vs)} de {len(vs)}"
M = {f"{n} {p}": {ms: limiar(FAT, n, p, i) for i, ms in ((1, 25), (2, 50), (3, 100), (4, 200))}
     for n in ("padrao", "calibrada", "super", "vpa") for p in POL}
chk("M1", "rodadas que violam com o limiar em 25, 50, 100 e 200 ms (fatorial)", "ver o relatorio final", M, ok=True)
chk("M2", "conferencia: a coluna de 25 ms reproduz a violacao do SLO (R1)", True,
    all(M[f"{n} {p}"][25] == viol(FAT, n, p) for n in ("padrao", "calibrada", "super", "vpa") for p in POL))

# ------------------------------------------------------------------ H: refaz o resumo de cada rodada a partir das requisicoes
# Fonte: CSV do k6 (cada requisicao; repeticoes 1 e 2) ou histograma por segundo (demais repeticoes).
# Janela do SLO: [inicio do lote + 20 s, + 240 s). Falha (valor <= 0) conta acima de qualquer limiar.
LIM = (25, 50, 100, 200)
def resumo_txt(r):
    t = open(r["txt"]).read()
    m = re.search(r"\n\s+JANELA_SLO\s+(\d+)\s+[\d.]+\s+[\d.]+\s+([\d.]+)\s+([\d.]+)%\s+([\d.]+)%\s+([\d.]+)%\s+([\d.]+)%", t)
    return int(m.group(1)), float(m.group(2)), [float(m.group(i)) for i in range(3, 7)]
def resumo_brutos(r):
    ini = r["meta"]["ini"] + 20; fim = ini + 240
    if os.path.exists(r["base"] + ".csv.gz"):
        cont = collections.Counter()
        with gzip.open(r["base"] + ".csv.gz", "rt") as f:
            cab = f.readline().rstrip("\n").split(",")
            im, it, iv = cab.index("metric_name"), cab.index("timestamp"), cab.index("metric_value")
            for linha in f:
                c = linha.split(",", iv + 1)
                if c[im] == "checkout_ms" and ini <= int(float(c[it])) < fim:
                    cont[float(c[iv])] += 1
        fonte = "csv"
    elif os.path.exists(r["base"] + ".hist.json"):
        cont = collections.Counter()
        for seg, cx in json.load(open(r["base"] + ".hist.json")).items():
            if ini <= int(seg) < fim:
                for b, c in cx.items(): cont[float(b)] += c
        fonte = "hist"
    else:
        return None
    n = sum(cont.values())
    acima = lambda t: sum(c for x, c in cont.items() if x <= 0 or x > t)
    # no histograma a faixa do proprio limiar mistura valores acima e abaixo dele: vira intervalo
    piso = [100 * acima(t) / n for t in LIM]
    teto = piso if fonte == "csv" else [100 * (acima(t) + cont.get(float(t), 0)) / n for t in LIM]
    ok = sorted(x for x, c in cont.items() if x > 0 for _ in range(c))
    p99 = ok[min(int(0.99 * len(ok)), len(ok) - 1)] if ok else float("nan")
    return fonte, n, p99, piso, teto
for r in TODAS:
    r["txt"] = [os.path.join(f"{D}/{r['bat']}", f) for f in os.listdir(f"{D}/{r['bat']}") if f.endswith(f"-r{r['rep']}.txt") and f"-pfg-{r['pol']}-{r['niv']}-" in f][0]
fontes = collections.Counter(); difs = []
for r in TODAS:
    b = resumo_brutos(r)
    if b is None:
        fontes["sem requisicoes guardadas"] += 1; continue
    fonte, n, p99, piso, teto = b; fontes[fonte] += 1
    n_t, p99_t, frac_t = resumo_txt(r)
    meio = 0.006                       # o resumo arredonda para 2 casas
    dentro = all(lo - meio <= x <= hi + meio for lo, hi, x in zip(piso, teto, frac_t))
    larg_p99 = 0.06 if fonte == "csv" else (1.01 if p99_t >= 100 else 0.06)
    viol_ok = (frac_t[0] > 1) in ({piso[0] > 1, teto[0] > 1})
    if n != n_t or not dentro or not viol_ok or abs(p99 - p99_t) > larg_p99:
        difs.append((r["txt"].split("/")[-2] + "/" + r["txt"].split("/")[-1], fonte, (n, n_t), (p99, p99_t),
                     [f"{a_:.2f}-{b_:.2f}" for a_, b_ in zip(piso, teto)], frac_t))
chk("H1", "resumo de cada rodada refeito das requisicoes (n, fracao em 25/50/100/200 ms, cumpre/viola, p99; histograma como intervalo): rodadas divergentes",
    0, len(difs), ok=not difs)
chk("H2", "rodadas conferidas por fonte de requisicoes", "ver contagem", dict(fontes), ok=True)
for d_ in difs[:8]:
    OUT.append(f"       divergente: {d_}")

# ------------------------------------------------------------------ L: referencias externas
txt = os.environ.get("PARTIES_TXT", "")   # texto extraido do PDF do PARTIES (nao redistribuido)
if os.path.exists(txt):
    s = re.sub(r"\s+", " ", open(txt).read())
    chk("L1", "PARTIES: meta de QoS = p99 no joelho", True, "set the QoS target of each application as the 99t h percentile latency of the knee" in s)
    chk("L1b", "PARTIES: joelho tipicamente entre 60% e 80% da carga maxima", True, "between 60% and 80% of their maximum RPS" in s)
else:
    pular("L1", "PARTIES: meta de QoS = p99 no joelho", "o texto do artigo nao e redistribuido; conferir na secao 3 do PDF (doi 10.1145/3297858.3304005)")
if "--web" in sys.argv:
    def get(u): return urllib.request.urlopen(urllib.request.Request(u, headers={"User-Agent": "curl/8"}), timeout=30).read().decode("utf-8", "replace")
    V = "https://raw.githubusercontent.com/kubernetes/autoscaler/vertical-pod-autoscaler-1.8.1/vertical-pod-autoscaler"
    f = get(f"{V}/docs/flags.md")
    chk("L2", "VPA 1.8.1: meia-vida do historico de CPU 24h; alvo = p90 + 15%", (True, True, True),
        ("`cpu-histogram-decay-half-life` | duration | 24h0m0s" in f, "`target-cpu-percentile` | float | 0.9" in f, "`recommendation-margin-fraction` | float | 0.15" in f))
    chk("L2b", "VPA 1.8.1: '8d' e a janela de consulta ao Prometheus (modo nao usado aqui)", True, '`history-length` | string | "8d" | How much time back Prometheus' in f)
    g = get(f"{V}/pkg/recommender/logic/recommender.go")
    chk("L3", "VPA 1.8.1: limite superior x (1 + 1/dias de historico); 30 min -> x49", (True, 49.0),
        ("the upper bound is multiplied by (1 + 1/history-length-in-days)" in g, 1 + 1 / (0.5 / 24)))
    k = get("https://kubernetes.io/blog/2025/12/19/kubernetes-v1-35-in-place-pod-resize-ga/")
    chk("L4", "Kubernetes 1.35: redimensionamento in-place estavel (GA)", True, "In-Place Pod Resize Graduates to Stable" in k)
    tr = get("https://raw.githubusercontent.com/kubernetes-sigs/scheduler-plugins/v0.35.7/pkg/trimaran/README.md")
    chk("L5", "Trimaran README: TargetLoadPacking empacota ate uma utilizacao alvo e depois espalha", True,
        "packing policy up to a configured CPU utilization" in re.sub(r"\s+", " ", tr))
    mf = get("https://raw.githubusercontent.com/GoogleCloudPlatform/microservices-demo/main/release/kubernetes-manifests.yaml")
    reqs = 0
    for doc in mf.split("\n---"):
        if "kind: Deployment" not in doc or "loadgenerator" in doc: continue
        b = re.search(r"requests:\s*\n\s+cpu:\s*(\S+)", doc)
        if b: reqs += mcpu(b.group(1).strip('"'))
    chk("L6", "manifesto atual do Online Boutique: soma das requisicoes de CPU (sem o loadgenerator)", 1270, reqs)
    txt_ = lambda u: re.sub(r"\s+", " ", re.sub(r"<[^>]+>", " ", get(u)))
    rm = txt_("https://kubernetes.io/docs/concepts/configuration/manage-resources-containers/")
    chk("L8", "docs do Kubernetes: o kube-scheduler usa a requisicao para escolher o no e recusa no cheio pelas requisicoes mesmo com uso baixo",
        (True, True), ("the kube-scheduler uses this information to decide which node to place the Pod on" in rm,
                       "although actual memory or CPU resource usage on nodes is very low, the scheduler still refuses" in rm))
    bp = txt_("https://kubernetes.io/docs/concepts/scheduling-eviction/resource-bin-packing/")
    sc_ = txt_("https://kubernetes.io/docs/reference/scheduling/config/")
    chk("L9", "docs do Kubernetes: MostAllocated favorece nos com mais alocacao (bin packing); LeastAllocated e o padrao",
        (True, True), ("The MostAllocated strategy scores the nodes based on the utilization of resources, favoring the ones with higher allocation" in bp,
                       "LeastAllocated (default)" in sc_))
    if os.path.exists(txt):
        s2 = re.sub(r"\s+", " ", open(txt).read())
        chk("L1c", "PARTIES: multi-tenancy limitada a um servico interativo ao lado de jobs best-effort", True,
            "Multi-tenancy in modern datacenters is currently limited to a single latency-critical, interactive service, running alongside one or more low-priority, best-effort jobs" in s2)
    # ---- conferencia individual de cada referencia da bibliografia
    cr = json.loads(get("https://api.crossref.org/works/10.1145/3297858.3304005"))["message"]
    chk("B1", "[1] PARTIES no registro do DOI: autores, paginas, ano, editora",
        (["Shuang Chen", "Christina Delimitrou", "José F. Martínez"], "107-120", 2019, "ACM"),
        ([a_["given"] + " " + a_["family"] for a_ in cr["author"]], cr["page"], cr["published"]["date-parts"][0][0], cr["publisher"]))
    bl = txt_("https://kubernetes.io/blog/2025/12/19/kubernetes-v1-35-in-place-pod-resize-ga/")
    chk("B2", "[2] blog: autora, data, e o modo InPlaceOrRecreate do VPA ainda beta no post", (True, True),
        ("By Natasha Sarkar (Google) | Friday, December 19, 2025" in bl, "InPlaceOrRecreate update mode, which leverages this feature, has graduated to beta" in bl))
    V = "https://raw.githubusercontent.com/kubernetes/autoscaler/vertical-pod-autoscaler-1.8.1/vertical-pod-autoscaler"
    fe = get(f"{V}/docs/features.md"); rd = re.sub(r"\s+", " ", get(f"{V}/README.md"))
    chk("B3", "[3] VPA: atualiza quando a requisicao sai da faixa, OOM rapido ou pod com mais de 12 h; ajusta pelo uso",
        (True, True, True, True), ("* Container requests are outside the recommended bounds" in fe, "* Quick OOM occurs" in fe,
                                   "* For long-running pods (>12h)" in fe, "set the requests automatically based on usage" in rd))
    tl = get("https://raw.githubusercontent.com/kubernetes-sigs/scheduler-plugins/v0.35.7/pkg/trimaran/targetloadpacking/README.md")
    chk("B4", "[4] TargetLoadPacking marcado como Alpha no projeto", True, "- [x] 👶 Alpha" in tl)
    gm = get("https://raw.githubusercontent.com/kubernetes-sigs/scheduler-plugins/v0.35.7/go.mod")
    lw = get("https://raw.githubusercontent.com/paypal/load-watcher/v0.2.4/pkg/watcher/api/client.go")
    chk("B8", "[8] scheduler-plugins v0.35.7 usa load-watcher v0.2.4, que le a janela de 15 min no modo biblioteca", (True, True),
        ("github.com/paypal/load-watcher v0.2.4" in gm, "return c.watcher.GetLatestWatcherMetrics(watcher.FifteenMinutes)" in lw))
    K8 = "https://raw.githubusercontent.com/kubernetes/kubernetes/v1.37.2/pkg/scheduler/framework/plugins/noderesources"
    chk("B9", "[9] codigo do Kubernetes 1.37.2: Least favorece menos requisicoes, Most favorece mais", (True, True),
        ("leastResourceScorer favors nodes with fewer requested resources" in get(f"{K8}/least_allocated.go"),
         "mostResourceScorer favors nodes with most requested resources" in get(f"{K8}/most_allocated.go")))
    mf2 = get("https://raw.githubusercontent.com/GoogleCloudPlatform/microservices-demo/38e7348eb2/release/kubernetes-manifests.yaml")
    dep = {}
    for doc in mf2.split("\n---"):
        if "kind: Deployment" not in doc: continue
        nm = re.search(r"\nmetadata:\s*\n\s+name:\s*(\S+)", doc).group(1)
        rq = re.search(r"requests:\s*\n\s+cpu:\s*(\S+)", doc); dep[nm] = rq.group(1).strip('"') if rq else None
    loc = {l.split()[0]: l.split()[1] for l in open(os.path.join(BASE, "scripts", "padrao.txt")) if l.strip() and not l.startswith("#")}
    fr = re.search(r"name: frontend\n.*?limits:\s*\n\s+cpu:\s*\S+\s*\n\s+memory:\s*(\S+)", mf2, re.S)
    chk("B5", "[5] manifesto (commit 38e7348): 11 servicos sem o gerador, requisicoes iguais as de padrao.txt, frontend com limite de 128Mi",
        (11, True, "128Mi"), (len([k for k in dep if k != "loadgenerator"]), all(dep.get(k) == v for k, v in loc.items()), fr.group(1) if fr else None))
    gh_ = get("https://api.github.com/repos/MatheusHenriqueSS/pfg-escalonamento-kubernetes")
    gj = json.loads(gh_)
    chk("B10", "[10] repositorio do trabalho existe e e publico", ("pfg-escalonamento-kubernetes", False), (gj.get("name"), gj.get("private")))
    ax = get("https://arxiv.org/abs/2511.08373")
    chk("L7", "arXiv 2511.08373 existe com o titulo citado", True, "Priority Matters" in ax)

open(os.path.join(os.path.dirname(os.path.abspath(__file__)), "verificacao.txt"), "w").write("\n".join(OUT) + "\n")
print("\n".join(OUT))
print(f"\n{sum('FALHA' in o for o in OUT)} falha(s), {sum('PULADO' in o for o in OUT)} pulada(s) em {len(OUT)} verificacoes")
