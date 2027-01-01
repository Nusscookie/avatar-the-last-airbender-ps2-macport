// Native back end for the Bink movie player. The decoder itself is recompiled game code; this
// replaces the two parts that ran on the PS2's I/O processor: file streaming and sound output.
#include "bink_native.h"
#include "fmod_native.h"
#include "guest.h"
#include "settings.h"
#include "runtime/ee_scheduler.h"
#include <algorithm>
#include <atomic>
#include <cstdio>
#include <cstdlib>
#include <mutex>
#include <utility>
#include <vector>

namespace
{
// Field offsets in Bink's BINKSND record.
enum : uint32_t { Ready = 0x00, Lock = 0x04, Unlock = 0x08, Volume = 0x0c, Pan = 0x10, Pause = 0x14, OnOff = 0x18, Close = 0x1c,
                  BestSizeIn16 = 0x54, BestSizeMask = 0x58, DroppedOut = 0x5c, NoThread = 0x60, On = 0x64, Latency = 0x68,
                  Freq = 0x70, Bits = 0x74, Chans = 0x78, Vol = 0x7c, PanPos = 0x80, Paused = 0x88 };
// Sound passes through here. The address belongs to the console's kernel, which this port does not have. It must not
// come from guestMalloc: that hands out memory the game's own allocator already uses.
constexpr uint32_t gBuffer = 0x000a0000, kBufferBytes = 0x2000;
bool gLog = std::getenv("AVATAR_SNDLOG") != nullptr;

// Linear resampler state for the open track (movies are 44.1 or 48 kHz, output is 48 kHz).
double gPhase = 0;
float gPrev[2] = {0, 0};

GUEST_FN(Nothing) { retI(c, 0); }
GUEST_FN(One) { retI(c, 1); }

// ---- file streaming ----
// Requests are completed at once; the guest's completion callback then runs the way it did on
// the PS2, as an interrupt.
enum : uint32_t { Status = 0x00, Result = 0x04, Done = 5, Failed = 4 };
std::string gRoot;
std::atomic<bool> gSkipLogos{false}; // settings window
std::vector<FILE *> gFiles;

void notify(PS2Runtime *rt, R5900Context *c, uint32_t callback, uint32_t request)
{
    if (!callback) return;
    GuestInvocation inv{};
    inv.kind = GuestInvocationKind::Interrupt;
    inv.context.pc = callback;
    SET_GPR_U32(&inv.context, 4, request);
    SET_GPR_U32(&inv.context, 28, static_cast<uint32_t>(_mm_extract_epi32(c->r[28], 0)));
    rt->eeScheduler().queueInvocation(std::move(inv));
}

GUEST_FN(AsyncOpen) // request: 04 handle out, 08 length out, 0c name, 14 callback
{
    const uint32_t r = argU(c, 0);
    std::string path = reinterpret_cast<const char *>(gp(ram, rd<uint32_t>(ram, r + 0x0c)));
    if (const size_t colon = path.find(':'); colon != std::string::npos) path.erase(0, colon + 1);
    if (const size_t semi = path.find(';'); semi != std::string::npos) path.erase(semi);
    for (char &ch : path) ch = ch == '\\' ? '/' : static_cast<char>(std::toupper(static_cast<unsigned char>(ch)));
    static const bool noMovies = std::getenv("AVATAR_NOMOVIES") != nullptr;
    const bool logo = path.find("NICK.BIK") != path.npos || path.find("THQ_") != path.npos;
    FILE *f = noMovies || (logo && gSkipLogos) ? nullptr : std::fopen((gRoot + "/" + path).c_str(), "rb");
    if (gLog) std::fprintf(stderr, "[bink] file %s %s\n", path.c_str(), f ? "ok" : "missing");
    if (f)
    {
        std::fseek(f, 0, SEEK_END);
        wr<uint32_t>(ram, r + 0x08, static_cast<uint32_t>(std::ftell(f)));
        for (FILE *&old : gFiles) if (old) std::fclose(std::exchange(old, nullptr)); // one movie at a time
        gFiles.push_back(f);
    }
    wr<uint32_t>(ram, r + Result, static_cast<uint32_t>(gFiles.size()));
    wr<uint32_t>(ram, r + Status, f ? Done : Failed);
    notify(rt, c, rd<uint32_t>(ram, r + 0x14), r);
    retI(c, 1);
}

GUEST_FN(AsyncRead) // request: 04 bytes done, 08 offset, 0c size, 10 destination, 18 handle, 1c callback
{
    const uint32_t r = argU(c, 0), h = rd<uint32_t>(ram, r + 0x18);
    FILE *f = h && h <= gFiles.size() ? gFiles[h - 1] : nullptr;
    size_t got = 0;
    if (f && !std::fseek(f, static_cast<long>(rd<uint32_t>(ram, r + 0x08)), SEEK_SET))
        got = std::fread(gp(ram, rd<uint32_t>(ram, r + 0x10)), 1, rd<uint32_t>(ram, r + 0x0c), f);
    wr<uint32_t>(ram, r + Result, static_cast<uint32_t>(got));
    wr<uint32_t>(ram, r + Status, f ? Done : Failed);
    notify(rt, c, rd<uint32_t>(ram, r + 0x1c), r);
    retI(c, 1);
}

GUEST_FN(FileClose) // (handle)
{
    const uint32_t h = argU(c, 0);
    if (h && h <= gFiles.size() && gFiles[h - 1]) std::fclose(std::exchange(gFiles[h - 1], nullptr));
    retI(c, 1);
}

// ---- sound output ----

GUEST_FN(Open) // (snd, freq, bits, chans)
{
    const uint32_t s = argU(c, 0);
    std::memset(gp(ram, s), 0, 0x17c);
    const uint32_t fns[] = {0x379cd8, 0x379ce0, 0x379ce8, 0x379cf0, 0x379d28, 0x379d78, 0x379d68, 0x379d88};
    for (uint32_t i = 0; i < 8; ++i) wr<uint32_t>(ram, s + i * 4, fns[i]);
    wr<uint32_t>(ram, s + Freq, argU(c, 1));
    wr<uint32_t>(ram, s + Bits, 16);
    wr<uint32_t>(ram, s + Chans, argU(c, 3));
    wr<uint32_t>(ram, s + Vol, 0x8000);
    wr<uint32_t>(ram, s + PanPos, 0x8000);
    wr<uint32_t>(ram, s + NoThread, 1);
    wr<uint32_t>(ram, s + On, 1);
    wr<uint32_t>(ram, s + BestSizeIn16, 1024);
    wr<uint32_t>(ram, s + BestSizeMask, 0xfffffffc);
    soundClearPcm();
    gPhase = 0;
    gPrev[0] = gPrev[1] = 0;
    if (gLog) std::fprintf(stderr, "[bink] open %u Hz %u ch\n", argU(c, 1), argU(c, 3));
    retI(c, 1);
}

GUEST_FN(IsReady)
{
    const uint32_t s = argU(c, 0);
    retI(c, !rd<uint32_t>(ram, s + Paused) && rd<uint32_t>(ram, s + On) && soundQueuedPcm() < 48000 / 8);
}

GUEST_FN(LockBuf) // (snd, void **addr, u32 *bytes)
{
    wr<uint32_t>(ram, argU(c, 1), gBuffer);
    wr<uint32_t>(ram, argU(c, 2), kBufferBytes);
    retI(c, 1);
}

GUEST_FN(UnlockBuf) // (snd, bytes)
{
    const uint32_t s = argU(c, 0), bytes = argU(c, 1), ch = std::max(1u, rd<uint32_t>(ram, s + Chans));
    const double step = rd<uint32_t>(ram, s + Freq) / 48000.0;
    const float vol = std::min(rd<uint32_t>(ram, s + Vol), 0x8000u) / 32768.0f / 32768.0f;
    const size_t n = bytes / (2 * ch);
    std::vector<float> out;
    out.reserve(static_cast<size_t>(n / step + 2) * 2);
    const uint8_t *src = gp(ram, gBuffer);
    for (size_t i = 0; i < n; ++i)
    {
        int16_t v[2];
        std::memcpy(&v[0], src + i * 2 * ch, 2);
        std::memcpy(&v[1], src + i * 2 * ch + (ch > 1 ? 2 : 0), 2);
        const float cur[2] = {v[0] * vol, v[1] * vol};
        for (; gPhase < 1.0; gPhase += step)
            for (int k = 0; k < 2; ++k) out.push_back(gPrev[k] + (cur[k] - gPrev[k]) * static_cast<float>(gPhase));
        gPhase -= 1.0;
        gPrev[0] = cur[0];
        gPrev[1] = cur[1];
    }
    soundPushPcm(out.data(), out.size() / 2);
    retI(c, 1);
}

// Bink's "try to lock" stub always fails on the PS2, because there the I/O processor fetched the
// sound itself. Letting it succeed at the sound check makes Bink hand its sound to UnlockBuf.
GUEST_FN(TryLock) { retI(c, static_cast<uint32_t>(_mm_extract_epi32(c->r[31], 0)) == 0x360d8c); }

GUEST_FN(SetVolume) { wr<uint32_t>(ram, argU(c, 0) + Vol, argU(c, 1)); retI(c, 1); }
GUEST_FN(SetPan) { wr<uint32_t>(ram, argU(c, 0) + PanPos, argU(c, 1)); retI(c, 1); }
GUEST_FN(SetPause) { wr<uint32_t>(ram, argU(c, 0) + Paused, argU(c, 1)); retI(c, argI(c, 1)); }
GUEST_FN(SetOnOff) { wr<uint32_t>(ram, argU(c, 0) + On, argU(c, 1)); retI(c, argI(c, 1)); }
GUEST_FN(CloseSnd) { soundClearPcm(); retI(c, 0); }
} // namespace

void installNativeBink(PS2Runtime &rt, const std::string &dataRoot)
{
    gRoot = dataRoot;
    const struct { uint32_t a; PS2Runtime::RecompiledFunction f; } t[] = {
        {0x374780, One}, {0x374b48, Nothing}, {0x375af0, AsyncOpen}, {0x375b80, AsyncRead}, {0x375cb0, One}, {0x375dc8, One},
        {0x375328, FileClose}, {0x375ae0, Nothing}, {0x375f60, Nothing}, {0x379b60, Open}, {0x379cd8, IsReady}, {0x379ce0, LockBuf},
        {0x379ce8, UnlockBuf}, {0x379cf0, SetVolume}, {0x379d28, SetPan}, {0x379d78, SetPause}, {0x379d68, SetOnOff}, {0x379d88, CloseSnd},
        {0x370640, TryLock},
    };
    for (const auto &e : t) rt.replaceFunction(e.a, e.f);
}

void avatarSetSkipLogos(bool skip) { gSkipLogos = skip; }
