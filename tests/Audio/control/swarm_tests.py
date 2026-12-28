"""Import this first: it lets an audio test find the shared Session test tools
(cli_session, local_sntp, local_reception), in tests/Apps and tests/Swarm."""
from pathlib import Path
import sys

ROOT = Path(__file__).resolve().parents[3]
CONTROL = ROOT / "tests/Swarm/control"
sys.path[1:1] = [str(ROOT / "tests/Apps/control"), str(CONTROL), str(ROOT / "tests/Swarm/Reception")]
