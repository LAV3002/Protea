#pragma once

#include <functional>
#include <memory>

#include "arch/riscv/pagetable_walker.hh"
#include "mem/packet_access.hh"
#include "params/ProteaRiscvWalker.hh"

namespace gem5 {

// Preserve the RISC-V walker ABI and the CPU's walker.port connection.
// The single outstanding packet belongs to the head of the TLB's FIFO.
class ProteaRiscvWalker final : public RiscvISA::Walker
{
    class TimingPort final : public RequestPort
    {
        ProteaRiscvWalker &owner;
        std::unique_ptr<Packet> blocked;

      public:
        explicit TimingPort(ProteaRiscvWalker &walker)
            : RequestPort(walker.name() + ".port"), owner(walker) {}

        void issue(std::unique_ptr<Packet> packet)
        {
            assert(!blocked);
            if (sendTimingReq(packet.get()))
                packet.release();
            else
                blocked = std::move(packet);
        }

        void recvReqRetry() override
        {
            ++owner.counters.portRetries;
            issue(std::move(blocked));
        }

        bool recvTimingResp(PacketPtr pkt) override
        {
            std::unique_ptr<Packet> response(pkt);
            const bool ok = !pkt->isError();
            owner.complete(ok, ok ? pkt->getLE<uint64_t>() : 0);
            return true;
        }
    } memory;

    // RemoteGDB can call Walker::startFunctional directly. The base class
    // uses its own non-virtual port member for those synchronous accesses.
    class NativePort final : public ResponsePort
    {
        RequestPort &out;

      public:
        NativePort(const std::string &name, RequestPort &memory)
            : ResponsePort(name), out(memory) {}
        AddrRangeList getAddrRanges() const override { return out.getAddrRanges(); }
        void recvFunctional(PacketPtr pkt) override { out.sendFunctional(pkt); }
        Tick recvAtomic(PacketPtr pkt) override { return out.sendAtomic(pkt); }
        bool recvTimingReq(PacketPtr) override { panic("Unexpected native timing walk"); }
        void recvRespRetry() override { panic("Unexpected native timing retry"); }
    } native;

    struct Counters : statistics::Group
    {
        statistics::Scalar pteReads, pteUpdates, portRetries;
        explicit Counters(statistics::Group *parent)
            : statistics::Group(parent),
              ADD_STAT(pteReads, statistics::units::Count::get(), "Timing PTE reads"),
              ADD_STAT(pteUpdates, statistics::units::Count::get(), "Timing PTE update attempts"),
              ADD_STAT(portRetries, statistics::units::Count::get(), "Timing request retries")
        {}
    } counters;

  public:
    std::function<void(bool, uint64_t)> complete;

    explicit ProteaRiscvWalker(const ProteaRiscvWalkerParams &p)
        : Walker(p), memory(*this), native(name() + ".native", memory), counters(this)
    {
        port.bind(native);
    }

    Port &getPort(const std::string &name, PortID id = InvalidPortID) override
    {
        if (name == "port")
            return memory;
        return Walker::getPort(name, id);
    }

    void issue(std::unique_ptr<Packet> packet)
    {
        if (packet->cmd == MemCmd::SwapReq)
            ++counters.pteUpdates;
        else
            ++counters.pteReads;
        memory.issue(std::move(packet));
    }
};

} // namespace gem5
