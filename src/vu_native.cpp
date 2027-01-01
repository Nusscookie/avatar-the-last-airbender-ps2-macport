// Runs translated VU microprograms in place of the runtime's interpreter.
// AVATAR_VUCHECK=1 additionally runs the interpreter on a copy of every input and compares all results.
#include "vu_native.h"
#include "runtime/gs/gs_frontend.h"
#include "runtime/gs/ps2_gif_arbiter.h"
#include "runtime/ps2_memory.h"
#include "runtime/ps2_vu1.h"
#include <cstdio>
#include <cstdlib>
#include <map>
#include <string>
#include <vector>

namespace
{
struct KickContext
{
    PS2Memory *memory;
    std::vector<uint8_t> *capture;
};

uint64_t fnv(const uint8_t *p, size_t n)
{
    uint64_t h = 0xcbf29ce484222325ull;
    while (n--) h = (h ^ *p++) * 0x100000001b3ull;
    return h;
}

// The program currently in micro memory, looked up again whenever that memory was written. kPrograms is sorted by
// descending size, so the longest match wins.
const vu::Program *programFor(int unit, const uint8_t *code, uint32_t codeSize, uint64_t generation)
{
    static struct { uint64_t generation = ~0ull; const vu::Program *program = nullptr; } cache[2];
    auto &c = cache[unit];
    if (c.generation == generation) return c.program;
    c.generation = generation;
    if (c.program && !std::memcmp(code, c.program->code, c.program->bytes)) return c.program;
    c.program = nullptr;
    for (unsigned i = 0; i < vu::kProgramCount && !c.program; ++i)
    {
        const vu::Program &p = vu::kPrograms[i];
        if (p.unit == unit && p.bytes <= codeSize && !std::memcmp(code, p.code, p.bytes)) c.program = &p;
    }
    static const char *dump = std::getenv("AVATAR_VUDUMP"); // directory for micro memory images without a translation
    if (dump && !c.program)
    {
        char name[64];
        std::snprintf(name, sizeof name, "/vu%d_%016llx.bin", unit, static_cast<unsigned long long>(fnv(code, codeSize)));
        if (FILE *f = std::fopen((std::string(dump) + name).c_str(), "wb")) { std::fwrite(code, 1, codeSize, f); std::fclose(f); }
    }
    return c.program;
}

class VuFpuMode
{
    uint64_t m_old;
public:
    VuFpuMode()
    {
        asm volatile("mrs %0, fpcr" : "=r"(m_old));
        const uint64_t mode = (m_old & ~(3ull << 22)) | (3ull << 22) | (1ull << 24); // round to zero, flush to zero
        asm volatile("msr fpcr, %0" :: "r"(mode));
    }
    ~VuFpuMode() { asm volatile("msr fpcr, %0" :: "r"(m_old)); }
};

void fallback(int unit, uint32_t pc, const char *why)
{
    static std::map<std::string, int> seen;
    char text[96];
    std::snprintf(text, sizeof text, "[vu%d] %s at %x: interpreted", unit, why, pc);
    if (!seen[text]++) std::fprintf(stderr, "%s\n", text);
}

uint32_t runNative(const vu::Program &p, VU1State &s, uint8_t *data, KickContext &kc)
{
    vu::VuState v;
    std::memcpy(v.vf, s.vf, sizeof v.vf);
    std::memcpy(&v.acc, s.acc, 16);
    std::memcpy(v.vi, s.vi, sizeof v.vi);
    v.q = s.q; v.i = s.i; v.clip = s.clip; v.top = s.top; v.itop = s.itop;
    uint32_t pc;
    {
        VuFpuMode mode;
        pc = p.run(v, data, s.pc, &kc);
    }
    if (pc == vu::kNoEntry) return pc;
    std::memcpy(s.vf, v.vf, sizeof v.vf);
    std::memcpy(s.acc, &v.acc, 16);
    std::memcpy(s.vi, v.vi, sizeof v.vi);
    s.q = v.q; s.i = v.i; s.clip = v.clip; s.pc = pc;
    return pc;
}

struct CheckStats
{
    uint64_t runs = 0, badRuns = 0, lanes = 0, offByUlp = 0, off = 0, packetBytes = 0, packetBad = 0;
} gStats;

int ulps(uint32_t a, uint32_t b)
{
    if (a == b) return 0;
    const int64_t x = a & 0x80000000u ? -int64_t(a & 0x7fffffffu) : a, y = b & 0x80000000u ? -int64_t(b & 0x7fffffffu) : b;
    return static_cast<int>(std::min<int64_t>(std::llabs(x - y), 1 << 30));
}

void compareWords(const void *a, const void *b, size_t bytes, const char *what, const char *program, uint32_t entry, bool &bad)
{
    const uint32_t *x = static_cast<const uint32_t *>(a), *y = static_cast<const uint32_t *>(b);
    for (size_t i = 0; i < bytes / 4; ++i)
    {
        ++gStats.lanes;
        if (x[i] == y[i]) continue;
        const int d = ulps(x[i], y[i]);
        if (d <= 2) { ++gStats.offByUlp; continue; }
        ++gStats.off;
        bad = true;
        static int shown = 0;
        if (shown++ < 60) std::fprintf(stderr, "[vucheck] %s entry %x %s word %zu: reference %08x native %08x\n", program, entry, what, i, x[i], y[i]);
    }
}

bool g_check = std::getenv("AVATAR_VUCHECK") != nullptr;

bool hook(VU1Interpreter &vuUnit, int unit, uint8_t *code, uint32_t codeSize, uint8_t *data, uint32_t dataSize, GS &gs, PS2Memory *memory,
          const std::function<void()> &interpret)
{
    VU1State &s = vuUnit.state();
    const vu::Program *p = memory ? programFor(unit, code, codeSize, unit ? memory->getVU1CodeGeneration() : memory->getVU0CodeGeneration()) : nullptr;
    if (!p) { fallback(unit, s.pc, "unknown program"); return false; }
    const uint32_t entry = s.pc;
    if (!g_check)
    {
        KickContext kc{memory, nullptr};
        if (runNative(*p, s, data, kc) != vu::kNoEntry) return true;
        fallback(unit, entry, "unknown entry");
        return false;
    }
    // Reference run on the real state, then native run on a copy of the input.
    const VU1State before = s;
    const std::vector<uint8_t> dataBefore(data, data + dataSize);
    std::vector<uint8_t> refKick, natKick;
    vuUnit.setKickCapture(&refKick);
    interpret();
    vuUnit.setKickCapture(nullptr);
    const VU1State ref = s;
    const std::vector<uint8_t> dataRef(data, data + dataSize);
    s = before;
    std::memcpy(data, dataBefore.data(), dataSize);
    KickContext kc{memory, &natKick};
    if (runNative(*p, s, data, kc) == vu::kNoEntry) { fallback(unit, entry, "unknown entry"); return false; }
    bool bad = false;
    compareWords(ref.vf, s.vf, sizeof s.vf, "vf", p->name, entry, bad);
    compareWords(ref.acc, s.acc, 16, "acc", p->name, entry, bad);
    compareWords(ref.vi, s.vi, sizeof s.vi, "vi", p->name, entry, bad);
    compareWords(&ref.q, &s.q, 4, "q", p->name, entry, bad);
    compareWords(&ref.clip, &s.clip, 4, "clip", p->name, entry, bad);
    compareWords(&ref.pc, &s.pc, 4, "pc", p->name, entry, bad);
    compareWords(dataRef.data(), data, dataSize, "mem", p->name, entry, bad);
    gStats.packetBytes += refKick.size();
    if (refKick.size() != natKick.size())
    {
        ++gStats.packetBad; bad = true;
        std::fprintf(stderr, "[vucheck] %s entry %x: packet size %zu / %zu\n", p->name, entry, refKick.size(), natKick.size());
    }
    else compareWords(refKick.data(), natKick.data(), refKick.size(), "packet", p->name, entry, bad);
    gStats.badRuns += bad;
    static std::map<std::string, uint64_t> perEntry;
    char key[32];
    std::snprintf(key, sizeof key, "%s:%x", p->name, entry);
    ++perEntry[key];
    if (++gStats.runs % 2000 == 0)
    {
        std::fprintf(stderr, "[vucheck] runs %llu bad %llu | words %llu, off by 1-2 ulp %llu, off %llu | packets %llu KB, size mismatch %llu |", gStats.runs,
                     gStats.badRuns, gStats.lanes, gStats.offByUlp, gStats.off, gStats.packetBytes >> 10, gStats.packetBad);
        for (const auto &[k, n] : perEntry) std::fprintf(stderr, " %s=%llu", k.c_str(), n);
        std::fprintf(stderr, "\n");
    }
    if (!natKick.empty())
        for (size_t at = 0; at < natKick.size();)
        {
            const uint32_t n = vuPacketBytes(natKick.data() + at, static_cast<uint32_t>(natKick.size() - at));
            memory->submitGifPacket(GifPathId::Path1, natKick.data() + at, n);
            at += n;
        }
    return true;
}
} // namespace

// Length of the GIF packet starting at p (through its EOP tag).
uint32_t vuPacketBytes(const uint8_t *p, uint32_t limit)
{
    uint32_t at = 0;
    while (at + 16 <= limit)
    {
        uint64_t tag;
        std::memcpy(&tag, p + at, 8);
        const uint32_t loops = tag & 0x7fff, format = tag >> 58 & 3, regs = (tag >> 60 & 15) ? tag >> 60 & 15 : 16;
        at += 16 + (format == 0 ? loops * regs * 16 : format == 1 ? ((loops * regs + 1) & ~1u) * 8 : loops * 16);
        if (tag >> 15 & 1) return std::min(at, limit);
    }
    return limit;
}

void vu::kick(void *ctx, const uint8_t *mem, int32_t qword)
{
    KickContext &kc = *static_cast<KickContext *>(ctx);
    constexpr uint32_t size = 0x4000;
    const uint32_t start = (static_cast<uint32_t>(qword) * 16) & (size - 1);
    const uint8_t *packet = mem + start;
    uint32_t n = vuPacketBytes(packet, size - start);
    static std::vector<uint8_t> wrapped;
    uint64_t tag = 0;
    if (n == size - start) // may run past the end of VU memory: unroll it once
    {
        wrapped.assign(mem + start, mem + size);
        wrapped.insert(wrapped.end(), mem, mem + start);
        packet = wrapped.data();
        n = vuPacketBytes(packet, size);
    }
    (void)tag;
    if (kc.capture) kc.capture->insert(kc.capture->end(), packet, packet + n);
    else if (kc.memory) kc.memory->submitGifPacket(GifPathId::Path1, packet, n);
}

uint32_t vu::badFlow(uint32_t pc)
{
    std::fprintf(stderr, "[vu] microprogram ran past its end at %x\n", pc);
    return pc;
}

void installNativeVu() { g_vuHook = hook; }
