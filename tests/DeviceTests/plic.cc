#include <any>
#include <cstdlib>
#include <iostream>
#include <map>
#include <optional>
#include <string>
#include <tuple>
#include <vector>

#include "plic_model.hh"

namespace
{

constexpr std::uint64_t pending = 0x1000;
constexpr std::uint64_t enable = 0x2000;
constexpr std::uint64_t threshold = 0x200000;
constexpr std::uint64_t claim = 0x200004;

void
check(bool ok, const char *description)
{
    if (!ok) {
        std::cerr << "PLIC: " << description << '\n';
        std::exit(EXIT_FAILURE);
    }
}

struct Environment : protea::device::IrqLines, protea::device::CycleTime
{
    std::vector<bool> levels;
    std::vector<std::tuple<Deadline, std::uint32_t, bool>> transitions;
    Deadline now = 0;
    std::optional<Deadline> next;
    protea::PlicModel model;

    explicit Environment(std::uint32_t slots = 38, std::uint32_t contexts = 3,
                         std::uint64_t delay = 0)
        : levels(contexts), model(*this, *this, slots, contexts, delay)
    {}

    void set_level(std::uint32_t context, bool level) override
    {
        if (levels.at(context) != level) {
            levels.at(context) = level;
            transitions.emplace_back(now, context, level);
        }
    }

    Deadline deadline_after(std::uint64_t cycles) const override { return now + cycles; }

    void arm_at(protea::device::TimerId timer, Deadline deadline) override
    {
        check(timer == 0 && deadline >= now, "invalid timer request");
        next = deadline;
    }

    void cancel(protea::device::TimerId) override { next.reset(); }

    void advance(Deadline until)
    {
        while (next && *next <= until) {
            now = *next;
            next.reset();
            model.fire_timer(0);
        }
        now = until;
    }

    void write(std::uint64_t offset, std::uint32_t data)
    {
        check(model.write_mmio(offset, 4, data), "expected MMIO write to succeed");
    }

    std::uint64_t read(std::uint64_t offset)
    {
        std::uint64_t data = 0;
        check(model.read_mmio(offset, 4, data), "expected MMIO read to succeed");
        return data;
    }
};

struct Checkpoint
{
    std::map<std::string, std::any> values;

    template <class T>
    void scalar(const std::string &key, const T &value) { values[key] = value; }

    template <class T>
    void array(const std::string &key, const T &value) { scalar(key, value); }

    struct Reader
    {
        const Checkpoint &checkpoint;

        template <class T>
        void scalar(const std::string &key, T &value)
        {
            value = std::any_cast<const T &>(checkpoint.values.at(key));
        }

        template <class T>
        void array(const std::string &key, T &value) { scalar(key, value); }
    };
};

template <typename Function>
void
reject(Function action, const char *description)
{
    try {
        action();
    } catch (const std::invalid_argument &) {
        return;
    }
    check(false, description);
}

void
test_layout()
{
    reject([] { Environment env(1); }, "source slot zero alone is invalid");
    reject([] { Environment env(1025); }, "too many source slots");
    reject([] { Environment env(2, 0); }, "missing context");
    reject([] { Environment env(2, 15873); }, "too many contexts");

    using protea::device::MmioLayout;
    MmioLayout<2> layout;
    reject([&] { layout.configure("test", 0, 4, 1024, {{{3, 4}, {2, 4}}}); },
           "strides cannot overlap their nested cells");
    reject([&] { layout.configure("test", 0, 4, 8, {{{3, 8}, {1, 4}}}); },
           "cells must fit the declared window");
    reject([&] {
        layout.configure("test", 0, 4, UINT64_MAX, {{{UINT64_MAX, 8}, {1, 4}}});
    }, "large counts must be rejected before allocating storage");
    reject([] { protea::device::layout_arithmetic('*', UINT64_MAX, 2, "test"); },
           "layout expressions must not wrap on multiplication");

    MmioLayout<1> first, second;
    first.configure("first", 0, 4, 32, {{{3, 8}}});
    second.configure("second", 4, 4, 32, {{{3, 8}}});
    first.check_disjoint(second);
    second.configure("second", 8, 4, 32, {{{3, 8}}});
    reject([&] { first.check_disjoint(second); }, "overlap in strided layouts must be detected");

    Environment env;
    env.write(0, 0xffffffff);
    env.write(4 * 37, 0xffffffff);
    env.write(threshold + 0x1000, 0xffffffff);
    env.write(0x2100, 0xffffffff);
    env.write(0x2104, 0xffffffff);
    env.write(0x2108, 0xffffffff);
    check(env.read(0) == 0 && env.read(4 * 37) == 0xffffffff, "priority width and reserved ID");
    check(env.read(threshold + 0x1000) == 0xffffffff, "threshold must preserve all 32 bits");
    check(env.read(0x2100) == 0xfffffffe && env.read(0x2104) == 0x3f && env.read(0x2108) == 0,
          "multiword layout, reserved ID, final word and reserved gap");
    env.model.set_source_level(37, true);
    check(env.levels[2] && !env.levels[0], "decoded context and word must control source 37");
    std::uint64_t data = 17;
    check(!env.model.read_mmio(0x202004, 2, data) && data == 17, "bad width must not claim");
    check(!env.model.read_mmio(0x202005, 4, data) && data == 17, "misalignment must not claim");
    check(!env.model.write_mmio(0x4000000, 4, 0), "out-of-range access must fail");
    env.write(pending + 4, 0);
    check(env.read(pending + 4) == 32 && env.read(0x202004) == 37, "RO pending and good claim");

    Environment full(1024, 15872);
    full.write(enable + 15871 * 0x80 + 31 * 4, 0x80000000);
    full.write(4 * 1023, 1);
    full.model.set_source_level(1023, true);
    check(full.levels.back() && full.read(claim + 15871 * 0x1000) == 1023,
          "maximum configured source and context must remain addressable");
}

void
test_gateway()
{
    Environment env;
    env.write(4 * 10, 7);
    env.write(4 * 12, 7);
    env.write(enable, (1 << 10) | (1 << 12) | (1 << 15));
    env.write(enable + 0x80, (1 << 10) | (1 << 12));
    env.write(threshold, 7);
    env.model.set_source_level(0, true);
    env.model.set_source_level(38, true);
    env.model.set_source_level(UINT32_MAX, true);
    env.model.set_source_level(15, true);
    env.model.set_source_level(12, true);
    env.model.set_source_level(12, false);
    env.model.set_source_level(10, true);
    env.model.set_source_level(10, true);
    check(!env.levels[0] && env.levels[1] && env.transitions.size() == 1, "threshold and idempotent input");
    env.write(claim, 10);
    check(env.read(claim) == 10, "claim ignores threshold and ties choose the lowest ID");
    check(env.read(claim + 0x1000) == 12, "second context claims the remaining request after deassertion");
    check(env.read(claim) == 0 && env.read(pending) == (1 << 15), "priority zero cannot be claimed");
    env.write(claim + 0x2000, 10);
    env.write(claim, 0);
    env.write(claim, UINT32_MAX);
    check(env.read(claim) == 0, "invalid or disabled completion must be ignored");
    env.write(claim + 0x1000, 10);
    check(env.read(claim) == 10, "an enabled context can complete and a high input re-pends");
    env.model.set_source_level(10, false);
    env.write(claim, 10);
    env.write(claim, 12);
    check(env.read(claim + 0x1000) == 0 && !env.levels[1], "completed low inputs stay quiet");
    env.model.set_source_level(10, true);
    env.model.set_source_level(12, true);
    check(env.read(claim) == 10 && env.read(claim) == 12 && env.read(claim) == 0,
          "one context can claim multiple requests before completing them");
}

void
test_time_and_checkpoint()
{
    Environment env(38, 3, 3);
    env.write(4 * 10, 1);
    env.write(enable, 1 << 10);
    env.model.set_source_level(10, true);
    check(env.next == 3 && !env.levels[0], "initial notification is delayed");
    check(env.read(claim) == 10, "claim sees pending before the notification");
    env.advance(3);
    check(env.transitions.empty() && !env.next, "changes at one deadline must coalesce");

    env.write(claim, 10);
    env.advance(5);
    check(!env.levels[0], "IRQ arrived too early");
    env.advance(6);
    check(env.levels[0] && env.read(claim) == 10 && env.next == 9, "timed IRQ and delayed drop");
    env.advance(7);

    Checkpoint state;
    env.model.save_state(state);
    Environment resumed(38, 3, 3);
    resumed.now = 7;
    Checkpoint::Reader reader{state};
    resumed.model.load_state(reader);
    check(!resumed.next && !resumed.levels[0], "checkpoint loading must defer callbacks");
    resumed.model.resume_state();
    check(resumed.levels[0] && resumed.next == 9 && resumed.read(claim) == 0,
          "restore delivered IRQ, claimed gateway and absolute deadline");
    resumed.write(claim, 10);
    check(resumed.read(pending) == (1 << 10), "a restored high source re-pends at completion");
    resumed.advance(9);
    check(!resumed.levels[0] && resumed.next == 10, "restore must deliver the first queued change in order");
    resumed.advance(10);
    check(resumed.levels[0] && !resumed.next, "the later IRQ change must still be delivered");
}

} // namespace

int main()
{
    test_layout();
    test_gateway();
    test_time_and_checkpoint();
}
