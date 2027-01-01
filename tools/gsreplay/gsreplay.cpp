// Replays a recorded GS command stream (AVATAR_GSREC) with the CPU reference and/or the Metal renderer.
//   gsreplay FILE.gs [cpu|metal|both] [OUTDIR] [LOOPS]
// Prints timing, drawing-state statistics and the difference between the two renderers.
#include "../../src/gs_record.h"
#include "../../src/gs_metal.h"
#include "runtime/gs/gs_cpu_backend.h"
#include <chrono>
#include <cmath>
#include <cstdlib>
#include <cstring>
#include <map>
#include <random>
#include <sys/stat.h>
using namespace gsrec;
using Clock = std::chrono::steady_clock;

static std::vector<uint8_t> gFile;
static std::vector<uint8_t> readFile(const char *p)
{
    std::FILE *f = std::fopen(p, "rb");
    if (!f) { std::fprintf(stderr, "cannot open %s\n", p); std::exit(1); }
    std::fseek(f, 0, SEEK_END);
    std::vector<uint8_t> v(static_cast<size_t>(std::ftell(f)));
    std::rewind(f);
    std::fread(v.data(), 1, v.size(), f);
    std::fclose(f);
    return v;
}
static void writePpm(const std::string &path, const PresentationFrame &f)
{
    std::FILE *o = std::fopen(path.c_str(), "wb");
    if (!o) return;
    std::fprintf(o, "P6\n%u %u\n255\n", f.width, f.height);
    for (uint32_t y = 0; y < f.height; ++y)
        for (uint32_t x = 0; x < f.width; ++x)
            std::fwrite(f.pixels.data() + (y * 640 + x) * 4, 1, 3, o);
    std::fclose(o);
}

struct Result { std::vector<PresentationFrame> frames; std::vector<uint8_t> vram; double ms = 0; };

static Result replay(GSRasterBackend &b, bool keep, std::map<std::string, int> *stats)
{
    Result r;
    static std::vector<uint8_t> mem(4u << 20);
    static GSRegisters regs{};
    std::memset(static_cast<void *>(&regs), 0, sizeof regs);
    const uint8_t *p = gFile.data(), *e = p + gFile.size();
    auto get = [&](auto &v) { std::memcpy(static_cast<void *>(&v), p, sizeof v); p += sizeof v; };
    GSPrimitiveBatch batch{};
    bool changed = true, first = true;
    Clock::time_point t0 = Clock::now();
    // GSDUMP=first:last lists the commands between two recorded frames.
    int dumpFrom = -1, dumpTo = -1, frameNo = -1, prims = 0;
    if (const char *d = std::getenv("GSDUMP")) std::sscanf(d, "%d:%d", &dumpFrom, &dumpTo);
    while (p < e)
    {
        const bool dump = frameNo >= dumpFrom && frameNo <= dumpTo;
        if (dump && *p != Prim)
        {
            if (prims) std::printf("  %d primitives, last (%.1f,%.1f) (%.1f,%.1f) z=%.0f rgba=%d,%d,%d,%d\n", prims, batch.vertices[0].x - batch.state.context.xyoffset.ofx / 16.0, batch.vertices[0].y - batch.state.context.xyoffset.ofy / 16.0, batch.vertices[1].x - batch.state.context.xyoffset.ofx / 16.0, batch.vertices[1].y - batch.state.context.xyoffset.ofy / 16.0, batch.vertices[1].z, batch.vertices[1].r, batch.vertices[1].g, batch.vertices[1].b, batch.vertices[1].a);
            prims = 0;
            static const char *const names[] = {"?", "state", "prim", "clut", "transfer", "upload", "texflush", "clear", "vsync", "write", "consume", "present", "vram"};
            std::printf("%d %s", frameNo, names[*p]);
            if (*p == State) { GSDrawState q; std::memcpy(static_cast<void *>(&q), p + 1, sizeof q); std::printf(" f=%x/%u/%02x z=%x tme%d tbp=%x psm=%02x type%d abe%d test=%llx scissor %d-%d %d-%d", q.context.frame.fbp, q.context.frame.fbw, q.context.frame.psm, q.context.zbuf.zbp, q.prim.tme, q.context.tex0.tbp0, q.context.tex0.psm, q.prim.type, q.prim.abe, (unsigned long long)q.context.test, q.context.scissor.x0, q.context.scissor.x1, q.context.scissor.y0, q.context.scissor.y1); }
            if (*p == VSync) { Display q; std::memcpy(&q, p + 1, sizeof q); std::printf(" dispfb1=%llx display1=%llx dispfb2=%llx display2=%llx pmode=%llx smode2=%llx bg=%llx", (unsigned long long)q.dispfb1, (unsigned long long)q.display1, (unsigned long long)q.dispfb2, (unsigned long long)q.display2, (unsigned long long)q.pmode, (unsigned long long)q.smode2, (unsigned long long)q.bgcolor); }
            if (*p == Clear) { ClearArgs q; std::memcpy(static_cast<void *>(&q), p + 1, sizeof q); std::printf(" fbp=%x rgba=%08x", q.context.frame.fbp, q.rgba); }
            if (*p == Transfer) { GSTransferCommand q; std::memcpy(&q, p + 1, sizeof q); std::printf(" dst=%x/%02x %ux%u", q.bitbltbuf.dbp, q.bitbltbuf.dpsm, q.trxreg.rrw, q.trxreg.rrh); }
            std::printf("\n");
        }
        if (dump && *p == Prim) ++prims;
        if (*p == VSync) ++frameNo;
        switch (*p++)
        {
        case Vram:
            std::memcpy(mem.data(), p, mem.size());
            p += mem.size();
            b.Initialize(mem.data(), static_cast<uint32_t>(mem.size()));
            b.SetDisplayRegisters(&regs);
            t0 = Clock::now();
            break;
        case State:
            get(batch.state);
            changed = true;
            if (stats)
            {
                const auto &s = batch.state; const auto &c = s.context;
                char k[200];
                std::snprintf(k, sizeof k, "f=%x/%u/%02x msk=%08x z=%x/%02x/m%d tme%d t=%02x c=%02x tfx%d tcc%d clamp=%llx filt=%llx test=%05llx abe%d al=%llx fge%d aa%d dthe%llu cc%llu iip%d fst%d ty%d pabe%d fba%llu",
                              c.frame.fbp, c.frame.fbw, c.frame.psm, c.frame.fbmsk, c.zbuf.zbp, c.zbuf.psm, c.zbuf.zmask, s.prim.tme, s.prim.tme ? c.tex0.psm : 0, s.prim.tme ? c.tex0.cpsm : 0, c.tex0.tfx, c.tex0.tcc,
                              (unsigned long long)(c.clamp & 15), (unsigned long long)(c.tex1 & 0x1fd), (unsigned long long)c.test, s.prim.abe, (unsigned long long)c.alpha, s.prim.fge, s.prim.aa1, (unsigned long long)s.dthe, (unsigned long long)s.colclamp, s.prim.iip, s.prim.fst, s.prim.type, s.pabe, (unsigned long long)c.fba);
                ++(*stats)[k];
            }
            break;
        case Prim:
            batch.vertexCount = *p++;
            std::memcpy(static_cast<void *>(batch.vertices.data()), p, sizeof(GSVertex) * batch.vertexCount);
            p += sizeof(GSVertex) * batch.vertexCount;
            b.SubmitCached(batch, changed);
            changed = false;
            // With GSDUMP, PROBE=x:y reports each primitive that changes this pixel of the frame it draws to.
            if (static const char *probe = std::getenv("PROBE"); probe && dump)
            {
                static uint32_t was = 0;
                unsigned x = 0, y = 0;
                std::sscanf(probe, "%u:%u", &x, &y);
                const auto &f = batch.state.context.frame;
                const uint32_t v = b.ReadVram(f.psm, f.fbp << 5, f.fbw, x, y);
                if (v != was)
                {
                    const auto &a = batch.vertices[0]; const auto &c = batch.vertices[1]; const auto &o = batch.state.context.xyoffset;
                    std::printf("  PROBE %08x -> %08x by (%.1f,%.1f)-(%.1f,%.1f) uv %d,%d-%d,%d st %g,%g,%g rgba %d,%d,%d,%d type %d tme %d tbp %x psm %x cbp %x tfx %d abe %d alpha %llx\n", was, v, a.x - o.ofx / 16.0, a.y - o.ofy / 16.0, c.x - o.ofx / 16.0, c.y - o.ofy / 16.0, a.u, a.v, c.u, c.v, c.s, c.t, c.q, c.r, c.g, c.b, c.a, batch.state.prim.type, batch.state.prim.tme, batch.state.context.tex0.tbp0, batch.state.context.tex0.psm, batch.state.context.tex0.cbp, batch.state.context.tex0.tfx, batch.state.prim.abe, (unsigned long long)batch.state.context.alpha);
                }
                was = v;
            }
            break;
        case Clut: { ClutArgs a; get(a); b.LoadClut(a.tex0, a.texclut); break; }
        case Transfer:
        {
            GSTransferCommand a; get(a);
            if (stats)
            {
                char k[120];
                std::snprintf(k, sizeof k, "transfer dir%u %ux%u dst=%x/%02x src=%x/%02x", a.direction, a.trxreg.rrw, a.trxreg.rrh, a.bitbltbuf.dbp, a.bitbltbuf.dpsm, a.bitbltbuf.sbp, a.bitbltbuf.spsm);
                ++(*stats)[k];
            }
            b.BeginTransfer(a);
            break;
        }
        case Upload: { uint32_t n; get(n); b.UploadImage(p, n); p += n; break; }
        case TexFlush: b.TextureFlush(); break;
        case Clear: { ClearArgs a; get(a); b.ClearFramebuffer(a.context, a.rgba); break; }
        case Write: { WriteArgs a; get(a); b.WriteVram(a.psm, a.base, a.bw, a.x, a.y, a.value); break; }
        case VSync:
        {
            Display d; get(d);
            regs.pmode = d.pmode; regs.smode2 = d.smode2; regs.dispfb1 = d.dispfb1; regs.display1 = d.display1;
            regs.dispfb2 = d.dispfb2; regs.display2 = d.display2; regs.bgcolor = d.bgcolor;
            regs.vsyncTick.store(d.tick);
            if (keep && !first)
            {
                GSPresentationRequest q{};
                q.pmode = d.pmode; q.smode2 = d.smode2; q.dispfb1 = d.dispfb1; q.display1 = d.display1;
                q.dispfb2 = d.dispfb2; q.display2 = d.display2; q.bgcolor = d.bgcolor; q.vsyncTick = d.tick;
                b.Flush();
                r.frames.push_back(b.Present(q));
            }
            first = false;
            break;
        }
        default: std::fprintf(stderr, "bad stream at %zu\n", size_t(p - gFile.data())); std::exit(1);
        }
    }
    b.SnapshotVram(r.vram);
    r.ms = std::chrono::duration<double, std::milli>(Clock::now() - t0).count();
    return r;
}

// Random sprites, uploads, copies and palettes in all formats, limited to cases where the CPU reference is exact
// (whole-pixel rectangles, unscaled nearest sampling). Memory must match bit for bit.
static int fuzz(int seeds, int only = -1, int limit = 150, bool quiet = false)
{
    auto metal = makeMetalBackend();
    if (!metal) return 1;
    GSCpuBackend cpu;
    std::vector<uint8_t> start(4u << 20);
    int bad = 0;
    for (int seed = only < 0 ? 0 : only; seed < (only < 0 ? seeds : only + 1); ++seed)
    {
        std::mt19937 r(seed + 1);
        auto pick = [&](std::initializer_list<int> v) { return *(v.begin() + r() % v.size()); };
        for (size_t i = 0; i < start.size(); i += 4) { const uint32_t v = r(); std::memcpy(&start[i], &v, 4); }
        for (GSRasterBackend *b : {static_cast<GSRasterBackend *>(&cpu), metal.get()}) { b->Reset(); b->Initialize(start.data(), 4u << 20); }
        auto both = [&](auto &&f) { f(static_cast<GSRasterBackend &>(cpu)); f(*metal); };
        for (int n = 0; n < limit; ++n)
        {
            if (r() % 6 == 0)
            {
                GSTransferCommand t{};
                t.direction = r() % 4 == 0 ? 2 : 0;
                t.bitbltbuf.dpsm = t.bitbltbuf.spsm = pick({0, 1, 2, 10, 19, 20, 27, 36, 44, 48, 49, 50, 58});
                t.bitbltbuf.dbp = r() % 0x3800;
                t.bitbltbuf.sbp = r() % 0x3800;
                t.bitbltbuf.dbw = t.bitbltbuf.sbw = 2 * (1 + r() % 4);
                t.trxreg.rrw = 8 * (1 + r() % 12);
                t.trxreg.rrh = 2 * (1 + r() % 40);
                t.trxpos.dsax = 8 * (r() % 5);
                t.trxpos.dsay = r() % 20;
                if (t.direction == 2) t.bitbltbuf.sbp = (t.bitbltbuf.dbp + 0x400) % 0x3800;
                std::vector<uint8_t> data(t.trxreg.rrw * t.trxreg.rrh * 4 + 16);
                for (auto &d : data) d = r();
                size_t bits = (t.bitbltbuf.dpsm == 1 || t.bitbltbuf.dpsm == 49) ? 24 : (t.bitbltbuf.dpsm & 7) == 2 ? 16 : (t.bitbltbuf.dpsm == 19 || t.bitbltbuf.dpsm == 27) ? 8 : (t.bitbltbuf.dpsm == 0 || t.bitbltbuf.dpsm == 48) ? 32 : 4;
                if (!quiet && only >= 0 && n > limit - 12)
                    std::printf("%3d transfer dir%d dst=%x/%u/%02x src=%x/%02x %ux%u at %u,%u\n", n, t.direction, t.bitbltbuf.dbp, t.bitbltbuf.dbw, t.bitbltbuf.dpsm, t.bitbltbuf.sbp, t.bitbltbuf.spsm, t.trxreg.rrw, t.trxreg.rrh, t.trxpos.dsax, t.trxpos.dsay);
                const size_t total = t.trxreg.rrw * t.trxreg.rrh * bits / 8, cut = (r() % (total / 16 + 1)) * 16;
                both([&](GSRasterBackend &b)
                     {
                    b.TextureFlush();
                    b.BeginTransfer(t);
                    if (t.direction == 0)
                    {
                        if (cut) b.UploadImage(data.data(), cut);
                        if (total > cut) b.UploadImage(data.data() + cut, total - cut);
                    }
                    b.TextureFlush(); });
                continue;
            }
            GSPrimitiveBatch p{};
            auto &s = p.state; auto &c = s.context;
            p.vertexCount = 2;
            s.prim.type = GS_PRIM_SPRITE;
            const int area = r() % 4;
            c.frame.fbp = area * 64;
            c.frame.fbw = pick({2, 4, 5, 10});
            c.frame.psm = pick({0, 1, 2, 10});
            c.frame.fbmsk = r() % 3 ? 0 : r() % 2 ? 0xFF000000u : r();
            c.zbuf.zbp = ((area + 1) % 4) * 64;
            c.zbuf.psm = pick({48, 49, 50, 58});
            c.zbuf.zmask = r() % 2;
            c.scissor = {uint16_t(r() % 20), uint16_t(60 + r() % 60), uint16_t(r() % 20), uint16_t(60 + r() % 60)};
            c.xyoffset = {uint16_t(16 * (r() % 100)), uint16_t(16 * (r() % 100))};
            c.alpha = (r() & 0xFF) | uint64_t(r() & 0xFF) << 32;
            for (int k = 0; k < 8; k += 2) if ((c.alpha >> k & 3) == 3) c.alpha ^= 1ull << k;
            c.test = (r() & 0xFFFF) | 1u << 16 | pick({0, 1, 1, 1, 2, 2, 3}) << 17;
            if (r() % 2) c.test &= ~1ull;
            if (r() % 2) c.test &= ~(1ull << 14);
            c.fba = r() % 4 == 0;
            s.prim.abe = r() % 2;
            s.pabe = r() % 4 == 0;
            s.colclamp = 1;
            s.texa = {uint8_t(r()), (r() & 1) != 0, uint8_t(r())};
            const int x = r() % 100, y = r() % 100, w = 1 + r() % 90, h = 1 + r() % 90;
            auto &a = p.vertices[0], &b = p.vertices[1];
            a.x = x + c.xyoffset.ofx / 16; a.y = y + c.xyoffset.ofy / 16;
            b.x = a.x + w; b.y = a.y + h;
            b.z = (c.zbuf.psm & 7) == 0 ? double(r()) : (c.zbuf.psm & 7) == 1 ? double(r() & 0xFFFFFF) : double(r() & 0xFFFF);
            b.r = r(); b.g = r(); b.b = r(); b.a = r();
            s.textureWidth = s.textureHeight = 128;
            if (r() % 4)
            {
                s.prim.tme = s.prim.fst = true;
                auto &t = c.tex0;
                t.psm = pick({0, 1, 2, 10, 19, 20, 27, 36, 44, 48, 49, 50, 58});
                if (t.psm > 48) s.texa = {0, false, 0x80}; // the reference ignores TEXA for depth formats
                t.tbw = 2 * (1 + r() % 4);
                t.tbp0 = ((area + 2 + r() % 2) % 4) * 64 * 32 + r() % 600;
                t.tw = t.th = 7;
                t.tcc = r() & 1;
                t.tfx = r() & 3;
                t.cpsm = pick({0, 0, 2, 10});
                t.cbp = r() % 0x3F00;
                t.csa = r() % ((t.cpsm & 7) == 2 ? 32 : 16);
                t.cld = 1;
                c.clamp = uint64_t(r() & 15) | uint64_t(r() & 127) << 4 | uint64_t(r() & 127) << 14 | uint64_t(r() & 127) << 24 | uint64_t(r() & 127) << 34;
                a.u = 16 * (r() % 100); a.v = 16 * (r() % 100);
                b.u = a.u + 16 * w; b.v = a.v + 16 * h;
                both([&](GSRasterBackend &k) { k.TextureFlush(); if (t.psm == 19 || t.psm == 20 || t.psm == 27 || t.psm == 36 || t.psm == 44) k.LoadClut(t, {}); });
            }
            both([&](GSRasterBackend &k) { k.TextureFlush(); k.SubmitCached(p, true); k.TextureFlush(); });
            if (!quiet && only >= 0 && n > limit - 12)
                std::printf("%3d f=%x/%u/%02x msk=%08x z=%x/%02x/m%d tme%d tbp=%x/%u/%02x cbp=%x c=%02x test=%05llx %d,%d+%dx%d sc %d-%d,%d-%d uv %d,%d clamp %llx\n", n, c.frame.fbp, c.frame.fbw, c.frame.psm, c.frame.fbmsk, c.zbuf.zbp, c.zbuf.psm, c.zbuf.zmask, s.prim.tme, c.tex0.tbp0, c.tex0.tbw, c.tex0.psm, c.tex0.cbp, c.tex0.cpsm, (unsigned long long)c.test, x, y, w, h, c.scissor.x0, c.scissor.x1, c.scissor.y0, c.scissor.y1, a.u / 16, a.v / 16, (unsigned long long)c.clamp);
            if (std::getenv("FUZZ_STEP"))
            {
                std::vector<uint8_t> va, vb;
                cpu.SnapshotVram(va); metal->SnapshotVram(vb);
                if (va != vb)
                {
                    size_t i = 0; while (va[i] == vb[i]) ++i;
                    std::printf("seed %d draw %d: first difference at %zx (cpu %08x metal %08x) f=%x/%u/%02x z=%x/%02x/m%d tme%d t=%02x c=%02x tfx%d tcc%d clamp=%llx test=%05llx abe%d al=%llx msk=%08x pabe%d fba%llu\n", seed, n, i, *(uint32_t *)&va[i & ~3u], *(uint32_t *)&vb[i & ~3u],
                                c.frame.fbp, c.frame.fbw, c.frame.psm, c.zbuf.zbp, c.zbuf.psm, c.zbuf.zmask, s.prim.tme, c.tex0.psm, c.tex0.cpsm, c.tex0.tfx, c.tex0.tcc, (unsigned long long)c.clamp, (unsigned long long)c.test, s.prim.abe, (unsigned long long)c.alpha, c.frame.fbmsk, s.pabe, (unsigned long long)c.fba);
                    return 1;
                }
            }
        }
        std::vector<uint8_t> va, vb;
        cpu.SnapshotVram(va);
        metal->SnapshotVram(vb);
        size_t diff = 0;
        for (size_t i = 0; i < va.size(); ++i) diff += va[i] != vb[i];
        if (only >= 0)
        {
            if (!quiet && diff) { size_t i = 0; while (va[i] == vb[i]) ++i; std::printf("first at %zx block %zx: cpu %08x metal %08x start %08x\n", i, i >> 8, *(uint32_t *)&va[i & ~3u], *(uint32_t *)&vb[i & ~3u], *(uint32_t *)&start[i & ~3u]); }
            return diff != 0;
        }
        if (diff) { ++bad; if (bad < 6) std::printf("seed %d: %zu bytes differ\n", seed, diff); }
    }
    std::printf("fuzz: %d of %d random command lists differ\n", bad, seeds);
    metalBackendStats(*metal);
    return bad != 0;
}

int main(int argc, char **argv)
{
    if (argc < 2) return 1;
    if (std::string(argv[1]) == "fuzz") return fuzz(argc > 2 ? std::atoi(argv[2]) : 20);
    if (std::string(argv[1]) == "fuzz1" && argc > 2) // find the shortest failing prefix of one seed
    {
        for (int n = 1; n <= 150; ++n)
            if (fuzz(0, std::atoi(argv[2]), n, true)) { fuzz(0, std::atoi(argv[2]), n); return 1; }
        return 0;
    }
    gFile = readFile(argv[1]);
    const std::string mode = argc > 2 ? argv[2] : "both", out = argc > 3 ? argv[3] : "";
    const int loops = argc > 4 ? std::atoi(argv[4]) : 1;
    if (!out.empty()) mkdir(out.c_str(), 0755);
    if (mode == "stats")
    {
        GSCpuBackend b;
        std::map<std::string, int> st;
        replay(b, false, &st);
        for (auto &[k, n] : st) std::printf("%6d %s\n", n, k.c_str());
        return 0;
    }
    Result c, m;
    if (mode != "metal")
    {
        GSCpuBackend b;
        c = replay(b, true, nullptr);
        std::printf("cpu   %zu frames %.1f ms\n", c.frames.size(), c.ms);
    }
    if (mode != "cpu")
    {
        auto b = makeMetalBackend();
        if (!b) return 1;
        m = replay(*b, true, nullptr);
        std::printf("metal %zu frames %.1f ms (with readback of every frame)\n", m.frames.size(), m.ms);
        double best = 1e9;
        for (int i = 0; i < loops; ++i) best = std::min(best, replay(*b, false, nullptr).ms);
        std::printf("metal %.1f ms per pass, %.2f ms per vblank\n", best, best / std::max<size_t>(1, m.frames.size()));
        metalBackendStats(*b);
    }
    for (size_t i = 0; i < std::max(c.frames.size(), m.frames.size()); ++i)
    {
        char n[32];
        std::snprintf(n, sizeof n, "%02zu", i);
        if (!out.empty() && i < c.frames.size()) writePpm(out + "/cpu" + n + ".ppm", c.frames[i]);
        if (!out.empty() && i < m.frames.size()) writePpm(out + "/mtl" + n + ".ppm", m.frames[i]);
        if (i < c.frames.size() && i < m.frames.size())
        {
            const auto &a = c.frames[i], &b = m.frames[i];
            if (a.width != b.width || a.height != b.height || a.pixels.size() != b.pixels.size()) { std::printf("frame %zu: size differs\n", i); continue; }
            size_t over2 = 0, over16 = 0, alone = 0, n = 0; double sum = 0;
            for (uint32_t y = 0; y < a.height; ++y)
                for (uint32_t x = 0; x < a.width * 4; ++x)
                {
                    const int d = std::abs(a.pixels[y * 2560 + x] - b.pixels[y * 2560 + x]);
                    sum += d; ++n; over2 += d > 2; over16 += d > 16;
                    if (d <= 16) continue;
                    // Edges sit half a pixel apart in the two renderers: look for the same colour next door.
                    int best = d;
                    for (int dy = -1; dy <= 1; ++dy)
                        for (int dx = -4; dx <= 4; dx += 4)
                            if (int(y) + dy >= 0 && y + dy < a.height && int(x) + dx >= 0 && x + dx < a.width * 4)
                                best = std::min(best, std::abs(a.pixels[(y + dy) * 2560 + x + dx] - b.pixels[y * 2560 + x]));
                    alone += best > 16;
                }
            std::printf("frame %zu: mean diff %.3f, >2: %.2f%%, >16: %.2f%%, also against neighbours: %.3f%%\n", i, sum / n, 100.0 * over2 / n, 100.0 * over16 / n, 100.0 * alone / n);
        }
    }
    return 0;
}
