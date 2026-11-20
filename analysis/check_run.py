"""Sprawdza jeden przebieg pod kątem zakłóceń: python analysis/check_run.py <wynik_bez_rozszerzenia>
Kryteria: load.disturbance (seria A ze stałym ruchem, DIST_CONFIGS) oraz przerwa w próbkach docker stats > 10 s
(każda seria; np. uśpienie laptopa).

Zapisuje <wynik>_check.json. Kody wyjścia: 0 = w porządku albo kryterium nie dotyczy przebiegu, 4 = zakłócony,
2 = błąd odczytu. Używany przez loadtests/run_matrix.sh do automatycznego ponawiania.
"""
import json
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from load import DIST_GAP_S, disturbance, load_points, sample_gap  # noqa: E402


def main(base):
    try:
        meta = json.loads(Path(base + "_meta.json").read_text())
        pts = load_points(base + "_points.csv.gz")
    except Exception as e:  # noqa: BLE001
        print(f"check_run: błąd odczytu {base}: {e}", file=sys.stderr)
        return 2
    if pts is None:
        print(f"check_run: brak punktów {base}", file=sys.stderr)
        return 2
    res = disturbance(pts, meta)
    gap = sample_gap(base + "_resources.csv")
    res["dist_sample_gap_s"] = gap
    if gap == gap and gap > DIST_GAP_S:  # przerwa w próbkach dotyczy każdej serii (np. uśpienie)
        res["dist_disturbed"] = True
        res["dist_reason"] = "; ".join(filter(None, [res["dist_reason"], f"przerwa w próbkach {gap:.0f} s"]))
    res = {k: (None if isinstance(v, float) and v != v else v) for k, v in res.items()}
    Path(base + "_check.json").write_text(json.dumps(res, ensure_ascii=False) + "\n")
    state = {None: "nie dotyczy", False: "OK", True: "ZAKŁÓCONY"}[res["dist_disturbed"]]
    print(f"check_run {Path(base).name}: {state} {res['dist_reason']}")
    return 4 if res["dist_disturbed"] else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1]))
