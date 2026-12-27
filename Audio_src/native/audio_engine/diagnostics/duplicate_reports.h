#pragma once
#include "../engine/common.h"
#include "../transport/receiver.h"
#include <algorithm>
#include <array>
#include <atomic>
#include <condition_variable>
#include <mutex>
#include <thread>

namespace ba {
// A stalled control connection must not stall the packet thread. Copy only
// fixed-size metadata here; the reporter builds and writes Erlang terms.
class DuplicateReports {
    uint64_t context = 0;
    static constexpr size_t Capacity = 128;
    std::array<DuplicateObservation, Capacity> pending;
    std::mutex mutex;
    std::condition_variable ready;
    size_t count = 0;
    bool running = false;
    std::atomic<uint64_t> dropped{0};
    std::thread reporter;

    void report() {
        std::array<DuplicateObservation, Capacity> batch;
        std::unique_lock<std::mutex> lock(mutex);
        while (running) {
            ready.wait(lock, [this] { return count || !running; });
            if (!running) break;
            const size_t size = count;
            std::copy_n(pending.begin(), size, batch.begin());
            count = 0;
            lock.unlock();
            json rows = json::array();
            for (size_t i = 0; i < size; ++i) {
                const auto &r = batch[i];
                if (r.reason == DuplicateObservation::Reason::stalled) {
                    emit_context(context, {{"event", "input_stalled"}, {"ssrc", r.ssrc}, {"conn", r.conn}, {"primary_progress_ns", r.arrival_ns}});
                    continue;
                }
                if (r.reason == DuplicateObservation::Reason::source) {
                    emit_context(context, {{"event", "input_source"}, {"ssrc", r.ssrc}, {"conn", r.conn}});
                    continue;
                }
                json row = {{"ssrc", r.ssrc}, {"conn", r.conn}, {"sequence", r.sequence}, {"timestamp", r.timestamp},
                            {"arrival_ns", r.arrival_ns}, {"size", r.size},
                            {"reason", r.reason == DuplicateObservation::Reason::replay ? "replay" : "too_old"}};
                if (r.matched) {
                    row["first_conn"] = r.first_conn;
                    row["first_arrival_ns"] = r.first_arrival_ns;
                    row["first_timely"] = r.first_timely;
                }
                rows.push_back(std::move(row));
            }
            if (!rows.empty()) emit_context(context, {{"event", "duplicate_observations"}, {"observations", std::move(rows)}, {"dropped", dropped.load()}});
            lock.lock();
            // Report the first hit promptly and coalesce subsequent bursts.
            ready.wait_for(lock, std::chrono::milliseconds(10), [this] { return !running; });
        }
    }

public:
    void start(uint64_t id) {
        context = id;
        std::lock_guard<std::mutex> lock(mutex);
        count = 0;
        dropped.store(0, std::memory_order_relaxed);
        running = true;
        reporter = std::thread([this] { report(); });
    }

    void stop() {
        {
            std::lock_guard<std::mutex> lock(mutex);
            running = false;
        }
        ready.notify_one();
        reporter.join();
    }

    void push(const DuplicateObservation &row) {
        std::unique_lock<std::mutex> lock(mutex, std::try_to_lock);
        if (!lock.owns_lock()) return void(dropped.fetch_add(1, std::memory_order_relaxed));
        if (!running) return;
        if (count == Capacity) return void(dropped.fetch_add(1, std::memory_order_relaxed));
        const bool wake = count == 0;
        pending[count++] = row;
        lock.unlock();
        if (wake) ready.notify_one();
    }
};
}  // namespace ba
