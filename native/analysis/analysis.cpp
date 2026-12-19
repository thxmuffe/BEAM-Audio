// Analysis: measurements on recorded audio, outside the audio engine so heavy
// work never competes with playback (docs/PLAN.md, Synth and DSP processes).
// ba_analysis (src/audio/analysis/ba_analysis.erl) runs it once per request.
//
//   ba_analysis --wav PATH --tones "HZ:MS HZ:MS ..."
//   ba_analysis --wav PATH --sweep F1:F2:MS
//
// PATH is the engine recorder's float32 WAV (default channel 1). The
// signal is one the synth played; its samples come from the synth's own code
// (native/synth/signals.h). Prints one JSON line with the recording's rate and:
// For tones:
//   onset_frame  where the sequence starts in the recording: the peak of its
//                cross-correlation with the synth's samples
//   tones        per tone: its amplitude at its own frequency over the middle
//                80% of its slot in dBFS (a sine of amplitude 1 is 0 dBFS; the
//                synth plays -12), and how far that is above the same
//                frequency in the 400 ms of silence the synth leaves before it
// For a sweep, the impulse response: the recording deconvolved by the sweep.
//   onset_frame         the direct sound, to a fraction of a frame: the
//                       earliest peak within 10 dB of the strongest and at
//                       most 30 ms before it (a reflection can be stronger)
//   strongest_after_ms  how much later the strongest peak is (0: the direct)
//   ir_snr_db           the direct peak above the response's noise
//   bands               1/3-octave gain (dB) from the first 100 ms after the
//                       direct sound: 0 dB is the level the synth played
#include <algorithm>
#include <cmath>
#include <complex>
#include <cstdint>
#include <cstdio>
#include <cstring>
#include <fstream>
#include <iterator>
#include <sstream>
#include <string>
#include <vector>

#include "../synth/signals.h"

namespace {
using Complex = std::complex<double>;

[[noreturn]] void fail(const std::string &why) {
    fprintf(stderr, "ba_analysis: %s\n", why.c_str());
    exit(1);
}

uint32_t le32(const unsigned char *p) { return p[0] | p[1] << 8 | p[2] << 16 | uint32_t(p[3]) << 24; }

// One mono channel of a float32 WAV, and its rate.
std::vector<float> read_wav(const std::string &path, uint32_t &rate, uint32_t channel) {
    std::ifstream in(path, std::ios::binary);
    const std::vector<unsigned char> data((std::istreambuf_iterator<char>(in)), std::istreambuf_iterator<char>());
    if (data.size() < 12 || memcmp(data.data(), "RIFF", 4) || memcmp(data.data() + 8, "WAVE", 4)) fail("not a WAV: " + path);
    uint32_t channels = 0, bits = 0;
    for (size_t at = 12; at + 8 <= data.size();) {
        const unsigned char *chunk = data.data() + at;
        const uint32_t size = le32(chunk + 4);
        if (size > data.size() - at - 8) fail("truncated WAV");
        if (!memcmp(chunk, "fmt ", 4) && size >= 16) {
            channels = chunk[10] | chunk[11] << 8, rate = le32(chunk + 12), bits = chunk[22] | chunk[23] << 8;
        } else if (!memcmp(chunk, "data", 4)) {
            if (bits != 32 || channels == 0) fail("not a float32 WAV: " + path);
            if (channel < 1 || channel > channels) fail("no such input channel");
            const size_t frames = size / (4 * channels);
            std::vector<float> mono(frames);
            for (size_t i = 0; i < frames; ++i) memcpy(&mono[i], chunk + 8 + (i * channels + channel - 1) * 4, 4);
            return mono;
        }
        at += 8 + size + (size & 1);
    }
    fail("no data in " + path);
}

// In-place radix-2 FFT; inverse without the 1/n scale.
void fft(std::vector<Complex> &a, bool inverse) {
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

// Where `ref` best matches `x`: the peak of their cross-correlation.
size_t onset(const std::vector<float> &x, const std::vector<float> &ref) {
    size_t n = 1;
    while (n < x.size() + ref.size()) n <<= 1;
    std::vector<Complex> a(n), b(n);
    std::copy(x.begin(), x.end(), a.begin());
    std::copy(ref.begin(), ref.end(), b.begin());
    fft(a, false), fft(b, false);
    for (size_t i = 0; i < n; ++i) a[i] *= std::conj(b[i]);
    fft(a, true);
    size_t best = 0;
    for (size_t i = 1; i < x.size(); ++i)
        if (a[i].real() > a[best].real()) best = i;
    return best;
}

// The amplitude of `hz` in x[from, to).
double amplitude(const std::vector<float> &x, size_t from, size_t to, double hz, uint32_t rate) {
    to = std::min(to, x.size());
    if (from >= to) return 0;
    Complex sum(0);
    for (size_t i = from; i < to; ++i) sum += double(x[i]) * std::polar(1.0, -signals::TwoPi * hz * double(i - from) / rate);
    return 2 * std::abs(sum) / double(to - from);
}

void tones_report(const std::vector<float> &x, uint32_t rate, const std::vector<signals::Tone> &sequence) {
    const size_t start = onset(x, signals::tones(sequence));
    const size_t quiet_from = start > rate * 45 / 100 ? start - rate * 45 / 100 : 0;
    const size_t quiet_to = start > rate * 5 / 100 ? start - rate * 5 / 100 : 0;
    printf("{\"rate\":%u,\"onset_frame\":%zu,\"tones\":[", rate, start);
    size_t at = start;
    for (size_t i = 0; i < sequence.size(); ++i) {
        const signals::Tone &t = sequence[i];
        const double level = amplitude(x, at + t.frames / 10, at + t.frames - t.frames / 10, t.hz, rate);
        const double noise = std::max(amplitude(x, quiet_from, quiet_to, t.hz, rate), 1e-9);
        printf("%s{\"hz\":%g,\"dbfs\":%.1f,\"snr_db\":%.1f}", i ? "," : "", t.hz, 20 * std::log10(std::max(level, 1e-9)),
               20 * std::log10(std::max(level, 1e-9) / noise));
        at += t.frames;
    }
    printf("]}\n");
}

void sweep_report(const std::vector<float> &y, uint32_t rate, double f1, double f2, double ms, size_t offset) {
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

    // Gain by 1/3 octave from the first 100 ms (from 2 ms before the direct sound),
    // the last 20 ms faded out.
    const size_t from = direct > rate / 500 ? direct - rate / 500 : 0, length = rate / 10, taper = rate / 50, size = 8192;
    std::vector<Complex> w(size);
    for (size_t i = 0; i < length && from + i < h.size(); ++i) {
        const double gain = i + taper < length ? 1 : 0.5 + 0.5 * std::cos(3.14159265358979323846 * double(i + taper - length) / double(taper));
        w[i] = h[from + i] * gain;
    }
    fft(w, false);
    printf("{\"rate\":%u,\"onset_frame\":%.3f,\"strongest_after_ms\":%.2f,\"ir_snr_db\":%.1f,\"bands\":[", rate,
           double(offset + direct) + fraction, double(strongest > direct ? strongest - direct : 0) * 1000 / rate,
           20 * std::log10(std::max(std::abs(h[direct]), 1e-12) / std::max(noise, 1e-12)));
    bool first = true;
    for (int k = -20; k <= 13; ++k) {  // centres 10 Hz .. 20 kHz
        const double centre = 1000 * std::pow(10.0, k / 10.0), lo = centre / std::pow(2.0, 1.0 / 6), hi = centre * std::pow(2.0, 1.0 / 6);
        if (lo < f1 || hi > f2) continue;
        double power = 0;
        size_t bins = 0;
        for (size_t i = size_t(std::ceil(lo * size / rate)); i <= size_t(hi * size / rate) && i < size / 2; ++i) power += std::norm(w[i]), ++bins;
        if (!bins) continue;
        printf("%s{\"hz\":%.0f,\"db\":%.1f}", first ? "" : ",", centre, 10 * std::log10(std::max(power / double(bins), 1e-12)));
        first = false;
    }
    printf("]}\n");
}
}  // namespace

int main(int argc, const char **argv) {
    std::string wav, list, sweep;
    uint32_t channel = 1;
    size_t from = 0, frames = 0;
    for (int i = 1; i + 1 < argc; i += 2) {
        if (!strcmp(argv[i], "--channel")) channel = std::strtoul(argv[i + 1], nullptr, 10);
        if (!strcmp(argv[i], "--from-frame")) from = std::strtoull(argv[i + 1], nullptr, 10);
        if (!strcmp(argv[i], "--frames")) frames = std::strtoull(argv[i + 1], nullptr, 10);
        if (!strcmp(argv[i], "--wav")) wav = argv[i + 1];
        if (!strcmp(argv[i], "--tones")) list = argv[i + 1];
        if (!strcmp(argv[i], "--sweep")) sweep = argv[i + 1];
    }
    std::istringstream words(list);
    const std::vector<signals::Tone> sequence = signals::parse_tones(words);
    double f1 = 0, f2 = 0, ms = 0;
    const bool swept = sscanf(sweep.c_str(), "%lf:%lf:%lf", &f1, &f2, &ms) == 3 && f1 > 0 && f2 > f1 && ms > 0;
    if (wav.empty() || (sequence.empty() && !swept))
        return fprintf(stderr, "usage: ba_analysis --wav PATH (--tones \"HZ:MS ...\" | --sweep F1:F2:MS)\n"), 2;
    uint32_t rate = 0;
    const auto x = read_wav(wav, rate, channel);
    if (x.empty()) fail("empty recording");
    if (swept) {
        if ((rate != 44100 && rate != 48000) || f2 > rate / 2) fail("unsupported sweep rate");
        // Isolate this speaker's slot but report positions in the continuous recording.
        if (from >= x.size() || frames > x.size() - from) fail("incomplete sweep window");
        const size_t end = frames ? from + frames : x.size();
        sweep_report({x.begin() + from, x.begin() + end}, rate, f1, f2, ms, from);
    } else {
        if (rate != signals::Rate) fail("the recording is not " + std::to_string(signals::Rate) + " Hz");
        tones_report(x, rate, sequence);
    }
    return 0;
}
