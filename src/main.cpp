#include "gs_metal.h"
// Avatar: The Legend of Aang - native macOS port. Launcher and debug monitor.
#include "gs_record.h"
#include "runtime/gs/gs_cpu_backend.h"
#include "ps2_runtime.h"
#include "runtime/ee_scheduler.h"
#include "fmod_native.h"
#include "bink_native.h"
#include "iop_native.h"
#include "app_mac.h"
#include "present.h"
#include "settings.h"
#include "vu_native.h"
#include <raylib.h>
#include <chrono>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <filesystem>
#include <string>
#include <thread>
#include <unordered_map>
#include <vector>

namespace fs = std::filesystem;

static const char *waitName(EeWaitReason r)
{
    static const char *n[] = {"none", "sleep", "sema", "evflag", "w4", "w5", "w6", "w7", "w8"};
    const int i = static_cast<int>(r);
    return i < 9 ? n[i] : "?";
}

// Return addresses found on a guest stack (words that follow a jal/jalr).
static void guestTrace(PS2Runtime &rt, uint32_t sp, int max)
{
    uint8_t *ram = rt.memory().getRDRAM();
    std::fprintf(stderr, "     bt:");
    for (uint32_t a = sp & ~7u, n = 0; n < 0x1800 && max && a < 0x1fffff8; a += 8, n += 8)
    {
        uint32_t v, w;
        std::memcpy(&v, ram + a, 4);
        if (v < 0x100008 || v >= 0x44b700 || (v & 3)) continue;
        std::memcpy(&w, ram + v - 8, 4);
        if ((w >> 26) == 3 || ((w >> 26) == 0 && (w & 63) == 9)) { std::fprintf(stderr, " %x", v); --max; }
    }
    std::fprintf(stderr, "\n");
}

static void dumpHardware(PS2Runtime &rt);
static void dumpState(PS2Runtime &rt)
{
    const auto s = rt.eeScheduler().snapshot();
    std::fprintf(stderr, "[mon] cycle=%llu run=%d\n", (unsigned long long)s.eeCycle, s.runningThreadId);
    for (const auto &t : s.threads)
        std::fprintf(stderr, "  thr %d pc=%06x ra=%06x sp=%07x entry=%06x prio=%d st=%d wait=%s/%d inv=%u\n", t.id, t.pc, t.ra, t.sp,
                     t.entry, t.currentPriority, (int)t.status, waitName(t.waitReason), t.waitId, t.invocationDepth), guestTrace(rt, t.sp, 14);
    for (const auto &m : s.semaphores)
        if (m.waiters)
            std::fprintf(stderr, "  sema %d count=%d waiters=%u\n", m.id, m.count, m.waiters);
    dumpHardware(rt);
}

static void dumpHardware(PS2Runtime &rt)
{
    PS2Memory &m = rt.memory();
    auto io = [&](uint32_t a) { return m.readIORegister(a); };
    for (uint32_t ch : {0x10009000u, 0x1000a000u})
        std::fprintf(stderr, "  dma %08x chcr=%x madr=%x qwc=%x tadr=%x\n", ch, io(ch), io(ch + 0x10), io(ch + 0x20), io(ch + 0x30));
    std::fprintf(stderr, "  dstat=%x vif1 stat=%x code=%08x err=%x imr=%llx backlog=%u events=%x %s\n", io(0x1000e010), m.vif1_regs.stat, m.vif1_regs.code,
                 m.vif1_regs.err, (unsigned long long)m.gs().imr, (unsigned)g_gsIrqState.signalBacklog.load(), (unsigned)g_gsIrqState.events.load(), m.vif1DebugState().c_str());
}

static void dumpFrame(PS2Runtime &rt, const std::string &path)
{
    std::vector<uint8_t> px;
    uint32_t w = 0, h = 0;
    if (!rt.gs().copyLatchedHostPresentationFrame(px, w, h, nullptr, nullptr, nullptr) || !w || !h)
        return;
    const size_t stride = px.size() / 4 / h >= 640 ? 640 : w;
    if (FILE *f = std::fopen(path.c_str(), "wb"))
    {
        std::fprintf(f, "P6\n%u %u\n255\n", w, h);
        for (uint32_t y = 0; y < h; ++y)
            for (uint32_t x = 0; x < w; ++x)
                std::fwrite(&px[(y * stride + x) * 4], 1, 3, f);
        std::fclose(f);
    }
}

void applyAvatarOverrides(PS2Runtime &rt);
namespace ps2_stubs
{
void setPadOverrideState(uint16_t buttons, uint8_t lx, uint8_t ly, uint8_t rx, uint8_t ry);
void clearPadOverrideState();
}

// "6:key75" presses a keyboard key (raylib number) instead.
// AVATAR_INPUT="6:x 9:down,start 12:lup/3" presses buttons at the given second (optional /duration).
static PS2Runtime *gRuntime;
// Waits until the console has run for so many seconds (50 vblanks each).
static void waitGuest(double seconds)
{
    while (gRuntime->memory().gs().vsyncTick.load(std::memory_order_relaxed) < seconds * 50) std::this_thread::sleep_for(std::chrono::milliseconds(2));
}
static void playInput(std::string script)
{
    static const struct { const char *n; uint16_t m; } names[] = {
        {"select", 1}, {"l3", 2}, {"r3", 4}, {"start", 8}, {"up", 16}, {"right", 32}, {"down", 64}, {"left", 128}, {"l2", 256},
        {"r2", 512}, {"l1", 1024}, {"r1", 2048}, {"tri", 4096}, {"o", 8192}, {"x", 16384}, {"sq", 32768}};
    std::thread([script]
                {
        size_t p = 0;
        while (p < script.size())
        {
            size_t e = script.find(' ', p);
            if (e == std::string::npos) e = script.size();
            std::string item = script.substr(p, e - p);
            p = e + 1;
            const size_t colon = item.find(':'), slash = item.find('/');
            if (colon == std::string::npos) continue;
            const double at = std::atof(item.c_str()), hold = slash == std::string::npos ? 0.12 : std::atof(item.c_str() + slash + 1);
            if (const size_t key = item.find(":key"); key != std::string::npos)
            {
                AutomationEvent e{};
                e.params[0] = std::atoi(item.c_str() + key + 4);
                waitGuest(at);
                std::fprintf(stderr, "[input] %s\n", item.c_str());
                ps2_stubs::clearPadOverrideState();
                e.type = 2; // raylib INPUT_KEY_DOWN
                PlayAutomationEvent(e);
                waitGuest(at + hold);
                e.type = 1; // INPUT_KEY_UP
                PlayAutomationEvent(e);
                continue;
            }
            if (const size_t command = item.find(":cmd"); command != std::string::npos) // "9:cmdp/3" presses ⌘P, and again after 3 real seconds
            {
                for (int n = 0; n < 2; ++n)
                {
                    n ? std::this_thread::sleep_for(std::chrono::duration<double>(hold)) : waitGuest(at);
                    std::fprintf(stderr, "[input] %s at vblank %llu\n", item.c_str(), (unsigned long long)gRuntime->memory().gs().vsyncTick.load());
                    pressCommandKey(item[command + 4]);
                }
                continue;
            }
            uint16_t b = 0xffff;
            uint8_t lx = 128, ly = 128;
            std::string keys = item.substr(colon + 1, slash == std::string::npos ? slash : slash - colon - 1) + ",";
            for (size_t k = 0, c; (c = keys.find(',', k)) != std::string::npos; k = c + 1)
            {
                const std::string key = keys.substr(k, c - k);
                for (auto &n : names) if (key == n.n) b &= ~n.m;
                if (key == "lup") ly = 0;
                if (key == "ldown") ly = 255;
                if (key == "lleft") lx = 0;
                if (key == "lright") lx = 255;
            }
            waitGuest(at);
            std::fprintf(stderr, "[input] %s\n", item.c_str());
            ps2_stubs::setPadOverrideState(b, lx, ly, 128, 128);
            waitGuest(std::max(at, gRuntime->memory().gs().vsyncTick.load() / 50.0) + hold);
            ps2_stubs::setPadOverrideState(0xffff, 128, 128, 128, 128);
        } }).detach();
}

// AVATAR_TRACE="361070,2965b0" logs each entry into those guest functions, with arguments and return value.
static std::unordered_map<uint32_t, PS2Runtime::RecompiledFunction> gTraced;
static void traced(uint8_t *ram, R5900Context *c, PS2Runtime *rt)
{
    const uint32_t pc = c->pc;
    auto reg = [&](int i) { return static_cast<uint32_t>(_mm_extract_epi32(c->r[i], 0)); };
    const uint32_t ra = reg(31);
    std::fprintf(stderr, "[trace] %x(%x, %x, %x, %x) from %x", pc, reg(4), reg(5), reg(6), reg(7), ra);
    if (reg(4) >= 0x100000 && reg(4) < 0x2000000 && ram[reg(4)] >= 32 && ram[reg(4)] < 127)
        std::fprintf(stderr, " \"%.40s\"", reinterpret_cast<char *>(ram + reg(4)));
    std::fputc('\n', stderr);
    gTraced[pc](ram, c, rt);
    if (c->pc == ra) std::fprintf(stderr, "[trace]   %x -> %x\n", pc, reg(2));
}
static void installTrace(PS2Runtime &rt, const char *list)
{
    for (char *end; *list; list = *end ? end + 1 : end)
    {
        const uint32_t a = static_cast<uint32_t>(std::strtoul(list, &end, 16));
        if (end == list) break;
        gTraced[a] = rt.lookupFunction(a);
        rt.replaceFunction(a, traced);
    }
}

// AVATAR_GSREC="file:first:last" records the drawing commands between two vblanks for tools/gsreplay.
static std::unique_ptr<GSRasterBackend> makeBackend()
{
    std::unique_ptr<GSRasterBackend> backend;
    if (!std::getenv("AVATAR_CPU_GS")) backend = makeMetalBackend();
    if (!backend)
    {
        auto cpu = std::make_unique<GSCpuBackend>();
        cpu->SetAsync(true);
        backend = std::move(cpu);
    }
    if (const char *rec = std::getenv("AVATAR_GSREC"))
    {
        char path[512];
        unsigned long long first = 0, last = ~0ull;
        if (std::sscanf(rec, "%511[^:]:%llu:%llu", path, &first, &last) >= 1)
            backend = makeRecorder(std::move(backend), path, first, last);
    }
    return backend;
}

// Memory cards and game files are in ~/Library/Application Support (AVATAR_SAVES=dir, AVATAR_FILES=dir: elsewhere, for tests).
static fs::path userFolder()
{
    const char *const home = std::getenv("HOME");
    return fs::path(home ? home : ".") / "Library/Application Support/Avatar The Legend of Aang";
}

// The files copied from the disc at the first start; development builds also use ./gamedata.
static fs::path gameFolder()
{
    const char *const dir = std::getenv("AVATAR_FILES");
    return dir ? fs::path(dir) : userFolder() / "Game Files";
}
static fs::path findGame()
{
    std::error_code ec;
    const fs::path program = "SLES_541.88", installed = gameFolder() / program, local = fs::path("gamedata") / program;
    if (std::getenv("AVATAR_INSTALL") || std::getenv("AVATAR_SETUPSHOT")) return {};
    if (fs::exists(installed, ec)) return installed;
    return !std::getenv("AVATAR_FILES") && fs::exists(local, ec) ? local : fs::path();
}

static std::string gSaveFolder;
const char *avatarSaveFolder(void) { return gSaveFolder.c_str(); }
static void useSaveFolder()
{
    const char *const dir = std::getenv("AVATAR_SAVES");
    const fs::path saves = dir ? fs::path(dir) : userFolder();
    gSaveFolder = saves.string();
    std::error_code ec;
    fs::create_directories(saves / "mc0", ec);
    fs::create_directories(saves / "mc1", ec);
    if (ec) std::fprintf(stderr, "cannot create %s: %s\n", saves.c_str(), ec.message().c_str());
    PS2Runtime::IoPaths paths = PS2Runtime::getIoPaths();
    paths.mcRoot = saves / "mc0";
    PS2Runtime::setIoPaths(paths);
}

int main(int argc, char *argv[])
{
    g_gsBackendFactory = makeBackend;
    if (!std::getenv("AVATAR_IOP")) g_nativeIopRpc = nativeIopRpc; // AVATAR_IOP=1 runs the original modules instead
    const fs::path elf = argc > 1 && argv[1][0] != '-' ? fs::path(argv[1]) : findGame();
    if (elf.empty()) avatarSetup(gameFolder().c_str()); // does not return
    PS2Runtime runtime;
    gRuntime = &runtime;
    if (!runtime.initialize("Avatar: The Legend of Aang") || !runtime.loadELF(elf.string()))
        return 1;
    useAppIcon((elf.parent_path() / "icon.png").string());
    useSaveFolder();
    if (!startPresenter(runtime)) return 1;
    avatarSettingsStart();
    // AVATAR_SETTINGSHOT=dir draws the settings pages into pictures and quits (test).
    if (const char *dir = std::getenv("AVATAR_SETTINGSHOT"))
    {
        avatarSettingsSnapshot(dir);
        return 0;
    }
    applyAvatarOverrides(runtime);
    setIopFileRoot(elf.parent_path().string());
    installNativeFmod(runtime, elf.parent_path().string());
    installNativeVu();
    installNativeBink(runtime, elf.parent_path().string());
    // AVATAR_MON=seconds prints guest thread state; AVATAR_SHOTS=dir also saves the displayed frame.
    if (const char *mon = std::getenv("AVATAR_MON"))
    {
        const double every = std::atof(mon);
        const char *shots = std::getenv("AVATAR_SHOTS");
        std::thread([&runtime, every, shots]
                    {
            for (int n = 0;; ++n)
            {
                waitGuest(every * (n + 1));
                if (runtime.isStopRequested()) return;
                dumpState(runtime);
                if (shots)
                {
                    char name[32];
                    std::snprintf(name, sizeof name, "/f%03d.ppm", n);
                    dumpFrame(runtime, std::string(shots) + name);
                }
            } }).detach();
    }
    if (const char *t = std::getenv("AVATAR_TRACE"))
        installTrace(runtime, t);
    if (const char *in = std::getenv("AVATAR_INPUT"))
        playInput(in);
    // AVATAR_WINSHOT="file.png:second ..." saves what the (hidden) window shows at those moments.
    if (const char *shots = std::getenv("AVATAR_WINSHOT"))
        std::thread([list = std::string(shots) + " "]
                    {
            for (size_t p = 0, e; (e = list.find(' ', p)) != std::string::npos; p = e + 1)
            {
                const std::string item = list.substr(p, e - p);
                const size_t colon = item.rfind(':');
                if (colon == std::string::npos) continue;
                waitGuest(std::atof(item.c_str() + colon + 1));
                savePresentedPicture(item.substr(0, colon));
            } }).detach();
    runtime.run();
    std::fflush(nullptr);
    std::_Exit(0);
}
