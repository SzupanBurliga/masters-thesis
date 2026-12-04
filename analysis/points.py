"""Strumieniowe czytanie latencji z <wynik>_points.csv.gz (k6) przy małym zużyciu pamięci.

Plik punktów k6 ma ~12 wierszy na żądanie (http_reqs, blocked, connecting, tls_handshaking, sending, waiting, ...),
a rampa REST O1 do 18 000 RPS to ~530 MB gz i ~150 mln wierszy. Wczytanie całości jako napisy zajmowało ~43x rozmiar
pliku w RAM (WSL padł 4 XII 2026). Tu gzip -dc | grep zostawia tylko wiersze *_req_duration, a pandas czyta je porcjami
po CHUNK wierszy, tylko z potrzebnych kolumn, od razu w typach liczbowych / kategoriach (~15 bajtów na żądanie).
"""
import subprocess

import numpy as np
import pandas as pd
from pandas.api.types import union_categoricals

LAT = ("http_req_duration", "grpc_req_duration")
CHUNK = 1_000_000
_DTYPES = {"metric_name": "category", "timestamp": "float64", "metric_value": "float32",
           "expected_response": "category", "status": "category", "scenario": "category"}


def latency_rows(path, extra=()):
    """Wiersze latencji: DataFrame t (float64, czas uniksowy k6), ms (float32), ok (bool) + kolumny z extra
    (np. "scenario", jako kategorie). ok = expected_response true (HTTP) albo status 0 (gRPC): błędy, 4xx (w tym 429)
    i odrzucenia nie są poprawne."""
    cols = ["metric_name", "timestamp", "metric_value", "expected_response", "status", *extra]
    pat = "^(metric_name|" + "|".join(LAT) + "),"
    zcat = subprocess.Popen(["gzip", "-dc", str(path)], stdout=subprocess.PIPE)
    grep = subprocess.Popen(["grep", "-E", pat], stdin=zcat.stdout, stdout=subprocess.PIPE)
    zcat.stdout.close()
    parts = []
    try:
        for c in pd.read_csv(grep.stdout, usecols=cols, chunksize=CHUNK, keep_default_na=False,
                             dtype={k: _DTYPES.get(k, "category") for k in cols}):
            ok = (c.expected_response.astype(str) == "true") | \
                 ((c.metric_name.astype(str) == "grpc_req_duration") & (c.status.astype(str) == "0"))
            part = pd.DataFrame({"t": c.timestamp.to_numpy(), "ms": c.metric_value.to_numpy(), "ok": ok.to_numpy()})
            for k in extra:
                part[k] = c[k]
            parts.append(part)
    finally:
        grep.stdout.close()
        rc_grep, rc_zcat = grep.wait(), zcat.wait()
    if rc_zcat != 0 or rc_grep not in (0, 1):
        raise RuntimeError(f"{path}: gzip -dc kod {rc_zcat}, grep kod {rc_grep}")
    if not parts:
        return pd.DataFrame({"t": np.array([], "float64"), "ms": np.array([], "float32"), "ok": np.array([], bool),
                             **{k: np.array([], object) for k in extra}})
    cats = {k: union_categoricals([p[k] for p in parts]) for k in extra}  # kategorie różne w porcjach
    out = pd.concat([p.drop(columns=list(extra)) for p in parts], ignore_index=True)
    for k in extra:
        out[k] = pd.Categorical(cats[k])
    return out
