"""Screening estimate of contact-PPG SNR from raw frames (no reference needed).
SNR = pulse peak-to-peak amplitude / per-frame white-noise SD (same definition as camera_timing.py).
  noise SD  : robust SD of the second difference / sqrt(6)  (white noise; smooth pulse cancels)
  amplitude : median over 10 s windows of (p95 - p5) of the 1.5 s-detrended signal, minus a
              small noise correction
Validated against camera_timing.py frames of known SNR."""
import numpy as np

def moving_mean(x, w):
    w = max(1, int(w)); c = np.concatenate([[0], np.cumsum(x)])
    i = np.arange(len(x)); lo = np.maximum(0, i - w // 2); hi = np.minimum(len(x), i + (w + 1) // 2)
    return (c[hi] - c[lo]) / (hi - lo)

def estimate_snr(times, values):
    t = np.asarray(times, float); x = np.asarray(values, float)
    dt = np.median(np.diff(t)); fs = 1 / dt
    d2 = x[2:] - 2 * x[1:-1] + x[:-2]
    noise = 1.4826 * np.median(np.abs(d2 - np.median(d2))) / np.sqrt(6)
    det = x - moving_mean(x, round(1.5 * fs))
    win = int(round(10 * fs)); amps = []
    for a in range(0, len(det) - win + 1, win):
        seg = det[a:a + win]; amps.append(np.percentile(seg, 95) - np.percentile(seg, 5))
    amp = float(np.median(amps)) if amps else float(np.percentile(det, 95) - np.percentile(det, 5))
    amp = np.sqrt(max(amp ** 2 - (3.29 * noise) ** 2, 0.0))   # remove noise spread (p95-p5 of N(0,s) = 3.29 s)
    return amp / max(noise, 1e-12), amp, noise
