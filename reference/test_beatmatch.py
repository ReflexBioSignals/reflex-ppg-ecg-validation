"""Acceptance tests for the beat matcher. Each scenario has known ground truth.
The Swift port must reproduce these outcomes (export the inputs as golden vectors).
Run: python3 -m pytest -q test_beatmatch.py
"""
import sys
import numpy as np
import pytest
sys.path.insert(0, __import__("os").path.dirname(__import__("os").path.abspath(__file__)))
from beatmatch import match_beats, metrics, v03_compare, SwiftRangeTrap, MatchConfig
from simgen import subject, degrade


def run(R, C, **kw):
    return metrics(R, C, match_beats(R, C, MatchConfig(**kw)))


def test_perfect_constant_pat():
    R, P, _ = subject(seed=1, pat_resp_ms=0, pat_white_ms=0)
    m = run(R, P)
    assert m["se"] == 1 and m["ppv"] == 1
    assert m["conditional"]["mae"] < 1e-6
    assert m["index_check"]["verdict"] == "pass"


def test_missed_beat_counted_not_hidden():
    R, P, _ = subject(seed=2)
    C = np.delete(P, 100)
    m = run(R, C)
    assert m["fn"] == 1 and m["fp"] == 0
    assert m["conditional"]["n"] == len(R) - 1 - 2          # two intervals lose a valid pair
    # as-delivered must contain one ~+RR error (merged interval)
    assert m["delivered"]["max"] > 700


def test_extra_beat_counted():
    R, P, _ = subject(seed=3)
    C = np.sort(np.append(P, P[50] + 0.4))
    m = run(R, C)
    assert m["fp"] == 1 and m["fn"] == 0
    assert m["delivered"]["n"] == len(R) - 1                 # scored per reference interval
    assert m["delivered"]["max"] > 300                       # the short interval after the extra beat


def test_pat_drift_tracked():
    R, P, _ = subject(seed=4, pat_drift_ms=80)
    m = run(R, P)
    assert m["se"] == 1
    o = v03_compare(R, P, lag=0.25, tol=0.05)                 # v0.3 fixed lag loses the tail
    assert o["matched"] < 0.9 * len(R)


def test_unknown_fiducial_lag_found_without_tuning():
    R, P, _ = subject(seed=5, pat0=0.42)
    m = run(R, P)
    assert m["se"] == 1 and abs(m["lag0"] - 0.42) < 0.01


def test_no_overlap_returns_empty_not_crash():
    R, P, _ = subject(seed=6, dur=60)
    C = P + 1000.0
    m = run(R, C)
    assert m["tp"] == 0 and m["se"] == 0
    with pytest.raises(SwiftRangeTrap):                       # documents the v0.3 crash
        v03_compare(R, C, lag=0.25)


@pytest.mark.parametrize("kw", [dict(white_ms=6, rsa_ms=10), dict(white_ms=12, rsa_ms=25),
                                dict(white_ms=12, rsa_ms=120, resp_hz=0.1)])
def test_off_by_one_clock_error_detected(kw):
    R, P, _ = subject(seed=7, **kw)
    C = degrade(P, seed=8, jitter_ms=4)
    rr = np.median(np.diff(R))
    assert run(R, C)["index_check"]["verdict"] == "pass"
    assert run(R, C - rr)["index_check"]["verdict"] == "index_error"
    assert run(R, C + rr)["index_check"]["verdict"] == "index_error"


def test_tolerance_choice_does_not_move_results_on_clean_data():
    R, P, _ = subject(seed=9)
    C = degrade(P, seed=10, jitter_ms=5)
    maes = [run(R, C, tol=t)["conditional"]["mae"] for t in (0.12, 0.15, 0.18)]
    assert max(maes) - min(maes) < 1e-9


def test_high_hr_still_correct():
    R, P, _ = subject(seed=11, hr=140, white_ms=4, rsa_ms=5, pat0=0.20)
    C = degrade(P, seed=12, jitter_ms=4)
    m = run(R, C, pat_window=(0.10, 0.35), tol=0.12)
    assert m["se"] > 0.99 and abs(m["lag0"] - 0.20) < 0.01


def test_pulse_deficit_ectopic():
    # a premature beat with no peripheral pulse: ECG has it, PPG does not
    R, P, _ = subject(seed=13)
    pvc = 0.5 * (R[120] + R[121])
    R2 = np.sort(np.append(R, pvc))
    m = run(R2, P)
    assert m["fn"] == 1 and m["fp"] == 0          # must be labelled from ECG review, not 'device miss'


def test_motion_episode_metrics_separate():
    R, P, _ = subject(seed=14)
    C = degrade(P, seed=15, jitter_ms=5, motion=[(100, 115)])
    m = run(R, C)
    assert m["delivered"]["rmse"] > 3 * m["conditional"]["rmse"]
    assert m["coverage"] < 0.98


def test_invalid_input_rejected():
    R, P, _ = subject(seed=20, dur=60)
    with pytest.raises(ValueError):
        match_beats(R, P[::-1])
    with pytest.raises(ValueError):
        match_beats(np.append(R, np.nan), P)
    with pytest.raises(ValueError):
        match_beats(R, P, MatchConfig(bin_s=0))
    with pytest.raises(ValueError):
        match_beats(R, P, MatchConfig(bin_s=0.2))


def test_empty_inputs_do_not_crash():
    R, P, _ = subject(seed=21, dur=60)
    for a, b in ((R, []), ([], P), ([], []), (R[:1], P[:1])):
        m = metrics(a, b, match_beats(a, b))
        assert m["tp"] <= 1 and m["index_check"]["verdict"] == "insufficient_data"


def test_device_gap_is_missing_time_not_an_error():
    R, P, _ = subject(seed=22)
    C = degrade(P, seed=23, jitter_ms=4)
    C = C[(C < 100) | (C > 130)]                             # 30 s with no output
    m = run(R, C)
    assert m["delivered_gap"] == 1
    assert m["delivered_missing"] > 25
    assert m["delivered"]["max"] < 100                       # the gap is not scored as an interval
    assert m["delivered_coverage"] < 0.92


def test_metronome_has_no_skill_and_does_not_pass():
    R, P, _ = subject(seed=24, white_ms=6, rsa_ms=10)
    met = P[0] + np.arange(len(P)) * np.mean(np.diff(P))  # evenly spaced fake beats
    m = run(R, met)
    assert m["skill"] < 0.2
    assert m["index_check"]["verdict"] != "pass"
    real = run(R, degrade(P, seed=25, jitter_ms=2))
    assert real["skill"] > m["skill"]


def test_partial_and_breath_length_misalignment_detected():
    R, P, _ = subject(seed=26, white_ms=12, rsa_ms=120, resp_hz=0.1)
    C = degrade(P, seed=27, jitter_ms=4); rr = np.median(np.diff(R))
    assert run(R, C)["index_check"]["verdict"] == "pass"
    assert run(R, C - 10 * rr)["index_check"]["verdict"] == "index_error"          # one breath off
    tail = np.where(C > C[int(0.8 * len(C))], C + rr, C)                           # last 20% off by one
    assert run(R, tail)["index_check"]["verdict"] == "index_error"
