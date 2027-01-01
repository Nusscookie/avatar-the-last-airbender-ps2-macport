#include "gs_record.h"
#include <cstring>
#include <mutex>
using namespace gsrec;

namespace
{
class Recorder final : public GSRasterBackend
{
public:
    Recorder(std::unique_ptr<GSRasterBackend> inner, const std::string &path, uint64_t first, uint64_t last)
        : m_inner(std::move(inner)), m_path(path), m_first(first), m_last(last) {}
    ~Recorder() override { if (m_file) std::fclose(m_file); }

    void Initialize(uint8_t *vram, uint32_t size) override { m_inner->Initialize(vram, size); }
    void Reset() override { m_inner->Reset(); }
    void Submit(const GSPrimitiveBatch &batch) override { SubmitCached(batch, true); }
    void SubmitCached(const GSPrimitiveBatch &batch, bool stateChanged) override
    {
        poll();
        if (m_file)
        {
            if (stateChanged || !m_stateWritten) put(State, batch.state);
            m_stateWritten = true;
            op(Prim);
            std::fputc(batch.vertexCount, m_file);
            std::fwrite(batch.vertices.data(), sizeof(GSVertex), batch.vertexCount, m_file);
        }
        m_inner->SubmitCached(batch, stateChanged);
    }
    void LoadClut(const GSTex0Reg &tex0, const GSTexClutReg &texclut) override
    {
        poll();
        if (m_file) put(Clut, ClutArgs{tex0, texclut});
        m_inner->LoadClut(tex0, texclut);
    }
    void BeginTransfer(const GSTransferCommand &c) override
    {
        poll();
        if (m_file) put(Transfer, c);
        m_inner->BeginTransfer(c);
    }
    void UploadImage(const uint8_t *data, uint32_t size) override
    {
        poll();
        if (m_file)
        {
            put(Upload, size);
            std::fwrite(data, 1, size, m_file);
        }
        m_inner->UploadImage(data, size);
    }
    void Flush() override { m_inner->Flush(); }
    void TextureFlush() override
    {
        poll();
        if (m_file) op(TexFlush);
        m_inner->TextureFlush();
    }
    void Sync(GSSyncReason r) override { m_inner->Sync(r); }
    PresentationFrame Present(const GSPresentationRequest &r) override { return m_inner->Present(r); }
    bool ClearFramebuffer(const GSContext &c, uint32_t rgba) override
    {
        poll();
        if (m_file) put(Clear, ClearArgs{c, rgba});
        return m_inner->ClearFramebuffer(c, rgba);
    }
    uint32_t ConsumeLocalToHostBytes(uint8_t *dst, uint32_t n) override { return m_inner->ConsumeLocalToHostBytes(dst, n); }
    uint32_t ReadVram(uint32_t psm, uint32_t base, uint32_t bw, uint32_t x, uint32_t y) const override { return m_inner->ReadVram(psm, base, bw, x, y); }
    void WriteVram(uint32_t psm, uint32_t base, uint32_t bw, uint32_t x, uint32_t y, uint32_t v) override
    {
        if (m_file) put(Write, WriteArgs{psm, base, bw, x, y, v});
        m_inner->WriteVram(psm, base, bw, x, y, v);
    }
    void SnapshotVram(std::vector<uint8_t> &out) const override { m_inner->SnapshotVram(out); }
    GSTransferSnapshot GetTransferSnapshot() const override { return m_inner->GetTransferSnapshot(); }
    void SetDisplayRegisters(const GSRegisters *regs) override
    {
        m_regs = regs;
        m_inner->SetDisplayRegisters(regs);
    }

private:
    void op(Op o) { std::fputc(o, m_file); }
    template <class T> void put(Op o, const T &v)
    {
        op(o);
        std::fwrite(&v, sizeof v, 1, m_file);
    }
    void poll()
    {
        if (!m_regs) return;
        const uint64_t tick = m_regs->vsyncTick.load(std::memory_order_acquire);
        if (tick == m_tick) return;
        m_tick = tick;
        if (!m_file && !m_done && tick >= m_first)
        {
            m_file = std::fopen(m_path.c_str(), "wb");
            if (!m_file) { m_done = true; return; }
            std::setvbuf(m_file, nullptr, _IOFBF, 1 << 22);
            std::vector<uint8_t> vram;
            m_inner->SnapshotVram(vram);
            op(Vram);
            std::fwrite(vram.data(), 1, 4u << 20, m_file);
        }
        if (m_file)
            put(VSync, Display{m_regs->pmode, m_regs->smode2, m_regs->dispfb1, m_regs->display1, m_regs->dispfb2, m_regs->display2, m_regs->bgcolor, tick});
        if (m_file && tick >= m_last)
        {
            std::fclose(m_file);
            m_file = nullptr;
            m_done = true;
            std::fprintf(stderr, "[gsrec] finished %s\n", m_path.c_str());
        }
    }
    std::unique_ptr<GSRasterBackend> m_inner;
    std::string m_path;
    uint64_t m_first, m_last, m_tick = ~0ull;
    const GSRegisters *m_regs = nullptr;
    std::FILE *m_file = nullptr;
    bool m_done = false, m_stateWritten = false;
};
}

std::unique_ptr<GSRasterBackend> makeRecorder(std::unique_ptr<GSRasterBackend> inner, const std::string &path, uint64_t firstTick, uint64_t lastTick)
{
    return std::make_unique<Recorder>(std::move(inner), path, firstTick, lastTick);
}
