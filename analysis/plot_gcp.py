"""Materiały na 3 slajdy z wyników GCP: A1 (nasycenie C0 vs C2), A2 (narzut C0-C5), B (napastnik).

Użycie:
  ~/venv-thesis/bin/python analysis/plot_gcp.py                       # wszystko z results/gcp
  ~/venv-thesis/bin/python analysis/plot_gcp.py --env gcp --out analysis/plots/gcp
  # test na danych lokalnych (każda część z innego katalogu):
  ~/venv-thesis/bin/python analysis/plot_gcp.py --a1-env local_db3cpu --a2-env pilot --b-env pilot_bcd2 --out analysis/plots/gcp_test

Wejście (układ z loadtests/run_blocks.sh, bloki gcp_a1 / gcp_a2 / gcp_b_mini):
  A1: results/<env>/seria_a/<iface>_<op>_ramp_<C0|C2>_<rep>_*  -> punkt nasycenia z analysis/saturation.py
      (pliki seria_a_saturation_<op>_ramp[_C2]_summary.csv; brakujące są liczone automatycznie)
  A2: results/<env>/seria_a/<iface>_<op>_<cfg>_<rep>_*          (tag == op, stały ruch)
  B:  results/<env>/seria_b/<iface>_<tag>_<cfg>_<rep>_*         (C0/C4/C5)
Wyjście w --out: a1_nasycenie.png, a2_p95.png, a2_cpu_na_zadanie.png, b_napastnik[_<tag>].png, tabele *.csv i slajdy.md (tabele w Markdown).

Zasady liczenia (jak w analysis/stats.py i load.py):
  - A1: punkt nasycenia przebiegu = sat_rps (saturation.py); brak nasycenia do sufitu rampy -> peak_rps z oznaczeniem ">=".
    W tabeli mediana z powtórzeń (odporna na pojedynczy fałszywy wcześniejszy punkt), obok wartości powtórzeń.
  - A2: p50 i p95 z fazy pomiarowej, tylko poprawne odpowiedzi (measure_p50/p95); CPU = średnie CPU kontenera aplikacji
    w fazie pomiaru (docker stats, % jednego rdzenia); CPU na żądanie = ms czasu rdzenia na obsłużone żądanie
    (load.cpu_per_request). Mediana z powtórzeń bez przebiegów z flagą dist_disturbed; narzut = mediana / mediana C0 - 1.
    Frakcja SAT w tytule z _meta.json (params.LOAD_FRAC).
  - B: p95 legalnych (tylko poprawne) w oknach przed / w trakcie / po ataku (load.point_metrics), mediana z powtórzeń;
    "napastnik odrzucony" = odsetek żądań napastnika bez poprawnej odpowiedzi w czasie ataku (429/401/413/błąd/timeout).
"""
import argparse
import subprocess
import sys
from pathlib import Path

import matplotlib
import matplotlib.ticker

matplotlib.use("Agg")
import matplotlib.pyplot as plt  # noqa: E402
import numpy as np  # noqa: E402
import pandas as pd  # noqa: E402

sys.path.insert(0, str(Path(__file__).resolve().parent))
from load import RESULTS, load_series  # noqa: E402
from stats import ORDER, overhead  # noqa: E402

ROOT = Path(__file__).resolve().parent.parent
IFACES = [("rest", "REST"), ("graphql", "GraphQL"), ("grpc", "gRPC")]
LABEL = dict(IFACES)
COLORS = {"rest": "#2a78d6", "graphql": "#eb6834", "grpc": "#1baf7a"}  # jak plot_a1.py
PHASES = [("base", "przed atakiem", "#9a9893"), ("attack", "w trakcie ataku", "#6a4ce2"), ("recover", "po ataku", "#f2a600")]
INK, INK2, GRID, SURFACE = "#1f1f1e", "#5f5e58", "#e4e3df", "#fcfcfb"
OP_DESC = {"O1": "O1: użytkownik po id", "O3": "O3: użytkownik → zamówienia → pozycje → produkt"}


def style(ax):
    ax.set_facecolor(SURFACE)
    ax.grid(True, axis="y", color=GRID, linewidth=0.8, zorder=0)
    for sp in ("top", "right"):
        ax.spines[sp].set_visible(False)
    for sp in ("left", "bottom"):
        ax.spines[sp].set_color(GRID)
    ax.tick_params(colors=INK2, length=0)


def new_fig(ncols, title, subtitle, width=5.2, sharey=False):
    # min. 10 cali szerokości: przy jednym panelu (np. tylko O1) tytuł i podtytuł mieszczą się w całości
    fig, axes = plt.subplots(1, ncols, figsize=(max(width * ncols, 10), 4.8), dpi=150, squeeze=False, sharey=sharey)
    fig.patch.set_facecolor(SURFACE)
    fig.suptitle(title, x=0.01, ha="left", fontsize=12, color=INK)
    fig.text(0.01, 0.915, subtitle, fontsize=8, color=INK2)
    for ax in axes[0]:
        style(ax)
    return fig, list(axes[0])


def save(fig, out, name):
    fig.tight_layout(rect=(0, 0, 1, 0.9))
    fig.savefig(out / name, facecolor=SURFACE)
    plt.close(fig)
    print(out / name)


def md_table(df):
    cols = list(df.columns)
    lines = ["| " + " | ".join(cols) + " |", "|" + "---|" * len(cols)]
    for _, r in df.iterrows():
        lines.append("| " + " | ".join("" if (isinstance(v, float) and np.isnan(v)) else str(v) for v in r.values) + " |")
    return "\n".join(lines)


def n_range(n):
    lo, hi = int(n.min()), int(n.max())
    return str(lo) if lo == hi else f"{lo}-{hi}"


def num(v, d=2):
    """Liczba z przecinkiem dziesiętnym (jak w tekście pracy)."""
    return "" if pd.isna(v) else f"{v:.{d}f}".replace(".", ",")


def pct(v):
    return "" if pd.isna(v) else f"{v:+.1f}%".replace(".", ",")


# ------------------------------------------------------------------ A1
def a1_runs(env):
    """Punkty nasycenia wszystkich przebiegów rampowych C0 i C2: iface, op, config, rep, value, censored."""
    rows = []
    for op in ("O1", "O3"):
        for cfg in ("C0", "C2"):
            summ = RESULTS / env / f"seria_a_saturation_{op}_ramp{'' if cfg == 'C0' else '_' + cfg}_summary.csv"
            if not summ.exists():
                if not list((RESULTS / env / "seria_a").glob(f"*_{op}_ramp_{cfg}_*_points.csv.gz")):
                    continue
                log = RESULTS / env / f"saturation_{op}_{cfg}.txt"
                with open(log, "w") as f:
                    subprocess.run([sys.executable, str(ROOT / "analysis" / "saturation.py"), env, "seria_a", f"{op}_ramp", cfg],
                                   stdout=f, check=True)
            s = pd.read_csv(summ)
            for _, r in s.iterrows():
                cens = pd.isna(r.sat_rps)
                rows.append({"iface": r.iface, "op": op, "config": cfg, "rep": int(r.rep),
                             "value": float(r.peak_rps if cens else r.sat_rps), "censored": bool(cens)})
    return pd.DataFrame(rows)


def a1(env, out):
    runs = a1_runs(env)
    if runs.empty:
        print(f"A1: brak przebiegów rampowych w results/{env}/seria_a", file=sys.stderr)
        return None
    g = runs.groupby(["iface", "op", "config"])
    summ = g.agg(median=("value", "median"), n=("value", "size"), censored=("censored", "any"),
                 reps=("value", lambda v: ", ".join(str(int(round(x))) for x in v))).reset_index()
    summ.to_csv(out / "a1_nasycenie.csv", index=False)

    ops = [o for o in ("O1", "O3") if o in set(summ.op)]
    fig, axes = new_fig(len(ops), "A1: punkt nasycenia, C0 (bez zabezpieczeń) vs C2 (TLS + JWT)",
                        f"env {env}; słupek = mediana z powtórzeń, kropki = powtórzenia; "
                        "'≥' = brak nasycenia do sufitu rampy (pokazany szczyt)")
    w = 0.36
    for ax, op in zip(axes, ops):
        for k, (iface, label) in enumerate(IFACES):
            for j, cfg in enumerate(("C0", "C2")):
                row = summ[(summ.iface == iface) & (summ.op == op) & (summ.config == cfg)]
                if row.empty:
                    continue
                x = k + (j - 0.5) * w
                v = row["median"].iloc[0]
                ax.bar(x, v, width=w - 0.03, color=COLORS[iface], alpha=1.0 if cfg == "C0" else 0.45,
                       hatch=None if cfg == "C0" else "///", edgecolor=SURFACE if cfg == "C0" else COLORS[iface],
                       linewidth=0, zorder=3)
                reps = runs[(runs.iface == iface) & (runs.op == op) & (runs.config == cfg)]
                ax.scatter(np.full(len(reps), x), reps.value, s=12, color=INK, zorder=4, linewidth=0)
                ax.text(x, max(v, reps.value.max()) * 1.02, ("≥" if row.censored.iloc[0] else "") + f"{v:,.0f}".replace(",", "\u00a0"),
                        ha="center", va="bottom", fontsize=7.5, color=INK)
        ax.set_xticks(range(len(IFACES)), [f"{lab}\nC0 | C2" for _, lab in IFACES], color=INK)
        ax.set_title(OP_DESC[op], loc="left", fontsize=10, color=INK)
        ax.set_ylabel("punkt nasycenia [RPS]", color=INK)
        ax.set_ylim(0, ax.get_ylim()[1] * 1.08)
    save(fig, out, "a1_nasycenie.png")

    t = []
    for op in ops:
        for iface, label in IFACES:
            r = {c: summ[(summ.iface == iface) & (summ.op == op) & (summ.config == c)] for c in ("C0", "C2")}
            if r["C0"].empty and r["C2"].empty:
                continue

            def cell(x):
                return "" if x.empty else ("≥" if x.censored.iloc[0] else "") + f"{x['median'].iloc[0]:.0f} ({x.reps.iloc[0]})"
            ch = (r["C2"]["median"].iloc[0] / r["C0"]["median"].iloc[0] - 1) * 100 if not (r["C0"].empty or r["C2"].empty) else np.nan
            t.append({"operacja": op, "interfejs": label, "C0 [RPS] mediana (powt.)": cell(r["C0"]),
                      "C2 [RPS] mediana (powt.)": cell(r["C2"]), "C2 vs C0": pct(ch)})
    return pd.DataFrame(t)


# ------------------------------------------------------------------ A2
def _a2_panels(df, tab, col, title, subtitle, ylabel, out, name):
    """Wykres A2: panel na operację, linia na interfejs, punkt = mediana (tab[col]), kreska = min-max powtórzeń (df[col])."""
    ops = [o for o in ("O1", "O3") if o in set(tab.op)]
    fig, axes = new_fig(len(ops), title, subtitle)
    for ax, op in zip(axes, ops):
        cfgs = [c for c in ORDER if c in set(tab[tab.op == op].config)]
        xs = {c: i for i, c in enumerate(cfgs)}
        for iface, label in IFACES:
            s = tab[(tab.iface == iface) & (tab.op == op)].set_index("config").reindex(cfgs).dropna(subset=[col])
            if s.empty:
                continue
            x = [xs[c] for c in s.index]
            ok = df[(df.iface == iface) & (df.op == op) & ~df.get("dist_disturbed", pd.Series(False, index=df.index)).eq(True)]
            rng = ok.groupby("config")[col].agg(["min", "max"]).reindex(s.index)
            ax.vlines(x, rng["min"], rng["max"], color=COLORS[iface], linewidth=1, alpha=0.5, zorder=2)
            ax.plot(x, s[col], color=COLORS[iface], linewidth=2, marker="o", markersize=6,
                    markeredgecolor=SURFACE, markeredgewidth=1.5, zorder=3, label=label)
            ax.annotate(label, (x[-1], s[col].iloc[-1]), xytext=(6, 0), textcoords="offset points",
                        va="center", fontsize=8, color=INK)
        ax.set_xticks(range(len(cfgs)), cfgs, color=INK)
        ax.set_xlim(-0.3, len(cfgs) - 0.4)
        ax.set_ylim(0, ax.get_ylim()[1] * 1.05)
        ax.set_title(OP_DESC[op], loc="left", fontsize=10, color=INK)
        ax.set_ylabel(ylabel, color=INK)
        ax.set_xlabel("C1 TLS · C2 +JWT · C3 +walidacja · C4 +rate limit · C5 +złożoność", fontsize=7.5, color=INK2)
    axes[0].legend(frameon=False, fontsize=8, loc="upper left")
    save(fig, out, name)


def load_frac(df):
    """Frakcja SAT z _meta.json (params.LOAD_FRAC; brak = 0.7, A2 sprzed parametru A2_FRAC) jako tekst "50%"."""
    f = df.get("param_LOAD_FRAC", pd.Series("", index=df.index)).fillna("").replace("", "0.7").astype(float)
    vals = sorted({round(v * 100) for v in f})
    return "/".join(f"{v}%" for v in vals)


def a2(env, out):
    df = load_series(RESULTS, env, "seria_a",
                     keep=lambda m: m.get("tag") == m.get("op") and m.get("params", {}).get("MODE", "const") != "ramp")
    if df.empty:
        print(f"A2: brak przebiegów ze stałym ruchem w results/{env}/seria_a", file=sys.stderr)
        return None, None
    p95 = overhead(df, "measure_p95")
    p50 = overhead(df, "measure_p50").rename(columns={"median": "p50", "vs_C0_pct": "p50_vs_C0_pct"})
    # CPU aplikacji w fazie pomiaru i CPU na obsłużone żądanie (load.cpu_per_request); cpu_mean (cały plik) tylko awaryjnie
    cpu_col = "measure_cpu" if df.get("measure_cpu", pd.Series(dtype=float)).notna().any() else "cpu_mean"
    cpu = overhead(df, cpu_col).rename(columns={"median": "cpu", "vs_C0_pct": "cpu_vs_C0_pct"})
    tab = p95.merge(p50[["iface", "op", "config", "p50", "p50_vs_C0_pct"]], on=["iface", "op", "config"], how="left")
    tab = tab.merge(cpu[["iface", "op", "config", "cpu", "cpu_vs_C0_pct"]], on=["iface", "op", "config"], how="left")
    if df.get("cpu_ms_per_req", pd.Series(dtype=float)).notna().any():
        cpr = overhead(df, "cpu_ms_per_req").rename(columns={"median": "cpu_ms_per_req", "vs_C0_pct": "cpu_req_vs_C0_pct"})
        tab = tab.merge(cpr[["iface", "op", "config", "cpu_ms_per_req", "cpu_req_vs_C0_pct"]], on=["iface", "op", "config"], how="left")
    else:
        tab["cpu_ms_per_req"], tab["cpu_req_vs_C0_pct"] = np.nan, np.nan
    tab.to_csv(out / "a2_narzut.csv", index=False)

    frac, n_txt = load_frac(df), n_range(tab.n)
    common = f"env {env}; punkt = mediana z {n_txt} powtórzeń (bez zakłóconych), pionowa kreska = min-max powtórzeń; "
    _a2_panels(df, tab.rename(columns={"median": "measure_p95"}), "measure_p95",
               f"A2: p95 opóźnienia przy stałym ruchu ({frac} nasycenia C0) w konfiguracjach C0-C5",
               common + "tylko poprawne odpowiedzi, faza pomiaru", "p95 [ms]", out, "a2_p95.png")
    if tab.cpu_ms_per_req.notna().any():
        _a2_panels(df, tab, "cpu_ms_per_req",
                   f"A2: CPU aplikacji na obsłużone żądanie ({frac} nasycenia C0) w konfiguracjach C0-C5",
                   common + "CPU kontenera w fazie pomiaru / poprawne odpowiedzi na sekundę",
                   "CPU [ms rdzenia / żądanie]", out, "a2_cpu_na_zadanie.png")

    t = tab.copy()
    t["interfejs"] = t.iface.map(LABEL)
    t["iface_order"] = t.iface.map({k: i for i, (k, _) in enumerate(IFACES)})
    t["cfg_order"] = t.config.map({c: i for i, c in enumerate(ORDER)})
    t = t.sort_values(["op", "iface_order", "cfg_order"])
    md = pd.DataFrame({
        "operacja": t.op, "interfejs": t.interfejs, "konf.": t.config,
        "p50 [ms]": t.p50.map(num), "p95 [ms]": t["median"].map(num), "p95 vs C0": t.vs_C0_pct.map(pct),
        "CPU app [%]": t.cpu.map(lambda v: num(v, 0)),
        "CPU/żąd. [ms]": t.cpu_ms_per_req.map(lambda v: num(v, 3)), "CPU/żąd. vs C0": t.cpu_req_vs_C0_pct.map(pct),
        "n (zakł.)": [f"{int(a)}" + (f" ({int(b)})" if b else "") for a, b in zip(t.n, t.n_disturbed)],
    })
    # kompaktowa macierz narzutu p95 (wiersze: interfejs x operacja, kolumny: konfiguracje) na slajd
    mat = t.pivot_table(index=["op", "iface_order", "interfejs"], columns="config", values="vs_C0_pct", aggfunc="first")
    mat = mat[[c for c in ORDER if c in mat.columns]].map(pct).reset_index().drop(columns="iface_order")
    return md, mat


# ------------------------------------------------------------------ B
def b(env, out):
    df = load_series(RESULTS, env, "seria_b")
    if df.empty:
        print(f"B: brak przebiegów w results/{env}/seria_b", file=sys.stderr)
        return []
    df["atk_rejected_pct"] = (1 - df["attacker_ok_share"]) * 100
    df["legit_attack_ok_pct"] = df["attack_ok_share"] * 100
    cols = ["base_p95", "attack_p95", "recover_p95", "atk_rejected_pct", "legit_attack_ok_pct", "attacker_n"]
    summ = df.groupby(["tag", "iface", "config"])[cols].median().reset_index()
    summ["n"] = df.groupby(["tag", "iface", "config"]).size().values
    summ.to_csv(out / "b_napastnik.csv", index=False)

    tables = []
    for tag in sorted(summ.tag.unique()):
        s = summ[summ.tag == tag]
        meta = df[df.tag == tag].iloc[0]
        ifs = [(i, lab) for i, lab in IFACES if i in set(s.iface)]
        fig, axes = new_fig(len(ifs), f"B: legalni użytkownicy przy ataku ({tag}), C0 vs konfiguracje z ochroną",
                            f"env {env}; legalni {meta.get('param_LEGIT_RATE', '?')} req/s, napastnik {meta.get('param_ATTACK_RATE', '?')} req/s "
                            f"(jeden token); słupek = mediana p95 z {n_range(s.n)} powtórzeń, tylko poprawne odpowiedzi; "
                            "skala logarytmiczna", width=4.4, sharey=True)
        w = 0.26
        for ax, (iface, label) in zip(axes, ifs):
            g = s[s.iface == iface].set_index("config")
            cfgs = [c for c in ORDER if c in g.index]
            for k, c in enumerate(cfgs):
                for j, (ph, phl, col) in enumerate(PHASES):
                    v = g.loc[c, f"{ph}_p95"]
                    if np.isfinite(v):
                        ax.bar(k + (j - 1) * w, v, width=w - 0.03, color=col, zorder=3, label=phl if k == 0 else None)
            rej = g["atk_rejected_pct"]
            ax.set_xticks(range(len(cfgs)), [f"{c}\nnapastnik odrzucony: {num(rej[c], 0)}%" if np.isfinite(rej[c]) else c for c in cfgs],
                          color=INK, fontsize=8)
            ax.set_yscale("log")
            ax.yaxis.set_major_formatter(matplotlib.ticker.FuncFormatter(lambda v, _: f"{v:g}"))
            ax.grid(True, axis="y", which="major", color=GRID, linewidth=0.8, zorder=0)
            ax.set_title(label, loc="left", fontsize=10, color=INK)
        vals = s[["base_p95", "attack_p95", "recover_p95"]].values
        axes[0].set_ylim(np.nanmin(vals) * 0.7, np.nanmax(vals) * 1.6)
        axes[0].set_ylabel("p95 legalnych [ms]", color=INK)
        h, lab = axes[0].get_legend_handles_labels()
        fig.legend(h, lab, frameon=False, fontsize=8, loc="upper right", ncol=3, bbox_to_anchor=(0.99, 0.965))
        save(fig, out, f"b_napastnik{'' if summ.tag.nunique() == 1 else '_' + tag}.png")

        s = s.assign(io=s.iface.map({k: i for i, (k, _) in enumerate(IFACES)}), co=s.config.map({c: i for i, c in enumerate(ORDER)}))
        s = s.sort_values(["io", "co"])
        tables.append((tag, pd.DataFrame({
            "interfejs": s.iface.map(LABEL), "konf.": s.config,
            "p95 przed [ms]": s.base_p95.map(num), "p95 w trakcie [ms]": s.attack_p95.map(num),
            "p95 po [ms]": s.recover_p95.map(num),
            "legalni poprawni w trakcie": s.legit_attack_ok_pct.map(lambda v: num(v, 1) + "%"),
            "napastnik odrzucony": s.atk_rejected_pct.map(lambda v: num(v, 1) + "%"), "n": s.n,
        })))
    return tables


def main():
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("--env", default="gcp", help="katalog results/<env> dla wszystkich części (domyślnie gcp)")
    ap.add_argument("--a1-env")
    ap.add_argument("--a2-env")
    ap.add_argument("--b-env")
    ap.add_argument("--out", help="katalog wyjściowy (domyślnie analysis/plots/<env>_slajdy)")
    a = ap.parse_args()
    e1, e2, e3 = a.a1_env or a.env, a.a2_env or a.env, a.b_env or a.env
    out = Path(a.out) if a.out else ROOT / "analysis" / "plots" / f"{a.env}_slajdy"
    out.mkdir(parents=True, exist_ok=True)

    md = ["# Materiały na slajdy (analysis/plot_gcp.py)", "",
          f"Źródła: A1 `results/{e1}`, A2 `results/{e2}`, B `results/{e3}`.", ""]
    t1 = a1(e1, out)
    if t1 is not None:
        md += ["## Slajd 1: A1, punkt nasycenia C0 vs C2", "", "![](a1_nasycenie.png)", "", md_table(t1), ""]
    t2, mat = a2(e2, out)
    if t2 is not None:
        md += ["## Slajd 2: A2, narzut C0-C5", "", "![](a2_p95.png)", ""]
        if (out / "a2_cpu_na_zadanie.png").exists():
            md += ["![](a2_cpu_na_zadanie.png)", ""]
        md += ["Narzut p95 względem C0 (mediana z powtórzeń):", "", md_table(mat), "",
               "Szczegóły (mediany z powtórzeń; CPU app = CPU kontenera w fazie pomiaru w % jednego rdzenia; "
               "CPU/żąd. = ms czasu rdzenia na obsłużone żądanie):", "", md_table(t2), ""]
    t3 = b(e3, out)
    for tag, t in t3:
        img = f"b_napastnik{'' if len(t3) == 1 else '_' + tag}.png"
        md += [f"## Slajd 3: B, napastnik ({tag})", "", f"![]({img})", "", md_table(t), ""]
    (out / "slajdy.md").write_text("\n".join(md))
    print(out / "slajdy.md")
    if t1 is None and t2 is None and not t3:
        sys.exit("brak danych")


if __name__ == "__main__":
    main()
