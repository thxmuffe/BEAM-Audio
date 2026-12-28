#!/usr/bin/env python3
"""Mac system audio through a 3-Device Session, recorded where the speaker would be.

Manual test (macOS only, run by hand): it PLAYS A SIGNAL ALOUD on this Mac with
afplay and needs the System Audio Recording permission for the audio engine.
Nothing else may be playing: the system tap captures everything the Mac outputs.

    beamaudio monitor --createsession      a Session on a local Reception
    beamaudio devices 3 --enable speaker   device-1..3, each with a speaker (null output)
    record_speaker on all three            each engine writes its speaker mix to a WAV
    device-3 on air                        its source is this Mac's system audio (the tap)
    afplay source.wav                      a known signal, played on the Mac
    record_speaker_stop on all three
    analysis                               level, gaps, clipping, onset, SNR, sync

device-3 sends the stream and does not receive it: its recording is the control
(it must stay empty or silent). device-1 and device-2 are the speakers.
Exit 0 passed, 1 failed, 2 unavailable (permission, or something else played).

Usage: python3 tests/Audio/macOS/system-audio-recording.py [--keep-running] [--wait SECONDS]
"""
import argparse
import importlib.util
import json
import os
from pathlib import Path
import shutil
import socket
import subprocess
import sys
import time

import numpy as np

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[2]
CONTROL = ROOT / "tests/Swarm/control"
BEAMAUDIO = str(ROOT / "scripts/cli/beamaudio")
RATE = 48000
SEGMENT_S = 1.5
# (name, kind, peak in dBFS): noise segments give a sharp alignment. The loud ones
# are the peaking probe: the receivers resample, which can overshoot the source's
# peaks, and the engine clamps at full scale. Nothing here reaches 0 dBFS itself.
SEGMENTS = [("noise -12 dBFS", "noise", -12), ("sine 1 kHz -12 dBFS", "sine", -12),
            ("sine 1 kHz -1 dBFS", "sine", -1), ("noise -1 dBFS", "noise", -1),
            ("noise -0.3 dBFS", "noise", -0.3), ("sine 1 kHz -0.1 dBFS", "sine", -0.1),
            ("noise -0.1 dBFS", "noise", -0.1)]


def load_session_load():
    """The Session load test's fixture helpers (its file name is not importable)."""
    sys.path.insert(0, str(CONTROL)), sys.path.insert(0, str(ROOT / "tests/Swarm/Reception"))
    spec = importlib.util.spec_from_file_location("session_load", CONTROL / "session-load.py")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


# ---- WAV files ---------------------------------------------------------------------------

def write_wav(path, samples, rate=RATE):
    """Float32 stereo WAV."""
    data = np.ascontiguousarray(samples, dtype="<f4").tobytes()
    header = (b"RIFF" + (36 + len(data)).to_bytes(4, "little") + b"WAVEfmt " + (16).to_bytes(4, "little") +
              (3).to_bytes(2, "little") + (2).to_bytes(2, "little") + rate.to_bytes(4, "little") +
              (rate * 8).to_bytes(4, "little") + (8).to_bytes(2, "little") + (32).to_bytes(2, "little") +
              b"data" + len(data).to_bytes(4, "little"))
    Path(path).write_bytes(header + data)


def read_wav(path):
    """Float32 stereo samples. A crashed engine leaves zero sizes: use the file length."""
    raw = Path(path).read_bytes()
    at = raw.index(b"data") + 8
    usable = (len(raw) - at) // 8 * 8
    return np.frombuffer(raw[at:at + usable], dtype="<f4").reshape(-1, 2)


def source_signal():
    """The known signal: different content per channel, 10 ms fades at the segment edges."""
    rng = np.random.default_rng(7)
    n = int(SEGMENT_S * RATE)
    fade = np.ones(n)
    ramp = np.linspace(0, 1, RATE // 100)
    fade[:len(ramp)], fade[-len(ramp):] = ramp, ramp[::-1]
    t = np.arange(n) / RATE
    parts = []
    for _, kind, db in SEGMENTS:
        peak = 10 ** (db / 20)
        channels = []
        for c in range(2):
            if kind == "sine":
                x = np.sin(2 * np.pi * (1000 if c == 0 else 1500) * t)
            else:  # noise limited to 100 Hz - 8 kHz
                spectrum = np.fft.rfft(rng.standard_normal(n))
                f = np.fft.rfftfreq(n, 1 / RATE)
                spectrum[(f < 100) | (f > 8000)] = 0
                x = np.fft.irfft(spectrum, n)
            channels.append(x / np.abs(x).max() * peak * fade)
        parts.append(np.stack(channels, axis=1))
    return np.concatenate(parts).astype("<f4")


# ---- analysis ----------------------------------------------------------------------------

def best_lag(rec, ref):
    """Where ref sits in rec: the index in rec of ref's first sample."""
    n = 1 << (len(rec) + len(ref)).bit_length()
    corr = np.fft.irfft(np.fft.rfft(rec, n) * np.conj(np.fft.rfft(ref, n)), n)
    return int(np.argmax(corr[:len(rec)]))


def fractional_delay(x, d):
    """x delayed by d samples (frequency domain)."""
    return np.fft.irfft(np.fft.rfft(x) * np.exp(-2j * np.pi * np.fft.rfftfreq(len(x)) * d), len(x))


def windowed_snr(x, start, s, pad=200, window=2400):
    """The recording against the source in 50 ms windows, each with its own fractional-sample
    delay and gain. The receivers follow the Mac's output clock, a few ppm off their own, so the
    delay drifts through a segment: one delay for the whole segment would score the drift, not the audio.
    Also returns the drift itself."""
    r = x[start - pad:start + len(s) + pad].astype(np.float64)
    snrs, delays = [], []
    for k in range(0, len(s) - window + 1, window):
        ref, seg = s[k:k + window], r[k:k + window + 2 * pad]
        best = (-np.inf, 0.0)
        for d in np.arange(-1.5, 1.5001, 0.02):
            shifted = fractional_delay(seg, d)[pad:-pad]
            gain = (shifted * ref).sum() / (ref * ref).sum()
            residual = shifted - gain * ref
            snr = 10 * np.log10(((gain * ref) ** 2).sum() / max((residual ** 2).sum(), 1e-20))
            if snr > best[0]:
                best = (snr, d)
        snrs.append(best[0]), delays.append(best[1])
    slope = np.polyfit(np.arange(len(delays)) * window / RATE, delays, 1)[0]  # samples per second
    return {"snr_median_db": float(np.median(snrs)), "snr_min_db": float(min(snrs)), "drift_ppm": float(slope / RATE * 1e6)}


def db(x):
    return 20 * np.log10(max(float(x), 1e-12))


def analyse(name, rec, src, first_session_ns):
    """Everything measured about one speaker recording against the source."""
    lag = best_lag(rec[:, 0], src[:, 0])
    end = lag + len(src)
    out = {"device": name, "frames": len(rec), "file_at_frame": lag, "file_at_s": lag / RATE,
           "session_ns_of_file_start": None if first_session_ns is None else first_session_ns + int(lag / RATE * 1e9)}
    if end > len(rec):
        out["error"] = "the recording ends before the file does"
        return out
    # Anything audible outside the file's span (and a 0.3 s margin) is not ours.
    margin = int(0.3 * RATE)
    outside = np.concatenate([rec[:max(lag - margin, 0)], rec[end + margin:]])
    out["outside_peak_dbfs"] = db(np.abs(outside).max()) if len(outside) else -120.0
    out["segments"] = []
    n = int(SEGMENT_S * RATE)
    inset = RATE // 50  # skip the fades
    lags = {}
    for i, (label, kind, level) in enumerate(SEGMENTS):
        a, b = i * n + inset, (i + 1) * n - inset
        row = {"segment": label, "channels": []}
        for c in range(2):
            s = src[a:b, c].astype(np.float64)
            r = rec[lag + a:lag + b, c].astype(np.float64)
            entry = {"level_error_db": db(np.sqrt((r ** 2).mean())) - db(np.sqrt((s ** 2).mean())),
                     "peak_dbfs": db(np.abs(r).max()), "source_peak_dbfs": db(np.abs(s).max()),
                     "overshoot_db": db(np.abs(r).max()) - db(np.abs(s).max()),
                     "clipped": int((np.abs(rec[lag + a:lag + b, c]) >= 0.999).sum())}
            if kind == "noise":
                # Whole-sample alignment first, then the windowed fit.
                search = 200
                window = rec[lag + a - search:lag + b + search, c].astype(np.float64)
                shift = best_lag(window, s) - search
                lags[(i, c)] = shift
                entry.update(local_shift_frames=shift, **windowed_snr(rec[:, c], lag + a + shift, s))
            # Gaps: runs of digital silence where the source is not silent, over 5 ms.
            silent = (np.abs(rec[lag + a:lag + b, c]) < 1e-5).astype(np.int8)
            runs = np.diff(np.flatnonzero(np.diff(np.concatenate([[0], silent, [0]]))))[::2]
            entry["longest_silent_run_ms"] = float(runs.max() / RATE * 1000) if len(runs) else 0.0
            row["channels"].append(entry)
        out["segments"].append(row)
    shifts = list(lags.values())
    out["clock_drift_frames"] = (max(shifts) - min(shifts)) if shifts else None
    return out


def judge(results, reports):
    """(name, passed, detail) lines."""
    checks = []
    speakers = [r for r in results if "error" not in r]
    checks.append(("Both speaker recordings hold the whole file", len(speakers) == 2 and len(results) == 2,
                   [r.get("error") for r in results if "error" in r]))
    for r in speakers:
        rows = [(s["segment"], c) for s in r["segments"] for c in s["channels"]]
        checks.append((f"{r['device']}: level preserved (within 0.5 dB)",
                       all(abs(c["level_error_db"]) < 0.5 for _, c in rows),
                       [f"{n}: {c['level_error_db']:+.2f} dB" for n, c in rows if abs(c["level_error_db"]) >= 0.5]))
        checks.append((f"{r['device']}: nothing at full scale", all(c["clipped"] == 0 for _, c in rows),
                       [f"{n}: {c['clipped']} samples at full scale (peak {c['peak_dbfs']:.2f} dBFS, source {c['source_peak_dbfs']:.2f})"
                        for n, c in rows if c["clipped"]]))
        checks.append((f"{r['device']}: no gaps over 5 ms", all(c["longest_silent_run_ms"] <= 5 for _, c in rows),
                       [f"{n}: {c['longest_silent_run_ms']:.1f} ms" for n, c in rows if c["longest_silent_run_ms"] > 5]))
        noise = [c for _, c in rows if "snr_median_db" in c]
        checks.append((f"{r['device']}: noise matches the source (50 ms windows: median over 35 dB, worst over 25 dB)",
                       bool(noise) and min(c["snr_median_db"] for c in noise) > 35 and min(c["snr_min_db"] for c in noise) > 25,
                       [f"median {min(c['snr_median_db'] for c in noise):.1f} dB, worst window {min(c['snr_min_db'] for c in noise):.1f} dB"
                        if noise else "no noise segment"]))
        checks.append((f"{r['device']}: clock drift under 100 ppm", bool(noise) and all(abs(c["drift_ppm"]) < 100 for c in noise),
                       [f"{c['drift_ppm']:+.1f} ppm" for c in noise]))
    if len(speakers) == 2:
        a, b = (r["session_ns_of_file_start"] for r in speakers)
        apart = None if a is None or b is None else abs(a - b) / 1e6
        checks.append(("The two speakers play the file together (within 5 ms)", apart is not None and apart < 5,
                       [f"{apart:.2f} ms apart" if apart is not None else "no Session time"]))
    for report in reports:
        checks.append((f"{report['label']}: no dropped frames, discontinuities or rate change",
                       report["dropped_frames"] == 0 and report["discontinuities"] == 0 and not report["rate_changed"],
                       [json.dumps({k: report[k] for k in ("dropped_frames", "discontinuities", "rate_changed")})]))
    return checks


# ---- the run -----------------------------------------------------------------------------

def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--wait", type=int, default=90, help="seconds each step may take")
    parser.add_argument("--keep-running", action="store_true", help="leave the Devices and services running")
    args = parser.parse_args()
    if sys.platform != "darwin" or not shutil.which("afplay"):
        print("UNAVAILABLE: needs macOS and afplay")
        return 2
    for need in ("builds/Audio/ba_audio_engine", "builds/intermediates/control/default/lib/ba_device/ebin/swarm_session.beam",
                 "builds/Swarm/Reception/default/lib/reception/ebin/reception.app"):
        if not (ROOT / need).exists():
            print(f"UNAVAILABLE: build missing: {need} (run ./build.sh core and the engine build)")
            return 2
    load = load_session_load()
    stamp = time.strftime("%Y%m%d-%H%M%S")
    out = ROOT / "builds/test-artifacts" / f"system-audio-recording-{stamp}"
    out.mkdir(parents=True)
    home = ROOT / "builds/intermediates/system-audio-recording-runtime"
    env = dict(os.environ, BA_CLI_HOME=str(home))

    def beam(*command, stdin=None, timeout=None):
        done = subprocess.run([BEAMAUDIO, *command], env=env, capture_output=True, text=True, input=stdin,
                              timeout=timeout or args.wait + 60)
        try:
            data = json.loads(done.stdout)
        except ValueError:
            data = {}
        return done.returncode, data, done.stderr

    def call(device, **request):
        code, data, err = beam("call", "device", "--devicename", device, stdin=json.dumps(request))
        if code or data.get("error"):
            raise RuntimeError(f"{device} {request['method']}: {data.get('error') or err.strip()}")
        return data.get("result", data)

    if home.exists():
        subprocess.run([BEAMAUDIO, "kill", "device", "--all", "--yes"], env=env, capture_output=True)
        load.stop_previous_services(home)
        shutil.rmtree(home)
    home.mkdir(parents=True, mode=0o700)
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        port = sock.getsockname()[1]
    services_log = (home / "services.log").open("w")
    services = subprocess.Popen([sys.executable, str(CONTROL / "session-load.py"), "--serve-fixtures", str(home), str(port)],
                                stdout=services_log, stderr=services_log)
    for _ in range(150):
        if (home / "services.json").exists():
            break
        time.sleep(.1)
    else:
        services.terminate()
        raise TimeoutError("test services did not start")
    sntp_port = json.loads((home / "services.json").read_text())["sntp_port"]
    settings = home / "settings.config"
    settings.write_text('{runtime,#{broadcast_capture_source => <<"system">>,audio_output => null,'
                        f'clock_reference => {{ntp,"127.0.0.1",{sntp_port}}}}}}}.\n')
    env["BA_DEFAULT_SETTINGS"] = str(settings)
    url, wait = f"ws://127.0.0.1:{port}/reception", f"{args.wait}s"
    source = source_signal()
    write_wav(out / "source.wav", source)
    reports, status = [], 1
    try:
        for label, command in [("Monitor creates the Session", ["monitor", "--createsession", "--reception", url, "--timeout", wait]),
                               ("Devices join", ["devices", "3", "--reception", url, "--enable", "speaker", "--timeout", wait]),
                               ("everyone joined", ["monitor", "--output", "graph", "--until", "joined", "--expect", "4", "--wait", wait])]:
            code, _, err = beam(*command)
            print(f"{'ok' if code == 0 else 'FAILED'}: {label}", flush=True)
            if code:
                print(err.strip()[:600])
                return 1
        paths = {d: out / f"{d}.wav" for d in ("device-1", "device-2", "device-3")}
        for device, path in paths.items():
            call(device, method="record_speaker", path=str(path))
        code, _, err = beam("control", "--devicename", "device-3", "--onair", "true", "--timeout", wait)
        print(f"{'ok' if code == 0 else 'FAILED'}: device-3 on air (system audio)", flush=True)
        if code:
            print(err.strip()[:600])
            return 1
        time.sleep(3)  # a silent lead-in: the Mac's own silence is recorded too
        started = time.monotonic()
        subprocess.run(["afplay", str(out / "source.wav")], check=True)
        print(f"ok: played {time.monotonic() - started:.1f} s on the Mac", flush=True)
        time.sleep(4)  # the Response time (1.5 s by default) and some margin
        for device in paths:
            reports.append(dict(call(device, method="record_speaker_stop"), label=device))
        beam("control", "--devicename", "device-3", "--onair", "false", "--timeout", wait)

        results, unavailable = [], []
        for report in reports:
            if report["label"] == "device-3":
                rec = read_wav(paths["device-3"]) if report["frames"] else np.zeros((0, 2), "<f4")
                peak = float(np.abs(rec).max()) if len(rec) else 0.0
                print(f"device-3 (the sender, control): {report['frames']} frames, peak {db(peak):.1f} dBFS")
                continue
            rec = read_wav(paths[report["label"]])
            if not len(rec) or np.abs(rec).max() < 1e-4:
                unavailable.append(f"{report['label']} recorded only silence: macOS gives the tap zeros without System Audio Recording "
                                   "permission, which belongs to the app that launched this test (run it from Terminal)")
                continue
            result = analyse(report["label"], rec, source, report["first_session_ns"])
            results.append(result)
            if result.get("outside_peak_dbfs", -120) > -60:
                unavailable.append(f"{report['label']}: sound outside the file at {result['outside_peak_dbfs']:.0f} dBFS: "
                                   "something else was playing on this Mac")
        (out / "analysis.json").write_text(json.dumps({"reports": reports, "results": results}, indent=1))
        if unavailable:
            print("UNAVAILABLE: " + "; ".join(unavailable))
            return 2
        for r in results:
            print(f"\n{r['device']}: file starts {r['file_at_s']:.3f} s into the recording; clock drift "
                  f"{r['clock_drift_frames']} frames; outside the file {r['outside_peak_dbfs']:.0f} dBFS")
            for s in r["segments"]:
                for c, ch in zip("LR", s["channels"]):
                    snr = (f", SNR median {ch['snr_median_db']:.1f} / worst {ch['snr_min_db']:.1f} dB, drift {ch['drift_ppm']:+.1f} ppm"
                           if "snr_median_db" in ch else "")
                    print(f"  {s['segment']:<22} {c}: level {ch['level_error_db']:+.2f} dB, peak {ch['peak_dbfs']:.2f} "
                          f"(source {ch['source_peak_dbfs']:.2f}, overshoot {ch['overshoot_db']:+.2f}), clipped {ch['clipped']}, "
                          f"longest silent run {ch['longest_silent_run_ms']:.1f} ms{snr}")
        failed = 0
        print()
        for name, passed, detail in judge(results, [r for r in reports if r["label"] != "device-3"]):
            print(f"{'PASS' if passed else 'FAIL'}: {name}" + ("" if passed else "  " + "; ".join(map(str, detail))))
            failed += not passed
        print(f"\nFiles: {out}")
        status = 1 if failed else 0
        return status
    finally:
        if args.keep_running:
            print(f"Devices still running: BA_CLI_HOME={home} beamaudio kill device --all --yes")
        else:
            subprocess.run([BEAMAUDIO, "kill", "device", "--all", "--yes"], env=env, capture_output=True, timeout=300)
            load.stop_previous_services(home)
        services_log.close()


if __name__ == "__main__":
    sys.exit(main())
