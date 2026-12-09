#pragma once
#include <stdbool.h>
#include <stdint.h>
#ifdef __cplusplus
extern "C" {
#endif
typedef struct VRCadence VRCadence;
VRCadence *vr_cadence_new(void);
void vr_cadence_delete(VRCadence *);
bool vr_accept(VRCadence *, int64_t pts, double fps, bool half);
typedef struct VRRate VRRate;
VRRate *vr_rate_new(void);
void vr_rate_delete(VRRate *);
void vr_reset(VRRate *, int64_t now);
void vr_complete(VRRate *, int64_t now);
double vr_value(const VRRate *, int64_t now);
#ifdef __cplusplus
}
#endif
