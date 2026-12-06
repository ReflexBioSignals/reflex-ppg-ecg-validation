import sys; sys.path.insert(0, __import__("os").path.dirname(__import__("os").path.abspath(__file__)))
import numpy as np
from beatmatch import match_beats, MatchConfig

from simgen import subject, degrade
def verdict(R, C, cfg=MatchConfig()):
    return match_beats(R, C, cfg).index_check['verdict']
conds = {
 'rest_normal': dict(white_ms=12, rsa_ms=25),
 'rest_low': dict(white_ms=6, rsa_ms=10),
 'very_low': dict(white_ms=2, rsa_ms=3),
 'paced': dict(white_ms=12, rsa_ms=120, resp_hz=0.1),
 'paced_lowwhite': dict(white_ms=3, rsa_ms=60, resp_hz=0.1),
 'hr100': dict(hr=100, white_ms=6, rsa_ms=10),
 'hr140': dict(hr=140, white_ms=4, rsa_ms=5, pat0=0.2),
}
N=20
for name, kw in conds.items():
  for jit in (4, 10, 15):
    tally = {}
    for seed in range(N):
        R,P,_ = subject(seed=100+seed, **kw); C = degrade(P, seed=500+seed, jitter_ms=jit)
        rr = np.median(np.diff(R)); cfg = MatchConfig(pat_window=(0.10,0.35), tol=0.12) if kw.get('hr',65)>=140 else MatchConfig()
        res = {
          'ok': verdict(R, C, cfg),
          'off1': verdict(R, C - rr, cfg),
          'off10': verdict(R, C - 10*rr, cfg),
          'part20': verdict(R, np.where(C > C[int(0.8*len(C))], C + rr, C), cfg) if True else None,
        }
        for k,v in res.items(): tally.setdefault(k,{}); tally[k][v]=tally[k].get(v,0)+1
    print(f"{name:15s} jit{jit:2d}", {k: dict(sorted(v.items())) for k,v in tally.items()})
