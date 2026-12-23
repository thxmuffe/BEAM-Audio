#!/usr/bin/env python3
"""audio_lifecycle pauses one Device's audio: it stays in the Session, the others
play on, and it resumes."""
import importlib.util
from pathlib import Path
import time

HERE = Path(__file__).resolve().parent
spec = importlib.util.spec_from_file_location("rights", HERE / "cli-response-time-rights-integration.py")
rights = importlib.util.module_from_spec(spec)
spec.loader.exec_module(rights)


def check(run, call, wait, _policy):
    ids = {name: call(name, "snapshot")["device"] for name in ("creator", "mac", "phone")}

    def playing(name):
        streams = call(name, "snapshot")["audio"]["subscriptions"]
        return any(s.get("state") == "active" for s in (streams.values() if isinstance(streams, dict) else streams))

    def expect(what, seconds=20, **want):
        wait(what, seconds, lambda: {name: playing(name) for name in want}, lambda got: got == want)

    expect("nobody played", creator=True, phone=True)
    call("phone", "audio_lifecycle", active=False)
    expect("the paused listener did not stop alone", creator=True, phone=False)
    time.sleep(5)
    expect("the pause did not last", 1, creator=True, phone=False)
    assert ids["phone"] in call("creator", "snapshot")["session"]["members"]
    call("phone", "audio_lifecycle", active=True)
    expect("the listener did not resume", creator=True, phone=True)
    print("PASS: a paused listener stays in the Session, the others play on, and it resumes", flush=True)

    call("mac", "audio_lifecycle", active=False)
    expect("the paused source was still heard", creator=False, phone=False)
    call("mac", "audio_lifecycle", active=True)
    expect("the source did not resume", 40, creator=True, phone=True)
    print("PASS: a paused source goes silent and resumes", flush=True)


if __name__ == "__main__":
    rights.main(check)
