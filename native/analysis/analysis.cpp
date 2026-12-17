// Analysis: measurements on recorded audio, outside the audio engine so heavy
// work never competes with playback (docs/PLAN.md, Synth and DSP processes).
// ba_analysis (src/audio/analysis/ba_analysis.erl) runs it once per request.
//
//   ba_analysis --wav PATH --tones "HZ:MS HZ:MS ..."
//
// PATH is the engine recorder's float32 WAV (its left channel is read). The
// tones are a sequence the synth played; their samples come from the synth's
// own code (native/synth/tones.h). Prints one JSON line:
//   rate         the recording's sample rate
//   onset_frame  where the sequence starts in the recording: the peak of its
//                cross-correlation with the synth's samples
//   tones        per tone: its amplitude at its own frequency over the middle
//                80% of its slot in dBFS (a sine of amplitude 1 is 0 dBFS; the
//                synth plays -12), and how far that is above the same
//                frequency in the 400 ms of silence the synth leaves before it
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

#include "../synth/tones.h"

namespace {
using Complex = std::complex<double>;

[[noreturn]] void fail(const std::string &why) {
    fprintf(stderr, "ba_analysis: %s\n", why.c_str());
    exit(1);
}

uint32_t le32(const unsigned char *p) { return p[0] | p[1] << 8 | p[2] << 16 | uint32_t(p[3]) << 24; }

// The left channel of a float32 WAV, and its rate.
std::vector<float> read_wav(const std::string &path, uint32_t &rate) {
    std::ifstream in(path, std::ios::binary);
    const std::vector<unsigned char> data((std::istreambuf_iterator<char>(in)), std::istreambuf_iterator<char>());
    if (data.size() < 12 || memcmp(data.data(), "RIFF", 4) || memcmp(data.data() + 8, "WAVE", 4)) fail("not a WAV: " + path);
    uint32_t channels = 0, bits = 0;
    for (size_t at = 12; at + 8 <= data.size();) {
        const unsigned char *chunk = data.data() + at;
        const uint32_t size = le32(chunk + 4);
        if (!memcmp(chunk, "fmt ", 4) && size >= 16) {
            channels = chunk[10] | chunk[11] << 8, rate = le32(chunk + 12), bits = chunk[22] | chunk[23] << 8;
        } else if (!memcmp(chunk, "data", 4)) {
            if (bits != 32 || channels == 0) fail("not a float32 WAV: " + path);
            const size_t frames = std::min<size_t>(size, data.size() - at - 8) / (4 * channels);
            std::vector<float> left(frames);
            for (size_t i = 0; i < frames; ++i) memcpy(&left[i], chunk + 8 + i * 4 * channels, 4);
            return left;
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
    for (size_t i = from; i < to; ++i) sum += double(x[i]) * std::polar(1.0, -tones::TwoPi * hz * double(i - from) / rate);
    return 2 * std::abs(sum) / double(to - from);
}
}  // namespace

int main(int argc, const char **argv) {
    std::string wav, list;
    for (int i = 1; i + 1 < argc; i += 2) {
        if (!strcmp(argv[i], "--wav")) wav = argv[i + 1];
        if (!strcmp(argv[i], "--tones")) list = argv[i + 1];
    }
    std::istringstream words(list);
    const std::vector<tones::Tone> sequence = tones::parse(words);
    if (wav.empty() || sequence.empty()) return fprintf(stderr, "usage: ba_analysis --wav PATH --tones \"HZ:MS ...\"\n"), 2;
    uint32_t rate = 0;
    const std::vector<float> x = read_wav(wav, rate);
    if (rate != tones::Rate) fail("the recording is not " + std::to_string(tones::Rate) + " Hz");
    const size_t start = onset(x, tones::samples(sequence));
    const size_t quiet_from = start > rate * 45 / 100 ? start - rate * 45 / 100 : 0;
    const size_t quiet_to = start > rate * 5 / 100 ? start - rate * 5 / 100 : 0;

    printf("{\"rate\":%u,\"onset_frame\":%zu,\"tones\":[", rate, start);
    size_t at = start;
    for (size_t i = 0; i < sequence.size(); ++i) {
        const tones::Tone &t = sequence[i];
        const double level = amplitude(x, at + t.frames / 10, at + t.frames - t.frames / 10, t.hz, rate);
        const double noise = std::max(amplitude(x, quiet_from, quiet_to, t.hz, rate), 1e-9);
        printf("%s{\"hz\":%g,\"dbfs\":%.1f,\"snr_db\":%.1f}", i ? "," : "", t.hz, 20 * std::log10(std::max(level, 1e-9)),
               20 * std::log10(std::max(level, 1e-9) / noise));
        at += t.frames;
    }
    printf("]}\n");
    return 0;
}
