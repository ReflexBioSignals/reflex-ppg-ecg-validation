"""Synthetic ECG-R / finger-PPG beat-time generator with known ground truth."""
import numpy as np


def subject(seed=0, dur=300.0, hr=65.0, white_ms=12.0, resp_hz=0.25, rsa_ms=25.0,
            pat0=0.25, pat_resp_ms=4.0, pat_drift_ms=0.0, pat_white_ms=1.5):
    """Return true R-peak times, true PPG fiducial times, PAT series (s)."""
    rng = np.random.default_rng(seed)
    rr0 = 60.0 / hr
    t, R, ar = 0.5, [], 0.0
    while t < dur:
        R.append(t)
        ar = 0.6 * ar + rng.normal(0, white_ms / 1000)
        rr = rr0 + (rsa_ms / 1000) * np.sin(2 * np.pi * resp_hz * t) + ar
        t += rr
    R = np.array(R)
    pat = (pat0 + (pat_resp_ms / 1000) * np.sin(2 * np.pi * resp_hz * R + 1.0)
           + (pat_drift_ms / 1000) * (R / dur) + rng.normal(0, pat_white_ms / 1000, len(R)))
    return R, R + pat, pat


def degrade(true_ppg, seed=1, jitter_ms=3.0, fps=None, interp=True, motion=(), miss_p=0.5,
            motion_jitter_ms=40.0, extra_rate_hz=0.6):
    """Detection: Gaussian fiducial jitter, optional frame quantisation, motion episodes
    with missed beats, extra beats and large jitter. Returns detected times only."""
    rng = np.random.default_rng(seed)
    t = true_ppg + rng.normal(0, jitter_ms / 1000, len(true_ppg))
    if fps and not interp:
        t = np.round(t * fps) / fps
    keep = np.ones(len(t), bool)
    extras = []
    for (a, b) in motion:
        inside = (true_ppg >= a) & (true_ppg < b)
        t[inside] += rng.normal(0, motion_jitter_ms / 1000, inside.sum())
        keep &= ~(inside & (rng.random(len(t)) < miss_p))
        n_ex = rng.poisson(extra_rate_hz * (b - a))
        extras.extend(rng.uniform(a, b, n_ex))
    det = np.sort(np.concatenate([t[keep], extras]))
    return det
