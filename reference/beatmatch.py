"""Reflex beat matching — reference implementation v1.1 + v0.3 port for comparison.

Rules this file enforces:
  1. Matching uses event TIMES only, never interval errors.
  2. The match tolerance is fixed in config; because ANY window truncates large errors,
     every report also carries a tolerance-sensitivity table (80/150/250 ms).
  3. Accuracy is scored per REFERENCE interval: each is either measured (error), missing,
     or inside a device gap. Nothing is dropped; gaps are time without output, not errors.
  4. Correspondence is verified in windows over shifts up to +-12 beats; a failure is a
     sync failure, reported, never silently excluded.
  5. Interval error is always shown beside a no-information baseline (skill score).

Times are seconds on one common (host) timeline after clock mapping.
"""
from __future__ import annotations
import numpy as np
from dataclasses import dataclass, field

# ---------------------------------------------------------------------------
# v0.3 BeatComparator, ported line-for-line from Comparison.swift
# ---------------------------------------------------------------------------
class SwiftRangeTrap(RuntimeError):
    """`for i in 1..<matched.count` traps in Swift when matched.count == 0."""


def v03_compare(ref, cand, lag, tol=0.10):
    ref = list(ref); cand = list(cand)
    matched = []
    used = set()
    c = 0
    for r, t in enumerate(ref):
        target = t + lag
        while c < len(cand) and cand[c] < target - tol:
            c += 1
        best = None
        for j in range(c, min(c + 2, len(cand))):
            if j in used:
                continue
            if abs(cand[j] - target) <= tol and (best is None or abs(cand[j] - target) < abs(cand[best] - target)):
                best = j
        if best is not None:
            matched.append((r, best, t, cand[best]))
            used.add(best)
            c = best + 1
    if len(matched) == 0:
        raise SwiftRangeTrap("Fatal error: Range requires lowerBound <= upperBound")
    errs = []
    for i in range(1, len(matched)):
        p, q = matched[i - 1], matched[i]
        if not (q[0] == p[0] + 1 and q[1] == p[1] + 1):
            continue
        errs.append(1000 * (q[3] - p[3]) - 1000 * (q[2] - p[2]))
    errs = np.array(errs)
    out = dict(matched=len(matched), compared=len(errs), ref_n=len(ref), cand_n=len(cand))
    if len(errs):
        s = np.sort(np.abs(errs))
        out.update(bias=errs.mean(), mae=np.abs(errs).mean(), rmse=np.sqrt((errs ** 2).mean()),
                   p95=s[int(np.ceil(0.95 * len(s))) - 1])
    return out



# ---------------------------------------------------------------------------
# Proposed matcher
# ---------------------------------------------------------------------------
@dataclass
class MatchConfig:
    pat_window: tuple = (0.08, 0.55)   # physiological prior for ECG R -> finger fiducial (s)
    tol: float = 0.15                  # half-width around tracked lag (s); fixed BEFORE seeing results
    track_half: int = 15               # rolling-median half-width (matched beats) for lag tracking
    bin_s: float = 0.005               # histogram bin for coarse lag mode
    gap_factor: float = 3.0            # candidate interval > gap_factor * median RR = device gap
    index_window: int = 90             # intervals per correspondence-check window
    index_max_shift: int = 12          # shifts searched: +-1..+-12 beats (> one slow breath)
    index_pass_ratio: float = 1.2      # window passes if ratio >= 1.2
    index_error_ratio: float = 1.5     # window is index_error if ratio < 1/1.5 (calibrated:
                                       # 2/450 false alarms, only in no-HRV-information cases)
    baseline_k: int = 5                # no-information baseline: mean of previous k RR

    def validate(self):
        lo, hi = self.pat_window
        if not (np.isfinite(lo) and np.isfinite(hi) and 0 <= lo < hi):
            raise ValueError("pat_window must satisfy 0 <= lo < hi")
        if not (self.bin_s > 0 and self.bin_s * 5 <= hi - lo):
            raise ValueError("bin_s must be > 0 and at most a fifth of the PAT window")
        if not (0 < self.tol < 1):
            raise ValueError("tol must be in (0, 1) s")
        if self.track_half < 1 or self.index_window < 30 or self.index_max_shift < 1 or self.baseline_k < 1:
            raise ValueError("track_half, index_window, index_max_shift, baseline_k out of range")
        if not (self.gap_factor > 1 and self.index_pass_ratio > 1 and self.index_error_ratio > 1):
            raise ValueError("gap_factor and index_pass_ratio must exceed 1")


def _check_events(x, name):
    x = np.asarray(x, float)
    if x.ndim != 1 or not np.all(np.isfinite(x)) or np.any(np.diff(x) <= 0):
        raise ValueError(f"{name}: event times must be finite and strictly increasing")
    return x


@dataclass
class MatchResult:
    pairs: np.ndarray                  # (k,2) int: ref index, cand index
    lag0: float
    lag_at_ref: np.ndarray             # tracked lag evaluated at each ref beat
    ambiguous_ref: int
    index_check: dict = field(default_factory=dict)
    lag_peak_ratio: float = np.nan


def _coarse_lag(ref, cand, cfg):
    lo, hi = cfg.pat_window
    d = []
    j0 = 0
    for t in ref:
        while j0 < len(cand) and cand[j0] < t + lo:
            j0 += 1
        j = j0
        while j < len(cand) and cand[j] <= t + hi:
            d.append(cand[j] - t); j += 1
    if not d:
        return np.nan, np.nan
    nb = int(np.floor((hi - lo) / cfg.bin_s + 0.5))       # round half up (same in Swift)
    d = np.asarray(d)
    idx = np.clip(np.floor((d - lo) / cfg.bin_s).astype(int), 0, nb - 1)
    h = np.bincount(idx, minlength=nb).astype(float)
    e = lo + cfg.bin_s * np.arange(nb + 1)
    hs = np.convolve(h, np.ones(5), mode="same")          # integer 5-bin moving sum (exact)
    i = int(np.argmax(hs))
    lag0 = 0.5 * (e[i] + e[i + 1])
    centre = (np.abs(0.5 * (e[:-1] + e[1:]) - lag0) <= 0.025)
    bg = float(np.median(hs[~centre])) if (~centre).any() else 0.0
    return lag0, float(hs[i] / max(bg, 1.0))              # diagnostic only


def _align(ref, cand, lag_at_ref, tol):
    """Maximum-weight order-preserving one-to-one matching on sparse edges.
    weight = 1 - 1e-3*|dev|/tol  -> maximise matches first, then closeness."""
    edges = []  # (i, j, w)
    j0 = 0
    for i, t in enumerate(ref):
        target = t + lag_at_ref[i]
        while j0 < len(cand) and cand[j0] < target - tol:
            j0 += 1
        j = j0
        while j < len(cand) and cand[j] <= target + tol:
            edges.append((i, j, 1.0 - 1e-3 * abs(cand[j] - target) / tol)); j += 1
    if not edges:
        return np.zeros((0, 2), int), 0
    # Fenwick tree over j for prefix max of (score, edge index)
    n = len(cand)
    tree_v = np.full(n + 1, -np.inf); tree_k = np.full(n + 1, -1, int)

    def query(j):  # max over cand index < j  (1-based prefix j)
        v, k = -np.inf, -1
        while j > 0:
            if tree_v[j] > v: v, k = tree_v[j], tree_k[j]
            j -= j & -j
        return v, k

    def update(j, v, k):
        j += 1
        while j <= n:
            if v > tree_v[j]: tree_v[j], tree_k[j] = v, k
            j += j & -j

    score = np.zeros(len(edges)); back = np.full(len(edges), -1, int)
    ambiguous = 0
    e = 0
    while e < len(edges):
        i = edges[e][0]; g = [e]
        while e + 1 < len(edges) and edges[e + 1][0] == i:
            e += 1; g.append(e)
        if len(g) > 1:
            ambiguous += 1
        for k in g:
            _, j, w = edges[k]
            v, kb = query(j)
            score[k] = (0 if v == -np.inf else v) + w
            back[k] = kb
        for k in g:
            update(edges[k][1], score[k], k)
        e += 1
    k = int(np.argmax(score)); pairs = []
    while k >= 0:
        pairs.append((edges[k][0], edges[k][1])); k = back[k]
    return np.array(pairs[::-1], int), ambiguous


def match_beats(ref, cand, cfg: MatchConfig = MatchConfig()):
    cfg.validate()
    ref = _check_events(ref, "reference"); cand = _check_events(cand, "candidate")
    empty = MatchResult(np.zeros((0, 2), int), np.nan, np.full(len(ref), np.nan), 0,
                        dict(verdict="insufficient_data", windows=[]), np.nan)
    if len(ref) == 0 or len(cand) == 0:
        return empty
    lag0, ratio = _coarse_lag(ref, cand, cfg)
    if not np.isfinite(lag0):
        return empty
    lag = np.full(len(ref), lag0)
    pairs, amb = _align(ref, cand, lag, cfg.tol)
    if len(pairs) >= 5:
        dl = cand[pairs[:, 1]] - ref[pairs[:, 0]]
        h = cfg.track_half
        med = np.array([np.median(dl[max(0, k - h):k + h + 1]) for k in range(len(dl))])
        lag = np.interp(np.arange(len(ref)), pairs[:, 0], med)
        pairs, amb = _align(ref, cand, lag, cfg.tol)
    return MatchResult(pairs, lag0, lag, amb, index_check(ref, cand, pairs, cfg), ratio)


def _robust_sd(d):
    """SD after discarding points beyond 5 MADs of the median (outlier-safe, low variance)."""
    m = np.median(d); mad = np.median(np.abs(d - m))
    keep = np.abs(d - m) <= 5 * max(mad, 1e-9)
    return float(np.std(d[keep]))


def index_check(ref, cand, pairs, cfg: MatchConfig = MatchConfig()):
    """Independent check of beat correspondence, run in windows of `index_window` intervals.

    A time-domain matcher cannot tell beat n from beat n+s if the clock mapping is off by
    about s beats. So we test the interval sequence: for each window and each shift s,
    D(s) = robust SD of (PPI[i+s] - RR[i]). Correct correspondence => D(0) is clearly lowest.
      ratio = min_{s != 0} D(s) / D(0)
      ratio >= 1.2           -> window 'pass'
      ratio <  1/1.5         -> window 'index_error'
      otherwise              -> window 'unverifiable'
    Recording: any index_error window -> 'index_error'; all windows pass -> 'pass';
    else 'unverifiable'. Verdicts accept or reject whole windows/recordings only; they never
    select individual beats. The clock mapping (uncertainty << RR/2) is the PRIMARY source of
    correspondence; this check is the independent backstop."""
    ref = np.asarray(ref, float); cand = np.asarray(cand, float)
    rr, pp = [], []
    for (i0, j0), (i1, j1) in zip(pairs[:-1], pairs[1:]):
        ok = (i1 == i0 + 1 and j1 == j0 + 1)
        rr.append(1000 * (ref[i1] - ref[i0]) if ok else np.nan)
        pp.append(1000 * (cand[j1] - cand[j0]) if ok else np.nan)
    rr, pp = np.array(rr), np.array(pp)
    n = len(rr); S = cfg.index_max_shift; W = cfg.index_window
    windows = []
    for w0 in range(0, n, W):
        w1 = min(w0 + W, n)
        if w1 - w0 < 30:
            continue
        D = {}
        for s in range(-S, S + 1):
            i = np.arange(w0, w1); i = i[(i + s >= 0) & (i + s < n)]
            a, b = rr[i], pp[i + s]
            g = np.isfinite(a) & np.isfinite(b)
            D[s] = _robust_sd(b[g] - a[g]) if g.sum() >= 30 else np.nan
        others = [v for k, v in D.items() if k != 0 and np.isfinite(v)]
        if not np.isfinite(D[0]) or not others:
            continue
        r = min(others) / max(D[0], 1e-9)
        v = "pass" if r >= cfg.index_pass_ratio else ("index_error" if r < 1 / cfg.index_error_ratio else "unverifiable")
        best = min((k for k in D if k != 0 and np.isfinite(D[k])), key=lambda k: D[k])
        windows.append(dict(start=w0, end=w1, ratio=float(r), best_other_shift=int(best), verdict=v))
    if not windows:
        verdict = "insufficient_data"
    elif any(w["verdict"] == "index_error" for w in windows):
        verdict = "index_error"
    elif all(w["verdict"] == "pass" for w in windows):
        verdict = "pass"
    else:
        verdict = "unverifiable"
    return dict(verdict=verdict, windows=windows,
                min_ratio=min((w["ratio"] for w in windows), default=np.nan))


def white_pat_residual_ms(ref, cand, pairs, window=7):
    """White residual of the PAT series (ms) after a quadratic Savitzky-Golay smoother.
    Estimates combined WHITE fiducial noise (ECG + optical) only where physiological PAT is
    smooth beat to beat (paced 6/min breathing). It overestimates when PAT oscillates fast
    (normal breathing) and UNDERestimates correlated detector noise and frame quantisation.
    Quote it only from paced-breathing segments. Requires >= 40 matched beats."""
    ref = np.asarray(ref, float); cand = np.asarray(cand, float)
    if len(pairs) < 40:
        return np.nan
    runs, cur = [], [pairs[0]]
    for p, q in zip(pairs[:-1], pairs[1:]):
        if q[0] == p[0] + 1 and q[1] == p[1] + 1:
            cur.append(q)
        else:
            runs.append(cur); cur = [q]
    runs.append(cur)
    h = np.array([-2, 3, 6, 7, 6, 3, -2]) / 21.0           # window 7, quadratic
    k = 1 - 2 * h[3] + np.sum(h ** 2)                      # = 2/3
    res = []
    for r in runs:
        if len(r) < 3 * window:
            continue
        r = np.array(r)
        d = 1000 * (cand[r[:, 1]] - ref[r[:, 0]])
        res.append(d[3:-3] - np.convolve(d, h[::-1], mode="valid"))
    if not res:
        return np.nan
    return float(np.sqrt(np.var(np.concatenate(res)) / k))


# ---------------------------------------------------------------------------
# Metrics
# ---------------------------------------------------------------------------
def _summ(x):
    x = np.asarray(x, float)
    if len(x) == 0:
        return dict(n=0)
    a = np.abs(x)
    return dict(n=len(x), bias=float(x.mean()), mae=float(a.mean()), rmse=float(np.sqrt((x ** 2).mean())),
                p95=float(np.percentile(a, 95)), max=float(a.max()))


def _rmssd_seq(x):
    """RMSSD over successive pairs where both values exist (NaN marks missing)."""
    x = np.asarray(x, float)
    d = np.diff(x); d = d[np.isfinite(d)]
    return float(np.sqrt(np.mean(d ** 2))) if len(d) >= 2 else np.nan


def rmssd(ibi_ms):
    return _rmssd_seq(ibi_ms)


def metrics(ref, cand, res: MatchResult, cfg: MatchConfig = MatchConfig()):
    ref = np.asarray(ref, float); cand = np.asarray(cand, float)
    pairs = res.pairs; tp = len(pairs)
    out = dict(tp=tp, lag0=res.lag0, lag_peak_ratio=res.lag_peak_ratio, ambiguous_ref=res.ambiguous_ref,
               index_check=res.index_check)
    if tp == 0 or len(ref) < 2 or len(cand) < 2:
        out.update(se=0.0, ppv=0.0, fn=len(ref), fp=len(cand), ref_in_overlap=0, cand_in_overlap=0,
                   coverage=0.0, conditional=dict(n=0), delivered=dict(n=0), delivered_missing=0,
                   delivered_gap=0, delivered_coverage=0.0, baseline_mae=np.nan, skill=np.nan,
                   rmssd_ref=np.nan, rmssd_delivered=np.nan, white_pat_residual_ms=np.nan)
        return out
    lag = res.lag_at_ref; tol = cfg.tol
    # overlap: reference beats whose expected arrival lies within the candidate recording,
    # candidate beats within the reference recording (lag-shifted)
    exp = ref + lag
    ref_in = (exp >= cand[0] - tol) & (exp <= cand[-1] + tol)
    cand_in = (cand >= exp[0] - tol) & (cand <= exp[-1] + tol)
    n_ref, n_cand = int(ref_in.sum()), int(cand_in.sum())
    m_ref = {int(i): int(j) for i, j in pairs}
    rr = 1000 * np.diff(ref)                       # rr[i-1] = RR ending at ref beat i
    med_rr = float(np.median(rr))
    # Layer 2: matched intervals (consecutive in both)
    cond, cond_i = [], []
    for (i0, j0), (i1, j1) in zip(pairs[:-1], pairs[1:]):
        if i1 == i0 + 1 and j1 == j0 + 1:
            cond.append(1000 * (cand[j1] - cand[j0]) - rr[i1 - 1]); cond_i.append(int(i1))
    cond = np.array(cond); cond_i = np.array(cond_i, int)
    # Layer 3: per reference interval, what did the device deliver?
    deliv, deliv_seq, n_missing, n_gap, n_ref_int = [], [], 0, 0, 0
    for i in range(1, len(ref)):
        if not (ref_in[i] and ref_in[i - 1]):
            continue
        n_ref_int += 1
        j = m_ref.get(i)
        if j is None or j < 1:
            n_missing += 1; deliv_seq.append(np.nan); continue
        ibi = 1000 * (cand[j] - cand[j - 1])
        if ibi > cfg.gap_factor * med_rr:
            n_gap += 1; deliv_seq.append(np.nan); continue
        deliv.append(ibi - rr[i - 1]); deliv_seq.append(ibi)
    # No-information baseline on the same intervals as Layer 2: predict RR_i by the mean
    # of the previous k reference RRs. Skill = 1 - MAE_device / MAE_baseline.
    k = cfg.baseline_k
    sel = cond_i >= k + 1
    if sel.sum() >= 10:
        base = np.array([abs(rr[i - 1] - rr[i - 1 - k:i - 1].mean()) for i in cond_i[sel]])
        baseline_mae = float(base.mean())
        skill = float(1 - np.abs(cond[sel]).mean() / max(baseline_mae, 1e-9))
    else:
        baseline_mae, skill = np.nan, np.nan
    ref_seq = [rr[i - 1] for i in range(1, len(ref)) if ref_in[i] and ref_in[i - 1]]
    out.update(se=tp / max(1, n_ref), ppv=tp / max(1, n_cand), fn=n_ref - tp, fp=n_cand - tp,
               ref_in_overlap=n_ref, cand_in_overlap=n_cand,
               coverage=len(cond) / max(1, n_ref_int),
               conditional=_summ(cond), delivered=_summ(deliv),
               delivered_missing=n_missing, delivered_gap=n_gap,
               delivered_coverage=len(deliv) / max(1, n_ref_int),
               baseline_mae=baseline_mae, skill=skill,
               rmssd_ref=_rmssd_seq(ref_seq), rmssd_delivered=_rmssd_seq(deliv_seq),
               white_pat_residual_ms=white_pat_residual_ms(ref, cand, pairs))
    return out


def tolerance_sensitivity(ref, cand, cfg: MatchConfig = MatchConfig(), tols=(0.08, 0.15, 0.25)):
    """Mandatory companion table: how matched-interval error moves with the tolerance.
    If MAE/p95 grow materially with tolerance, large errors are being relabelled as
    missed+extra beats and the primary numbers are optimistic."""
    rows = []
    for t in tols:
        c = MatchConfig(**{**cfg.__dict__, "tol": t})
        m = metrics(ref, cand, match_beats(ref, cand, c), c)
        rows.append(dict(tol_ms=1000 * t, se=m["se"], ppv=m["ppv"], n=m["conditional"].get("n", 0),
                         mae=m["conditional"].get("mae", np.nan), p95=m["conditional"].get("p95", np.nan)))
    return rows
