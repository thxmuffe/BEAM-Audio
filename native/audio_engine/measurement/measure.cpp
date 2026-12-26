#include "measure.h"
#include "../adapters/adapter.h"
#include "ba_feed.h"

// Measurement cpp helper entry points for platform sources (see measure.h).
extern "C" void ba_measure_buffer(int kind, uint32_t frames) {
    if (kind >= 0 && kind < ba::Measure::Kinds) ba::measure().buffer(ba::Measure::Kind(kind), frames, ba::host_now_ns());
}
extern "C" void ba_measure_pcm(const float *samples, uint32_t count) { ba::measure().pcm(samples, count); }
extern "C" void ba_measure_dropped(void) { ba::measure().dropped(); }
extern "C" void ba_measure_attach(void *shared, int reset) {
    static_assert(sizeof(ba::MeasureCounts) <= BA_FEED_BYTES, "feed block too small");
    ba::measure().attach(static_cast<ba::MeasureCounts *>(shared), reset != 0);
}
