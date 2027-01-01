// Support for the natively translated VU microprograms (generated_vu/vu_programs.cpp).
// The programs run with the FPU set to round-toward-zero and flush-to-zero, like the VUs.
#pragma once
#include <arm_neon.h>
#include <cstdint>
#include <cstring>

namespace vu
{
using V4 = float32x4_t;
struct VuState
{
    V4 vf[32];
    V4 acc;
    int32_t vi[16];
    float q, i;
    uint32_t clip, top, itop;
};
constexpr uint32_t kNoEntry = 0xffffffffu;
struct Program
{
    int unit;
    uint32_t bytes;
    const uint32_t *code; // the original microcode, to recognise the program in micro memory
    uint32_t (*run)(VuState &, uint8_t *mem, uint32_t entry, void *ctx); // returns the pc after the program end
    const char *name;
};
extern const Program kPrograms[];
extern const unsigned kProgramCount;

void kick(void *ctx, const uint8_t *mem, int32_t qword); // XGKICK
uint32_t badFlow(uint32_t pc);
constexpr uint32_t kMemMask = 0x3ff; // VU1 quadwords; the VU0 program does not touch memory

inline V4 vf0() { const float c[4] = {0, 0, 0, 1}; return vld1q_f32(c); }
// VU floats have no infinities or NaNs: the largest exponent is an ordinary (huge) number.
inline V4 fin(V4 a)
{
    const uint32x4_t sign = vdupq_n_u32(0x80000000u), b = vreinterpretq_u32_f32(a);
    return vreinterpretq_f32_u32(vbslq_u32(sign, b, vminq_u32(vbicq_u32(b, sign), vdupq_n_u32(0x7f7fffffu))));
}
inline float finf(float a) { return vgetq_lane_f32(fin(vdupq_n_f32(a)), 0); }
inline float lit(uint32_t b) { float f; std::memcpy(&f, &b, 4); return finf(f); }
inline V4 dup(float f) { return vdupq_n_f32(f); }
inline V4 dupi(int32_t i) { return vreinterpretq_f32_s32(vdupq_n_s32(i)); }
template <int L> inline V4 bc(V4 a) { return vdupq_laneq_f32(a, L); }
template <int L> inline float lanef(V4 a) { return vgetq_lane_f32(a, L); }
template <int L> inline int32_t lanei(V4 a) { return static_cast<int16_t>(vgetq_lane_s32(vreinterpretq_s32_f32(a), L)); }
inline V4 yzwx(V4 a) { return vextq_f32(a, a, 1); }
inline V4 yzx(V4 a) { return vsetq_lane_f32(vgetq_lane_f32(a, 0), vextq_f32(a, a, 1), 2); }
inline V4 zxy(V4 a) { const V4 t = vextq_f32(a, a, 3); return vsetq_lane_f32(vgetq_lane_f32(a, 2), t, 0); }
// Write-mask: bit 3 = x .. bit 0 = w.
template <int M> inline V4 sel(V4 old, V4 now)
{
    static const uint32_t m[4] = {M & 8 ? ~0u : 0u, M & 4 ? ~0u : 0u, M & 2 ? ~0u : 0u, M & 1 ? ~0u : 0u};
    return vbslq_f32(vld1q_u32(m), now, old);
}
// MAX/MINI compare the raw sign-magnitude patterns.
inline V4 vmax(V4 a, V4 b)
{
    const int32x4_t x = vreinterpretq_s32_f32(a), y = vreinterpretq_s32_f32(b);
    const uint32x4_t neg = vreinterpretq_u32_s32(vshrq_n_s32(vandq_s32(x, y), 31));
    return vreinterpretq_f32_s32(vbslq_s32(neg, vminq_s32(x, y), vmaxq_s32(x, y)));
}
inline V4 vmin(V4 a, V4 b)
{
    const int32x4_t x = vreinterpretq_s32_f32(a), y = vreinterpretq_s32_f32(b);
    const uint32x4_t neg = vreinterpretq_u32_s32(vshrq_n_s32(vandq_s32(x, y), 31));
    return vreinterpretq_f32_s32(vbslq_s32(neg, vmaxq_s32(x, y), vminq_s32(x, y)));
}
template <int N> inline V4 itof(V4 a)
{
    if constexpr (N == 0) return vcvtq_f32_s32(vreinterpretq_s32_f32(a));
    else return vcvtq_n_f32_s32(vreinterpretq_s32_f32(a), N);
}
template <int N> inline V4 ftoi(V4 a)
{
    if constexpr (N == 0) return vreinterpretq_f32_s32(vcvtq_s32_f32(a));
    else return vreinterpretq_f32_s32(vcvtq_n_s32_f32(a, N));
}
inline uint32_t vclip(V4 a, V4 b)
{
    const int32_t w = vgetq_lane_s32(vreinterpretq_s32_f32(b), 3);
    const int32x4_t lim = vdupq_n_s32((w & 0x7f800000) ? (w & 0x7fffffff) : 0x007fffff), x = vreinterpretq_s32_f32(a);
    static const uint32_t pb[4] = {1, 4, 16, 0}, nb[4] = {2, 8, 32, 0};
    const uint32x4_t p = vandq_u32(vcgtq_s32(x, lim), vld1q_u32(pb));
    const uint32x4_t n = vandq_u32(vcgtq_s32(veorq_s32(x, vdupq_n_s32(INT32_MIN)), lim), vld1q_u32(nb));
    return vaddvq_u32(vorrq_u32(p, n));
}
// MAC flag bits: zero in 3..0, sign in 7..4 (x highest), for the written lanes.
template <int M> inline uint32_t macflags(V4 a)
{
    static const uint32_t sb[4] = {M & 8 ? 0x80u : 0u, M & 4 ? 0x40u : 0u, M & 2 ? 0x20u : 0u, M & 1 ? 0x10u : 0u};
    const uint32x4_t b = vld1q_u32(sb), s = vandq_u32(vcltzq_s32(vreinterpretq_s32_f32(a)), b), z = vandq_u32(vceqzq_f32(a), vshrq_n_u32(b, 4));
    return vaddvq_u32(vorrq_u32(s, z));
}
inline float huge(bool neg) { return neg ? -0x1.fffffep127f : 0x1.fffffep127f; }
inline bool isZero(float f) { uint32_t b; std::memcpy(&b, &f, 4); return (b & 0x7f800000u) == 0; }
inline bool isNeg(float f) { uint32_t b; std::memcpy(&b, &f, 4); return b >> 31; }
inline float vdiv(float n, float d) { return isZero(d) ? huge(isNeg(n) != isNeg(d)) : n / d; }
inline float vsqrt(float a) { return __builtin_sqrtf(__builtin_fabsf(a)); }
inline float vrsqrt(float n, float a) { return isZero(a) ? huge(isNeg(n)) : n / __builtin_sqrtf(__builtin_fabsf(a)); }

inline V4 load(const uint8_t *m, int32_t q) { return vld1q_f32(reinterpret_cast<const float *>(m + (static_cast<uint32_t>(q) & kMemMask) * 16)); }
inline int32_t loadi(const uint8_t *m, int32_t q, int c)
{
    int16_t v;
    std::memcpy(&v, m + (static_cast<uint32_t>(q) & kMemMask) * 16 + c * 4, 2);
    return v;
}
template <int M> inline void store(uint8_t *m, int32_t q, V4 v)
{
    float *p = reinterpret_cast<float *>(m + (static_cast<uint32_t>(q) & kMemMask) * 16);
    vst1q_f32(p, M == 15 ? v : sel<M>(vld1q_f32(p), v));
}
template <int M> inline void storei(uint8_t *m, int32_t q, int32_t v) { store<M>(m, q, dupi(v & 0xffff)); }
} // namespace vu

class PS2Runtime;
void installNativeVu(); // routes VU0/VU1 microprogram starts to the translated programs
