"""How precisely can a beat be timed from contact-camera PPG at a given frame rate?

Model: continuous finger blood-volume pulse (gamma-shaped systolic upstroke + diastolic wave)
at 1 kHz, driven by realistic RR and PAT. The camera integrates transmitted light over the
exposure of each frame, PTS at frame start (a constant offset cancels in IBIs), adds white
noise at the frame-mean level. Beats are located by an oracle (we know roughly where each
beat is) so this measures TIMING precision only, not detection.

Fiducials compared, each against its own true continuous-time location:
  peak_parabola  - systolic peak, 3-point parabola on filtered frames (v0.3 approach)
  peak_spline    - systolic peak on a cubic-spline-interpolated signal
  maxslope       - maximum first derivative of the spline (steepest upstroke)
  foot_tangent   - intersecting tangents: max-slope tangent meets the preceding minimum level
Output: per-fiducial timing SD (ms) by fps and SNR; IBI error SD = sqrt(2) * that.
"""
import os, sys, json
import numpy as np
from scipy.signal import butter, sosfiltfilt
from scipy.interpolate import CubicSpline
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from simgen import subject

FS_HI = 1000.0


def pulse_shape(tau):
    """Single beat blood-volume waveform, tau = time since pulse foot (s)."""
    tau = np.asarray(tau)
    out = np.zeros_like(tau)
    m = tau > 0
    tp, k = 0.13, 3.0
    out[m] = (tau[m] / tp) ** k * np.exp(k * (1 - tau[m] / tp))
    out += 0.35 * np.exp(-0.5 * ((tau - 0.38) / 0.07) ** 2) * (tau > 0)
    return out


def continuous_ppg(foot_times, dur):
    t = np.arange(0, dur, 1 / FS_HI)
    v = np.zeros_like(t)
    for f in foot_times:
        a, b = int(max(0, (f - 0.01) * FS_HI)), int(min(len(t), (f + 1.2) * FS_HI))
        v[a:b] += pulse_shape(t[a:b] - f)
    return t, v


def true_fiducials(t, v, feet):
    """Locate each fiducial on the noise-free continuous signal (1 kHz, fine)."""
    dv = np.gradient(v, t)
    out = {"peak": [], "maxslope": [], "foot": []}
    for f in feet:
        w = (t >= f - 0.05) & (t <= f + 0.30)
        tt, vv, dd = t[w], v[w], dv[w]
        ip = np.argmax(vv); im = np.argmax(dd)
        out["peak"].append(tt[ip]); out["maxslope"].append(tt[im])
        pre = (tt <= tt[im]); vmin = vv[pre].min()
        out["foot"].append(tt[im] - (vv[im] - vmin) / dd[im])
    return {k: np.array(x) for k, x in out.items()}


def camera_frames(t, v, fps, exposure_frac, noise, rng, dur):
    n = int(dur * fps) - 2
    pts = np.arange(n) / fps + rng.normal(0, 0.0001, n)          # 0.1 ms PTS jitter
    exp_s = exposure_frac / fps
    cs = np.concatenate([[0], np.cumsum(v)]) / FS_HI
    a = np.clip((pts * FS_HI).astype(int), 0, len(v)); b = np.clip(((pts + exp_s) * FS_HI).astype(int), 0, len(v))
    integ = (cs[b] - cs[a]) / np.maximum((b - a) / FS_HI, 1e-9)  # mean volume during exposure
    light = 180.0 * (1 - 0.01 * integ)                            # transmitted light falls as volume rises
    light += rng.normal(0, noise, n)
    return pts, light, exp_s


def estimate(pts, light, fps, approx_feet):
    y = -(light - light.mean())                                   # back to blood-volume polarity
    sos = butter(3, [0.5, min(8.0, 0.45 * fps)], btype="bandpass", fs=fps, output="sos")
    y = sosfiltfilt(sos, y)
    cs = CubicSpline(pts, y)
    out = {"peak_parabola": [], "peak_spline": [], "maxslope": [], "foot_tangent": []}
    for f in approx_feet:
        w = np.where((pts >= f - 0.05) & (pts <= f + 0.30))[0]
        if len(w) < 4:
            for k in out: out[k].append(np.nan)
            continue
        j = w[np.argmax(y[w])]
        if 0 < j < len(y) - 1:
            a_, b_, c_ = y[j - 1], y[j], y[j + 1]
            den = a_ - 2 * b_ + c_
            off = 0.5 * (a_ - c_) / den if abs(den) > 1e-12 else 0.0
            out["peak_parabola"].append(pts[j] + np.clip(off, -0.5, 0.5) / fps)
        else:
            out["peak_parabola"].append(np.nan)
        g = np.arange(f - 0.05, f + 0.30, 0.0005)
        yy = cs(g); dd = cs(g, 1)
        ip = np.argmax(yy); im = np.argmax(dd[: max(ip, 1) + 1]) if ip > 0 else np.argmax(dd)
        out["peak_spline"].append(g[ip]); out["maxslope"].append(g[im])
        vmin = yy[: im + 1].min()
        out["foot_tangent"].append(g[im] - (yy[im] - vmin) / dd[im] if dd[im] > 0 else np.nan)
    return {k: np.array(x) for k, x in out.items()}


def run(fps_list=(30, 60, 120, 240), snrs=(20, 10, 5), dur=300, seeds=(1, 2, 3)):
    rows = []
    for seed in seeds:
        R, P, _ = subject(seed=seed, dur=dur + 2)
        feet = P[(P > 1.0) & (P < dur - 1.5)]
        t, v = continuous_ppg(feet, dur)
        truth = true_fiducials(t, v, feet)
        ac = 180 * 0.01 * (v.max() - np.percentile(v, 5))           # peak-to-peak light AC
        for fps in fps_list:
            for snr in snrs:
                rng = np.random.default_rng(int(1000 * seed + fps + 10 * snr))
                pts, light, _ = camera_frames(t, v, fps, 0.9, ac / snr, rng, dur)
                est = estimate(pts, light, fps, feet)
                for meth, tkey in (("peak_parabola", "peak"), ("peak_spline", "peak"),
                                   ("maxslope", "maxslope"), ("foot_tangent", "foot")):
                    e = 1000 * (est[meth] - truth[tkey]); e = e[np.isfinite(e)]
                    e = e - np.median(e)
                    # robust SD (MAD) plus plain SD for transparency
                    rows.append(dict(seed=seed, fps=fps, snr=snr, method=meth,
                                     sd_ms=float(np.std(e)), robust_sd_ms=float(1.4826 * np.median(np.abs(e))),
                                     ibi_sd_ms=float(np.std(np.diff(e)))))
    # average over seeds
    agg = {}
    for r in rows:
        k = (r["fps"], r["snr"], r["method"])
        agg.setdefault(k, []).append(r)
    out = []
    for (fps, snr, meth), L in sorted(agg.items()):
        out.append(dict(fps=fps, snr=snr, method=meth,
                        sd_ms=round(float(np.mean([x["sd_ms"] for x in L])), 2),
                        robust_sd_ms=round(float(np.mean([x["robust_sd_ms"] for x in L])), 2),
                        ibi_sd_ms=round(float(np.mean([x["ibi_sd_ms"] for x in L])), 2)))
    return out


if __name__ == "__main__":
    res = run()
    json.dump(res, open(os.path.join(os.path.dirname(os.path.abspath(__file__)), "camera_timing_results.json"), "w"), indent=1)
    for r in res:
        print(f"fps={r['fps']:3d} snr={r['snr']:2d} {r['method']:14s} sd={r['sd_ms']:6.2f}  robust={r['robust_sd_ms']:6.2f}  ibi_sd={r['ibi_sd_ms']:6.2f}")
