// The engine's clock estimate (timing.h ProbeStats) on simulated links: a
// congested one, where most probes queue for hundreds of milliseconds and
// queueing is one-sided, and a clean one. No audio, network or Erlang.
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <random>
#include <string>
#include <utility>
#include <vector>

#include "timing/timing.h"

uint64_t ba::host_now_ns() { return 0; }

namespace {
constexpr double DriftPpm = 20;           // sender's crystal against the listener's
constexpr int64_t TrueOffsetNs = 37000000;  // sender's Session clock minus the listener's at time 0

// One probe at true time t (ns): stamps on both Devices' host and Session clocks.
struct Link {
    std::mt19937_64 rng{42};
    double fast_share, queue_ms;
    std::vector<std::pair<int64_t, int64_t>> seen;  // (round trip, Session offset) per probe
    int64_t forward(double ms) { return int64_t((6.0 + ms) * 1e6); }
    // Queueing is correlated: a clear link is clear both ways. When busy, the
    // uplink (towards the sender) queues three times longer than the downlink.
    double queue(bool fast, double scale) {
        if (fast) return std::uniform_real_distribution<double>(0, 0.2)(rng);
        return std::exponential_distribution<double>(1.0 / scale)(rng);
    }
    void probe(ba::ProbeStats &stats, int64_t t) {
        const double drift = DriftPpm * 1e-6;
        auto listener = [](int64_t at) { return ba::Stamp{at + 5000000000000000, at}; };
        auto sender = [&](int64_t at) {
            return ba::Stamp{int64_t(double(at) * (1 + drift)) + 700000000000000, at + TrueOffsetNs + int64_t(double(at) * drift)};
        };
        const bool fast = std::uniform_real_distribution<double>(0, 1)(rng) < fast_share;
        const int64_t t1 = t, t2 = t1 + forward(queue(fast, queue_ms)), t3 = t2 + 20000, t4 = t3 + forward(queue(fast, queue_ms / 3));
        stats.add(listener(t1), sender(t2), sender(t3), listener(t4));
        const ba::Stamp a = listener(t1), b = sender(t2), c = sender(t3), d = listener(t4);
        seen.push_back({(d.host - a.host) - (c.host - b.host), ((b.session - a.session) + (c.session - d.session)) / 2});
    }
};

int check(const char *name, double fast_share, double queue_ms, double limit_ms) {
    ba::ProbeStats stats;
    Link link{std::mt19937_64(42), fast_share, queue_ms, {}};
    int64_t t = 0;
    for (int i = 0; i < 256; ++i, t += 250000000) link.probe(stats, t);
    int64_t estimate = 0;
    if (!stats.offset(estimate)) return std::printf("FAIL %s: no estimate\n", name), 1;
    // The newest sample arrived just after its send at t - 250 ms.
    const double truth = double(TrueOffsetNs) + double(t - 250000000) * DriftPpm * 1e-6;
    const double error_ms = (double(estimate) - truth) / 1e6;
    // The previous estimate, for comparison: the median of the fastest quarter of the last 32 probes.
    std::vector<std::pair<int64_t, int64_t>> recent(link.seen.end() - 32, link.seen.end());
    std::sort(recent.begin(), recent.end());
    std::vector<int64_t> quarter;
    for (size_t i = 0; i < recent.size() / 4; ++i) quarter.push_back(recent[i].second);
    std::sort(quarter.begin(), quarter.end());
    const double old_ms = (double(quarter[quarter.size() / 2]) - truth) / 1e6;
    const auto summary = stats.summary();
    // Drift is reported only when at least eight trusted samples show it.
    const bool rated = summary.contains("drift_ppb");
    const double drift_ppm = rated ? summary["drift_ppb"].get<double>() / 1000.0 : 0;
    std::printf("%s: error %.3f ms (previous estimate %.3f ms; limit %.1f), trusted %d of %d, round trip min %.1f / median %.1f ms, drift %s ppm (true %.0f)\n",
                name, error_ms, old_ms, limit_ms, summary["trusted"].get<int>(), summary["window"].get<int>(),
                summary["rtt_min_us"].get<double>() / 1e3, summary["rtt_p50_us"].get<double>() / 1e3,
                rated ? std::to_string(drift_ppm).substr(0, 5).c_str() : "not shown", DriftPpm);
    const bool drift_ok = rated ? std::fabs(drift_ppm - DriftPpm) <= 5 : summary["trusted"].get<int>() < 8;
    return std::fabs(error_ms) <= limit_ms && drift_ok ? 0 : (std::printf("FAIL %s\n", name), 1);
}
}  // namespace

int main() {
    const int failures = check("congested (10% of probes fast, the rest queue ~300 ms up, ~100 ms down)", 0.10, 450, 2.0) +
                         check("very congested (2% of probes fast)", 0.02, 450, 2.0) +
                         check("clean (every probe fast)", 1.0, 0.2, 0.2);
    if (!failures) std::printf("PASS: clock estimate within limits on congested and clean links\n");
    return failures ? 1 : 0;
}
