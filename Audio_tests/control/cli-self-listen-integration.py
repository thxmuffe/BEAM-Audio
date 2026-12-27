#!/usr/bin/env python3
"""An on-air Device with its speaker on plays its own broadcast stream.

One real CLI Device with synth broadcast, null output, and speaker enabled.
Going on air opens a local speaker for its own SSRC; the synth's tone sequence
plays through the normal receive buffer one Response time after its start.
Muting the speaker or going off air closes that local speaker.
"""
import time

import swarm_tests
from cli_session import cli_session, SYNTH

RESPONSE_MS = 200


def main():
    with cli_session("self-listen", runtime=SYNTH) as cli:
        call, wait = cli.call, cli.wait

        def rows(kind):
            return call("sender", "audio_streams").get(kind, [])

        def playing(ssrc, delay_ms=None):
            wait("the Device does not play itself", 20, lambda: rows("speakers"),
                 lambda s: len(s) == 1 and s[0]["ssrc"] == ssrc and s[0].get("packets", 0) > 0
                 and delay_ms in (None, s[0]["delay_ms"]))

        def silent():
            wait("the local speaker stayed open", 20, lambda: rows("speakers"), lambda s: s == [])

        cli.create("sender", "broadcast,speaker")
        call("sender", "offset", offset_ms=RESPONSE_MS)
        cli.join("listener", "speaker")
        cli.ready("sender", "listener")
        cli.on_air("sender")

        ssrc = wait("capture never started", 20, lambda: rows("captures"), lambda c: len(c) == 1)[0]["ssrc"]
        playing(ssrc, RESPONSE_MS)

        recording = cli.home / "self.wav"
        call("sender", "record_speaker", path=str(recording))
        played = call("sender", "synth_tones")
        time.sleep(0.5 + 4 + RESPONSE_MS / 1000 + 2)
        call("sender", "record_speaker_stop")

        job = call("sender", "analyse_tones", path=str(recording), tones=played["tones"],
                   session_ns=played["session_ns"])
        found = call("sender", "analysis_result", id=job["id"])
        arrival_ms = found["arrival_ms"]
        assert all(abs(t["dbfs"] + 12) <= 1 and t["snr_db"] >= 40 for t in found["tones"]), ("a tone is missing or weak", found["tones"])
        assert abs(arrival_ms - RESPONSE_MS) < 1, ("the sequence did not play one Response time after its start", arrival_ms)

        call("sender", "speaker_mute", muted=True)
        silent()
        call("sender", "speaker_mute", muted=False)
        playing(ssrc)
        cli.on_air("sender", False)
        silent()

        print(f"PASS: on-air Device opened its own speaker (SSRC {ssrc}) and played {len(played['tones'])} tones "
              f"at {arrival_ms:.2f} ms (Response time {RESPONSE_MS} ms); mute and off-air closed it")


if __name__ == "__main__":
    main()
