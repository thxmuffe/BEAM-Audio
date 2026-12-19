// Shared by the offline analyzer and the in-process Session measurement worker.
#pragma once
#include "../synth/signals.h"
#include <complex>
#include <utility>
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
inline Response response(const std::vector<float> &y, uint32_t rate, double f1, double f2, double ms) {
    const std::vector<float> x = signals::sweep(f1, f2, ms, rate);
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
    for (size_t i = 0; i < n; ++i) a[i] = a[i] * std::conj(b[i]) / (std::norm(b[i]) + 1e-4 * peak_power);
    fft(a, true);
    // h[k]: the response to the sweep starting at frame k of the recording.
    std::vector<double> h(y.size());
    for (size_t k = 0; k < h.size(); ++k) h[k] = a[k].real() / double(n);

    size_t strongest = 0;
    for (size_t k = 1; k < h.size(); ++k)
        if (std::abs(h[k]) > std::abs(h[strongest])) strongest = k;
    const double top = std::abs(h[strongest]);
    size_t direct = strongest;
    for (size_t k = strongest > rate * 3 / 100 ? strongest - rate * 3 / 100 : 0; k < strongest; ++k)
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
    // Noise: the response 200-20 ms before the direct sound, when nothing had arrived.
    double noise = 0;
    size_t count = 0;
    for (size_t k = direct > rate / 5 ? direct - rate / 5 : 0; k + rate / 50 < direct; ++k) noise += h[k] * h[k], ++count;
    noise = count ? std::sqrt(noise / double(count)) : 0;

    const double snr = 20 * std::log10(std::max(std::abs(h[direct]), 1e-12) / std::max(noise, 1e-12));
    return {std::move(h), strongest, direct, fraction, snr};
}
}  // namespace acoustic
