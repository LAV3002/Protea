#include <array>
#include <cstdlib>
#include <deque>
#include <iostream>
#include <optional>
#include <vector>

#include "uart8250_model.hh"

namespace
{

void
check(bool result, const char *description)
{
    if (!result) {
        std::cerr << "UART8250: " << description << '\n';
        std::exit(EXIT_FAILURE);
    }
}

struct Environment : protea::device::Serial, protea::device::IrqLine, protea::device::Time
{
    std::deque<std::uint8_t> rx;
    std::vector<std::uint8_t> tx;
    bool irq = false;
    protea::device::Nanoseconds time = 0;
    std::array<std::optional<protea::device::Nanoseconds>, protea::Uart8250Model::timer_count> deadlines;
    protea::Uart8250Model uart{*this, *this, *this};

    bool rx_ready() const override { return !rx.empty(); }
    std::uint8_t read_byte() override
    {
        const auto value = rx.front();
        rx.pop_front();
        return value;
    }
    void write_byte(std::uint8_t value) override { tx.push_back(value); }
    void set_level(bool asserted) override { irq = asserted; }
    protea::device::Nanoseconds now() const override { return time; }
    void arm(protea::device::TimerId id, protea::device::Nanoseconds delay) override
    {
        deadlines.at(id) = time + delay;
    }
    void cancel(protea::device::TimerId id) override { deadlines.at(id).reset(); }

    void advance(protea::device::Nanoseconds until)
    {
        for (++time; time <= until; ++time) {
            for (protea::device::TimerId id = 0; id < deadlines.size(); ++id) {
                if (deadlines[id] == time) {
                    deadlines[id].reset();
                    uart.fire_timer(id);
                }
            }
        }
        time = until;
    }

    void write(std::uint64_t offset, std::uint8_t value)
    {
        check(uart.write_mmio(offset, 1, value), "expected write to succeed");
    }

    std::uint64_t read(std::uint64_t offset)
    {
        std::uint64_t data = 0;
        check(uart.read_mmio(offset, 1, data), "expected read to succeed");
        return data;
    }
};

} // namespace

int
main()
{
    Environment env;
    Environment other;
    std::uint64_t data = 17;
    check(!env.uart.read_mmio(0, 4, data) && data == 17, "incorrect-width read must be rejected");
    check(!env.uart.write_mmio(8, 1, 0), "out-of-window write must be rejected");
    check(!env.uart.write_mmio(5, 1, 0), "write to LSR must be rejected");

    env.rx = {0x61, 0x62};
    env.write(3, 0x80);
    env.write(0, 0x34);
    env.write(1, 0x12);
    check(env.read(0) == 0x34 && env.read(1) == 0x12, "DLAB must select DLL and DLM");
    check(env.tx.empty() && env.rx.size() == 2, "divisor accesses must leave the terminal alone");
    env.write(3, 0);
    check(env.read(1) == 0, "DLAB clear must select IER");
    env.write(1, 1);
    env.uart.receive_serial();
    check(env.irq && !other.irq && env.read(2) == 4, "RX interrupt must belong to this UART");

    check(env.read(0) == 0x61 && !env.irq, "RBR must consume one byte and clear RX IRQ");
    env.advance(224);
    check(!env.irq, "RX timer fired too early");
    env.advance(225);
    check(env.irq && env.read(0) == 0x62 && !env.irq, "RX timer must deliver the second byte");

    env.write(1, 2);
    env.write(0, 0x78);
    env.advance(300);
    env.write(0, 0x79);
    env.advance(450);
    check(!env.irq, "writing THR must rearm the pending TX timer");
    env.advance(525);
    check(env.irq && env.read(2) == 2 && !env.irq, "IIR must report and clear TX IRQ");
    check(env.tx == std::vector<std::uint8_t>{0x78, 0x79}, "THR must send both bytes to the serial interface");

    env.write(0, 0x7a);
    env.write(1, 0);
    env.advance(750);
    check(!env.irq && !other.irq, "disabling TX IRQ must cancel the pending timer");
}
