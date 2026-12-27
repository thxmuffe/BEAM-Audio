#pragma once
#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <mutex>
#include <vector>
#include "../engine/message.h"

namespace ba {
// One moment on both of an engine's clocks: its host clock and the Session
// time Erlang maps it to (nanoseconds).
struct Stamp {
    int64_t host = 0, session = 0;
};

// Two-way timing samples with one stream's sender (PLAN "Playback clock") and
// the estimate made from them. Only a round trip is measurable: an offset
// assumes both directions take equally long, so its error is at most half its
// round trip. Queueing only adds delay, so the estimate trusts only samples
// close to the fastest (NTP's clock filter) and fits offset and rate across
// them (as chrony does). Samples arrive on the packet thread; status reads.
class ProbeStats {
   public:
    // t1 listener sends, t2 sender receives, t3 sender replies, t4 listener receives.
    void add(Stamp t1, Stamp t2, Stamp t3, Stamp t4) {
        const int64_t rtt = (t4.host - t1.host) - (t3.host - t2.host);
        if (rtt < 0 || rtt > 2000000000 || t3.host < t2.host) return;
        const Sample s{t4.host, rtt, ((t2.host - t1.host) + (t3.host - t4.host)) / 2,
                       ((t2.session - t1.session) + (t3.session - t4.session)) / 2};
        std::lock_guard<std::mutex> lock(mutex_);
        samples_[total_ % Size] = s;
        ++total_;
    }

    // The sender's Session clock minus this one's, at the newest sample.
    // False until four samples have arrived.
    bool offset(int64_t &offset_ns) const {
        const std::vector<Sample> all = window();
        if (all.size() < 4) return false;
        offset_ns = int64_t(std::llround(fit(trusted(all), &Sample::session).at(newest(all))));
        return true;
    }

    // Over the window (about a minute): round trips; the estimated offset; how
    // many samples it trusted; how fast the host clocks drift apart (when
    // enough samples show it); and how far offsets scatter around that, for
    // trusted and for all samples.
    json summary() const {
        std::vector<Sample> all = window();
        json out = {{"samples", total()}};
        if (all.size() < 4) return out;
        const std::vector<Sample> fast = trusted(all);
        const Fit host = fit(fast, &Sample::host);
        const auto spread = [&](const std::vector<Sample> &set) {
            double sum = 0;
            for (const auto &s : set) sum += std::pow(double(s.host) - host.at(s.at), 2);
            return std::sqrt(sum / double(set.size()));
        };
        std::sort(all.begin(), all.end(), [](const Sample &a, const Sample &b) { return a.rtt < b.rtt; });
        const size_t n = all.size();
        int64_t first = all[0].at;
        for (const auto &s : all) first = std::min(first, s.at);
        const auto us = [](double ns) { return int64_t(std::llround(ns / 1000.0)); };
        out["window"] = n, out["trusted"] = fast.size(), out["span_ms"] = (newest(all) - first) / 1000000;
        out["rtt_min_us"] = us(double(all[0].rtt)), out["rtt_p50_us"] = us(double(all[n / 2].rtt));
        out["rtt_p90_us"] = us(double(all[n * 9 / 10].rtt));
        out["offset_session_us"] = us(fit(fast, &Sample::session).at(newest(all)));
        out["spread_us"] = us(spread(fast)), out["spread_all_us"] = us(spread(all));
        if (host.rated) out["drift_ppb"] = int64_t(std::llround(host.slope * 1e9));  // absent: too few trusted samples
        return out;
    }

   private:
    struct Sample {
        int64_t at = 0, rtt = 0, host = 0, session = 0;  // at: t4 on the host clock
    };
    // A least-squares line of an offset over time; flat (the median) when
    // too few trusted samples, or too short a span, can show a rate.
    struct Fit {
        double t0 = 0, v0 = 0, slope = 0;
        bool rated = false;  // slope measured, not assumed zero
        double at(int64_t t) const { return v0 + slope * (double(t) - t0); }
    };
    static constexpr uint64_t Size = 256;     // about a minute at four a second
    static constexpr int64_t MinSpanNs = 5000000000;
    static constexpr size_t MinRateSamples = 8;
    static constexpr int64_t MinMarginNs = 1000000;

    std::vector<Sample> window() const {
        std::lock_guard<std::mutex> lock(mutex_);
        return {samples_.begin(), samples_.begin() + long(std::min<uint64_t>(total_, Size))};
    }
    uint64_t total() const {
        std::lock_guard<std::mutex> lock(mutex_);
        return total_;
    }
    static int64_t newest(const std::vector<Sample> &all) {
        int64_t t = all[0].at;
        for (const auto &s : all) t = std::max(t, s.at);
        return t;
    }
    // Samples within the fastest round trip plus max(1 ms, half of it); at
    // least the three fastest.
    static std::vector<Sample> trusted(std::vector<Sample> all) {
        std::sort(all.begin(), all.end(), [](const Sample &a, const Sample &b) { return a.rtt < b.rtt; });
        const int64_t limit = all[0].rtt + std::max(MinMarginNs, all[0].rtt / 2);
        size_t keep = 0;
        while (keep < all.size() && (keep < 3 || all[keep].rtt <= limit)) ++keep;
        all.resize(keep);
        return all;
    }
    static Fit fit(const std::vector<Sample> &set, int64_t Sample::*field) {
        // Relative to the first sample: offsets between host clocks are large.
        const int64_t t_ref = set[0].at, v_ref = set[0].*field;
        double mt = 0, mv = 0;
        int64_t first = set[0].at, last = set[0].at;
        for (const auto &s : set) {
            mt += double(s.at - t_ref), mv += double(s.*field - v_ref);
            first = std::min(first, s.at), last = std::max(last, s.at);
        }
        mt /= double(set.size()), mv /= double(set.size());
        Fit f;
        f.t0 = double(t_ref) + mt;
        if (set.size() < MinRateSamples || last - first < MinSpanNs) {
            std::vector<int64_t> values;
            for (const auto &s : set) values.push_back(s.*field);
            std::nth_element(values.begin(), values.begin() + long(values.size() / 2), values.end());
            f.v0 = double(values[values.size() / 2]);
            return f;
        }
        double cov = 0, var = 0;
        for (const auto &s : set) {
            const double t = double(s.at - t_ref) - mt;
            cov += t * (double(s.*field - v_ref) - mv), var += t * t;
        }
        f.slope = var > 0 ? cov / var : 0, f.rated = var > 0;
        f.v0 = double(v_ref) + mv;
        return f;
    }

    mutable std::mutex mutex_;
    std::array<Sample, Size> samples_{};
    uint64_t total_ = 0;
};
}  // namespace ba
