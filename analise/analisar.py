#!/usr/bin/env python3
"""Analise do fatorial e da dose-resposta do PFG (AWS, 240 it/s, 3 executores, SLO de 25 ms).

Le as rodadas de ~/pfg-aws/dados/{fatorial,etapa2,dose} e grava em ~/pfg-aws/analise/saida/:
  rodadas.csv        uma linha por rodada
  celulas.csv        uma linha por celula (politica x nivel)
  diferencas.csv     diferenca entre politicas dentro de cada nivel, com intervalo de bootstrap
  resumo.txt         as mesmas tabelas em texto
  fig1-rodadas.pdf   fracao acima de 25 ms por rodada, por nivel e politica
  fig2-fronteira.pdf nos usados x proporcao de rodadas que violam, uma marca por celula
  fig3-dose.pdf      proporcao de rodadas que violam x fator da requisicao sobre o calibrado

Decisoes (PFG-log, decisoes de 04/11, 26/11 e 29/11):
  violacao de uma rodada: mais de 1% dos checkouts acima de 25 ms (ou com falha) na janela fixa
  proporcao de rodadas que violam: intervalo de Wilson de 95%
  mediana da fracao e do p99: intervalo de bootstrap percentil, 10.000 reamostras, semente fixa
  diferenca entre politicas: bootstrap das rodadas de cada celula, independente por celula
"""
import csv, glob, json, math, os, re
import numpy as np

BASE = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
SAIDA = f"{BASE}/analise/saida"; os.makedirs(SAIDA, exist_ok=True)
POL = ["least", "most", "tlp"]
NOME_POL = {"least": "LeastAllocated", "most": "MostAllocated", "tlp": "TargetLoadPacking"}
NIVEIS = ["padrao", "calibrada", "super", "vpa"]
NOME_NIV = {"padrao": "padrão", "calibrada": "calibrado", "super": "superdimensionado", "vpa": "VPA",
            "c025": "0,25×", "c050": "0,5×", "c075": "0,75×"}
# fator da requisicao total do online sobre o calibrado (6,76 CPU)
FATOR = {"padrao": 1.27 / 6.76, "c025": 0.25, "c050": 0.5, "c075": 0.75, "calibrada": 1.0, "super": 1.2}
B = 10000; RNG = np.random.default_rng(20261129)


# ---------------------------------------------------------------- leitura
def linha_fase(t, fase):
    m = re.search(rf"\n\s+{fase}\s+(\d+)\s+([\d.]+)\s+([\d.]+)\s+([\d.]+)\s+([\d.]+)%\s+([\d.]+)%\s+([\d.]+)%\s+([\d.]+)%\s+([\d.]+)%", t)
    if not m: return None
    n, p50, p95, p99, a25, a50, a100, a200, falhas = m.groups()
    return dict(n=int(n), p50=float(p50), p95=float(p95), p99=float(p99), a25=float(a25),
                a50=float(a50), a100=float(a100), a200=float(a200), falhas=float(falhas))

def ler_rodadas():
    rod = []
    for bat in ("fatorial", "etapa2", "dose", "grao"):
        for f in sorted(glob.glob(f"{BASE}/dados/{bat}/[0-9]*-pfg-*-r*.txt")):
            m = re.match(r"(\d+)-pfg-(least|most|tlp)-(\w+)-r(\d+)\.txt", os.path.basename(f))
            if not m: continue
            ordem, pol, niv, rep = m.groups()
            t = open(f).read()
            jan, iso = linha_fase(t, "JANELA_SLO"), linha_fase(t, "isolado")
            v = re.search(r"violacao ([\d.]+)% -> (CUMPRE|VIOLA)", t)
            if not (jan and v): continue          # rodada sem resultado (nao chegou ao Mac)
            tag = re.search(r"=== (tc1-\S+)", t).group(1)
            d = os.path.dirname(f)
            nos = nos_online = None
            try:
                onl = set(json.load(open(f"{d}/{tag}.meta.json"))["colocacao_online"].values())
                exe = {w for l in open(f"{d}/{tag}.execs") for w in l.split() if w.startswith("pfg-")}   # um no por linha
                nos, nos_online = len(onl | exe), len(onl)
            except (FileNotFoundError, KeyError):
                pass
            mk = re.search(r"makespan=([\d.]+)s\s+executores em (\d+) nos", t)
            des = re.search(r"desequilibrio: ([\d.]+)x", t)
            rod.append(dict(bateria=bat, ordem=int(ordem), politica=pol, nivel=niv, rep=int(rep),
                            fracao25=float(v.group(1)), viola=int(v.group(2) == "VIOLA"),
                            acima50=jan["a50"], acima100=jan["a100"], acima200=jan["a200"], falhas=jan["falhas"],
                            p50=jan["p50"], p95=jan["p95"], p99=jan["p99"], p99_isolado=iso["p99"] if iso else None,
                            nos_usados=nos, nos_online=nos_online,
                            nos_lote=int(mk.group(2)) if mk else None, makespan=float(mk.group(1)) if mk else None,
                            desequilibrio=float(des.group(1)) if des else None))
    return rod


# ---------------------------------------------------------------- estatistica
def wilson(k, n, z=1.96):
    if n == 0: return (float("nan"),) * 2
    p = k / n; c = z * z / n
    cen = (p + c / 2) / (1 + c); h = z * math.sqrt(p * (1 - p) / n + c / (4 * n)) / (1 + c)
    return max(0.0, cen - h), min(1.0, cen + h)

def boot(x, fn=np.median):
    x = np.asarray(x, float)
    r = fn(x[RNG.integers(0, len(x), (B, len(x)))], axis=1)
    return float(np.percentile(r, 2.5)), float(np.percentile(r, 97.5))

def boot_dif(a, b, fn):
    a, b = np.asarray(a, float), np.asarray(b, float)
    ra = fn(a[RNG.integers(0, len(a), (B, len(a)))], axis=1)
    rb = fn(b[RNG.integers(0, len(b), (B, len(b)))], axis=1)
    d = ra - rb
    return float(fn(a, axis=0) - fn(b, axis=0)), float(np.percentile(d, 2.5)), float(np.percentile(d, 97.5))

log = lambda v: np.log10(np.maximum(np.asarray(v, float), 0.01))   # 0,01% = piso da medida


# ---------------------------------------------------------------- tabelas
def celulas(rod, niveis):
    out = []
    for niv in niveis:
        for pol in POL:
            r = [x for x in rod if x["nivel"] == niv and x["politica"] == pol]
            if not r: continue
            k, n = sum(x["viola"] for x in r), len(r)
            fr, p99 = [x["fracao25"] for x in r], [x["p99"] for x in r]
            nos = [x["nos_usados"] for x in r if x["nos_usados"]]
            lo, hi = wilson(k, n); flo, fhi = boot(fr); plo, phi = boot(p99)
            out.append(dict(nivel=niv, politica=pol, n=n, violam=k, prop=k / n, prop_ic_inf=lo, prop_ic_sup=hi,
                            fracao_mediana=float(np.median(fr)), fracao_ic_inf=flo, fracao_ic_sup=fhi,
                            p99_mediano=float(np.median(p99)), p99_ic_inf=plo, p99_ic_sup=phi,
                            nos_medio=float(np.mean(nos)) if nos else None,
                            rodadas_menos_de_4_nos=sum(1 for v in nos if v < 4),
                            dp_log10=float(np.std(log(fr), ddof=1)) if n > 1 else None))
    return out

def diferencas(rod, niveis):
    out = []
    media = lambda m, axis=None: np.mean(m, axis=axis)
    mediana = lambda m, axis=None: np.median(m, axis=axis)
    for niv in niveis:
        base = [x for x in rod if x["nivel"] == niv and x["politica"] == "least"]
        for pol in ("most", "tlp"):
            r = [x for x in rod if x["nivel"] == niv and x["politica"] == pol]
            if not (base and r): continue
            dp, plo, phi = boot_dif([x["viola"] for x in r], [x["viola"] for x in base], media)
            dl, llo, lhi = boot_dif(log([x["fracao25"] for x in r]), log([x["fracao25"] for x in base]), mediana)
            out.append(dict(nivel=niv, comparacao=f"{pol} - least", dif_prop=dp, dif_prop_ic_inf=plo, dif_prop_ic_sup=phi,
                            dif_log10_mediana=dl, dif_log10_ic_inf=llo, dif_log10_ic_sup=lhi,
                            razao_medianas=10 ** dl))
    return out

def grava_csv(nome, linhas):
    if not linhas: return
    with open(f"{SAIDA}/{nome}", "w", newline="") as f:
        w = csv.DictWriter(f, fieldnames=list(linhas[0])); w.writeheader(); w.writerows(linhas)


# ---------------------------------------------------------------- figuras
def figuras(rod, cel_fat, cel_todas):
    import matplotlib; matplotlib.use("Agg")
    import matplotlib.pyplot as plt
    # paleta categorica validada (dataviz, modo claro): azul, laranja, agua; marcador por politica
    COR = {"least": "#2a78d6", "most": "#eb6834", "tlp": "#1baf7a"}
    MARC = {"least": "o", "most": "s", "tlp": "^"}
    TINTA, TINTA2, GRADE = "#1f1f1e", "#5c5b55", "#e4e3df"
    plt.rcParams.update({"font.family": "sans-serif", "font.size": 9, "axes.edgecolor": TINTA2,
                         "axes.labelcolor": TINTA, "xtick.color": TINTA2, "ytick.color": TINTA2,
                         "axes.spines.top": False, "axes.spines.right": False})

    # fig 1: fracao por rodada (escala log), grupos por nivel
    fig, ax = plt.subplots(figsize=(6.4, 3.4))
    for i, niv in enumerate(NIVEIS):
        for j, pol in enumerate(POL):
            v = np.maximum([x["fracao25"] for x in rod if x["nivel"] == niv and x["politica"] == pol], 0.01)
            if not len(v): continue
            xc = i + (j - 1) * 0.24
            jit = RNG.uniform(-0.06, 0.06, len(v))
            ax.scatter(xc + jit, v, s=14, marker=MARC[pol], color=COR[pol], alpha=0.75, linewidths=0,
                       label=NOME_POL[pol] if i == 0 else None, zorder=3)
            ax.plot([xc - 0.09, xc + 0.09], [np.median(v)] * 2, color=TINTA, lw=1.5, zorder=4)
    ax.axhline(1, color=TINTA2, lw=1, ls=(0, (4, 3)), zorder=2)
    ax.text(3.45, 1.15, "limite do SLO (1%)", color=TINTA2, fontsize=8, ha="right", va="bottom")
    ax.set_yscale("log"); ax.set_ylim(0.008, 150)
    ax.set_xticks(range(4), [NOME_NIV[n] for n in NIVEIS])
    ax.set_ylabel("checkouts acima de 25 ms (%)")
    ax.grid(axis="y", color=GRADE, lw=0.6, zorder=0)
    ax.legend(frameon=False, loc="upper right", ncol=3, fontsize=8, bbox_to_anchor=(1, 1.12))
    fig.tight_layout(); fig.savefig(f"{SAIDA}/fig1-rodadas.pdf"); fig.savefig(f"{SAIDA}/fig1-rodadas.png", dpi=200)
    plt.close(fig)

    # fig 2: fronteira densidade x QoS, uma marca por celula do fatorial
    fig, ax = plt.subplots(figsize=(5.2, 3.6))
    for c in cel_fat:
        if c["nos_medio"] is None: continue
        dx = {"least": -0.07, "most": 0.0, "tlp": 0.07}[c["politica"]]   # afasta as marcas empilhadas
        ax.errorbar(c["nos_medio"] + dx, c["prop"] * 100,
                    yerr=[[(c["prop"] - c["prop_ic_inf"]) * 100], [(c["prop_ic_sup"] - c["prop"]) * 100]],
                    fmt=MARC[c["politica"]], color=COR[c["politica"]], ms=7, mec="#fcfcfb", mew=1.2,
                    ecolor=COR[c["politica"]], elinewidth=1, capsize=0, zorder=3)
        if c["nivel"] == "padrao":
            ax.annotate("padrão", (c["nos_medio"] + dx, c["prop"] * 100), xytext=(7, -3),
                        textcoords="offset points", fontsize=8, color=TINTA2)
    ax.annotate("calibrado, superdimensionado\ne VPA (9 células)", (4.0, 3), xytext=(3.8, 30),
                fontsize=8, color=TINTA2, ha="right", arrowprops=dict(arrowstyle="-", color=TINTA2, lw=0.6))
    for pol in POL: ax.plot([], [], MARC[pol], color=COR[pol], label=NOME_POL[pol])
    ax.set_xlabel("nós usados (média por rodada)"); ax.set_ylabel("rodadas que violam o SLO (%)")
    ax.set_xlim(1.6, 4.3); ax.set_ylim(-5, 105); ax.set_xticks([2, 3, 4])
    ax.grid(color=GRADE, lw=0.6, zorder=0)
    ax.legend(frameon=False, fontsize=8, loc="center left")
    fig.tight_layout(); fig.savefig(f"{SAIDA}/fig2-fronteira.pdf"); fig.savefig(f"{SAIDA}/fig2-fronteira.png", dpi=200)
    plt.close(fig)

    # fig 3: dose-resposta, com padrao, calibrado e super do fatorial
    fig, ax = plt.subplots(figsize=(5.6, 3.4))
    for pol in POL:
        # o padrao fica fora: soma 0,19x do calibrado, mas com outra distribuicao entre os servicos
        pts = sorted(((FATOR[c["nivel"]], c) for c in cel_todas
                      if c["politica"] == pol and c["nivel"] in FATOR and c["nivel"] != "padrao"), key=lambda p: p[0])
        if not pts: continue
        xs = [p[0] for p in pts]; ys = [p[1]["prop"] * 100 for p in pts]
        lo = [(p[1]["prop"] - p[1]["prop_ic_inf"]) * 100 for p in pts]
        hi = [(p[1]["prop_ic_sup"] - p[1]["prop"]) * 100 for p in pts]
        ax.errorbar(xs, ys, yerr=[lo, hi], fmt=MARC[pol] + "-", color=COR[pol], lw=2, ms=6, mec="#fcfcfb",
                    elinewidth=1, capsize=0, label=NOME_POL[pol], zorder=3)
    ax.set_xlabel("requisição do online ÷ calibrado"); ax.set_ylabel("rodadas que violam o SLO (%)")
    ax.set_xticks([0.25, 0.5, 0.75, 1.0, 1.2], ["0,25", "0,5", "0,75", "1\n(calibrado)", "1,2\n(super)"])
    ax.set_ylim(-5, 105); ax.grid(color=GRADE, lw=0.6, zorder=0)
    ax.legend(frameon=False, fontsize=8, loc="lower center", ncol=3, bbox_to_anchor=(0.5, 1.0))
    fig.tight_layout(); fig.savefig(f"{SAIDA}/fig3-dose.pdf"); fig.savefig(f"{SAIDA}/fig3-dose.png", dpi=200)
    plt.close(fig)


# ---------------------------------------------------------------- principal
def fmt_cel(c):
    nos = f"{c['nos_medio']:.1f}" if c["nos_medio"] is not None else "-"
    return (f"{NOME_NIV[c['nivel']]:<18}{NOME_POL[c['politica']]:<18}{c['n']:>3}{c['violam']:>4} "
            f"{c['prop']:>5.0%} [{c['prop_ic_inf']:.0%}-{c['prop_ic_sup']:.0%}]"
            f"{c['fracao_mediana']:>9.2f} [{c['fracao_ic_inf']:.2f}-{c['fracao_ic_sup']:.2f}]"
            f"{c['p99_mediano']:>9.1f} [{c['p99_ic_inf']:.1f}-{c['p99_ic_sup']:.1f}]{nos:>6}")

def main():
    rod = ler_rodadas()
    grava_csv("rodadas.csv", rod)
    fat = [x for x in rod if x["bateria"] in ("fatorial", "etapa2")]
    dose = [x for x in rod if x["bateria"] == "dose"]
    grao = [x for x in rod if x["bateria"] == "grao"]   # 6 executores de 500m (04/12)
    cel_fat = celulas(fat, NIVEIS)
    cel_dose = celulas(dose, ["c025", "c050", "c075"])
    cel_grao = celulas(grao, ["calibrada", "super"])
    dif = diferencas(fat, NIVEIS) + diferencas(dose, ["c025", "c050", "c075"])
    grava_csv("celulas.csv", cel_fat + cel_dose + [dict(c, nivel="grao-" + c["nivel"]) for c in cel_grao]); grava_csv("diferencas.csv", dif)
    cab = (f"{'nivel':<18}{'politica':<18}{'n':>3}{'vio':>4} {'prop [IC95 Wilson]':<17}"
           f"{'fracao % mediana [boot]':<24}{'p99 ms mediano [boot]':<22}{'nos':>4}")
    with open(f"{SAIDA}/resumo.txt", "w") as f:
        def p(s=""): print(s); f.write(s + "\n")
        p(f"rodadas lidas: fatorial {len(fat)}, dose-resposta {len(dose)}, grao fino {len(grao)}")
        p("\n== fatorial (etapas 1 e 2) =="); p(cab); [p(fmt_cel(c)) for c in cel_fat]
        if cel_dose: p("\n== dose-resposta =="); p(cab); [p(fmt_cel(c)) for c in cel_dose]
        if cel_grao: p("\n== lote de grao fino (6 executores de 500m) =="); p(cab); [p(fmt_cel(c)) for c in cel_grao]
        p("\n== diferenca para o LeastAllocated, dentro de cada nivel (bootstrap, IC 95%) ==")
        p(f"{'nivel':<18}{'comparacao':<14}{'dif. proporcao':<28}{'razao das medianas da fracao':<30}")
        for d in dif:
            p(f"{NOME_NIV[d['nivel']]:<18}{d['comparacao']:<14}{d['dif_prop']:>+6.0%} [{d['dif_prop_ic_inf']:+.0%} a {d['dif_prop_ic_sup']:+.0%}]"
              f"{'':<6}{d['razao_medianas']:>6.2f}x [{10**d['dif_log10_ic_inf']:.2f} a {10**d['dif_log10_ic_sup']:.2f}]")
    figuras(rod, cel_fat, cel_fat + cel_dose)
    print(f"\nsaida em {SAIDA}")

if __name__ == "__main__":
    main()
