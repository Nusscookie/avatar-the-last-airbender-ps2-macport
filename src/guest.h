// Helpers for native replacements of guest functions.
#pragma once
#include "ps2_runtime.h"
#include "ps2_runtime_macros.h"
#include <cstring>

#define GUEST_FN(name) void name([[maybe_unused]] uint8_t *ram, [[maybe_unused]] R5900Context *c, [[maybe_unused]] PS2Runtime *rt)

inline uint32_t argU(const R5900Context *c, int i) { return static_cast<uint32_t>(_mm_extract_epi32(c->r[4 + i], 0)); }
inline int32_t argI(const R5900Context *c, int i) { return static_cast<int32_t>(argU(c, i)); }
inline float argF(const R5900Context *c, int i) { return c->f[12 + i]; }
inline void leave(R5900Context *c) { c->pc = static_cast<uint32_t>(_mm_extract_epi32(c->r[31], 0)); }
inline void retI(R5900Context *c, int32_t v) { c->r[2] = _mm_set_epi64x(0, v); leave(c); }
inline uint8_t *gp(uint8_t *ram, uint32_t a) { return ram + (a & 0x1ffffffu); }
template <class T> inline T rd(uint8_t *ram, uint32_t a) { T v; std::memcpy(&v, gp(ram, a), sizeof v); return v; }
template <class T> inline void wr(uint8_t *ram, uint32_t a, T v) { std::memcpy(gp(ram, a), &v, sizeof v); }
