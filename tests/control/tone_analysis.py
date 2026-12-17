"""Tone sequences in recordings: the synth's tones_in a WAV the recorder wrote."""
import numpy as np


def read_wav(path):
    """Left channel and rate of the recorder's float32 stereo WAV."""
    data, at = path.read_bytes(), 12
    while at < len(data):
        kind, size = data[at:at + 4], int.from_bytes(data[at + 4:at + 8], "little")
        if kind == b"fmt ":
            rate = int.from_bytes(data[at + 12:at + 16], "little")
        if kind == b"data":
            return np.frombuffer(data[at + 8:at + 8 + size], dtype="<f4")[0::2], rate
        at += 8 + size
    raise ValueError("no data chunk")


def tones_in(samples, rate):
    """[(hz, ms, dBFS)] of the 500-3000 Hz sequence: 10 ms windows 12 dB above the
    recording's noise floor (its quietest tenth; at least -60 dBFS), their spectral
    peak rounded to 100 Hz, merged.
    Silence, the 440 Hz tone before the sequence and transitions under 50 ms drop out."""
    window = rate // 100
    windows = [samples[s:s + window] for s in range(0, len(samples) - window, window)]
    rms = np.array([np.sqrt(np.mean(x * x)) for x in windows])
    floor, runs = max(4 * np.percentile(rms, 10), 1e-3), []
    for x, level in zip(windows, rms):
        hz = None
        if level > floor:
            spectrum = np.abs(np.fft.rfft(x * np.hanning(window), 8192))
            hz = int(round(np.argmax(spectrum) * rate / 8192 / 100)) * 100
        if runs and runs[-1][0] == hz:
            runs[-1][1] += 10
            runs[-1][2].append(level)
        else:
            runs.append([hz, 10, [level]])
    return [(hz, ms, round(float(20 * np.log10(np.mean(levels))), 1)) for hz, ms, levels in runs
            if hz and 500 <= hz <= 3000 and ms >= 50]
