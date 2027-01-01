// Metal shader for the PS2 GS pixel pipeline. Colour, depth and textures all live in one buffer holding GS local
// memory in its original layout; raster order groups give overlapping triangles the GS drawing order.
#pragma once
static const char *const kGsShader = R"MSL(
#include <metal_stdlib>
using namespace metal;

struct Vertex { float x, y; uint z; uint rgba; float s, t, q; float fog; };
struct Prim { Vertex v[3]; uint state; uint kind; uint pad0, pad1; }; // kind: 0 triangle, 1/2 halves of a sprite
struct State
{
    uint fbp, fbw, fpsm, fbmsk;
    uint zbp, zpsm, zmask, ztst;
    uint tme, fst, iip, tpsm;
    uint tcc, tfx, tw, th;
    uint wmu, wmv, minu, maxu;
    uint minv, maxv, atst, aref;
    uint afail, date, datm, abe;
    uint ba, bb, bc, bd;
    uint fix, pabe, fba, colclamp;
    uint dthe, fge, fogcol, ta0;
    uint ta1, aem, clut, snapshot;
    uint lcm, mxl, mmag, mmin;
    int l, k; uint fgkeep, pad;
    int4 dimx[4];
    uint tbp[8];
    uint tbw[8];
};

struct VOut { float4 pos [[position]]; uint prim [[flat]]; };

vertex VOut gs_vertex(uint vid [[vertex_id]], const device Prim *prims [[buffer(0)]])
{
    VOut o;
    const uint p = vid / 3, c = vid % 3;
    const device Prim &pr = prims[p];
    float2 at;
    if (pr.kind == 0)
        at = float2(pr.v[c].x, pr.v[c].y) + 0.5; // the GS samples at whole coordinates, Metal at pixel centres
    else
    {
        const float2 a = ceil(float2(pr.v[0].x, pr.v[0].y)), b = ceil(float2(pr.v[1].x, pr.v[1].y));
        const bool second = pr.kind == 2;
        const bool right = second ? c != 0 : c == 1;
        const bool low = second ? c != 1 : c == 2;
        at = float2(right ? max(a.x, b.x) : min(a.x, b.x), low ? max(a.y, b.y) : min(a.y, b.y));
    }
    o.pos = float4(at.x / 1024.0 - 1.0, 1.0 - at.y / 1024.0, 0.0, 1.0);
    o.prim = p;
    return o;
}

constant uchar kCol8[256] = {@T8@};
constant ushort kCol4[512] = {@T4@};

// Interleaves block coordinates as the GS does for 32-bit, 16-bit and 16S pages.
inline uint block32(uint x, uint y) { return (x & 1) | (y & 1) << 1 | (x & 2) << 1 | (y & 2) << 2 | (x & 4) << 2; }
inline uint block16(uint x, uint y) { return (y & 1) | (x & 1) << 1 | (y & 2) << 1 | (x & 2) << 2 | (y & 4) << 2; }
inline uint block16s(uint x, uint y) { return (y & 1) | (x & 1) << 1 | (y & 4) | (y & 2) << 2 | (x & 2) << 3; }

inline uint fullword32(uint bp, uint bw, uint x, uint y, uint flip)
{
    const uint page = (y >> 5) * bw + (x >> 6);
    const uint block = bp + page * 32 + (block32((x >> 3) & 7, (y >> 3) & 3) ^ flip);
    const uint col = (x & 1) | (y & 1) << 1 | (x & 6) << 1 | (y & 6) << 3;
    return (block * 64 + col) & 0xFFFFF;
}
inline uint halfword16(uint bp, uint bw, uint x, uint y, bool s, uint flip)
{
    const uint page = (y >> 6) * bw + (x >> 6);
    const uint bx = (x >> 4) & 3, by = (y >> 3) & 7;
    const uint block = bp + page * 32 + ((s ? block16s(bx, by) : block16(bx, by)) ^ flip);
    const uint col = ((x >> 3) & 1) | (x & 1) << 1 | (y & 1) << 2 | (x & 6) << 2 | (y & 6) << 4;
    return (block * 128 + col) & 0x1FFFFF;
}
inline uint byte8(uint bp, uint bw, uint x, uint y)
{
    const uint page = (y >> 6) * (bw >> 1) + (x >> 7);
    const uint block = bp + page * 32 + block32((x >> 4) & 7, (y >> 4) & 3);
    return (block * 256 + kCol8[(y & 15) * 16 + (x & 15)]) & 0x3FFFFF;
}
inline uint nibble4(uint bp, uint bw, uint x, uint y)
{
    const uint page = (y >> 7) * (bw >> 1) + (x >> 7);
    const uint block = bp + page * 32 + block16((x >> 5) & 3, (y >> 4) & 7);
    return (block * 512 + kCol4[(y & 15) * 32 + (x & 31)]) & 0x7FFFFF;
}
inline bool is16(uint psm) { return (psm & 7) == 2; }
inline uint pixelAddress(uint psm, uint bp, uint bw, uint x, uint y)
{
    const uint flip = (psm & 0x30) == 0x30 ? 24 : 0;
    return is16(psm) ? halfword16(bp, bw, x, y, (psm & 8) != 0, flip) : fullword32(bp, bw, x, y, flip);
}
inline uint expand16(uint c) { return (c & 0x1F) << 3 | (c & 0x3E0) << 6 | (c & 0x7C00) << 9 | (c & 0x8000) << 16; }

// Returns the texel as RGBA8888 (alpha 0x80 = 1.0).
inline uint fetchTexel(const device uint *mem, const device uint *clut, const device State &s, uint level, uint x, uint y)
{
    const uint bp = s.tbp[level], bw = s.tbw[level];
    switch (s.tpsm)
    {
    case 0x13: { const uint a = byte8(bp, bw, x, y); return clut[s.clut + ((mem[a >> 2] >> ((a & 3) * 8)) & 0xFF)]; }
    case 0x14: { const uint a = nibble4(bp, bw, x, y); return clut[s.clut + ((mem[a >> 3] >> ((a & 7) * 4)) & 0xF)]; }
    case 0x1B: return clut[s.clut + (mem[fullword32(bp, bw, x, y, 0)] >> 24)];
    case 0x24: return clut[s.clut + ((mem[fullword32(bp, bw, x, y, 0)] >> 24) & 0xF)];
    case 0x2C: return clut[s.clut + (mem[fullword32(bp, bw, x, y, 0)] >> 28)];
    default: break;
    }
    const uint a = pixelAddress(s.tpsm, bp, bw, x, y);
    if (is16(s.tpsm))
    {
        const uint c = expand16((mem[a >> 1] >> ((a & 1) * 16)) & 0xFFFF);
        const uint rgb = c & 0xFFFFFF;
        const uint alpha = (c >> 31) ? s.ta1 : (s.aem && rgb == 0) ? 0 : s.ta0;
        return rgb | alpha << 24;
    }
    const uint c = mem[a];
    if ((s.tpsm & 7) == 1)
    {
        const uint rgb = c & 0xFFFFFF;
        return rgb | ((s.aem && rgb == 0) ? 0 : s.ta0) << 24;
    }
    return c;
}
inline uint wrapCoord(int c, int size, uint mode, uint mn, uint mx)
{
    switch (mode)
    {
    case 0: return uint(c) & uint(size - 1);
    case 1: return uint(clamp(c, 0, size - 1));
    case 2: return uint(min(max(c, int(mn)), int(mx)));
    default: return (uint(c) & mn) | mx;
    }
}
inline int4 unpack(uint c) { return int4(c & 0xFF, (c >> 8) & 0xFF, (c >> 16) & 0xFF, c >> 24); }

// uv in texels of level 0 with 4 fraction bits.
inline int4 sampleLevel(const device uint *mem, const device uint *clut, const device State &s, int2 uv, uint level, bool linear)
{
    const int w = max(1, int(1u << s.tw) >> level), h = max(1, int(1u << s.th) >> level);
    const uint mnu = s.minu >> level, mxu = s.maxu >> level, mnv = s.minv >> level, mxv = s.maxv >> level;
    uv >>= int(level);
    if (!linear)
    {
        const int2 c = uv >> 4;
        return unpack(fetchTexel(mem, clut, s, level, wrapCoord(c.x, w, s.wmu, mnu, mxu), wrapCoord(c.y, h, s.wmv, mnv, mxv)));
    }
    uv -= 8;
    const int2 c = uv >> 4, f = uv & 15;
    const uint x0 = wrapCoord(c.x, w, s.wmu, mnu, mxu), x1 = wrapCoord(c.x + 1, w, s.wmu, mnu, mxu);
    const uint y0 = wrapCoord(c.y, h, s.wmv, mnv, mxv), y1 = wrapCoord(c.y + 1, h, s.wmv, mnv, mxv);
    const int4 c00 = unpack(fetchTexel(mem, clut, s, level, x0, y0)), c10 = unpack(fetchTexel(mem, clut, s, level, x1, y0));
    const int4 c01 = unpack(fetchTexel(mem, clut, s, level, x0, y1)), c11 = unpack(fetchTexel(mem, clut, s, level, x1, y1));
    const int4 top = c00 + ((c10 - c00) * f.x >> 4), low = c01 + ((c11 - c01) * f.x >> 4);
    return top + ((low - top) * f.y >> 4);
}

inline int4 sampleTexture(const device uint *mem, const device uint *clut, const device State &s, float2 st, float q)
{
    // st is already in texels
    const int2 uv = int2(floor(clamp(st * 16.0, -1.0e8, 1.0e8)));
    if (s.mmag == (s.mmin == 1 || s.mmin >= 4 ? 1u : 0u) && (s.mxl == 0 || s.mmin < 2))
        return sampleLevel(mem, clut, s, uv, 0, s.mmag != 0);
    const float lod = (s.lcm ? 0.0 : -log2(max(abs(q), 1.0e-30)) * float(1 << s.l)) + float(s.k) / 16.0;
    if (lod <= 0.0)
        return sampleLevel(mem, clut, s, uv, 0, s.mmag != 0);
    const bool linear = s.mmin == 1 || s.mmin >= 4;
    if (s.mmin < 2 || s.mxl == 0)
        return sampleLevel(mem, clut, s, uv, 0, linear);
    if ((s.mmin & 1) == 0)
        return sampleLevel(mem, clut, s, uv, min(uint(lod + 0.5), s.mxl), linear);
    const float held = min(lod, float(s.mxl));
    const uint level = uint(held);
    const int f = int((held - float(level)) * 256.0);
    const int4 a = sampleLevel(mem, clut, s, uv, level, linear);
    if (f == 0) return a;
    return a + ((sampleLevel(mem, clut, s, uv, level + 1, linear) - a) * f >> 8);
}

inline bool alphaPasses(uint atst, int a, int ref)
{
    switch (atst)
    {
    case 0: return false;
    case 1: return true;
    case 2: return a < ref;
    case 3: return a <= ref;
    case 4: return a == ref;
    case 5: return a >= ref;
    case 6: return a > ref;
    default: return a != ref;
    }
}
inline int3 pick(uint sel, int3 cs, int3 cd) { return sel == 0 ? cs : sel == 1 ? cd : int3(0); }

fragment void gs_fragment(VOut in [[stage_in]],
                          const device Prim *prims [[buffer(0)]],
                          const device State *states [[buffer(1)]],
                          const device uint *clut [[buffer(2)]],
                          const device uint *texmem [[buffer(3)]],
                          const device uint *snapshot [[buffer(4)]],
                          device uint *vram [[buffer(5), raster_order_group(0)]])
{
    const device Prim &p = prims[in.prim];
    const device State &s = states[p.state];
    const uint2 at = uint2(in.pos.xy);
    const float2 pos = float2(at);
    const float2 d = pos - float2(p.v[0].x, p.v[0].y);

    int4 color;
    uint z;
    int fog;
    float2 st = 0;
    float q = 1;
    if (p.kind == 0)
    {
        const float2 e1 = float2(p.v[1].x, p.v[1].y) - float2(p.v[0].x, p.v[0].y);
        const float2 e2 = float2(p.v[2].x, p.v[2].y) - float2(p.v[0].x, p.v[0].y);
        const float area = e1.x * e2.y - e1.y * e2.x;
        const float w1 = (d.x * e2.y - d.y * e2.x) / area;
        const float w2 = (e1.x * d.y - e1.y * d.x) / area;
        color = unpack(p.v[2].rgba);
        if (s.iip)
        {
            const float4 c0 = float4(unpack(p.v[0].rgba));
            const float4 c = c0 + (float4(unpack(p.v[1].rgba)) - c0) * w1 + (float4(color) - c0) * w2;
            color = clamp(int4(floor(c + 1.0 / 256.0)), 0, 255);
        }
        // Differences stay small, so the sum keeps all the depth bits that matter.
        const float dz = float(int(p.v[1].z - p.v[0].z)) * w1 + float(int(p.v[2].z - p.v[0].z)) * w2;
        z = p.v[0].z + uint(int(floor(dz + 0.5)));
        fog = clamp(int(p.v[0].fog + (p.v[1].fog - p.v[0].fog) * w1 + (p.v[2].fog - p.v[0].fog) * w2), 0, 255);
        st = float2(p.v[0].s, p.v[0].t) + float2(p.v[1].s - p.v[0].s, p.v[1].t - p.v[0].t) * w1 + float2(p.v[2].s - p.v[0].s, p.v[2].t - p.v[0].t) * w2;
        q = p.v[0].q + (p.v[1].q - p.v[0].q) * w1 + (p.v[2].q - p.v[0].q) * w2;
    }
    else
    {
        color = unpack(p.v[1].rgba);
        z = p.v[1].z;
        fog = int(p.v[1].fog);
        q = p.v[1].q;
        const float2 size = float2(p.v[1].x, p.v[1].y) - float2(p.v[0].x, p.v[0].y);
        st = float2(p.v[0].s, p.v[0].t) + float2(p.v[1].s - p.v[0].s, p.v[1].t - p.v[0].t) * (d / size);
    }

    if (s.tme)
    {
        if (!s.fst)
            st = st / (abs(q) > 1.0e-30 ? q : 1.0) * float2(1u << s.tw, 1u << s.th);
        else
            st += 1.0 / 1024.0; // rounding in the division above must not fall below a texel edge
        const int4 t = sampleTexture(s.snapshot ? snapshot : texmem, clut, s, st, s.fst ? 1.0 : q);
        const int va = color.a;
        switch (s.tfx)
        {
        case 0:
            color.rgb = min(t.rgb * color.rgb >> 7, 255);
            if (s.tcc) color.a = min(t.a * va >> 7, 255);
            break;
        case 1:
            color.rgb = t.rgb;
            if (s.tcc) color.a = t.a;
            break;
        default:
            color.rgb = min((t.rgb * color.rgb >> 7) + va, 255);
            if (s.tcc) color.a = s.tfx == 2 ? min(t.a + va, 255) : t.a;
            break;
        }
    }
    if (s.fge)
        color.rgb = (color.rgb * fog + unpack(s.fogcol).rgb * (255 - fog)) >> 8;

    bool writeRgb = true, writeAlpha = true, writeZ = s.zmask == 0;
    if (!alphaPasses(s.atst, color.a, int(s.aref)))
    {
        if (s.afail == 0) return;
        if (s.afail == 1) writeZ = false;
        if (s.afail == 2) writeRgb = writeAlpha = false;
        if (s.afail == 3) { writeZ = false; writeAlpha = (s.fpsm & 7) != 0; }
    }

    // Everything from here on touches colour and depth and runs in drawing order.
    device ushort *vram16 = reinterpret_cast<device ushort *>(vram);
    if (s.ztst == 0) return;
    const uint za = pixelAddress(s.zpsm, s.zbp, s.fbw, at.x, at.y);
    const bool z16 = is16(s.zpsm), z24 = (s.zpsm & 7) == 1;
    z = min(z, z16 ? 0xFFFFu : z24 ? 0xFFFFFFu : 0xFFFFFFFFu);
    uint oldZ = 0;
    if (s.ztst > 1 || (writeZ && z24))
    {
        oldZ = z16 ? uint(vram16[za]) : vram[za];
        const uint have = z24 ? oldZ & 0xFFFFFF : oldZ;
        if (s.ztst == 2 ? z < have : s.ztst == 3 ? z <= have : false) return;
    }
    const uint fa = pixelAddress(s.fpsm, s.fbp, s.fbw, at.x, at.y);
    const bool f16 = is16(s.fpsm), f24 = (s.fpsm & 7) == 1;
    const bool writesColor = writeRgb || writeAlpha;
    uint old = 0;
    if (s.date || (writesColor && (s.abe || s.fbmsk || f24 || !writeAlpha)))
    {
        old = f16 ? expand16(vram16[fa]) : vram[fa];
        if (s.date && !f24 && (old >> 31) != s.datm) return;
    }
    if (writesColor)
    {
        const int4 dst = f24 ? int4(unpack(old).rgb, 128) : unpack(old);
        if (s.abe && !(s.pabe && color.a < 128))
        {
            const int c = s.bc == 0 ? color.a : s.bc == 1 ? dst.a : int(s.fix);
            color.rgb = ((pick(s.ba, color.rgb, dst.rgb) - pick(s.bb, color.rgb, dst.rgb)) * c >> 7) + pick(s.bd, color.rgb, dst.rgb);
        }
        if (s.dthe && f16)
            color.rgb += s.dimx[at.y & 3][at.x & 3];
        color.rgb = s.colclamp ? clamp(color.rgb, 0, 255) : color.rgb & 255;
        uint out = uint(color.r) | uint(color.g) << 8 | uint(color.b) << 16 | uint(color.a) << 24;
        if (s.fba) out |= 0x80000000;
        uint keep = s.fbmsk;
        if (!writeAlpha) keep |= 0xFF000000;
        if (f24) keep |= 0xFF000000;
        out = (out & ~keep) | (old & keep);
        if (f16)
            vram16[fa] = ushort((out >> 3 & 0x1F) | (out >> 6 & 0x3E0) | (out >> 9 & 0x7C00) | (out >> 16 & 0x8000));
        else
            vram[fa] = out;
    }
    if (writeZ)
    {
        if (z16) vram16[za] = ushort(z);
        else vram[za] = z24 ? (oldZ & 0xFF000000) | z : z;
    }
}

// Writes 256-byte blocks prepared by the CPU: entry = {block, data offset, mask offset or ~0} in words.
kernel void gs_upload(uint i [[thread_position_in_grid]],
                      const device uint4 *entries [[buffer(0)]],
                      const device uint *data [[buffer(1)]],
                      device uint *vram [[buffer(2)]])
{
    const uint4 e = entries[i >> 6];
    const uint w = i & 63, to = (e.x * 64 + w) & 0xFFFFF;
    if (e.z == 0xFFFFFFFF) vram[to] = data[e.y + w];
    else { const uint m = data[e.z + w]; vram[to] = (vram[to] & ~m) | (data[e.y + w] & m); }
}
)MSL";
