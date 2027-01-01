"""Compares a recorded game mix (AVATAR_PCM) with the original sound decoded by ffmpeg.
   sndcheck.py REC.pcm movie FILE.BIK...            or   sndcheck.py REC.pcm stream PAK:offset:sub[:seconds_hint]...
"""
import struct, subprocess, sys, tempfile, os
import numpy as np
from scipy.signal import fftconvolve, resample_poly

def ff(path, *pre):
    r = subprocess.run(["ffmpeg", "-v", "error", *pre, "-i", path, "-ac", "1", "-ar", "48000", "-f", "f32le", "-"], capture_output=True)
    return np.frombuffer(r.stdout, np.float32)

def substream(spec):
    pak, off, sub = spec.split(":")[:3]
    with open(pak, "rb") as f:
        f.seek(int(off, 16)); h = f.read(24)
        magic, n, hdr, size, ver, flags = struct.unpack("<4sIIIII", h)
        assert magic == b"FSB3", magic
        heads = f.read(hdr); o = 0; d = int(off, 16) + 24 + hdr
        for i in range(n):
            if i == 0 or not flags & 2:
                length, size = struct.unpack_from("<II", heads, o + 32); freq = struct.unpack_from("<I", heads, o + 52)[0]
                o += struct.unpack_from("<H", heads, o)[0]
            else:
                length, size = struct.unpack_from("<II", heads, o); o += 8
            if i == int(sub): break
            d += size
        f.seek(d); data = f.read(size)
    with tempfile.NamedTemporaryFile(suffix=".vag", delete=False) as t:
        t.write(b"VAGp" + struct.pack(">IIII", 32, 0, size, freq) + bytes(10) + bytes(18) + data)
    x = ff(t.name); os.unlink(t.name)
    print(f"  {spec}: {length} samples at {freq} Hz")
    return x

def locate(rec, ref):
    """Lag at which a loud 4 s piece of ref appears in rec, and its correlation."""
    w = 48000 * 4
    best = (0, 0)
    for start in range(0, max(1, min(len(ref), len(rec)) - w), w):
        p = ref[start:start + w]
        if np.sqrt((p ** 2).mean()) < 0.01: continue
        c = fftconvolve(rec, p[::-1], "valid")
        e = np.sqrt(np.maximum(np.convolve(rec ** 2, np.ones(1), "same").cumsum(), 0))
        cs = np.concatenate([[0], np.cumsum(rec.astype(np.float64) ** 2)])
        energy = np.sqrt(np.maximum(cs[w:] - cs[:-w], 1e-9)) * np.sqrt((p.astype(np.float64) ** 2).sum())
        r = c / energy[:len(c)]
        i = int(np.abs(r).argmax())
        if abs(r[i]) > abs(best[1]): best = (i - start, float(r[i]))
        if abs(best[1]) > 0.9: break
    return best

raw = np.fromfile(sys.argv[1], np.float32).reshape(-1, 2)
rec = raw.mean(axis=1)
print(f"recording {len(rec) / 48000:.1f} s, peak {np.abs(raw).max():.2f}, clipped samples {(np.abs(raw) >= 1).sum()}, loudness {np.sqrt((rec ** 2).mean()):.3f}")
refs = [(p, ff(p) if sys.argv[2] == "movie" else substream(p)) for p in sys.argv[3:]]
placed = []
for name, ref in refs:
    lag, r = locate(rec, ref)
    print(f"  {name}: {len(ref) / 48000:.1f} s, found at {lag / 48000:.2f} s, correlation {r:.3f}")
    placed.append((ref, lag))
# How much of the recording do the originals explain, second by second?
n = len(rec); m = np.zeros((len(placed), n))
for k, (ref, lag) in enumerate(placed):
    a, b = max(0, lag), min(n, lag + len(ref))
    if b > a: m[k, a:b] = ref[a - lag:b - lag]
out = []
for s in range(0, n - 24000, 24000):
    x = m[:, s:s + 24000]; y = rec[s:s + 24000]
    if (x ** 2).sum() < 1: out.append(" . "); continue
    g, *_ = np.linalg.lstsq(x.T, y, rcond=None)
    out.append(f"{100 * (1 - ((y - g @ x) ** 2).sum() / max((y ** 2).sum(), 1e-9)):3.0f}")
print("  explained % per half second:", " ".join(out))
