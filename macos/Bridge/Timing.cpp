#include "VeyraBridge.h"
#include "../../include/veyra/engine/CaptureHalfRate.h"
#include "../../include/veyra/engine/FrameRateWindow.h"

struct VRCadence {
    veyra::engine::CaptureHalfRate sample;
    int64_t lastPTS = 0;
    uint64_t sequence = 0;
};
struct VRRate { veyra::engine::FrameRateWindow rate; };

VRCadence *vr_cadence_new() { return new VRCadence; }
void vr_cadence_delete(VRCadence *c) { delete c; }
bool vr_accept(VRCadence *c, int64_t pts, double fps, bool half) {
    if (!half || !c->sample.supported(fps)) {
        c->sample.reset();
        c->sequence = 0;
        return true;
    }
    // Count transport slots locally, so 59.94 Hz on a nominal 60 Hz device
    // does not accumulate enough drift to select adjacent frames. Pass
    // the original PTS to the engine, including when a USB slot is missing.
    const auto interval = std::llround(10000000. / fps);
    const auto gap = uint64_t(pts) - uint64_t(c->lastPTS);
    if (!c->sequence || pts < c->lastPTS || gap > uint64_t(interval * 6)) {
        c->sample.reset();
        c->sequence = 1;
    } else {
        const auto slots = (gap + interval / 2) / interval;
        if (!slots) return false;
        c->sequence += slots;
    }
    c->lastPTS = pts;
    return c->sample.accept(pts, interval, false, nullptr, c->sequence);
}
VRRate *vr_rate_new() { return new VRRate; }
void vr_rate_delete(VRRate *r) { delete r; }
void vr_reset(VRRate *r, int64_t now) { r->rate.reset(now); }
void vr_complete(VRRate *r, int64_t now) { r->rate.complete(now); }
double vr_value(const VRRate *r, int64_t now) { return r->rate.rate(now); }
