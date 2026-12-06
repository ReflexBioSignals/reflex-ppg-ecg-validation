"""Synthetic ECG-R / finger-PPG beat-time generator with known ground truth, and the
experiments used in the review. Run:  python3 -I simulate.py  (prints JSON-ish results)
"""
from __future__ import annotations
import json, sys
import numpy as np
sys.path.insert(0, __import__("os").path.dirname(__import__("os").path.abspath(__file__)))
from beatmatch import v03_compare, match_beats, metrics, MatchConfig, SwiftRangeTrap, rmssd, tolerance_sensitivity
from simgen import subject, degrade


def r3(x):
    if isinstance(x, dict):
        return {k: r3(v) for k, v in x.items()}
    if isinstance(x, (float, np.floating)):
        return round(float(x), 2)
    return x


OUT = {}

# ---------------------------------------------------------------------------
# E1. Tolerance truncation + "consecutive only" survivorship (v0.3 matcher)
# A mediocre sensor: 8 ms jitter + three 10 s motion episodes.
# ---------------------------------------------------------------------------
R, P, pat = subject(seed=11, pat_drift_ms=0)
motion = [(60, 70), (150, 160), (230, 240)]
det = degrade(P, seed=12, jitter_ms=8, motion=motion)
rows = []
for tol in (0.15, 0.10, 0.05, 0.03, 0.02):
    o = v03_compare(R, det, lag=0.25, tol=tol)
    rows.append(dict(tol_ms=tol * 1000, se=o["matched"] / len(R), compared=o["compared"],
                     mae=o.get("mae"), p95=o.get("p95")))
new = metrics(R, det, match_beats(R, det))
new.pop("index_check")
OUT["E1_tolerance"] = dict(v03=[r3(r) for r in rows], proposed=r3(new),
                          proposed_tolerance_sensitivity=[r3(r) for r in tolerance_sensitivity(R, det)])

# ---------------------------------------------------------------------------
# E2. Fixed lag vs drifting PAT; wrong fiducial (systolic peak ~ +150 ms) -> zero matches
# ---------------------------------------------------------------------------
R, P, pat = subject(seed=21, pat_drift_ms=60)
det = degrade(P, seed=22, jitter_ms=4)
e2 = {}
for tol in (0.10, 0.05):
    o = v03_compare(R, det, lag=0.25, tol=tol)
    e2[f"v03_tol{int(tol*1000)}"] = dict(se=o["matched"] / len(R), compared=o["compared"], mae=o.get("mae"))
try:
    v03_compare(R, det + 0.15, lag=0.25, tol=0.10)
    e2["v03_wrong_fiducial"] = "no trap"
except SwiftRangeTrap as ex:
    e2["v03_wrong_fiducial"] = "zero matches -> Swift runtime trap (app crash)"
m = metrics(R, det + 0.15, match_beats(R, det + 0.15))
e2["proposed_wrong_fiducial"] = dict(se=m["se"], lag0_ms=m["lag0"] * 1000, mae=m["conditional"]["mae"])
m = metrics(R, det, match_beats(R, det))
e2["proposed_drift"] = dict(se=m["se"], mae=m["conditional"]["mae"])
OUT["E2_lag"] = r3(e2)

# ---------------------------------------------------------------------------
# E3. Off-by-one correspondence looks plausible at rest.
# Clock offset wrong by exactly one RR (e.g. offset chosen to maximise match count).
# ---------------------------------------------------------------------------
e3 = {}
for label, kw in (("rest_low_hrv", dict(white_ms=6, rsa_ms=10)),
                  ("rest_normal", dict(white_ms=12, rsa_ms=25)),
                  ("paced_6pm", dict(white_ms=12, rsa_ms=120, resp_hz=0.1))):
    R, P, pat = subject(seed=31, **kw)
    det = degrade(P, seed=32, jitter_ms=4)
    rr = np.median(np.diff(R))
    ok = v03_compare(R, det, lag=0.25, tol=0.10)
    off = v03_compare(R, det - rr, lag=0.25, tol=0.10)   # one beat early
    # yield vs offset sweep
    offs = np.arange(-2.0, 2.0, 0.01)
    yields = []
    for d in offs:
        try:
            yields.append(v03_compare(R, det + d, lag=0.25, tol=0.10)["matched"] / len(R))
        except SwiftRangeTrap:
            yields.append(0.0)
    yields = np.array(yields)
    peaks = offs[(yields > 0.9)]
    pc = metrics(R, det, match_beats(R, det))["index_check"]
    pb = metrics(R, det - rr, match_beats(R, det - rr))["index_check"]
    e3[label] = dict(rmssd_true=rmssd(1000 * np.diff(R)), mae_correct=ok["mae"], mae_off_by_one=off["mae"],
                     se_off_by_one=off["matched"] / len(R),
                     offsets_with_yield_gt90=sorted(set(np.round(peaks, 1).tolist())),
                     proposed_check_correct=(round(pc["min_ratio"], 2), pc["verdict"]),
                     proposed_check_off_by_one=(round(pb["min_ratio"], 2), pb["verdict"]))
OUT["E3_off_by_one"] = r3(e3)

# ---------------------------------------------------------------------------
# E4. Fiducial jitter inflates RMSSD: RMSSD_meas^2 ~= RMSSD_true^2 + 6 sigma^2
# ---------------------------------------------------------------------------
e4 = []
for white, rsa in ((3, 6), (8, 15), (20, 40)):
    R, P, pat = subject(seed=41, white_ms=white, rsa_ms=rsa, pat_resp_ms=0, pat_white_ms=0)
    rt = rmssd(1000 * np.diff(R))
    for sig in (2, 5, 10):
        det = degrade(P, seed=42, jitter_ms=sig)
        rm = rmssd(1000 * np.diff(det))
        e4.append(dict(rmssd_true=rt, sigma_ms=sig, rmssd_meas=rm, predicted=np.sqrt(rt ** 2 + 6 * sig ** 2),
                       bias_pct=100 * (rm / rt - 1)))
    # 30 fps, no sub-frame interpolation
    det = degrade(P, seed=42, jitter_ms=0.5, fps=30, interp=False)
    rm = rmssd(1000 * np.diff(det))
    e4.append(dict(rmssd_true=rt, sigma_ms="30fps-quantised", rmssd_meas=rm,
                   predicted=np.sqrt(rt ** 2 + 6 * (1000 / 30) ** 2 / 12), bias_pct=100 * (rm / rt - 1)))
OUT["E4_rmssd_inflation"] = [r3(r) for r in e4]

# ---------------------------------------------------------------------------
# E5. Clock drift barely touches IBIs; it shows up as an apparent PAT trend.
# ---------------------------------------------------------------------------
ppm = 40
R, P, pat = subject(seed=51)
det = degrade(P, seed=52, jitter_ms=3)
ref_drifted = R * (1 + ppm * 1e-6)   # reference clock runs fast, uncorrected
m0 = metrics(R, det, match_beats(R, det)); m1 = metrics(ref_drifted, det, match_beats(ref_drifted, det))
OUT["E5_drift"] = r3(dict(ppm=ppm, ibi_bias_ms_at_1s=ppm * 1e-6 * 1000, offset_after_300s_ms=ppm * 1e-6 * 300 * 1000,
                         mae_no_drift=m0["conditional"]["mae"], mae_40ppm=m1["conditional"]["mae"],
                         bias_no_drift=m0["conditional"]["bias"], bias_40ppm=m1["conditional"]["bias"]))

# ---------------------------------------------------------------------------
# E6. Separating detection noise from physiological PAT change (lag-1 autocovariance)
# ---------------------------------------------------------------------------
e6 = []
for breath, resp_hz, rsa in (("paced_6pm", 0.1, 80), ("spont_15pm", 0.25, 25)):
    for sig in (3, 6, 10):
        for pat_resp in (3, 8):
            R, P, pat = subject(seed=61, pat_resp_ms=pat_resp, pat_white_ms=0.0, resp_hz=resp_hz, rsa_ms=rsa)
            det = degrade(P, seed=62, jitter_ms=sig)
            m = metrics(R, det, match_beats(R, det))
            e6.append(dict(breathing=breath, true_sigma_ms=sig, pat_resp_ms=pat_resp,
                           est_sigma_ms=m["white_pat_residual_ms"], conditional_rmse=m["conditional"]["rmse"]))
OUT["E6_noise_decomposition"] = [r3(r) for r in e6]

# ---------------------------------------------------------------------------
# E7. BLE-arrival clock mapping for H10: lower-envelope fit vs truth.
# ---------------------------------------------------------------------------
rng = np.random.default_rng(71)
dur = 600; fs = 130; per = 73
true_off, true_ppm = 12345.678, 35.0
dev_last = np.arange(per, int(dur * fs), per) / fs                  # device time of last sample
host_true = true_off + dev_last * (1 + true_ppm * 1e-6)
lat = 0.008 + rng.uniform(0, 0.030, len(dev_last)) + rng.exponential(0.010, len(dev_last))
retry = rng.random(len(lat)) < 0.03
lat[retry] += rng.uniform(0.05, 0.4, retry.sum())  # BLE retransmissions / stalls
arrive = host_true + lat
win = 30.0
xs, ys = [], []
for a in np.arange(0, dur, win):
    s = (dev_last >= a) & (dev_last < a + win)
    if s.sum() < 5: continue
    k = np.argmin(arrive[s] - dev_last[s])
    xs.append(dev_last[s][k]); ys.append((arrive[s] - dev_last[s])[k])
slope, icpt = np.polyfit(xs, ys, 1)
est = lambda d: d + icpt + slope * d
err = est(dev_last) - host_true
naive = arrive - host_true
OUT["E7_ble_sync"] = r3(dict(est_ppm=slope * 1e6, true_ppm=true_ppm, mapping_bias_ms=1000 * err.mean(),
                             mapping_sd_ms=1000 * err.std(), naive_arrival_mean_ms=1000 * naive.mean(),
                             naive_arrival_p99_ms=1000 * np.percentile(naive, 99),
                             min_latency_ms=1000 * lat.min()))

if __name__ == "__main__":
    print(json.dumps(OUT, indent=1, default=str))
