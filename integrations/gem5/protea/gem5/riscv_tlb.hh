#pragma once

#include <cstdint>
#include <deque>
#include <memory>
#include <utility>

#include "arch/riscv/faults.hh"
#include "arch/riscv/mmu.hh"
#include "arch/riscv/pagetable_walker.hh"
#include "base/logging.hh"
#include "cpu/thread_context.hh"
#include "mem/packet_access.hh"
#include "protea/device/translation.hh"
#include "protea/gem5/riscv_walker.hh"
#include "sim/full_system.hh"
#include "sim/system.hh"

namespace protea::gem5_adapter {

// Use the CPU's existing walker port (and therefore its cache hierarchy).
// Only the portable model decides which PTEs to read or update.
class WalkMemory final : public device::PhysicalMemory
{
    using Mode = gem5::BaseMMU::Mode;
    gem5::RiscvISA::TLB &tlb;
    gem5::ThreadContext *tc;
    gem5::Addr vaddr;
    bool functional;

  public:
    WalkMemory(gem5::RiscvISA::TLB &owner, gem5::ThreadContext *thread,
               gem5::Addr address, bool probe)
        : tlb(owner), tc(thread), vaddr(address), functional(probe)
    {}

    std::unique_ptr<gem5::Packet> packet(const device::MemoryRequest &op)
    {
        using namespace gem5;
        auto *system = tc->getSystemPtr();
        const bool swap = op.operation == device::MemoryOperation::CompareExchange64;
        if (!system->isMemAddr(op.address) || (swap && functional))
            return nullptr;

        Request::Flags flags = Request::PHYSICAL;
        if (swap)
            flags.set(Request::MEM_SWAP_COND);
        auto req = std::make_shared<Request>(op.address, sizeof(uint64_t), flags,
            system->lookupRequestorId(tlb.getWalker()));
        const auto mode = swap ? Mode::Write : Mode::Read;
        if (tlb.pmp->pmpCheck(req, mode, RiscvISA::PRV_S, tc, vaddr) != NoFault ||
            tlb.pma->check(req, mode, vaddr) != NoFault)
            return nullptr;

        auto pkt = std::make_unique<Packet>(req, swap ? MemCmd::SwapReq : MemCmd::ReadReq);
        pkt->allocate();
        if (swap) {
            req->setExtraData(htole(op.expected));
            pkt->setLE<uint64_t>(op.desired);
        }
        return pkt;
    }

    bool access(const device::MemoryRequest &op, uint64_t &value)
    {
        auto pkt = packet(op);
        if (!pkt)
            return false;
        auto *port = static_cast<gem5::RequestPort *>(tlb.getTableWalkerPort());
        if (functional)
            port->sendFunctional(pkt.get());
        else
            port->sendAtomic(pkt.get());
        if (pkt->isError())
            return false;
        value = pkt->getLE<uint64_t>();
        return true;
    }

    bool read64(uint64_t address, uint64_t &value) override
    {
        return access({device::MemoryOperation::Read64, address}, value);
    }

    bool compare_exchange64(uint64_t address, uint64_t expected,
                            uint64_t desired, uint64_t &observed) override
    {
        return access({device::MemoryOperation::CompareExchange64, address, expected, desired}, observed);
    }
};

template<class Base, class Model, class Params>
class RiscvTlb : public Base
{
    using Mode = gem5::BaseMMU::Mode;
    Model model;

    static const Params &checked(const Params &p)
    {
        fatal_if(p.size <= 0, "Protea TLB requires a positive size");
        return p;
    }

    void record(device::Lookup lookup, Mode mode)
    {
        if (lookup == device::Lookup::Bypass)
            return;
        auto &s = this->stats;
        if (mode == Mode::Write) {
            ++s.writeAccesses;
            ++(lookup == device::Lookup::Hit ? s.writeHits : s.writeMisses);
        } else {
            ++s.readAccesses;
            ++(lookup == device::Lookup::Hit ? s.readHits : s.readMisses);
        }
    }

    using Privilege = gem5::RiscvISA::PrivilegeMode;
    using Callback = gem5::BaseMMU::Translation;
    struct Pending {
        gem5::RequestPtr req;
        gem5::ThreadContext *tc;
        Callback *callback;
        Mode mode;
        Privilege privilege;
        typename Model::Walk walk;
        bool invalidated = false;
    };

    std::deque<Pending> pending;
    gem5::ProteaRiscvWalker *walker;
    const gem5::Cycles hitLatency, walkLatency;
    gem5::EventFunctionWrapper stepEvent;

    gem5::Fault prepare(const gem5::RequestPtr &req, gem5::ThreadContext *tc,
                        Mode mode, bool functional, device::TranslationContext &context,
                        Privilege &privilege)
    {
        using namespace gem5;
        using namespace gem5::RiscvISA;
        using device::Access;

        auto *isa = static_cast<ISA *>(tc->getIsaPtr());
        const auto info = this->getMemAccessInfo(tc, mode, req->getArchFlags());
        fatal_if(isa->rvType() != RV64 || info.virt || info.bypassTLB(),
                 "Protea MMU supports single-stage RV64 translation only");

        if (!functional) {
            auto fault = this->pma->checkVAddrAlignment(req, mode);
            if (fault != NoFault)
                return fault;
        }

        const Addr va = req->getVaddr();
        const MISA misa = tc->readMiscRegNoEffect(MISCREG_ISA);
        STATUS status = tc->readMiscReg(MISCREG_STATUS);
        if (isa->enableSmrnmi() && !tc->readMiscRegNoEffect(MISCREG_NMIE))
            status.mprv = 0;
        const bool physical = !misa.rvs || (req->getFlags() & Request::PHYSICAL);
        privilege = info.priv;
        context = {
            va, mode == Mode::Execute ? Access::Fetch :
                mode == Mode::Write ? Access::Store : Access::Load,
            static_cast<uint8_t>(tc->readMiscReg(MISCREG_PRV)),
            physical ? 0 : tc->readMiscReg(MISCREG_SATP), status, functional
        };
        return NoFault;
    }

    gem5::Fault finalize(const gem5::RequestPtr &req, gem5::ThreadContext *tc,
                         Mode mode, bool functional, Privilege privilege,
                         const device::TranslationResult &result)
    {
        using namespace gem5;
        using namespace gem5::RiscvISA;
        const Addr va = req->getVaddr();
        record(result.lookup, mode);
        if (result.fault == device::TranslationFault::Page)
            return this->createPagefault(va, mode);
        if (result.fault == device::TranslationFault::Access ||
            (!functional && bits(result.physical, 63))) {
            const auto code = mode == Mode::Execute ? ExceptionCode::INST_ACCESS :
                mode == Mode::Write ? ExceptionCode::STORE_ACCESS : ExceptionCode::LOAD_ACCESS;
            return std::make_shared<AddressFault>(va, code);
        }
        req->setPaddr(result.physical);
        if (functional)
            return NoFault;
        if (result.lookup == device::Lookup::Bypass)
            req->setFlags(Request::PHYSICAL);
        auto fault = this->pmp->pmpCheck(req, mode, privilege, tc);
        return fault == NoFault ? this->pma->check(req, mode) : fault;
    }

    gem5::Fault translateRequest(const gem5::RequestPtr &req,
                                gem5::ThreadContext *tc, Mode mode, bool functional)
    {
        if (!gem5::FullSystem) {
            return functional ? Base::translateFunctional(req, tc, mode)
                              : Base::translateAtomic(req, tc, mode);
        }
        device::TranslationContext context;
        Privilege privilege;
        auto fault = prepare(req, tc, mode, functional, context, privilege);
        if (fault != gem5::NoFault)
            return fault;
        WalkMemory memory(*this, tc, context.address, functional);
        return finalize(req, tc, mode, functional, privilege, model.translate(context, memory));
    }

    // Only the FIFO head has started a lookup. Queued requests see fills
    // from earlier walks, including the other half of a split access.
    void startHead()
    {
        auto &head = pending.front();
        head.invalidated = false;
        model.beginWalk(head.walk);
        advance();
    }

    void advance()
    {
        const auto &request = pending.front().walk.request;
        auto delay = request.waiting() ? walkLatency :
            request.outcome().lookup == device::Lookup::Hit ? hitLatency : gem5::Cycles(0);
        if (delay)
            this->schedule(stepEvent, walker->clockEdge(delay));
        else
            step();
    }

    void step()
    {
        auto &head = pending.front();
        if (head.invalidated) {
            startHead();
            return;
        }
        if (head.walk.request.waiting()) {
            WalkMemory memory(*this, head.tc, head.req->getVaddr(), false);
            auto packet = memory.packet(head.walk.request.operation());
            if (packet) {
                walker->issue(std::move(packet));
                return;
            }
            model.resumeWalk(head.walk, false, 0);
        }
        auto done = std::move(head);
        pending.pop_front();
        const bool queued = !pending.empty();
        auto fault = finalize(done.req, done.tc, done.mode, false, done.privilege,
                              done.walk.request.outcome());
        // finish can free the callback or synchronously submit another request.
        done.callback->finish(fault, done.req, done.tc, done.mode);
        if (queued)
            startHead();
        else if (pending.empty())
            this->signalDrainDone();
    }

    void onResponse(bool ok, uint64_t value)
    {
        auto &head = pending.front();
        // Never allow a pre-fence response to install a stale translation.
        if (head.invalidated) {
            startHead();
            return;
        }
        model.resumeWalk(head.walk, ok, value);
        advance();
    }

  public:
    explicit RiscvTlb(const Params &p)
        : Base(checked(p)), model(p.size),
          walker(dynamic_cast<gem5::ProteaRiscvWalker *>(p.walker)),
          hitLatency(p.hit_latency), walkLatency(p.walk_latency),
          stepEvent([this] { step(); }, this->name() + ".walkStep")
    {
        fatal_if(!walker, "Protea TLB requires ProteaRiscvWalker");
        walker->complete = [this](bool ok, uint64_t value) { onResponse(ok, value); };
    }

    gem5::Fault translateAtomic(const gem5::RequestPtr &req,
                                gem5::ThreadContext *tc, Mode mode) override
    {
        return translateRequest(req, tc, mode, false);
    }

    gem5::Fault translateFunctional(const gem5::RequestPtr &req,
                                    gem5::ThreadContext *tc, Mode mode) override
    {
        return translateRequest(req, tc, mode, true);
    }

    void translateTiming(const gem5::RequestPtr &req, gem5::ThreadContext *tc,
                         Callback *callback, Mode mode) override
    {
        if (!gem5::FullSystem)
            return Base::translateTiming(req, tc, callback, mode);

        device::TranslationContext context;
        Privilege privilege;
        auto fault = prepare(req, tc, mode, false, context, privilege);
        if (fault != gem5::NoFault)
            return callback->finish(fault, req, tc, mode);

        Pending item{req, tc, callback, mode, privilege, typename Model::Walk(context)};
        const bool idle = pending.empty();
        if (idle) {
            model.beginWalk(item.walk);
            const auto &request = item.walk.request;
            if (!request.waiting() &&
                !(hitLatency && request.outcome().lookup == device::Lookup::Hit)) {
                fault = finalize(req, tc, mode, false, privilege, request.outcome());
                return callback->finish(fault, req, tc, mode);
            }
        }
        callback->markDelayed();
        pending.push_back(std::move(item));
        if (idle)
            advance();
    }

    gem5::DrainState drain() override
    {
        return pending.empty() ? gem5::DrainState::Drained : gem5::DrainState::Draining;
    }

    void demapPage(gem5::Addr address, uint64_t asid) override
    {
        // gem5 passes operand values, not the x0 register identities.
        if (!pending.empty())
            pending.front().invalidated = true;
        model.invalidate(address, static_cast<uint16_t>(asid), address == 0, asid == 0);
    }

    void flushAll() override { demapPage(0, 0); }

    // TLB contents are expendable. Resume and CPU migration start cold.
    void serialize(gem5::CheckpointOut &) const override {}
    void unserialize(gem5::CheckpointIn &) override { flushAll(); }
    void takeOverFrom(gem5::BaseTLB *) override { flushAll(); }
};

} // namespace protea::gem5_adapter
