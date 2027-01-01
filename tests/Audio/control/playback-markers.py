"""Offline delay experiment. No microphone, sound output or recorded material.
Run with Python and NumPy. Compare equal-power marks with a known dry signal.
"""
import numpy as np

RATE = 16000
SIZE = 4 * RATE
LAGS = RATE // 5
N = 2 * SIZE


def compare(count, quiet=False, moving=False):
    rng = np.random.default_rng(42)
    # Coloured noise with pauses. All speakers render exactly the same signal.
    t = np.arange(SIZE) / RATE
    dry = np.convolve(rng.normal(size=SIZE), np.exp(-np.arange(24) / 5), 'same')
    dry *= np.maximum(0, .4 + np.sin(12*t)) * (.001 if quiet else 1)
    delays = rng.choice(np.arange(200, LAGS - 500), count, replace=False)
    dips, probes = [], []
    for _ in delays:
        # Smooth 2% gain dips, with one random decision every 2 ms.
        gain = np.repeat(rng.integers(2, size=SIZE // 32), 32)
        dip = -.02 * dry * np.convolve(gain, np.hanning(17) / 8, 'same')
        dips.append(dip)
        probes.append(rng.normal(size=SIZE) * np.abs(dry) * np.linalg.norm(dip) /
                      np.linalg.norm(dry))
    noise = rng.normal(scale=.002, size=SIZE + LAGS)
    for name, changes in [('unmarked', np.zeros_like(dips)), ('dips', dips), ('additive', probes)]:
        mic = noise.copy()
        for i, (delay, change) in enumerate(zip(delays, changes)):
            for lag, level in [(delay, 1), (delay + 139 + i, .45)]:
                signal = (dry + change) * level / (1 + i*.3)
                if moving:
                    # An extra 4 ms of travel over four seconds.
                    samples = np.arange(SIZE)
                    signal = np.interp(samples * .999, samples, signal)
                mic[lag:lag+SIZE] += signal
        # Whiten the programme spectrum for time resolution. The detector
        # knows the marks and dry signal, never the delays or room responses.
        spectrum = np.fft.rfft(mic, N)
        power = abs(np.fft.rfft(dry, N))**2
        weight = np.convolve(power, np.ones(101)/101, 'same') + 1
        # Estimate and subtract the room response shared by all speakers.
        # Fit only causal paths within the search window, leaving the rest
        # of the four-second recording available to distinguish the marks.
        source = np.fft.rfft(dry, N)
        response = np.zeros(LAGS)
        for _ in range(10):
            residual = spectrum - source * np.fft.rfft(response, N)
            response += np.fft.irfft(residual * source.conj() / weight, N)[:LAGS] * .6
        spectrum -= source * np.fft.rfft(response, N)
        errors = []
        for delay, mark in zip(delays, probes if name == 'additive' else dips):
            # Remove gain shared with the unmodified programme.
            template = mark - dry * (mark @ dry) / (dry @ dry)
            corr = np.fft.irfft(spectrum * np.fft.rfft(template, N).conj() / weight, N)[:LAGS]
            # Exploratory threshold. An uncertain peak must not retime playback.
            if corr.max() < 8 * corr.std():
                continue
            errors.append(abs(np.argmax(corr) - delay) * 1000 / RATE)
        print(f'{name:9} {count} outputs quiet={quiet} moving={moving}: {sum(e <= 1 for e in errors)}/{count} within 1 ms, '
              f'{len(errors)} accepted, {len(errors) - sum(e <= 1 for e in errors)} wrong')


if __name__ == '__main__':
    compare(2)
    compare(10)
    compare(10, quiet=True)
    compare(10, moving=True)
