// Metal renderer for the PS2 GS.
//
// GS local memory (4 MB) is one shared Metal buffer in its original layout. Triangles go through Metal's rasteriser;
// the fragment shader reads and writes colour and depth in that buffer, so every effect that reinterprets memory works
// as on the console. Commands are collected into passes: uploads first, then draws. A new pass starts only when a draw
// depends on memory the current pass writes (or the other way round).
//
// The CPU keeps its own copy of memory ("shadow"), which is current except for blocks the GPU has drawn to ("dirty").
// Palette loads and uploads use it, so they rarely have to wait for the GPU.
#include "gs_metal.h"
#include "gs_metal_shader.h"
#include "runtime/gs/gs_cpu_backend.h"
#include "runtime/gs/ps2_gs_memory.h"
#include "runtime/ps2_memory.h"
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <algorithm>
#include <array>
#include <cmath>
#include <condition_variable>
#include <cstdio>
#include <cstring>
#include <functional>
#include <mutex>
#include <string>
#include <unordered_map>

namespace
{
constexpr uint32_t kVramSize = 4u << 20, kBlocks = kVramSize / 256, kArenas = 3, kSnapshots = 4;
constexpr uint32_t kMaxPrims = 96 * 1024, kMaxStates = 16 * 1024, kClutWords = 2u << 20, kUploadWords = 4u << 20, kMaxUploads = 32 * 1024;

// ---- shader-side layouts (see gs_metal_shader.h)
struct GpuVertex { float x, y; uint32_t z, rgba; float s, t, q, fog; };
struct GpuPrim { GpuVertex v[3]; uint32_t state, kind, pad0, pad1; };
struct GpuState
{
    uint32_t fbp, fbw, fpsm, fbmsk, zbp, zpsm, zmask, ztst, tme, fst, iip, tpsm, tcc, tfx, tw, th;
    uint32_t wmu, wmv, minu, maxu, minv, maxv, atst, aref, afail, date, datm, abe, ba, bb, bc, bd;
    uint32_t fix, pabe, fba, colclamp, dthe, fge, fogcol, ta0, ta1, aem, clut, snapshot, lcm, mxl, mmag, mmin;
    int32_t l, k; uint32_t fgkeep, pad;
    int32_t dimx[4][4];
    uint32_t tbp[8], tbw[8];
};
static_assert(sizeof(GpuPrim) == 112 && sizeof(GpuState) == 336);

// ---- sets of 256-byte memory blocks
struct Blocks
{
    std::array<uint64_t, kBlocks / 64> w{};
    void set(uint32_t b) { b &= kBlocks - 1; w[b >> 6] |= 1ull << (b & 63); }
    bool test(uint32_t b) const { b &= kBlocks - 1; return w[b >> 6] >> (b & 63) & 1; }
    void clear() { w.fill(0); }
    void add(const Blocks &o) { for (size_t i = 0; i < w.size(); ++i) w[i] |= o.w[i]; }
    bool meets(const Blocks &o) const
    {
        uint64_t any = 0;
        for (size_t i = 0; i < w.size(); ++i) any |= w[i] & o.w[i];
        return any != 0;
    }
};

bool isHalf(uint32_t psm) { return (psm & 7) == 2; }
bool isIndexed(uint32_t psm) { return psm == GS_PSM_T8 || psm == GS_PSM_T4 || psm == GS_PSM_T8H || psm == GS_PSM_T4HL || psm == GS_PSM_T4HH; }
bool isFourBit(uint32_t psm) { return psm == GS_PSM_T4 || psm == GS_PSM_T4HL || psm == GS_PSM_T4HH; }
bool readsTopByteOnly(uint32_t psm) { return psm == GS_PSM_T8H || psm == GS_PSM_T4HL || psm == GS_PSM_T4HH; }

uint32_t block32(uint32_t x, uint32_t y) { return (x & 1) | (y & 1) << 1 | (x & 2) << 1 | (y & 2) << 2 | (x & 4) << 2; }
uint32_t block16(uint32_t x, uint32_t y) { return (y & 1) | (x & 1) << 1 | (y & 2) << 1 | (x & 2) << 2 | (y & 4) << 2; }
uint32_t block16s(uint32_t x, uint32_t y) { return (y & 1) | (x & 1) << 1 | (y & 4) | (y & 2) << 2 | (x & 2) << 3; }
void blockSize(uint32_t psm, uint32_t &w, uint32_t &h)
{
    if (isHalf(psm)) { w = 16; h = 8; }
    else if (psm == GS_PSM_T8) { w = 16; h = 16; }
    else if (psm == GS_PSM_T4) { w = 32; h = 16; }
    else { w = 8; h = 8; }
}
uint32_t blockOf(uint32_t psm, uint32_t bp, uint32_t bw, uint32_t x, uint32_t y)
{
    const uint32_t flip = (psm & 0x30) == 0x30 ? 24 : 0;
    if (isHalf(psm))
    {
        const uint32_t bx = (x >> 4) & 3, by = (y >> 3) & 7;
        return bp + ((y >> 6) * bw + (x >> 6)) * 32 + ((psm & 8 ? block16s(bx, by) : block16(bx, by)) ^ flip);
    }
    if (psm == GS_PSM_T8) return bp + ((y >> 6) * (bw >> 1) + (x >> 7)) * 32 + block32((x >> 4) & 7, (y >> 4) & 3);
    if (psm == GS_PSM_T4) return bp + ((y >> 7) * (bw >> 1) + (x >> 7)) * 32 + block16((x >> 5) & 3, (y >> 4) & 7);
    return bp + ((y >> 5) * bw + (x >> 6)) * 32 + (block32((x >> 3) & 7, (y >> 3) & 3) ^ flip);
}
void addRect(Blocks &out, uint32_t psm, uint32_t bp, uint32_t bw, uint32_t x0, uint32_t y0, uint32_t x1, uint32_t y1)
{
    uint32_t w, h;
    blockSize(psm, w, h);
    for (uint32_t y = y0 & ~(h - 1); y <= y1; y += h)
        for (uint32_t x = x0 & ~(w - 1); x <= x1; x += w) out.set(blockOf(psm, bp, bw, x, y));
}

using ReadFn = uint32_t (*)(uint8_t *, uint32_t, uint32_t, uint32_t, uint32_t);
using WriteFn = void (*)(uint8_t *, uint32_t, uint32_t, uint32_t, uint32_t, uint32_t);
ReadFn readerFor(uint32_t psm)
{
    using namespace GSMem;
    switch (psm)
    {
    case GS_PSM_CT32: return ReadCT32;
    case GS_PSM_CT24: return ReadCT24;
    case GS_PSM_CT16: return ReadCT16;
    case GS_PSM_CT16S: return ReadCT16S;
    case GS_PSM_T8: return ReadP8;
    case GS_PSM_T8H: return ReadP8H;
    case GS_PSM_T4: return ReadP4;
    case GS_PSM_T4HL: return ReadP4HL;
    case GS_PSM_T4HH: return ReadP4HH;
    case GS_PSM_Z32: return ReadZ32;
    case GS_PSM_Z24: return ReadZ24;
    case GS_PSM_Z16: return ReadZ16;
    case GS_PSM_Z16S: return ReadZ16S;
    default: return ReadNull;
    }
}
WriteFn writerFor(uint32_t psm)
{
    using namespace GSMem;
    switch (psm)
    {
    case GS_PSM_CT32: return WriteCT32;
    case GS_PSM_CT24: return WriteCT24;
    case GS_PSM_CT16: return WriteCT16;
    case GS_PSM_CT16S: return WriteCT16S;
    case GS_PSM_T8: return WriteP8;
    case GS_PSM_T8H: return WriteP8H;
    case GS_PSM_T4: return WriteP4;
    case GS_PSM_T4HL: return WriteP4HL;
    case GS_PSM_T4HH: return WriteP4HH;
    case GS_PSM_Z32: return WriteZ32;
    case GS_PSM_Z24: return WriteZ24;
    case GS_PSM_Z16: return WriteZ16;
    case GS_PSM_Z16S: return WriteZ16S;
    default: return WriteNull;
    }
}
uint32_t bitsOf(uint32_t psm)
{
    switch (psm)
    {
    case GS_PSM_CT32: case GS_PSM_Z32: return 32;
    case GS_PSM_CT24: case GS_PSM_Z24: return 24;
    case GS_PSM_CT16: case GS_PSM_CT16S: case GS_PSM_Z16: case GS_PSM_Z16S: return 16;
    case GS_PSM_T8: case GS_PSM_T8H: return 8;
    case GS_PSM_T4: case GS_PSM_T4HL: case GS_PSM_T4HH: return 4;
    default: return 0;
    }
}

struct Arena
{
    id<MTLBuffer> prims, states, cluts, uploads, entries;
    uint32_t nPrims = 0, nStates = 0, nClut = 0, nUpload = 0, nEntries = 0;
    bool busy = false;
};
struct Snapshot
{
    id<MTLBuffer> mem;
    GSPresentationRequest display{};
    uint64_t serial = 0;
    bool ready = false, inUse = false;
};
struct DrawRange { uint32_t first, count; MTLScissorRect scissor; };

class MetalBackend final : public GSRasterBackend
{
public:
    bool setup();
    ~MetalBackend() override
    {
        std::lock_guard lock(m_mutex);
        if (m_queue) finishAll();
    }
    void Initialize(uint8_t *vram, uint32_t size) override
    {
        std::lock_guard lock(m_mutex);
        finishAll();
        uint8_t *gpu = static_cast<uint8_t *>(m_vram.contents);
        std::memset(gpu, 0, kVramSize);
        if (vram) std::memcpy(gpu, vram, std::min(size, kVramSize));
        std::memcpy(m_shadow.data(), gpu, kVramSize);
        m_dirty.clear();
    }
    void Reset() override
    {
        std::lock_guard lock(m_mutex);
        finishAll();
        m_transfer = {};
        m_ts = {};
        m_toHost.clear();
        m_toHostPos = 0;
        m_clut.fill(0);
        m_clutCbp[0] = m_clutCbp[1] = 0;
        m_clutChanged = true;
    }
    void Submit(const GSPrimitiveBatch &batch) override { SubmitCached(batch, true); }
    void SubmitCached(const GSPrimitiveBatch &batch, bool stateChanged) override;
    void LoadClut(const GSTex0Reg &tex0, const GSTexClutReg &texclut) override;
    void BeginTransfer(const GSTransferCommand &command) override;
    void UploadImage(const uint8_t *data, uint32_t size) override;
    void Flush() override {}
    void TextureFlush() override { std::lock_guard lock(m_mutex); pollVblank(); }
    void Sync(GSSyncReason) override {}
    PresentationFrame Present(const GSPresentationRequest &request) override;
    bool ClearFramebuffer(const GSContext &context, uint32_t rgba) override;
    uint32_t ConsumeLocalToHostBytes(uint8_t *dst, uint32_t maxBytes) override
    {
        std::lock_guard lock(m_mutex);
        const size_t n = std::min<size_t>(maxBytes, m_toHost.size() - m_toHostPos);
        if (!dst || !n) return 0;
        std::memcpy(dst, m_toHost.data() + m_toHostPos, n);
        m_toHostPos += n;
        return static_cast<uint32_t>(n);
    }
    uint32_t ReadVram(uint32_t psm, uint32_t base, uint32_t bw, uint32_t x, uint32_t y) const override
    {
        auto *self = const_cast<MetalBackend *>(this);
        std::lock_guard lock(m_mutex);
        if (m_dirty.test(blockOf(psm, base, bw, x, y)) || self->m_passDirty.test(blockOf(psm, base, bw, x, y))) self->readBack("ReadVram");
        return readerFor(psm)(self->m_shadow.data(), base, bw, x, y);
    }
    void WriteVram(uint32_t psm, uint32_t base, uint32_t bw, uint32_t x, uint32_t y, uint32_t value) override
    {
        std::lock_guard lock(m_mutex);
        uploadRect(psm, base, bw, x, y, x, y, [&](uint8_t *mem, bool mask) { writerFor(psm)(mem, base, bw, x, y, mask ? ~0u : value); });
    }
    void SnapshotVram(std::vector<uint8_t> &out) const override
    {
        std::lock_guard lock(m_mutex);
        const_cast<MetalBackend *>(this)->readBack("snapshot");
        out.assign(m_shadow.begin(), m_shadow.end());
    }
    GSTransferSnapshot GetTransferSnapshot() const override
    {
        std::lock_guard lock(m_mutex);
        GSTransferSnapshot s = m_ts;
        s.localToHostPendingBytes = m_toHost.size() - m_toHostPos;
        return s;
    }
    void SetDisplayRegisters(const GSRegisters *regs) override { m_regs = regs; }

    struct Stats
    {
        uint64_t prims, states, passes, buffers, readbacks, snapshots, uploads, captures;
        uint64_t splitReads, splitWrites, splitLayout, splitUpload, selfReads;
        double gpuSeconds;
    } stats{};
    void printStats()
    {
        std::lock_guard lock(m_mutex);
        finishAll();
        std::printf("metal stats: prims %llu, states %llu, passes %llu, command buffers %llu, captures %llu, upload blocks %llu, readbacks %llu, gpu %.1f ms\n"
                    "  pass splits: reads drawn memory %llu, draws over read memory %llu, other layout %llu, upload %llu; draws sampling their own target %llu\n",
                    stats.prims, stats.states, stats.passes, stats.buffers, stats.captures, stats.uploads, stats.readbacks, stats.gpuSeconds * 1e3,
                    stats.splitReads, stats.splitWrites, stats.splitLayout, stats.splitUpload, stats.selfReads);
        stats = {};
    }

private:
    // ---- vblank capture
    void pollVblank()
    {
        if (!m_regs) return;
        const uint64_t tick = m_regs->vsyncTick.load(std::memory_order_acquire);
        if (tick == m_tick) return;
        m_tick = tick;
        GSPresentationRequest d{};
        d.pmode = m_regs->pmode;
        d.smode2 = m_regs->smode2;
        d.dispfb1 = m_regs->dispfb1;
        d.display1 = m_regs->display1;
        d.dispfb2 = m_regs->dispfb2;
        d.display2 = m_regs->display2;
        d.bgcolor = m_regs->bgcolor;
        d.vsyncTick = tick;
        capture(d);
    }
    void capture(const GSPresentationRequest &display);

    // ---- passes and command buffers
    Arena &arena() { return m_arenas[m_arena]; }
    id<MTLCommandBuffer> commands()
    {
        if (!m_cmd)
        {
            m_cmd = [m_queue commandBufferWithUnretainedReferences];
            ++stats.buffers;
        }
        return m_cmd;
    }
    void closePass();
    void commit(bool wait);
    void finishAll()
    {
        closePass();
        commit(true);
        std::unique_lock lock(m_gpuMutex);
        m_gpuDone.wait(lock, [&] { for (auto &a : m_arenas) if (a.busy) return false; return true; });
    }
    void readBack(const char *why)
    {
        closePass();
        static const Blocks none{};
        if (m_dirty.w == none.w) return;
        commit(true);
        ++stats.readbacks;
        if (m_logged++ < 20) std::fprintf(stderr, "[metal] waited for the GPU: %s\n", why);
        const uint8_t *gpu = static_cast<const uint8_t *>(m_vram.contents);
        for (uint32_t b = 0; b < kBlocks; ++b)
            if (m_dirty.test(b)) std::memcpy(m_shadow.data() + b * 256, gpu + b * 256, 256);
        m_dirty.clear();
    }

    // ---- state
    const Blocks &rect(uint32_t psm, uint32_t bp, uint32_t bw, uint32_t x0, uint32_t y0, uint32_t x1, uint32_t y1)
    {
        struct { uint64_t a, b; } k{uint64_t(psm) | uint64_t(bp) << 8 | uint64_t(bw) << 24, uint64_t(x0) | uint64_t(y0) << 16 | uint64_t(x1) << 32 | uint64_t(y1) << 48};
        const uint64_t key = (k.a * 0x9E3779B97F4A7C15ull) ^ (k.b * 0xC2B2AE3D27D4EB4Full) ^ (k.a >> 7);
        auto &slot = m_rects[key];
        for (auto &e : slot)
            if (e.a == k.a && e.b == k.b) return *e.blocks;
        slot.push_back({k.a, k.b, std::make_unique<Blocks>()});
        addRect(*slot.back().blocks, psm, bp, bw, x0, y0, x1, y1);
        return *slot.back().blocks;
    }
    void makeState(const GSDrawState &s);
    void textureBlocks(const GSDrawState &s, const GpuState &g, Blocks &out);
    void enterPass(const GSPrimitiveBatch &batch);
    uint32_t palette(const GSDrawState &s);
    uint32_t clutEntry(const GSDrawState &s, uint32_t index) const;
    void push(const GpuPrim &p)
    {
        Arena &a = arena();
        static_cast<GpuPrim *>(a.prims.contents)[a.nPrims++] = p;
        ++stats.prims;
    }

    // ---- uploads: write(mem, asMask) stores the pixels of the rectangle into mem
    template <class Write> void uploadRect(uint32_t psm, uint32_t bp, uint32_t bw, uint32_t x0, uint32_t y0, uint32_t x1, uint32_t y1, Write &&write);

    mutable std::mutex m_mutex;
    id<MTLDevice> m_device;
    id<MTLCommandQueue> m_queue;
    id<MTLRenderPipelineState> m_draw;
    id<MTLComputePipelineState> m_uploadPipe;
    id<MTLBuffer> m_vram, m_copy;
    std::vector<uint8_t> m_shadow = std::vector<uint8_t>(kVramSize), m_mask = std::vector<uint8_t>(kVramSize);
    Blocks m_dirty;

    Arena m_arenas[kArenas];
    uint32_t m_arena = 0;
    id<MTLCommandBuffer> m_cmd;
    std::mutex m_gpuMutex;
    std::condition_variable m_gpuDone;

    // current pass
    struct Target { uint64_t key; const Blocks *blocks; };
    Blocks m_reads, m_readsFull, m_writes, m_writesTop, m_passDirty;
    std::vector<Target> m_targets;
    std::vector<DrawRange> m_draws;
    uint32_t m_passFirstEntry = 0;
    std::unordered_map<uint32_t, uint32_t> m_passEntries; // block -> entry
    bool m_passCopy = false, m_inPass = false;
    MTLScissorRect m_scissor{};
    uint32_t m_passW = 0, m_passH = 0;

    // current state
    GpuState m_state{};
    bool m_haveState = false, m_selfRead = false;
    uint32_t m_stateIndex = 0;
    Blocks m_tex;
    const Blocks *m_frameBlocks = nullptr, *m_depthBlocks = nullptr;
    bool m_writesFrame = false, m_writesDepth = false, m_usesDepth = false, m_frameKeepsTop = false, m_depthKeepsTop = false, m_texTop = false;
    struct Rect { uint64_t a, b; std::unique_ptr<Blocks> blocks; };
    std::unordered_map<uint64_t, std::vector<Rect>> m_rects;

    // palettes
    std::array<uint16_t, 1024> m_clut{};
    uint32_t m_clutCbp[2]{};
    bool m_clutChanged = true;
    struct PaletteKey { uint32_t offset = ~0u; uint64_t key = 0; uint32_t arena = ~0u; } m_palette;

    // transfers
    GSTransferCommand m_transfer{};
    GSTransferSnapshot m_ts{};
    std::vector<uint8_t> m_carry, m_toHost;
    size_t m_toHostPos = 0;

    // presentation
    const GSRegisters *m_regs = nullptr;
    uint64_t m_tick = ~0ull, m_captureSerial = 0;
    Snapshot m_snaps[kSnapshots];
    std::mutex m_snapMutex;
    std::condition_variable m_snapReady;
    GSCpuBackend m_display;
    uint32_t m_logged = 0;
};

std::string tableText(int count, const std::function<unsigned(int)> &at)
{
    std::string s;
    for (int i = 0; i < count; ++i) s += std::to_string(at(i)) + ",";
    return s;
}

bool MetalBackend::setup()
{
    m_device = MTLCreateSystemDefaultDevice();
    if (!m_device || !m_device.rasterOrderGroupsSupported)
    {
        std::fprintf(stderr, "[metal] this Mac has no suitable GPU\n");
        return false;
    }
    m_queue = [m_device newCommandQueue];
    // The pixel order inside 8- and 4-bit blocks comes from the reference memory functions.
    GSMem::InitLookupTables();
    std::vector<uint8_t> probe(kVramSize);
    auto find = [&](WriteFn write, uint32_t x, uint32_t y, bool nibble) -> unsigned
    {
        write(probe.data(), 0, 2, x, y, nibble ? 0xF : 0xFF);
        for (unsigned i = 0; i < 256; ++i)
            if (const uint8_t v = probe[i])
            {
                probe[i] = 0;
                return nibble ? i * 2 + (v == 0xF0) : i;
            }
        return 0;
    };
    std::string src = kGsShader;
    auto put = [&](const char *tag, const std::string &text) { src.replace(src.find(tag), std::strlen(tag), text); };
    put("@T8@", tableText(256, [&](int i) { return find(GSMem::WriteP8, i & 15, i >> 4, false); }));
    put("@T4@", tableText(512, [&](int i) { return find(GSMem::WriteP4, i & 31, i >> 5, true); }));

    NSError *error = nil;
    MTLCompileOptions *options = [MTLCompileOptions new];
    options.mathMode = MTLMathModeSafe;
    id<MTLLibrary> lib = [m_device newLibraryWithSource:@(src.c_str()) options:options error:&error];
    if (!lib)
    {
        std::fprintf(stderr, "[metal] shader: %s\n", error.localizedDescription.UTF8String);
        return false;
    }
    MTLRenderPipelineDescriptor *pd = [MTLRenderPipelineDescriptor new];
    pd.vertexFunction = [lib newFunctionWithName:@"gs_vertex"];
    pd.fragmentFunction = [lib newFunctionWithName:@"gs_fragment"];
    pd.rasterSampleCount = 1;
    m_draw = [m_device newRenderPipelineStateWithDescriptor:pd error:&error];
    if (m_draw) m_uploadPipe = [m_device newComputePipelineStateWithFunction:[lib newFunctionWithName:@"gs_upload"] error:&error];
    if (!m_draw || !m_uploadPipe)
    {
        std::fprintf(stderr, "[metal] pipeline: %s\n", error.localizedDescription.UTF8String);
        return false;
    }
    auto shared = [&](size_t n) { return [m_device newBufferWithLength:n options:MTLResourceStorageModeShared]; };
    m_vram = shared(kVramSize);
    m_copy = [m_device newBufferWithLength:kVramSize options:MTLResourceStorageModePrivate];
    for (auto &a : m_arenas)
    {
        a.prims = shared(kMaxPrims * sizeof(GpuPrim));
        a.states = shared(kMaxStates * sizeof(GpuState));
        a.cluts = shared(kClutWords * 4);
        a.uploads = shared(kUploadWords * 4);
        a.entries = shared(kMaxUploads * 16);
    }
    for (auto &s : m_snaps) s.mem = shared(kVramSize);
    return true;
}

// ---------------------------------------------------------------- passes

void MetalBackend::closePass()
{
    Arena &a = arena();
    const uint32_t uploads = a.nEntries - m_passFirstEntry;
    if (!m_draws.empty()) m_draws.back().count = a.nPrims - m_draws.back().first;
    if (uploads)
    {
        id<MTLComputeCommandEncoder> e = [commands() computeCommandEncoder];
        [e setComputePipelineState:m_uploadPipe];
        [e setBuffer:a.entries offset:m_passFirstEntry * 16 atIndex:0];
        [e setBuffer:a.uploads offset:0 atIndex:1];
        [e setBuffer:m_vram offset:0 atIndex:2];
        [e dispatchThreads:MTLSizeMake(uploads * 64, 1, 1) threadsPerThreadgroup:MTLSizeMake(64, 1, 1)];
        [e endEncoding];
        stats.uploads += uploads;
    }
    if (m_passCopy)
    {
        id<MTLBlitCommandEncoder> e = [commands() blitCommandEncoder];
        [e copyFromBuffer:m_vram sourceOffset:0 toBuffer:m_copy destinationOffset:0 size:kVramSize];
        [e endEncoding];
        ++stats.snapshots;
    }
    bool any = false;
    for (auto &d : m_draws) any |= d.count != 0;
    if (any)
    {
        MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
        rp.renderTargetWidth = m_passW;
        rp.renderTargetHeight = m_passH;
        rp.defaultRasterSampleCount = 1;
        id<MTLRenderCommandEncoder> e = [commands() renderCommandEncoderWithDescriptor:rp];
        [e setRenderPipelineState:m_draw];
        [e setViewport:(MTLViewport){0, 0, 2048, 2048, 0, 1}];
        [e setVertexBuffer:a.prims offset:0 atIndex:0];
        [e setFragmentBuffer:a.prims offset:0 atIndex:0];
        [e setFragmentBuffer:a.states offset:0 atIndex:1];
        [e setFragmentBuffer:a.cluts offset:0 atIndex:2];
        [e setFragmentBuffer:m_vram offset:0 atIndex:3];
        [e setFragmentBuffer:m_copy offset:0 atIndex:4];
        [e setFragmentBuffer:m_vram offset:0 atIndex:5];
        for (auto &d : m_draws)
        {
            if (!d.count) continue;
            [e setScissorRect:d.scissor];
            [e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:d.first * 3 vertexCount:d.count * 3];
        }
        [e endEncoding];
        ++stats.passes;
    }
    m_dirty.add(m_passDirty);
    m_reads.clear();
    m_readsFull.clear();
    m_writes.clear();
    m_writesTop.clear();
    m_passDirty.clear();
    m_targets.clear();
    m_draws.clear();
    m_passEntries.clear();
    m_passFirstEntry = a.nEntries;
    m_passCopy = m_inPass = false;
    m_passW = m_passH = 0;
}

// Sends the recorded work to the GPU and moves to the next free set of buffers. The pass must be closed.
void MetalBackend::commit(bool wait)
{
    if (!m_cmd) return;
    Arena &a = arena();
    a.busy = true;
    Arena *done = &a;
    [m_cmd addCompletedHandler:^(id<MTLCommandBuffer> cb) {
        if (cb.error) std::fprintf(stderr, "[metal] GPU error: %s\n", cb.error.localizedDescription.UTF8String);
        std::lock_guard lock(m_gpuMutex);
        stats.gpuSeconds += cb.GPUEndTime - cb.GPUStartTime;
        done->busy = false;
        m_gpuDone.notify_all();
    }];
    [m_cmd commit];
    if (wait) [m_cmd waitUntilCompleted];
    m_cmd = nil;
    m_arena = (m_arena + 1) % kArenas;
    Arena &n = arena();
    {
        std::unique_lock lock(m_gpuMutex);
        m_gpuDone.wait(lock, [&] { return !n.busy; });
    }
    n.nPrims = n.nStates = n.nClut = n.nUpload = n.nEntries = 0;
    m_passFirstEntry = 0;
    m_haveState = false;
    m_palette = {};
}

void MetalBackend::capture(const GSPresentationRequest &display)
{
    closePass();
    Snapshot *s = nullptr;
    {
        // The newest finished picture stays available for Present while this one is drawn.
        std::unique_lock lock(m_snapMutex);
        m_snapReady.wait(lock, [&]
                         {
            uint64_t newest = 0;
            for (auto &c : m_snaps) if (c.ready) newest = std::max(newest, c.serial);
            s = nullptr;
            for (auto &c : m_snaps)
                if (!c.inUse && (c.serial == 0 || (c.ready && c.serial != newest)) && (!s || c.serial < s->serial)) s = &c;
            return s != nullptr; });
        s->ready = false;
        s->serial = ++m_captureSerial;
        s->display = display;
    }
    id<MTLBlitCommandEncoder> e = [commands() blitCommandEncoder];
    [e copyFromBuffer:m_vram sourceOffset:0 toBuffer:s->mem destinationOffset:0 size:kVramSize];
    [e endEncoding];
    [m_cmd addCompletedHandler:^(id<MTLCommandBuffer>) {
        std::lock_guard lock(m_snapMutex);
        s->ready = true;
        m_snapReady.notify_all();
    }];
    ++stats.captures;
    commit(false);
}

PresentationFrame MetalBackend::Present(const GSPresentationRequest &request)
{
    uint64_t want;
    {
        std::lock_guard lock(m_mutex);
        // Without drawing since this vblank, memory still holds exactly what it shows.
        if (m_tick != request.vsyncTick)
        {
            m_tick = request.vsyncTick;
            capture(request);
        }
        want = m_captureSerial;
    }
    Snapshot *s = nullptr;
    GSPresentationRequest shown = request;
    {
        std::unique_lock lock(m_snapMutex);
        m_snapReady.wait(lock, [&]
                         {
            s = nullptr;
            for (auto &c : m_snaps) if (c.ready && c.serial >= want && (!s || c.serial > s->serial)) s = &c;
            return s != nullptr; });
        s->inUse = true;
        shown.pmode = s->display.pmode;
        shown.smode2 = s->display.smode2;
        shown.dispfb1 = s->display.dispfb1;
        shown.display1 = s->display.display1;
        shown.dispfb2 = s->display.dispfb2;
        shown.display2 = s->display.display2;
        shown.bgcolor = s->display.bgcolor;
        shown.vsyncTick = s->display.vsyncTick;
    }
    m_display.Initialize(static_cast<uint8_t *>(s->mem.contents), kVramSize);
    PresentationFrame frame = m_display.Present(shown);
    std::lock_guard lock(m_snapMutex);
    s->inUse = false;
    m_snapReady.notify_all();
    return frame;
}

// ---------------------------------------------------------------- drawing state

uint32_t MetalBackend::clutEntry(const GSDrawState &s, uint32_t index) const
{
    const auto &tex = s.context.tex0;
    const bool sixteen = isHalf(tex.cpsm);
    const uint32_t base = (tex.csa & (sixteen ? 0x1Fu : 0x0Fu)) << 4;
    uint32_t at = (base + index) & (sixteen ? 0x1FFu : 0xFFu);
    if (!sixteen && tex.csm == 0 && !isFourBit(tex.psm)) at = std::min((index & 0xF0u) + base, 240u) + (index & 0xFu);
    if (sixteen)
    {
        const uint32_t c = m_clut[at];
        const uint32_t rgb = (c & 0x1F) << 3 | (c & 0x3E0) << 6 | (c & 0x7C00) << 9;
        const uint32_t a = (c >> 15) ? s.texa.ta1 : (s.texa.aem && !rgb) ? 0u : s.texa.ta0;
        return rgb | a << 24;
    }
    const uint32_t c = m_clut[at] | uint32_t(m_clut[at + 256]) << 16;
    if (tex.cpsm == GS_PSM_CT24) return (c & 0xFFFFFF) | ((s.texa.aem && !(c & 0xFFFFFF)) ? 0u : uint32_t(s.texa.ta0)) << 24;
    return c;
}

uint32_t MetalBackend::palette(const GSDrawState &s)
{
    const auto &tex = s.context.tex0;
    const uint64_t key = uint64_t(tex.cpsm) | uint64_t(tex.csm) << 8 | uint64_t(tex.csa) << 16 | uint64_t(isFourBit(tex.psm)) << 24 |
                         uint64_t(s.texa.ta0) << 32 | uint64_t(s.texa.ta1) << 40 | uint64_t(s.texa.aem) << 48;
    if (!m_clutChanged && m_palette.offset != ~0u && m_palette.key == key && m_palette.arena == m_arena) return m_palette.offset;
    Arena &a = arena();
    const uint32_t n = isFourBit(tex.psm) ? 16 : 256;
    uint32_t *out = static_cast<uint32_t *>(a.cluts.contents) + a.nClut;
    for (uint32_t i = 0; i < n; ++i) out[i] = clutEntry(s, i);
    m_palette = {a.nClut, key, m_arena};
    a.nClut += n;
    m_clutChanged = false;
    return m_palette.offset;
}

void MetalBackend::makeState(const GSDrawState &s)
{
    const auto &c = s.context;
    GpuState g{};
    g.fbp = c.frame.fbp << 5;
    g.fbw = std::max(1u, c.frame.fbw);
    g.fpsm = c.frame.psm;
    g.fbmsk = c.frame.fbmsk;
    g.zbp = c.zbuf.zbp << 5;
    g.zpsm = c.zbuf.psm;
    g.zmask = c.zbuf.zmask;
    g.ztst = (c.test >> 16 & 1) ? c.test >> 17 & 3 : 1;
    if (!(c.test >> 16 & 1)) g.zmask = 1;
    g.tme = s.prim.tme;
    g.fst = s.prim.fst;
    g.iip = s.prim.iip;
    g.atst = (c.test & 1) ? c.test >> 1 & 7 : 1;
    g.aref = c.test >> 4 & 0xFF;
    g.afail = c.test >> 12 & 3;
    g.date = c.test >> 14 & 1;
    g.datm = c.test >> 15 & 1;
    g.abe = s.prim.abe;
    g.ba = c.alpha & 3;
    g.bb = c.alpha >> 2 & 3;
    g.bc = c.alpha >> 4 & 3;
    g.bd = c.alpha >> 6 & 3;
    g.fix = c.alpha >> 32 & 0xFF;
    g.pabe = s.pabe;
    g.fba = c.fba & 1;
    g.colclamp = s.colclamp & 1;
    g.dthe = s.dthe & 1;
    g.fge = s.prim.fge;
    g.fogcol = s.fogR | uint32_t(s.fogG) << 8 | uint32_t(s.fogB) << 16;
    if (g.dthe)
        for (int i = 0; i < 16; ++i)
        {
            const int v = s.dimx >> (i * 4) & 7;
            g.dimx[i >> 2][i & 3] = v >= 4 ? v - 8 : v;
        }
    if (g.tme)
    {
        const auto &t = c.tex0;
        g.tpsm = t.psm;
        g.tcc = t.tcc;
        g.tfx = t.tfx;
        g.tw = std::min<uint32_t>(t.tw, 10);
        g.th = std::min<uint32_t>(t.th, 10);
        g.wmu = c.clamp & 3;
        g.wmv = c.clamp >> 2 & 3;
        g.minu = c.clamp >> 4 & 0x3FF;
        g.maxu = c.clamp >> 14 & 0x3FF;
        g.minv = c.clamp >> 24 & 0x3FF;
        g.maxv = c.clamp >> 34 & 0x3FF;
        g.ta0 = s.texa.ta0;
        g.ta1 = s.texa.ta1;
        g.aem = s.texa.aem;
        g.lcm = c.tex1 & 1;
        g.mxl = std::min<uint32_t>(c.tex1 >> 2 & 7, 6);
        g.mmag = c.tex1 >> 5 & 1;
        g.mmin = c.tex1 >> 6 & 7;
        g.l = c.tex1 >> 19 & 3;
        g.k = static_cast<int32_t>(uint32_t(c.tex1 >> 32 & 0xFFF) << 20) >> 20;
        if (g.mmin < 2) g.mxl = 0;
        if ((c.tex1 >> 9 & 1) && g.mxl && m_logged++ < 20) std::fprintf(stderr, "[metal] automatic mipmap addresses are not supported\n");
        for (auto &w : g.tbw) w = 1;
        g.tbp[0] = t.tbp0;
        g.tbw[0] = std::max<uint32_t>(t.tbw, 1);
        for (uint32_t i = 1; i <= g.mxl; ++i)
        {
            const uint64_t r = (i < 4 ? c.miptbp1 : c.miptbp2) >> ((i - 1) % 3 * 20);
            g.tbp[i] = r & 0x3FFF;
            g.tbw[i] = std::max<uint32_t>(r >> 14 & 0x3F, 1);
        }
        if (isIndexed(t.psm)) g.clut = palette(s);
    }

    // What this state reads and writes.
    const auto &sc = c.scissor;
    m_scissor = MTLScissorRect{sc.x0, sc.y0, sc.x1 >= sc.x0 ? uint32_t(sc.x1 - sc.x0 + 1) : 0u, sc.y1 >= sc.y0 ? uint32_t(sc.y1 - sc.y0 + 1) : 0u};
    m_writesFrame = (g.fpsm & 7) == 1 ? (g.fbmsk & 0xFFFFFF) != 0xFFFFFF : g.fbmsk != ~0u;
    m_writesDepth = !g.zmask;
    m_usesDepth = m_writesDepth || g.ztst > 1; // a depth test also depends on earlier writes
    m_frameKeepsTop = (g.fpsm & 7) == 1 || (!isHalf(g.fpsm) && g.fbmsk >> 24 == 0xFF);
    m_depthKeepsTop = (g.zpsm & 7) == 1;
    m_frameBlocks = &rect(g.fpsm, g.fbp, g.fbw, sc.x0, sc.y0, sc.x1, sc.y1);
    m_depthBlocks = &rect(g.zpsm, g.zbp, g.fbw, sc.x0, sc.y0, sc.x1, sc.y1);
    m_selfRead = false;
    if (g.tme)
    {
        m_texTop = readsTopByteOnly(g.tpsm);
        if (!m_haveState || std::memcmp(m_state.tbp, g.tbp, sizeof g.tbp + sizeof g.tbw) || m_state.tpsm != g.tpsm || !m_state.tme ||
            m_state.mxl != g.mxl || std::memcmp(&m_state.tw, &g.tw, 8 * 4))
            textureBlocks(s, g, m_tex);
        m_selfRead = (m_writesFrame && !(m_texTop && m_frameKeepsTop) && m_tex.meets(*m_frameBlocks)) ||
                     (m_writesDepth && !(m_texTop && m_depthKeepsTop) && m_tex.meets(*m_depthBlocks));
        g.snapshot = m_selfRead;
    }
    if (!m_haveState || std::memcmp(&g, &m_state, sizeof g))
    {
        Arena &a = arena();
        static_cast<GpuState *>(a.states.contents)[a.nStates] = g;
        m_stateIndex = a.nStates++;
        m_state = g;
        ++stats.states;
    }
    m_haveState = true;
}

void MetalBackend::textureBlocks(const GSDrawState &s, const GpuState &g, Blocks &out)
{
    (void)s;
    out.clear();
    for (uint32_t i = 0; i <= g.mxl; ++i)
    {
        auto range = [i](uint32_t mode, uint32_t size, uint32_t mn, uint32_t mx, uint32_t &lo, uint32_t &hi)
        {
            lo = 0;
            hi = std::max(1u, size >> i) - 1;
            if (mode == 2) { lo = std::min(mn, mx) >> i; hi = std::max(mn, mx) >> i; }
            if (mode == 3) { lo = mx >> i; hi = (mn | mx) >> i; }
        };
        uint32_t u0, u1, v0, v1;
        range(g.wmu, 1u << g.tw, g.minu, g.maxu, u0, u1);
        range(g.wmv, 1u << g.th, g.minv, g.maxv, v0, v1);
        out.add(rect(g.tpsm, g.tbp[i], g.tbw[i], u0, v0, u1, v1));
    }
}

// Makes sure the current pass can take a draw with the current state.
void MetalBackend::enterPass(const GSPrimitiveBatch &batch)
{
    Blocks exact;
    const Blocks *tex = &m_tex;
    if (m_selfRead && batch.state.prim.type == GS_PRIM_SPRITE && m_state.fst && m_state.wmu < 2 && m_state.wmv < 2 && m_state.mxl == 0)
    {
        // Textures are declared larger than the picture they hold; a sprite's coordinates tell what it really reads.
        const auto &a = batch.vertices[0], &b = batch.vertices[1];
        const int maxU = (1 << m_state.tw) - 1, maxV = (1 << m_state.th) - 1;
        const int u0 = std::min(a.u, b.u) / 16 - 1, u1 = std::max(a.u, b.u) / 16 + 1, v0 = std::min(a.v, b.v) / 16 - 1, v1 = std::max(a.v, b.v) / 16 + 1;
        if (u1 <= maxU + 1 && v1 <= maxV + 1)
        {
            addRect(exact, m_state.tpsm, m_state.tbp[0], m_state.tbw[0], std::max(u0, 0), std::max(v0, 0), std::min(u1, maxU), std::min(v1, maxV));
            tex = &exact;
        }
    }
    const bool self = m_selfRead && ((m_writesFrame && !(m_texTop && m_frameKeepsTop) && tex->meets(*m_frameBlocks)) ||
                                     (m_writesDepth && !(m_texTop && m_depthKeepsTop) && tex->meets(*m_depthBlocks)));
    if (self)
    {
        // Samples what it draws over: read a copy taken just before, as the GS texture cache does.
        closePass();
        m_passCopy = true;
        ++stats.selfReads;
    }
    const uint64_t frameKey = uint64_t(m_state.fbp) << 32 | m_state.fbw << 8 | (m_state.fpsm & ~1u);
    const uint64_t depthKey = uint64_t(m_state.zbp) << 32 | m_state.fbw << 8 | (m_state.zpsm & ~1u);
    bool split = false;
    if (m_state.tme && !self && (m_texTop ? m_writesTop : m_writes).meets(*tex)) { split = true; ++stats.splitReads; }
    auto writes = [&](const Blocks &b, bool keepsTop, uint64_t key)
    {
        if (split) return;
        if (m_readsFull.meets(b) || (!keepsTop && m_reads.meets(b))) { split = true; ++stats.splitWrites; return; }
        for (auto &t : m_targets)
            if (t.key != key && t.blocks->meets(b)) { split = true; ++stats.splitLayout; return; }
    };
    if (m_writesFrame) writes(*m_frameBlocks, m_frameKeepsTop, frameKey);
    if (m_usesDepth) writes(*m_depthBlocks, m_depthKeepsTop, depthKey);
    if (split) closePass();

    if (m_state.tme)
    {
        if (!self)
        {
            m_reads.add(*tex);
            if (!m_texTop) m_readsFull.add(*tex);
        }
    }
    auto target = [&](const Blocks *b, bool keepsTop, uint64_t key, bool dirties)
    {
        m_writes.add(*b);
        if (dirties) m_passDirty.add(*b);
        if (!keepsTop) m_writesTop.add(*b);
        for (auto &t : m_targets)
            if (t.key == key && t.blocks == b) return;
        m_targets.push_back({key, b});
    };
    if (m_writesFrame) target(m_frameBlocks, m_frameKeepsTop, frameKey, true);
    if (m_usesDepth) target(m_depthBlocks, m_depthKeepsTop, depthKey, m_writesDepth);

    if (self && !m_state.snapshot) m_state.snapshot = 1;
    if (!self && m_state.snapshot)
    {
        m_state.snapshot = 0;
        Arena &a = arena();
        static_cast<GpuState *>(a.states.contents)[a.nStates] = m_state;
        m_stateIndex = a.nStates++;
    }
    const MTLScissorRect &sc = m_scissor;
    if (m_draws.empty() || std::memcmp(&m_draws.back().scissor, &sc, sizeof sc))
    {
        const uint32_t at = arena().nPrims;
        if (!m_draws.empty()) m_draws.back().count = at - m_draws.back().first;
        m_draws.push_back({at, 0, sc});
    }
    m_passW = std::max<uint32_t>(m_passW, static_cast<uint32_t>(sc.x + sc.width));
    m_passH = std::max<uint32_t>(m_passH, static_cast<uint32_t>(sc.y + sc.height));
    m_inPass = true;
}

void MetalBackend::SubmitCached(const GSPrimitiveBatch &batch, bool stateChanged)
{
    std::lock_guard lock(m_mutex);
    pollVblank();
    const GSDrawState &s = batch.state;
    Arena *a = &arena();
    if (a->nPrims + 4096 > kMaxPrims || a->nStates + 8 > kMaxStates || a->nClut + 512 > kClutWords)
    {
        closePass();
        commit(false);
    }
    const bool fresh = stateChanged || !m_haveState || (s.prim.tme && m_clutChanged);
    if (fresh) makeState(s);
    if (!m_scissor.width || !m_scissor.height || (!m_writesFrame && !m_writesDepth)) return;
    if (fresh || !m_inPass || m_selfRead) enterPass(batch);

    const float ofx = s.context.xyoffset.ofx / 16.0f, ofy = s.context.xyoffset.ofy / 16.0f;
    GpuPrim p;
    auto vertex = [&](GpuVertex &o, const GSVertex &v)
    {
        o.x = v.x - ofx;
        o.y = v.y - ofy;
        o.z = static_cast<uint32_t>(v.z);
        o.rgba = v.r | uint32_t(v.g) << 8 | uint32_t(v.b) << 16 | uint32_t(v.a) << 24;
        if (s.prim.fst)
        {
            o.s = v.u / 16.0f;
            o.t = v.v / 16.0f;
            o.q = 1.0f;
        }
        else
        {
            o.s = v.s;
            o.t = v.t;
            o.q = v.q;
        }
        o.fog = v.fog;
    };
    p.state = m_stateIndex;
    p.pad0 = p.pad1 = 0;
    const float right = static_cast<float>(m_scissor.x + m_scissor.width), low = static_cast<float>(m_scissor.y + m_scissor.height);
    const float left = static_cast<float>(m_scissor.x) - 1.0f, top = static_cast<float>(m_scissor.y) - 1.0f;
    switch (s.prim.type)
    {
    case GS_PRIM_TRIANGLE:
    case GS_PRIM_TRISTRIP:
    case GS_PRIM_TRIFAN:
    {
        for (int i = 0; i < 3; ++i) vertex(p.v[i], batch.vertices[i]);
        const auto *v = p.v;
        if ((v[0].x < left && v[1].x < left && v[2].x < left) || (v[0].x > right && v[1].x > right && v[2].x > right) ||
            (v[0].y < top && v[1].y < top && v[2].y < top) || (v[0].y > low && v[1].y > low && v[2].y > low)) return;
        if ((v[1].x - v[0].x) * (v[2].y - v[0].y) == (v[1].y - v[0].y) * (v[2].x - v[0].x)) return;
        p.kind = 0;
        push(p);
        break;
    }
    case GS_PRIM_SPRITE:
    {
        vertex(p.v[0], batch.vertices[0]);
        vertex(p.v[1], batch.vertices[1]);
        p.v[2] = p.v[1];
        for (uint32_t k = 1; k <= 2; ++k)
        {
            p.kind = k;
            push(p);
        }
        break;
    }
    case GS_PRIM_POINT:
    case GS_PRIM_LINE:
    case GS_PRIM_LINESTRIP:
    {
        // One-pixel sprites along the major axis.
        GpuVertex e[2];
        vertex(e[0], batch.vertices[0]);
        vertex(e[1], batch.vertices[s.prim.type == GS_PRIM_POINT ? 0 : 1]);
        const float dx = e[1].x - e[0].x, dy = e[1].y - e[0].y;
        const int steps = std::min(2048, static_cast<int>(std::ceil(std::max(std::fabs(dx), std::fabs(dy)))));
        for (int i = 0; i < std::max(1, steps); ++i)
        {
            const float f = steps ? static_cast<float>(i) / steps : 0.0f;
            auto mix = [f](float from, float to) { return from + (to - from) * f; };
            GpuVertex o = e[1];
            const float x = std::floor(mix(e[0].x, e[1].x) + 0.5f), y = std::floor(mix(e[0].y, e[1].y) + 0.5f);
            if (s.prim.iip)
            {
                o.rgba = 0;
                for (int k = 0; k < 32; k += 8) o.rgba |= static_cast<uint32_t>(mix(e[0].rgba >> k & 0xFF, e[1].rgba >> k & 0xFF)) << k;
            }
            o.z = static_cast<uint32_t>(e[0].z + (double(e[1].z) - double(e[0].z)) * f);
            o.s = mix(e[0].s, e[1].s);
            o.t = mix(e[0].t, e[1].t);
            o.q = mix(e[0].q, e[1].q);
            o.fog = mix(e[0].fog, e[1].fog);
            o.x = x;
            o.y = y;
            p.v[0] = p.v[1] = p.v[2] = o;
            p.v[1].x += 1;
            p.v[1].y += 1;
            for (uint32_t k = 1; k <= 2; ++k)
            {
                p.kind = k;
                push(p);
            }
        }
        break;
    }
    }
}

bool MetalBackend::ClearFramebuffer(const GSContext &context, uint32_t rgba)
{
    if (!context.frame.fbw) return false;
    GSPrimitiveBatch b{};
    b.vertexCount = 2;
    b.state.context = context;
    b.state.context.test = 1u << 16 | 1u << 17; // always passes
    b.state.context.zbuf.zmask = true;
    b.state.context.xyoffset = {};
    b.state.prim.type = GS_PRIM_SPRITE;
    b.state.colclamp = 1;
    auto &v0 = b.vertices[0], &v1 = b.vertices[1];
    v0.x = context.scissor.x0;
    v0.y = context.scissor.y0;
    v1.x = context.scissor.x1 + 1.0f;
    v1.y = context.scissor.y1 + 1.0f;
    v1.r = rgba;
    v1.g = rgba >> 8;
    v1.b = rgba >> 16;
    v1.a = rgba >> 24;
    SubmitCached(b, true);
    std::lock_guard lock(m_mutex);
    m_haveState = false; // the caller's own state follows
    return true;
}

// ---------------------------------------------------------------- palettes and transfers

void MetalBackend::LoadClut(const GSTex0Reg &tex0, const GSTexClutReg &texclut)
{
    std::lock_guard lock(m_mutex);
    pollVblank();
    if (!isIndexed(tex0.psm)) return;
    switch (tex0.cld)
    {
    case 1: break;
    case 2: m_clutCbp[0] = tex0.cbp; break;
    case 3: m_clutCbp[1] = tex0.cbp; break;
    case 4: if (m_clutCbp[0] == tex0.cbp) return; m_clutCbp[0] = tex0.cbp; break;
    case 5: if (m_clutCbp[1] == tex0.cbp) return; m_clutCbp[1] = tex0.cbp; break;
    default: return;
    }
    const bool four = isFourBit(tex0.psm), sixteen = isHalf(tex0.cpsm);
    const uint32_t count = four ? 16 : 256, base = (tex0.csa & (sixteen ? 0x1Fu : 0x0Fu)) << 4;
    const bool suffix = tex0.csm == 0 && !sixteen && !four;
    const uint32_t bw = tex0.csm == 0 ? 1 : std::max<uint32_t>(texclut.cbw, 1);
    Blocks source;
    if (tex0.csm == 0) addRect(source, tex0.cpsm, tex0.cbp, 1, 0, 0, four ? 7 : 15, four ? 1 : 15);
    else addRect(source, tex0.cpsm, tex0.cbp, bw, texclut.cou * 16u, texclut.cov, texclut.cou * 16u + count - 1, texclut.cov);
    if (source.meets(m_dirty) || source.meets(m_passDirty)) readBack("palette");
    const ReadFn read = readerFor(tex0.cpsm);
    for (uint32_t i = suffix ? base : 0; i < count; ++i)
    {
        uint32_t x = (texclut.cou << 4) + i, y = texclut.cov;
        if (tex0.csm == 0)
        {
            const uint32_t at = (i & ~0x18u) | (i & 8) << 1 | (i & 0x10) >> 1;
            x = at & 15;
            y = at >> 4;
        }
        const uint32_t raw = read(m_shadow.data(), tex0.cbp, bw, x, y);
        const uint32_t to = (suffix ? i : base + i) & (sixteen ? 0x1FFu : 0xFFu);
        const uint16_t lo = static_cast<uint16_t>(raw), hi = static_cast<uint16_t>(raw >> 16);
        if (m_clut[to] != lo) { m_clut[to] = lo; m_clutChanged = true; }
        if (!sixteen && m_clut[to + 256] != hi) { m_clut[to + 256] = hi; m_clutChanged = true; }
    }
}

template <class Write>
void MetalBackend::uploadRect(uint32_t psm, uint32_t bp, uint32_t bw, uint32_t x0, uint32_t y0, uint32_t x1, uint32_t y1, Write &&write)
{
    Blocks touched;
    addRect(touched, psm, bp, bw, x0, y0, x1, y1);
    // Uploads run before the pass's draws, so the pass must not use this memory yet.
    if (m_writes.meets(touched) || m_reads.meets(touched)) { closePass(); ++stats.splitUpload; }
    const bool masked = touched.meets(m_dirty) || touched.meets(m_passDirty);
    write(m_shadow.data(), false);
    if (masked) write(m_mask.data(), true);
    uint32_t count = 0;
    for (uint64_t w : touched.w) count += static_cast<uint32_t>(__builtin_popcountll(w));
    if (arena().nEntries + count > kMaxUploads || arena().nUpload + count * 128 > kUploadWords)
    {
        closePass();
        commit(false);
    }
    Arena &a = arena();
    uint32_t *data = static_cast<uint32_t *>(a.uploads.contents);
    struct Entry { uint32_t block, data, mask, pad; } *entries = static_cast<Entry *>(a.entries.contents);
    for (uint32_t i = 0; i < kBlocks / 64; ++i)
        for (uint64_t bits = touched.w[i]; bits; bits &= bits - 1)
        {
            const uint32_t b = i * 64 + static_cast<uint32_t>(__builtin_ctzll(bits));
            const bool dirty = m_dirty.test(b) || m_passDirty.test(b);
            auto [it, isNew] = m_passEntries.try_emplace(b, a.nEntries);
            if (isNew)
            {
                entries[a.nEntries++] = {b, a.nUpload, ~0u, 0};
                a.nUpload += 64;
            }
            Entry &e = entries[it->second];
            uint32_t *to = data + e.data;
            const uint32_t *from = reinterpret_cast<const uint32_t *>(m_shadow.data()) + b * 64;
            if (!dirty)
            {
                std::memcpy(to, from, 256);
                if (masked) std::memset(m_mask.data() + b * 256, 0, 256);
                continue;
            }
            uint32_t *mask = reinterpret_cast<uint32_t *>(m_mask.data()) + b * 64;
            if (isNew)
            {
                e.mask = a.nUpload;
                a.nUpload += 64;
                std::memset(data + e.mask, 0, 256);
            }
            if (e.mask == ~0u) { std::memset(mask, 0, 256); continue; } // cannot happen: a block turns dirty only in a later pass
            uint32_t all = ~0u;
            for (int k = 0; k < 64; ++k)
            {
                to[k] = (to[k] & ~mask[k]) | (from[k] & mask[k]);
                all &= data[e.mask + k] |= mask[k];
            }
            std::memset(mask, 0, 256);
            if (all == ~0u) m_dirty.w[b >> 6] &= ~(1ull << (b & 63)); // fully replaced: the shadow is right again
        }
}

void MetalBackend::BeginTransfer(const GSTransferCommand &command)
{
    std::lock_guard lock(m_mutex);
    pollVblank();
    m_transfer = command;
    const auto &p = command.trxpos;
    const auto &r = command.trxreg;
    const auto &bb = command.bitbltbuf;
    m_ts = {p.dsax, p.dsay, uint32_t(r.rrw) * r.rrh, 0, command.direction, 0};
    m_carry.clear();
    if (command.direction != 1 && command.direction != 2) return;
    const uint32_t w = r.rrw, h = r.rrh, sbw = std::max<uint32_t>(bb.sbw, 1), dbw = std::max<uint32_t>(bb.dbw, 1);
    m_ts.copiedPixels = m_ts.totalPixels;
    if (command.direction == 1) { m_toHost.clear(); m_toHostPos = 0; }
    else m_ts.direction = 3;
    if (!w || !h) return;
    Blocks source;
    addRect(source, bb.spsm, bb.sbp, sbw, p.ssax, p.ssay, p.ssax + w - 1, p.ssay + h - 1);
    if (source.meets(m_dirty) || source.meets(m_passDirty)) readBack(command.direction == 1 ? "local to host" : "local copy");
    const ReadFn read = readerFor(bb.spsm);
    if (command.direction == 2)
    {
        std::vector<uint32_t> pixels(size_t(w) * h);
        for (uint32_t y = 0; y < h; ++y)
            for (uint32_t x = 0; x < w; ++x) pixels[y * w + x] = read(m_shadow.data(), bb.sbp, sbw, p.ssax + x, p.ssay + y);
        const WriteFn write = writerFor(bb.dpsm);
        uploadRect(bb.dpsm, bb.dbp, dbw, p.dsax, p.dsay, p.dsax + w - 1, p.dsay + h - 1, [&](uint8_t *mem, bool mask)
                   {
            for (uint32_t y = 0; y < h; ++y)
                for (uint32_t x = 0; x < w; ++x) write(mem, bb.dbp, dbw, p.dsax + x, p.dsay + y, mask ? ~0u : pixels[y * w + x]); });
        return;
    }
    const uint32_t bits = bitsOf(bb.spsm);
    uint32_t held = 0;
    for (uint32_t i = 0; i < w * h; ++i)
    {
        const uint32_t v = read(m_shadow.data(), bb.sbp, sbw, p.ssax + i % w, p.ssay + i / w);
        if (bits == 4)
        {
            if (i & 1) m_toHost.push_back(static_cast<uint8_t>(held | (v & 15) << 4));
            else if (i + 1 == w * h) m_toHost.push_back(static_cast<uint8_t>(v & 15));
            held = v & 15;
        }
        else
            for (uint32_t b = 0; b < bits; b += 8) m_toHost.push_back(static_cast<uint8_t>(v >> b));
    }
    m_ts.localToHostPendingBytes = m_toHost.size();
}

void MetalBackend::UploadImage(const uint8_t *data, uint32_t size)
{
    std::lock_guard lock(m_mutex);
    pollVblank();
    if (!data || !size || m_ts.direction != 0 || !m_ts.totalPixels) return;
    const auto &bb = m_transfer.bitbltbuf;
    const uint32_t bits = bitsOf(bb.dpsm), w = m_transfer.trxreg.rrw, dbw = std::max<uint32_t>(bb.dbw, 1);
    if (!bits) return;
    // Packets may end in the middle of a pixel.
    std::vector<uint8_t> joined;
    if (!m_carry.empty())
    {
        joined = m_carry;
        joined.insert(joined.end(), data, data + size);
        data = joined.data();
        size = static_cast<uint32_t>(joined.size());
        m_carry.clear();
    }
    const uint32_t first = m_ts.copiedPixels;
    const uint32_t n = std::min<uint32_t>(m_ts.totalPixels - first, static_cast<uint32_t>(uint64_t(size) * 8 / bits));
    if (first + n < m_ts.totalPixels) m_carry.assign(data + uint64_t(n) * bits / 8, data + size);
    if (!n) return;
    const uint32_t x0 = m_transfer.trxpos.dsax, y0 = m_transfer.trxpos.dsay;
    const WriteFn write = writerFor(bb.dpsm);
    const uint32_t rowFirst = first / w, rowLast = (first + n - 1) / w;
    uploadRect(bb.dpsm, bb.dbp, dbw, x0, y0 + rowFirst, x0 + w - 1, y0 + rowLast, [&](uint8_t *mem, bool mask)
               {
        uint32_t x = first % w, y = rowFirst;
        for (uint32_t i = 0; i < n; ++i)
        {
            uint32_t v;
            if (bits == 4) v = data[i >> 1] >> ((i & 1) * 4) & 15;
            else { v = 0; std::memcpy(&v, data + uint64_t(i) * bits / 8, bits / 8); }
            write(mem, bb.dbp, dbw, x0 + x, y0 + y, mask ? ~0u : v);
            if (++x == w) { x = 0; ++y; }
        } });
    m_ts.copiedPixels = first + n;
    m_ts.x = x0 + m_ts.copiedPixels % w;
    m_ts.y = y0 + m_ts.copiedPixels / w;
    if (m_ts.copiedPixels >= m_ts.totalPixels)
    {
        m_ts.direction = 3;
        m_ts.totalPixels = 0;
    }
}
}

std::unique_ptr<GSRasterBackend> makeMetalBackend()
{
    auto b = std::make_unique<MetalBackend>();
    return b->setup() ? std::move(b) : nullptr;
}
void metalBackendStats(GSRasterBackend &backend) { static_cast<MetalBackend &>(backend).printStats(); }
