"""Import this first: it lets an audio test find the shared Session test tools
(cli_session, local_sntp, local_reception), which live in Swarm_tests."""
from pathlib import Path
import sys

ROOT = Path(__file__).resolve().parents[2]
CONTROL = ROOT / "Swarm_tests/control"
sys.path[1:1] = [str(CONTROL), str(ROOT / "Swarm_tests/Reception")]
