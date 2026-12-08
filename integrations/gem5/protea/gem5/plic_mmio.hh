#pragma once

#include <array>
#include <cstdint>
#include <memory>
#include <optional>
#include <string>
#include <vector>

#include "arch/riscv/interrupts.hh"
#include "base/logging.hh"
#include "cpu/base.hh"
#include "cpu/thread_context.hh"
#include "dev/riscv/plic.hh"
#include "mem/packet_access.hh"
#include "protea/device/irq.hh"
#include "protea/device/time.hh"
#include "sim/cur_tick.hh"
#include "sim/eventq.hh"
#include "sim/serialize.hh"
#include "sim/system.hh"

namespace protea::gem5_adapter
{

// Connect a portable PLIC model to the gem5 PIO bus, clock and RISC-V harts.
template <class Base, class Model, class Parameters>
class PlicMmio : public Base, private device::IrqLines, private device::CycleTime
{
  public:
    explicit PlicMmio(const Parameters &params)
        : Base(params), source_slots(checked_sources(params.n_src)),
          hart_config(params.hart_config), output_latency(params.output_latency),
          contexts(parse_contexts(hart_config)), timers(make_timers()),
          model(*this, *this, source_slots, contexts.size(), output_latency)
    {
        fatal_if(params.pio_size != Model::mmio_size || this->pioAddr % 4 != 0 ||
                     this->pioAddr > gem5::MaxAddr - params.pio_size,
                 "%s: invalid Protea PLIC MMIO window", this->name());
    }

    ~PlicMmio() override
    {
        for (auto &timer : timers) {
            if (timer->scheduled()) {
                this->deschedule(*timer);
            }
        }
    }

    void startup() override
    {
        Base::startup();
        for (const auto &context : contexts) {
            fatal_if(context.hart >= this->sys->threads.size() ||
                         !this->sys->threads[context.hart],
                     "%s: hart_config references missing hart %u", this->name(), context.hart);
        }
        if (restoring) {
            model.resume_state();
        }
    }

    gem5::Tick read(gem5::PacketPtr packet) override
    {
        std::uint64_t data = 0;
        const bool ok = supported_packet(packet) && !packet->isWrite() &&
                        model.read_mmio(packet->getAddr() - this->pioAddr, 4, data);
        if (ok) {
            packet->setLE<std::uint32_t>(data);
        }
        return respond(packet, ok);
    }

    gem5::Tick write(gem5::PacketPtr packet) override
    {
        const bool ok = supported_packet(packet) && !packet->isRead() &&
                        model.write_mmio(packet->getAddr() - this->pioAddr, 4,
                                         packet->getLE<std::uint32_t>());
        return respond(packet, ok);
    }

    void post(int source_id) override { forward_source(source_id, true); }
    void clear(int source_id) override { forward_source(source_id, false); }

    void serialize(gem5::CheckpointOut &cp) const override
    {
        Base::serialize(cp);
        const std::uint32_t version = checkpoint_version;
        gem5::paramOut(cp, "version", version);
        gem5::paramOut(cp, "source_slots", source_slots);
        gem5::paramOut(cp, "hart_config", hart_config);
        gem5::paramOut(cp, "output_latency", output_latency);
        CheckpointWriter archive{cp};
        model.save_state(archive);
    }

    void unserialize(gem5::CheckpointIn &cp) override
    {
        Base::unserialize(cp);
        check_parameter(cp, "version", checkpoint_version);
        check_parameter(cp, "source_slots", source_slots);
        check_parameter(cp, "hart_config", hart_config);
        check_parameter(cp, "output_latency", output_latency);
        CheckpointReader archive{cp};
        model.load_state(archive);
        for (auto &context : contexts) {
            context.level.reset();
        }
        restoring = true;
    }

  private:
    struct Context
    {
        std::uint32_t hart;
        int interrupt;
        std::optional<bool> level{false};
    };

    // The portable archive API leaves checkpoint file syntax to gem5.
    struct CheckpointWriter
    {
        gem5::CheckpointOut &cp;

        template <class T>
        void scalar(const std::string &key, const T &value) { gem5::paramOut(cp, key, value); }

        template <class T>
        void array(const std::string &key, const T &values) { gem5::arrayParamOut(cp, key, values); }
    };

    struct CheckpointReader
    {
        gem5::CheckpointIn &cp;

        template <class T>
        void scalar(const std::string &key, T &value) { gem5::paramIn(cp, key, value); }

        template <class T>
        void array(const std::string &key, std::vector<T> &values)
        {
            if (values.empty()) {
                gem5::arrayParamIn(cp, key, values);
            } else {
                gem5::arrayParamIn(cp, key, values.data(), values.size());
            }
        }

        template <class T, std::size_t N>
        void array(const std::string &key, std::array<T, N> &values)
        {
            gem5::arrayParamIn(cp, key, values.data(), N);
        }
    };

    using Timers = std::array<std::unique_ptr<gem5::EventFunctionWrapper>, Model::timer_count>;
    static constexpr std::uint32_t checkpoint_version = 1;

    const std::uint32_t source_slots;
    const std::string hart_config;
    const std::uint64_t output_latency;
    std::vector<Context> contexts;
    Timers timers;
    Model model;
    bool restoring = false;

    std::uint32_t checked_sources(int count) const
    {
        fatal_if(count < 2 || count > 1024, "%s: n_src must be in [2, 1024]", this->name());
        return count;
    }

    // Hart numbers match mhartid, which gem5 derives from ThreadContext::contextId().
    std::vector<Context> parse_contexts(const std::string &config) const
    {
        std::vector<Context> result;
        std::uint32_t hart = 0;
        bool machine = false;
        bool supervisor = false;
        for (const char mode : config) {
            if (mode == ',' && (machine || supervisor)) {
                ++hart;
                machine = supervisor = false;
            } else if (mode == 'M' && !machine) {
                result.push_back({hart, gem5::RiscvISA::INT_EXT_MACHINE});
                machine = true;
            } else if (mode == 'S' && !supervisor) {
                result.push_back({hart, gem5::RiscvISA::INT_EXT_SUPER});
                supervisor = true;
            } else {
                fatal("%s: invalid hart_config '%s'", this->name(), config);
            }
            fatal_if(result.size() > 15872, "%s: hart_config exceeds 15872 contexts", this->name());
        }
        fatal_if(!machine && !supervisor, "%s: hart_config needs a mode for every hart", this->name());
        return result;
    }

    Timers make_timers()
    {
        Timers result;
        for (device::TimerId id = 0; id < result.size(); ++id) {
            result[id] = std::make_unique<gem5::EventFunctionWrapper>(
                [this, id] { model.fire_timer(id); }, this->name() + ".timer" + std::to_string(id));
        }
        return result;
    }

    bool supported_packet(gem5::PacketPtr packet) const
    {
        // Swap and AMO requests must be rejected before a claim read can take effect.
        return packet->getAddr() >= this->pioAddr && packet->getSize() == 4 &&
               !packet->isAtomicOp() && packet->cmd != gem5::MemCmd::SwapReq;
    }

    gem5::Tick respond(gem5::PacketPtr packet, bool ok) const
    {
        if (packet->needsResponse()) {
            packet->makeAtomicResponse();
            if (!ok) {
                packet->setBadAddress();
            }
        }
        return this->pioDelay;
    }

    void forward_source(int source_id, bool asserted)
    {
        if (source_id > 0 && static_cast<std::uint32_t>(source_id) < source_slots) {
            model.set_source_level(source_id, asserted);
        }
    }

    void set_level(std::uint32_t context_id, bool asserted) override
    {
        auto &context = contexts.at(context_id);
        if (context.level == asserted) {
            return;
        }

        // Resolve the live context on each delivery to support CPU switching.
        auto *thread = this->sys->threads[context.hart];
        if (asserted) {
            thread->getCpuPtr()->postInterrupt(thread->threadId(), context.interrupt, 0);
        } else {
            thread->getCpuPtr()->clearInterrupt(thread->threadId(), context.interrupt, 0);
        }
        context.level = asserted;
    }

    Deadline deadline_after(std::uint64_t cycles) const override
    {
        const auto edge = this->clockEdge();
        fatal_if(cycles > (gem5::MaxTick - edge) / this->clockPeriod(),
                 "%s: Protea PLIC timer deadline exceeds the event queue range", this->name());
        return this->clockEdge(gem5::Cycles(cycles));
    }

    void arm_at(device::TimerId timer, Deadline deadline) override
    {
        fatal_if(deadline < gem5::curTick(), "%s: Protea PLIC timer is in the past", this->name());
        auto &event = *timers.at(timer);
        if (!event.scheduled()) {
            this->schedule(event, deadline);
        } else if (event.when() != deadline) {
            this->reschedule(event, deadline);
        }
    }

    void cancel(device::TimerId timer) override
    {
        auto &event = *timers.at(timer);
        if (event.scheduled()) {
            this->deschedule(event);
        }
    }

    template <class T>
    void check_parameter(gem5::CheckpointIn &cp, const char *key, const T &expected) const
    {
        T saved{};
        gem5::paramIn(cp, key, saved);
        fatal_if(saved != expected, "%s: Protea PLIC checkpoint mismatch for %s", this->name(), key);
    }
};

} // namespace protea::gem5_adapter
