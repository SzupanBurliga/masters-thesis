"""Wczytywanie wyników przebiegów z results/<env>/<seria>/ do jednej ramki danych."""
import json
import sys
from pathlib import Path

import numpy as np
import pandas as pd

sys.path.insert(0, str(Path(__file__).resolve().parent))
from points import LAT, latency_rows  # noqa: E402,F401

RESULTS = Path(__file__).resolve().parent.parent / "results"


def _trend(metrics, name):
    m = metrics.get(name) or {}
    return {k: m.get(k) for k in ("avg", "med", "p(90)", "p(95)", "p(99)", "max")}


def _resources(path):
    if not path.exists():
        return {"cpu_mean": None, "cpu_max": None, "mem_max_mib": None}
    df = pd.read_csv(path)
    if df.empty:
        return {"cpu_mean": None, "cpu_max": None, "mem_max_mib": None}
    cpu = df["cpu_perc"].str.rstrip("%").astype(float)

    def mib(s):
        s = str(s)
        for unit, f in (("GiB", 1024), ("MiB", 1), ("KiB", 1 / 1024)):
            if s.endswith(unit):
                return float(s[: -len(unit)]) * f
        return float("nan")

    return {"cpu_mean": cpu.mean(), "cpu_max": cpu.max(), "mem_max_mib": df["mem_used"].map(mib).max()}


# domyślne osie czasu serii B (sekundy), gdy meta nie zawiera nadpisania
B_DEFAULTS = {"LEGIT_ONLY": 120, "ATTACK_DUR": 300, "RECOVER": 180}


def _cpu_window(path, t0, t1):
    """Średnie CPU kontenera (docker stats, % jednego rdzenia) z próbek o czasie uniksowym w [t0, t1)."""
    path = Path(path)
    if not path.exists():
        return np.nan
    d = pd.read_csv(path, usecols=["ts", "cpu_perc"])
    d = d[(d.ts >= t0) & (d.ts < t1)]
    return float(d.cpu_perc.str.rstrip("%").astype(float).mean()) if len(d) else np.nan


def cpu_per_request(pts, meta, resources_path):
    """A2 (stały ruch): CPU aplikacji w fazie pomiaru i koszt CPU na obsłużone żądanie.

    measure_cpu: średnie CPU kontenera aplikacji (% rdzenia) w oknie pomiaru [WARMUP, WARMUP + DURATION) od pierwszego
    żądania (cpu_mean z całego pliku obejmuje też start, rozgrzewkę i wystygnięcie); measure_rps_ok: poprawne odpowiedzi
    na sekundę w tym oknie; cpu_ms_per_req = measure_cpu / 100 * 1000 / measure_rps_ok, czyli milisekundy czasu rdzenia
    na obsłużone żądanie. Przy stałym tempie różnice między C0-C5 pokazują narzut zabezpieczeń po stronie serwera
    niezależnie od kolejki (p50/p95 rosną z obciążeniem nieliniowo, CPU na żądanie nie)."""
    params = meta["params"]
    if meta.get("series") != "seria_a" or meta.get("tag", "").endswith("_ramp") or "t_min" not in pts.attrs:
        return {}
    W, D = _secs(params.get("WARMUP")), _secs(params.get("DURATION"))
    if not D:
        return {}
    w = _window(pts, W, W + D, "measure")
    rps_ok = float(w["ok"].sum()) / D
    cpu = _cpu_window(resources_path, pts.attrs["t_min"] + W, pts.attrs["t_min"] + W + D)
    return {"measure_cpu": cpu, "measure_rps_ok": rps_ok,
            "cpu_ms_per_req": cpu * 10 / rps_ok if rps_ok > 0 and np.isfinite(cpu) else np.nan}


def _secs(v, default=None):
    """'90s' | '10m' | '1h' | '120' -> sekundy."""
    if v in (None, ""):
        return default
    v = str(v)
    mult = {"s": 1, "m": 60, "h": 3600}
    return int(v[:-1]) * mult[v[-1]] if v[-1] in mult else int(v)


def load_points(path):
    """Czyta *_points.csv.gz (k6): tylko latencje; zwraca t (s od pierwszego żądania), ms, ok, scenario;
    attrs["t_min"] = czas uniksowy pierwszego żądania (do zestawienia z docker stats).

    ok = odpowiedź poprawna: expected_response=true (HTTP) lub status=0 (gRPC). Błędy, 4xx (w tym 429)
    i odrzucenia nie wchodzą do percentyli (zasada 11.3 planu). Czytanie strumieniowe (points.latency_rows).
    """
    path = Path(path)
    if not path.exists():
        return None
    df = latency_rows(path, extra=("scenario",))
    if df.empty:
        return None
    t_min = float(df["t"].min())
    df["t"] = df["t"] - t_min
    df.attrs["t_min"] = t_min
    return df


def _window(pts, t0, t1, scenario=None):
    m = (pts["t"] >= t0) & (pts["t"] < t1)
    if scenario is not None:
        m &= pts["scenario"] == scenario
    return pts[m]


def _stats(w, prefix):
    """<prefix>_pXX: tylko poprawne odpowiedzi (zasada 11.3 planu); <prefix>_all_pXX: wszystkie odpowiedzi, także
    odrzucone przez mechanizm (np. 413/429/422) — pokazuje, jak szybko mechanizm odrzuca (P6, pilotaż 19.11)."""
    good = w[w["ok"]]["ms"]
    row = {f"{prefix}_n": len(w), f"{prefix}_ok_share": float(w["ok"].mean()) if len(w) else np.nan}
    for q in (50, 95, 99):
        row[f"{prefix}_p{q}"] = float(np.percentile(good, q)) if len(good) else np.nan
        row[f"{prefix}_all_p{q}"] = float(np.percentile(w["ms"], q)) if len(w) else np.nan
    return row


RECOVERY_FLOOR_MS = 1.0  # próg szumu: przy bazie < 1 ms samo "+10%" jest węższe niż zmienność między oknami (P5)


def recovery_time(pts, scenario, t_end_attack, baseline_p95, step=10, factor=1.10, floor_ms=RECOVERY_FLOOR_MS):
    """Czas (s) od końca ataku do pierwszego okna `step` s, w którym p95 <= max(baza * factor, baza + floor_ms).
    NaN gdy nigdy (np. za krótkie wystygnięcie)."""
    if not np.isfinite(baseline_p95):
        return np.nan
    limit = max(baseline_p95 * factor, baseline_p95 + floor_ms)
    t = t_end_attack
    tmax = pts["t"].max()
    while t < tmax:
        w = _window(pts, t, t + step, scenario)
        good = w[w["ok"]]["ms"]
        if len(good) and np.percentile(good, 95) <= limit:
            return t - t_end_attack
        t += step
    return np.nan


# ---- wykrywanie zakłóconych przebiegów (noc 19/20.11: epizody spadku RPS i skoków p95 niezależne od konfiguracji) ----
DIST_RPS_FRAC = 0.95      # osiągnięty RPS w fazie pomiaru < 95% zadanego
DIST_JUMP_FACTOR = 3.0    # p95 okna 10 s > max(3 x mediana p95 okien, mediana + 50 ms)
# 50 ms dobrane empirycznie (20.11, 15 przebiegów C0 bez zastrzeżeń): najwyższe okno przekraczało w nich medianę
# o 0,0-27,1 ms (GraphQL C0 powt. 1: 27,1 ms; REST: do 19,7 ms), w epizodzie (zmienność powt. 4) o 770,4 ms.
# Przy +10 ms 4 z 15 czystych przebiegów dostałyby flagę.
DIST_JUMP_MIN_MS = 50.0
DIST_WIN = 10


def disturbance(pts, meta, configs=None):
    """Flaga zakłóconego przebiegu dla serii A ze stałym ruchem. Zwraca dict z kolumnami dist_*; dist_disturbed = None,
    gdy kryterium nie dotyczy przebiegu (inna seria, rampa albo konfiguracja spoza `configs`, domyślnie env DIST_CONFIGS
    lub "C0": lokalnie z TLS host jest nasycony, więc spadek RPS nie oznacza zakłócenia)."""
    import os
    configs = configs or os.environ.get("DIST_CONFIGS", "C0").split(",")
    out = {"dist_disturbed": None, "dist_reason": "", "dist_rps_frac": np.nan, "dist_max_win_p95": np.nan, "dist_median_win_p95": np.nan}
    params = meta["params"]
    if meta["series"] != "seria_a" or meta.get("tag", "").endswith("_ramp") or meta["config"] not in configs:
        return out
    W, D = _secs(params.get("WARMUP")), _secs(params.get("DURATION"))
    w = _window(pts, W, W + D, "measure")
    if w.empty:
        return out
    frac = len(w) / D / float(meta["rate"])
    good = w[w["ok"]]
    win = ((good["t"] - W) // DIST_WIN).astype(int)
    p95w = good.groupby(win)["ms"].apply(lambda x: np.percentile(x, 95))
    med, mx = float(p95w.median()), float(p95w.max())
    reasons = []
    if frac < DIST_RPS_FRAC:
        reasons.append(f"RPS {frac * 100:.1f}% zadanego")
    if mx > max(DIST_JUMP_FACTOR * med, med + DIST_JUMP_MIN_MS):
        reasons.append(f"skok p95 okna {mx:.1f} ms (mediana okien {med:.1f} ms)")
    out.update(dist_disturbed=bool(reasons), dist_reason="; ".join(reasons), dist_rps_frac=frac,
               dist_max_win_p95=mx, dist_median_win_p95=med)
    return out


DIST_GAP_S = 10.0  # odstęp między próbkami docker stats (co ~1-2 s) > 10 s = system zamrożony (np. uśpienie laptopa)


def sample_gap(resources_path):
    """Największy odstęp [s] między próbkami docker stats; NaN, gdy brak pliku. Przerwa > DIST_GAP_S unieważnia
    przebieg każdej serii (20.11: uśpienie laptopa w trakcie przebiegu, przerwy 1782 s i 2981 s)."""
    path = Path(resources_path)
    if not path.exists():
        return np.nan
    ts = pd.read_csv(path, usecols=["ts"])["ts"].sort_values()
    return float(ts.diff().max()) if len(ts) > 1 else np.nan


def point_metrics(pts, meta):
    """Metryki z okien czasowych, zależnie od serii. Prefiksy: measure_ (A), base_/attack_/recover_ (B-D)."""
    series, params = meta["series"], meta["params"]
    W, D, C = (_secs(params.get(k)) for k in ("WARMUP", "DURATION", "COOLDOWN"))
    if series == "seria_a":
        if meta.get("tag", "").endswith("_ramp"):
            return {}
        row = _stats(_window(pts, W, W + D, "measure"), "measure")
        row.update(disturbance(pts, meta))
        return row
    row = {}
    if series == "seria_b":
        base_end = _secs(params.get("LEGIT_ONLY"), B_DEFAULTS["LEGIT_ONLY"])
        att_end = base_end + _secs(params.get("ATTACK_DUR"), B_DEFAULTS["ATTACK_DUR"])
    else:  # C, D: tło od początku, atak w fazie pomiarowej
        base_end, att_end = W, W + D
    # B: pierwsze 25% okna samych legalnych odrzucamy (start połączeń); C/D: baza = druga połowa rozgrzewki (P7),
    # bo początek rozgrzewki obejmuje nawiązywanie połączeń (np. gRPC C5 w pilotażu: base_p95 35 ms)
    base_start = 0.25 * base_end if series == "seria_b" else 0.5 * base_end
    row.update(_stats(_window(pts, base_start, base_end, "legit"), "base"))
    row.update(_stats(_window(pts, base_end, att_end, "legit"), "attack"))
    row.update(_stats(_window(pts, att_end, pts["t"].max() + 1, "legit"), "recover"))
    atk = [s for s in pts["scenario"].unique() if s not in ("legit",)]
    if atk:
        row.update(_stats(_window(pts, base_end, att_end, atk[0]), "attacker"))
    row["recovery_s"] = recovery_time(pts, "legit", att_end, row.get("base_p95", np.nan))
    return row


def load_series(results_dir, env, series, keep=None):
    """keep: opcjonalny filtr keep(meta) -> bool, sprawdzany przed wczytaniem punktów (np. pominięcie ramp A1,
    których pliki punktów są duże, gdy potrzebne są tylko przebiegi A2 z tego samego katalogu)."""
    rows = []
    for meta_path in sorted(Path(results_dir, env, series).glob("*_meta.json")):
        base = str(meta_path)[: -len("_meta.json")]
        meta = json.loads(meta_path.read_text())
        if keep is not None and not keep(meta):
            continue
        summary_path = Path(base + ".json")
        if not summary_path.exists():
            continue
        metrics = json.loads(summary_path.read_text())["metrics"]
        row = {k: meta[k] for k in ("env", "series", "iface", "op", "tag", "config", "rep", "rate", "oom_killed", "restart_count", "k6_exit")}
        row.update({f"param_{k}": v for k, v in meta["params"].items()})
        # UWAGA: poniższe percentyle z podsumowania k6 obejmują także odpowiedzi błędne i wszystkie fazy;
        # do pracy używaj kolumn z load_points (measure_*, base_*, attack_*, recover_*).
        # opóźnienia: dla serii A faza pomiarowa; dla B-D osobno legalni i napastnik
        for label, suffixes in (("measure", ["{phase:measure}"]), ("legit", ["{who:legit}"]), ("attacker", ["{who:attacker}"])):
            for proto, mname in (("http", "http_req_duration"), ("grpc", "grpc_req_duration")):
                for suf in suffixes:
                    t = _trend(metrics, mname + suf)
                    if t["avg"] not in (None, 0):
                        row.update({f"{label}_{k}": v for k, v in t.items()})
        row["http_failed_rate"] = (metrics.get("http_req_failed") or {}).get("value")
        row["checks_rate"] = (metrics.get("checks") or {}).get("value")
        row["iterations"] = (metrics.get("iterations") or {}).get("count")
        # rozmiar ładunku napastnika (seria C, D): bajty na drucie (HTTP: treść, gRPC: zakodowana wiadomość) i pozycje
        pb, pi = metrics.get("attack_payload_bytes") or {}, metrics.get("attack_payload_items") or {}
        row["payload_bytes_min"], row["payload_bytes_max"] = pb.get("min"), pb.get("max")
        row["payload_items"] = pi.get("max")
        pts = load_points(base + "_points.csv.gz")
        if pts is not None:
            row.update(point_metrics(pts, meta))
            row.update(cpu_per_request(pts, meta, base + "_resources.csv"))
        del pts  # jeden plik punktów w pamięci na raz
        row.update(_resources(Path(base + "_resources.csv")))
        row["dist_sample_gap_s"] = sample_gap(base + "_resources.csv")
        if np.isfinite(row["dist_sample_gap_s"]) and row["dist_sample_gap_s"] > DIST_GAP_S:
            row["dist_disturbed"] = True
            row["dist_reason"] = "; ".join(filter(None, [row.get("dist_reason", ""), f"przerwa w próbkach {row['dist_sample_gap_s']:.0f} s"]))
        rows.append(row)
    return pd.DataFrame(rows)


if __name__ == "__main__":
    env, series = (sys.argv[1:3] + ["local", "seria_a"])[:2] if len(sys.argv) < 3 else sys.argv[1:3]
    df = load_series(RESULTS, env, series)
    pd.set_option("display.width", 200)
    print(df.drop(columns=[c for c in df.columns if c.startswith("param_")]).to_string())
