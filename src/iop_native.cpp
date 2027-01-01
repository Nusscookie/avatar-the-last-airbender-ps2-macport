// Native version of the game's own I/O processor module (IOP_RPC.IRX, server 0x8675309): it opens
// game files and reads sectors into memory in the background. The other modules the game loads
// (pad, memory card, sound) are replaced at library level, so no I/O processor code runs at all.
#include "iop_native.h"
#include "guest.h"
#include <algorithm>
#include <cstdio>
#include <string>
#include <vector>

namespace
{
constexpr uint32_t kServer = 0x8675309, kSector = 2048;
enum : uint32_t { Hello = 0x00, Version = 0x01, Init = 0x40, Open = 0x41, Read = 0x42, Poll = 0x43, Release = 0x44, Wait = 0x45,
                  Size = 0x46, Suspend = 0x47, Resume = 0x48 };
struct File { std::string name; FILE *f; uint32_t size; };
struct Request { bool used = false; uint32_t bytes = 0; };
std::string gRoot;
std::vector<File> gFiles;
Request gRequests[32];
bool gSuspended = false;

int32_t openFile(std::string name)
{
    if (const size_t colon = name.find(':'); colon != std::string::npos) name.erase(0, colon + 1);
    if (const size_t semi = name.find(';'); semi != std::string::npos) name.erase(semi);
    for (char &ch : name) ch = ch == '\\' ? '/' : static_cast<char>(std::toupper(static_cast<unsigned char>(ch)));
    for (size_t i = 0; i < gFiles.size(); ++i)
        if (gFiles[i].name == name) return static_cast<int32_t>(i);
    FILE *f = std::fopen((gRoot + "/" + name).c_str(), "rb");
    if (!f)
    {
        std::fprintf(stderr, "[file] missing: %s\n", name.c_str());
        return -1;
    }
    std::fseek(f, 0, SEEK_END);
    gFiles.push_back({name, f, static_cast<uint32_t>(std::ftell(f))});
    return static_cast<int32_t>(gFiles.size() - 1);
}

// Sectors [first, first + count) without `skipFront` bytes at the start and `skipBack` at the end.
int32_t readFile(uint8_t *ram, int32_t file, int32_t first, int32_t count, uint32_t skipFront, uint32_t skipBack, uint32_t dest, uint8_t target)
{
    Request *const r = std::find_if(std::begin(gRequests), std::end(gRequests), [](const Request &q) { return !q.used; });
    if (r == std::end(gRequests)) return -2;
    if (file < 0 || static_cast<size_t>(file) >= gFiles.size()) return -3;
    const File &f = gFiles[file];
    const int32_t sectors = static_cast<int32_t>((f.size + kSector - 1) / kSector);
    if (first < 0 || first >= sectors) return -4;
    if (first + count > sectors) { count = sectors - first; skipBack = 0; }
    const uint32_t whole = static_cast<uint32_t>(std::max(count, 0)) * kSector, skip = skipFront + skipBack;
    const uint32_t bytes = whole > skip ? whole - skip : 0;
    if (target != 0) std::fprintf(stderr, "[file] read into I/O memory is not supported (%s)\n", f.name.c_str());
    else if (bytes && (dest & 0x1ffffffu) + bytes <= 0x2000000u)
    {
        uint8_t *const to = gp(ram, dest);
        std::fseek(f.f, static_cast<long>(first) * kSector + skipFront, SEEK_SET);
        const size_t got = std::fread(to, 1, bytes, f.f);
        std::memset(to + got, 0, bytes - got); // the disc pads the last sector with zeros
    }
    *r = {true, bytes};
    return static_cast<int32_t>(r - gRequests);
}

Request *request(int32_t h) { return h >= 0 && h < 32 && gRequests[h].used ? &gRequests[h] : nullptr; }
} // namespace

bool nativeIopRpc(uint8_t *ram, uint32_t server, uint32_t function, uint32_t send, uint32_t receive, uint32_t receiveSize)
{
    if (server != kServer) return false;
    if (!send || !receive || receiveSize < 8) return true;
    const auto arg = [&](int i) { return rd<uint32_t>(ram, send + i * 4); };
    const int32_t a0 = static_cast<int32_t>(arg(0));
    Request *const r = request(a0);
    int32_t result = 0;
    switch (function)
    {
    case Hello: case Init: result = 1; break;
    case Version: result = 0x10000; break;
    case Open: result = openFile(reinterpret_cast<const char *>(gp(ram, send))); break;
    case Read: result = readFile(ram, a0, static_cast<int32_t>(arg(1)), static_cast<int32_t>(arg(2)), arg(3), arg(4), arg(5), rd<uint8_t>(ram, send + 24)); break;
    case Poll: // 1 = finished, 0 = busy, -1 = unknown request; then the number of bytes read
        result = r ? 1 : -1;
        wr<int32_t>(ram, receive + 4, r ? static_cast<int32_t>(r->bytes) : -1);
        break;
    case Release: case Wait: // reads finish at once, so waiting only has to free the request
        result = r != nullptr;
        if (r) r->used = false;
        break;
    case Size: result = a0 >= 0 && static_cast<size_t>(a0) < gFiles.size() ? static_cast<int32_t>(gFiles[a0].size) : 0; break;
    case Suspend: result = !gSuspended; gSuspended = true; break;
    case Resume: result = gSuspended; gSuspended = false; break;
    default: std::fprintf(stderr, "[file] unknown call %x\n", function);
    }
    wr<int32_t>(ram, receive, result);
    return true;
}

void setIopFileRoot(const std::string &dataRoot) { gRoot = dataRoot; }

