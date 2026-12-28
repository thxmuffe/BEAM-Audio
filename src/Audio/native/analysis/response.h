// Shared by the offline analyzer and the in-process Session measurement worker.
#pragma once
#include "../synth/signals.h"
#include <algorithm>
#include <cmath>
#include <complex>
#include <utility>
#include <vector>
namespace acoustic {
using Complex = std::complex<double>;
// In-place radix-2 FFT; inverse without the 1/n scale.
inline void fft(std::vector<Complex> &a, bool inverse) {
    const size_t n = a.size();
    for (size_t i = 1, j = 0; i < n; ++i) {
        size_t bit = n >> 1;
        for (; j & bit; bit >>= 1) j ^= bit;
        j ^= bit;
        if (i < j) std::swap(a[i], a[j]);
    }
    for (size_t len = 2; len <= n; len <<= 1) {
        const double angle = (inverse ? 2 : -2) * 3.14159265358979323846 / double(len);
        const Complex step(std::cos(angle), std::sin(angle));
        for (size_t i = 0; i < n; i += len) {
            Complex w(1);
            for (size_t k = 0; k < len / 2; ++k, w *= step) {
                const Complex u = a[i + k], v = a[i + k + len / 2] * w;
                a[i + k] = u + v, a[i + k + len / 2] = u - v;
            }
        }
    }
}

struct Response {
    std::vector<double> impulse;
    size_t strongest, direct;
    double fraction, snr;
};
// The response in y to the sound x. The direct sound is looked for only in
// frames from..to, so the same sound from another speaker cannot win.
// floor: how far below its strongest frequency x still counts as sounding.
inline Response response_to(const std::vector<float> &y, uint32_t rate, const std::vector<float> &x, size_t from, size_t to,
                            double floor = 1e-4) {
    size_t n = 1;
    while (n < y.size() + x.size()) n <<= 1;
    std::vector<Complex> a(n), b(n);
    std::copy(y.begin(), y.end(), a.begin());
    std::copy(x.begin(), x.end(), b.begin());
    fft(a, false), fft(b, false);
    // H = Y X* / (|X|^2 + e): outside the sweep's band, where |X| is small, e
    // (-40 dB of the sweep's peak) keeps the noise there from being amplified.
    double peak_power = 0;
    for (const Complex &v : b) peak_power = std::max(peak_power, std::norm(v));
    for (size_t i = 0; i < n; ++i) a[i] = a[i] * std::conj(b[i]) / (std::norm(b[i]) + floor * peak_power);
    fft(a, true);
    // h[k]: the response to the sweep starting at frame k of the recording.
    std::vector<double> h(y.size());
    for (size_t k = 0; k < h.size(); ++k) h[k] = a[k].real() / double(n);

    size_t strongest = from;
    for (size_t k = from + 1, end = std::min(to, h.size()); k < end; ++k)
        if (std::abs(h[k]) > std::abs(h[strongest])) strongest = k;
    const double top = std::abs(h[strongest]);
    size_t direct = strongest;
    for (size_t k = std::max(from, strongest > rate * 3 / 100 ? strongest - rate * 3 / 100 : 0); k < strongest; ++k)
        if (std::abs(h[k]) >= 0.316 * top) {
            direct = k;
            break;
        }
    // The peak itself, within 1 ms after the first sample over the threshold.
    for (size_t k = direct, end = std::min(h.size(), direct + rate / 1000); k < end; ++k)
        if (std::abs(h[k]) > std::abs(h[direct])) direct = k;
    double fraction = 0;  // parabolic interpolation between frames
    if (direct > 0 && direct + 1 < h.size()) {
        const double l = std::abs(h[direct - 1]), c = std::abs(h[direct]), r = std::abs(h[direct + 1]), d = l - 2 * c + r;
        if (d < 0) fraction = 0.5 * (l - r) / d;
    }
    // Noise: the response 200-20 ms before the direct sound. Its median, as an
    // RMS, so that another speaker's short arrival in there does not count.
    std::vector<double> before;
    for (size_t k = direct > rate / 5 ? direct - rate / 5 : 0; k + rate / 50 < direct; ++k) before.push_back(std::abs(h[k]));
    const size_t count = before.size();
    // A peak at the window's start (a silent slot, or a stray click) has no
    // noise to compare with: under 10 ms of it gives no reading.
    if (count < rate / 100) return {std::move(h), strongest, direct, fraction, 0};
    std::nth_element(before.begin(), before.begin() + count / 2, before.end());
    const double noise = 1.4826 * before[count / 2];

    const double snr = 20 * std::log10(std::max(std::abs(h[direct]), 1e-12) / std::max(noise, 1e-12));
    return {std::move(h), strongest, direct, fraction, snr};
}

inline Response response(const std::vector<float> &y, uint32_t rate, double f1, double f2, double ms) {
    return response_to(y, rate, signals::sweep(f1, f2, ms, rate), 0, y.size());
}

// Gain by 1/3 octave from the first 100 ms of the response (from 2 ms before
// the direct sound, the last 20 ms faded out): 0 dB is the level played.
// Centres from 10 Hz to 20 kHz, those wholly inside f1..f2.
struct Band {
    double hz, db;
};
inline std::vector<Band> bands(const std::vector<double> &h, size_t direct, uint32_t rate, double f1, double f2) {
    const size_t from = direct > rate / 500 ? direct - rate / 500 : 0, length = rate / 10, taper = rate / 50, size = 8192;
    std::vector<Complex> w(size);
    for (size_t i = 0; i < length && from + i < h.size(); ++i) {
        const double gain = i + taper < length ? 1 : 0.5 + 0.5 * std::cos(3.14159265358979323846 * double(i + taper - length) / double(taper));
        w[i] = h[from + i] * gain;
    }
    fft(w, false);
    std::vector<Band> out;
    for (int k = -20; k <= 13; ++k) {
        const double centre = 1000 * std::pow(10.0, k / 10.0), lo = centre / std::pow(2.0, 1.0 / 6), hi = centre * std::pow(2.0, 1.0 / 6);
        if (lo < f1 || hi > f2) continue;
        double power = 0;
        size_t bins = 0;
        for (size_t i = size_t(std::ceil(lo * size / rate)); i <= size_t(hi * size / rate) && i < size / 2; ++i) power += std::norm(w[i]), ++bins;
        if (bins) out.push_back({std::round(centre), std::round(100 * std::log10(std::max(power / double(bins), 1e-12))) / 10});
    }
    return out;
}
}  // namespace acoustic
