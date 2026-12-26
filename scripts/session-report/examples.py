"""Generate public examples from synthetic data only."""
import math
from pathlib import Path
import sys
from report import page

START = 1767268800000
END = START + 90000


def device(i, size):
    name = f"Speaker {i+1}"
    levels, decisions, joins = [], [], []
    gap = size > 10 and i % 5 == 1
    for n in range(91):
        at = START + 1000*n
        level = round(-30 + 7*math.sin(n/4) + 2*math.cos(n+i) - i/2, 1)
        if not (gap and 40 <= n < 55):
            levels.append([at, level, level if not i else None, None, level-6, 0, 0, 40+i, 300, 65])
        if n:
            playback = dict(from_ms=at-1000, to_ms=at, duration_ms=1000, status="continuous", packets=250)
            decisions.append(dict(at_ms=at, action="playback", details=dict(ssrc=1, volume_pct=80), playback=playback))
        if n <= min(size-1, 7):
            joins.append(dict(at_ms=at, elapsed_ms=n*1000, attempt=1, seq=n, count=n, target=min(size-1, 7)))
    return dict(id=f"{i:04X}", name=name, levels=levels, decisions=decisions, joins=joins,
                now=dict(neighbours=joins[-1]["count"]), errors={}, rolled=[],
                reads={kind: dict(succeeded_at_ms=END) for kind in ("levels", "streams", "joins")})


if __name__ == "__main__":
    for size in (4, 24):
        data = {"session": "DEMO", "from": START, "to": END,
                "devices": [device(i, size) for i in range(size)]}
        html = page(data).replace("<h1>Session report", "<h1>Session report · Synthetic example")
        (Path(sys.argv[1]) / f"report-{size}.html").write_text(html, encoding="utf-8")
