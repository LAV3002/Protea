#pragma once

#include <array>
#include <cstddef>
#include <cstdint>
#include <memory>
#include <string>

#include "base/logging.hh"
#include "dev/platform.hh"
#include "dev/serial/uart.hh"
#include "mem/packet.hh"
#include "protea/device/irq.hh"
#include "protea/device/serial.hh"
#include "protea/device/time.hh"
#include "sim/core.hh"
#include "sim/cur_tick.hh"
#include "sim/eventq.hh"

namespace protea::gem5_adapter
{

template <class Base, class Model, class Parameters>
class SerialMmio : public Base, private device::Serial, private device::IrqLine,
                   private device::Time
{
  public:
    explicit SerialMmio(const Parameters &params)
        : Base(params, Model::mmio_size), timers(make_timers()), model(*this, *this, *this)
    {
        fatal_if(params.pio_size != Model::mmio_size,
                 "%s: pio_size must match the Protea MMIO window", this->name());
    }

    SerialMmio(const SerialMmio &) = delete;
    SerialMmio &operator=(const SerialMmio &) = delete;

    ~SerialMmio() override
    {
        for (auto &timer : timers) {
            if (timer->scheduled()) {
                this->deschedule(*timer);
            }
        }
    }

    gem5::Tick read(gem5::PacketPtr packet) override
    {
        const auto width = packet->getSize();
        std::uint64_t value = 0;
        const bool ok = !packet->isAtomicOp() && !packet->isWrite() &&
                        model.read_mmio(packet->getAddr() - this->pioAddr, width, value);
        if (ok) {
            auto *bytes = packet->getPtr<std::uint8_t>();
            for (std::size_t i = 0; i < width; ++i) {
                bytes[i] = static_cast<std::uint8_t>(value >> (8 * i));
            }
        }
        return respond(packet, ok);
    }

    gem5::Tick write(gem5::PacketPtr packet) override
    {
        const auto width = packet->getSize();
        if (width > sizeof(std::uint64_t) || packet->isAtomicOp() || packet->isRead()) {
            return respond(packet, false);
        }

        std::uint64_t value = 0;
        const auto *bytes = packet->getConstPtr<std::uint8_t>();
        for (std::size_t i = 0; i < width; ++i) {
            value |= static_cast<std::uint64_t>(bytes[i]) << (8 * i);
        }
        return respond(packet, model.write_mmio(packet->getAddr() - this->pioAddr, width, value));
    }

  private:
    using Timers = std::array<std::unique_ptr<gem5::EventFunctionWrapper>, Model::timer_count>;

    Timers timers;
    Model model;

    Timers make_timers()
    {
        Timers result;
        for (device::TimerId id = 0; id < result.size(); ++id) {
            result[id] = std::make_unique<gem5::EventFunctionWrapper>(
                [this, id] { model.fire_timer(id); }, this->name() + ".timer" + std::to_string(id));
        }
        return result;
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

    void dataAvailable() override { model.receive_serial(); }
    bool rx_ready() const override { return this->device->dataAvailable(); }
    std::uint8_t read_byte() override { return this->device->readData(); }
    void write_byte(std::uint8_t byte) override { this->device->writeData(byte); }

    void set_level(bool asserted) override
    {
        if (asserted == this->intStatus()) {
            return;
        }
        this->status = asserted;
        if (asserted) {
            this->platform->postConsoleInt();
        } else {
            this->platform->clearConsoleInt();
        }
    }

    gem5::Tick ticks_per_nanosecond() const
    {
        const auto ticks = gem5::sim_clock::as_int::ns;
        fatal_if(ticks == 0, "%s: gem5 clock does not provide nanosecond resolution", this->name());
        return ticks;
    }

    device::Nanoseconds now() const override { return gem5::curTick() / ticks_per_nanosecond(); }

    void arm(device::TimerId timer, device::Nanoseconds delay) override
    {
        const auto ticks = ticks_per_nanosecond();
        const auto current = gem5::curTick();
        fatal_if(delay > (gem5::MaxTick - current) / ticks,
                 "%s: Protea timer deadline exceeds the gem5 event queue range", this->name());
        auto &event = *timers.at(timer);
        const auto deadline = current + delay * ticks;
        if (event.scheduled()) {
            this->reschedule(event, deadline);
        } else {
            this->schedule(event, deadline);
        }
    }

    void cancel(device::TimerId timer) override
    {
        auto &event = *timers.at(timer);
        if (event.scheduled()) {
            this->deschedule(event);
        }
    }
};

} // namespace protea::gem5_adapter
