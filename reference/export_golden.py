"""Export golden vectors for the Swift port: python3 -I export_golden.py [outfile]"""
import os, sys, json, numpy as np
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from beatmatch import match_beats, metrics, MatchConfig
from simgen import subject, degrade
cases = {}
def cl(x):
    if isinstance(x, dict): return {str(k): cl(v) for k, v in x.items()}
    if isinstance(x, list): return [cl(v) for v in x]
    if isinstance(x, (np.floating, float)): return None if not np.isfinite(x) else float(x)
    if isinstance(x, (np.integer,)): return int(x)
    return x
def add(name, R, C, cfg=MatchConfig()):
    R = np.asarray(R, float); C = np.asarray(C, float)
    res = match_beats(R, C, cfg); m = metrics(R, C, res, cfg)
    ic = m['index_check']
    cases[name] = dict(ref=R.tolist(), cand=C.tolist(),
        config=dict(patWindowLo=cfg.pat_window[0], patWindowHi=cfg.pat_window[1], tol=cfg.tol),
        expected=cl(dict(pairs=res.pairs.tolist(), lag0=res.lag0, lagPeakRatio=res.lag_peak_ratio,
            se=m['se'], ppv=m['ppv'], tp=m['tp'], fn=m['fn'], fp=m['fp'],
            refInOverlap=m['ref_in_overlap'], candInOverlap=m['cand_in_overlap'], coverage=m['coverage'],
            conditional=m['conditional'], delivered=m['delivered'], deliveredMissing=m['delivered_missing'],
            deliveredGap=m['delivered_gap'], deliveredCoverage=m['delivered_coverage'],
            baselineMae=m['baseline_mae'], skill=m['skill'], rmssdRef=m['rmssd_ref'],
            rmssdDelivered=m['rmssd_delivered'], indexVerdict=ic['verdict'],
            indexMinRatio=ic.get('min_ratio', np.nan),
            windowVerdicts=[w['verdict'] for w in ic.get('windows', [])],
            whitePatResidual=m['white_pat_residual_ms'], ambiguousRef=int(res.ambiguous_ref))))
R,P,_=subject(seed=1, pat_resp_ms=0, pat_white_ms=0); add('perfect', R, P)
R,P,_=subject(seed=2); add('missed_beat', R, np.delete(P,100))
R,P,_=subject(seed=3); add('extra_beat', R, np.sort(np.append(P, P[50]+0.4)))
R,P,_=subject(seed=4, pat_drift_ms=80); add('pat_drift', R, P)
R,P,_=subject(seed=5, pat0=0.42); add('late_fiducial', R, P)
R,P,_=subject(seed=6, dur=60); add('no_overlap', R, P+1000.0)
R,P,_=subject(seed=7, white_ms=6, rsa_ms=10); C=degrade(P, seed=8, jitter_ms=4); rr=np.median(np.diff(R))
add('low_hrv_correct', R, C); add('low_hrv_off_by_one', R, C-rr)
R,P,_=subject(seed=7, white_ms=12, rsa_ms=120, resp_hz=0.1); C=degrade(P, seed=8, jitter_ms=4); rr=np.median(np.diff(R))
add('paced_correct', R, C); add('paced_off_by_one', R, C-rr); add('paced_off_by_breath', R, C-10*rr)
add('paced_tail_off_by_one', R, np.where(C > C[int(0.8*len(C))], C + rr, C))
R,P,_=subject(seed=11, hr=140, white_ms=4, rsa_ms=5, pat0=0.20)
add('high_hr', R, degrade(P, seed=12, jitter_ms=4), MatchConfig(pat_window=(0.10,0.35), tol=0.12))
R,P,_=subject(seed=14); add('motion', R, degrade(P, seed=15, jitter_ms=5, motion=[(100,115)]))
R,P,_=subject(seed=11); add('mediocre_sensor', R, degrade(P, seed=12, jitter_ms=8, motion=[(60,70),(150,160),(230,240)]))
R,P,_=subject(seed=22); C=degrade(P, seed=23, jitter_ms=4); add('device_gap_30s', R, C[(C < 100) | (C > 130)])
R,P,_=subject(seed=24, white_ms=6, rsa_ms=10); add('metronome', R, P[0] + np.arange(len(P)) * np.mean(np.diff(P)))
R,P,_=subject(seed=21, dur=60)
add('empty_candidate', R, []); add('empty_reference', [], P); add('single_beats', R[:1], P[:1])
out = sys.argv[1] if len(sys.argv) > 1 else 'beatmatch_golden_v1_1.json'
json.dump(cases, open(out, 'w'))
for k, v in cases.items():
    e = v['expected']
    print(f"{k:22s} tp={e['tp']:4d} verdict={e['indexVerdict']:17s} cond_mae={e['conditional'].get('mae')} skill={e['skill']}")
