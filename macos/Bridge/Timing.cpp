#include "VeyraBridge.h"
#include "../../include/veyra/engine/CaptureHalfRate.h"
#include "../../include/veyra/engine/FrameRateWindow.h"

struct VRCadence { veyra::engine::CaptureHalfRate sample; };
struct VRRate { veyra::engine::FrameRateWindow rate; };

VRCadence *vr_cadence_new() { return new VRCadence; }
void vr_cadence_delete(VRCadence *c) { delete c; }
bool vr_accept(VRCadence *c, int64_t pts, double fps, bool half) {
    if (!half || !c->sample.supported(fps)) {
        c->sample.reset();
        return true;
    }
    return c->sample.accept(pts, std::llround(10000000. / fps), false);
}
VRRate *vr_rate_new() { return new VRRate; }
void vr_rate_delete(VRRate *r) { delete r; }
void vr_reset(VRRate *r, int64_t now) { r->rate.reset(now); }
void vr_complete(VRRate *r, int64_t now) { r->rate.complete(now); }
double vr_value(const VRRate *r, int64_t now) { return r->rate.rate(now); }
