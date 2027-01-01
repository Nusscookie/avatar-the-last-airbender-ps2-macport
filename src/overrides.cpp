// Binds Sony SDK entry points in SLES-54188 to native implementations.
// Addresses were identified from RPC command numbers, diagnostics strings and call order.
#include "game_overrides.h"
#include "ps2_runtime.h"
#include "ps2_runtime_macros.h"
#include "runtime/ee_scheduler.h"
#include <cstdio>
#include <unordered_map>
#include <cstring>

namespace
{
struct Bind { uint32_t address; const char *name; };
const Bind kBinds[] = {
    {0x10d840, "sceSifLoadModuleBuffer"}, {0x10daa8, "sceSifLoadModule"},
    // libcdvd
    {0x117ee8, "sceCdInit"}, {0x1183e8, "sceCdDiskReady"}, {0x1186a0, "sceCdGetDiskType"}, {0x1186c8, "sceCdMmode"},
    {0x117bd0, "sceCdSync"}, {0x117c70, "sceCdSyncS"}, {0x1176c0, "sceCdSearchFile"}, {0x1187c0, "sceCdReadClock"}, {0x118880, "sceCdTrayReq"},
    // libpad
    {0x118970, "scePadInit"}, {0x118dc8, "scePadPortOpen"}, {0x118fb0, "scePadPortClose"}, {0x119218, "scePadRead"},
    {0x119290, "scePadGetState"}, {0x1193f8, "scePadGetReqState"}, {0x119488, "scePadInfoAct"}, {0x1196b8, "scePadInfoMode"},
    {0x1197f0, "scePadSetMainMode"}, {0x1198a8, "scePadSetActDirect"}, {0x119970, "scePadSetActAlign"},
    {0x119ba8, "scePadInfoPressMode"}, {0x119c28, "scePadEnterPressMode"},
    // libmc
    {0x11a0a0, "sceMcInit"}, {0x11a338, "sceMcEnd"}, {0x11a578, "sceMcOpen"}, {0x11a6a0, "sceMcMkdir"}, {0x11a6d8, "sceMcClose"},
    {0x11a798, "sceMcSeek"}, {0x11a928, "sceMcRead"}, {0x11aa40, "sceMcWrite"}, {0x11acd8, "sceMcGetInfo"},
    {0x11aec8, "sceMcGetDir"}, {0x11b0a8, "sceMcChdir"}, {0x11b1e8, "sceMcFormat"}, {0x11b2b8, "sceMcDelete"},
    {0x11b3d8, "sceMcFlush"}, {0x11b7c0, "sceMcUnformat"}, {0x11abb8, "sceMcSync"},
};

inline uint32_t arg(R5900Context *c, int i) { return static_cast<uint32_t>(_mm_extract_epi32(c->r[4 + i], 0)); }
inline void ret(R5900Context *c, int32_t v)
{
    c->r[2] = _mm_set_epi64x(0, v);
    c->pc = static_cast<uint32_t>(_mm_extract_epi32(c->r[31], 0));
}

// The SDK's debug console: print to stderr instead of the DECI2 devkit link.
void ttyWrite(uint8_t *ram, R5900Context *c, PS2Runtime *)
{
    const uint32_t a = arg(c, 0) & 0x1ffffff, n = arg(c, 1);
    std::fprintf(stderr, "[game] %.*s\n", static_cast<int>(strnlen(reinterpret_cast<char *>(ram + a), n)), ram + a);
    ret(c, n);
}
void ttyInit(uint8_t *, R5900Context *c, PS2Runtime *) { ret(c, 1); }
void ttyRead(uint8_t *, R5900Context *c, PS2Runtime *) { ret(c, 0); }

// The runtime's library functions leave the program counter alone to say "returned". The runtime understands that in a
// direct call, but not when a timer event falls between the call and the function: the scheduler then starts the
// function itself, and would start it again and again. So the return is made here.
std::unordered_map<uint32_t, PS2Runtime::RecompiledFunction> gLibrary;
void libraryCall(uint8_t *ram, R5900Context *c, PS2Runtime *rt)
{
    const uint32_t entry = c->pc;
    gLibrary.find(entry)->second(ram, c, rt);
    if (c->pc == entry && !rt->eeScheduler().unwinding()) c->pc = static_cast<uint32_t>(_mm_extract_epi32(c->r[31], 0));
}
} // namespace

void applyAvatarOverrides(PS2Runtime &rt)
{
    for (const Bind &b : kBinds)
        if (ps2_game_overrides::bindAddressHandler(rt, b.address, b.name))
        {
            gLibrary[b.address] = rt.lookupFunction(b.address);
            rt.replaceFunction(b.address, libraryCall);
        }
    rt.replaceFunction(0x105e78, ttyWrite);
    rt.replaceFunction(0x1060c0, ttyInit);
    rt.replaceFunction(0x105ff0, ttyRead);
}
