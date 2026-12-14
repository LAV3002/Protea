#include <cstdlib>
#include <iostream>
#include <map>
#include <optional>

#include "mmu_model.hh"

namespace
{
using namespace protea::device;
using Fault = TranslationFault;

constexpr uint64_t sv39 = (8ULL << 60) | 1;
constexpr uint64_t va = 0x40000123;
constexpr uint64_t root = 0x1008;
constexpr uint64_t middle = 0x2000;
constexpr uint64_t leaf = 0x3000;
constexpr uint64_t rw = 0x07;
constexpr uint64_t a = 0x40;
constexpr uint64_t d = 0x80;

void check(bool ok, const char *description)
{
    if (!ok) {
        std::cerr << "MMU: " << description << '\n';
        std::exit(EXIT_FAILURE);
    }
}

struct Memory final : PhysicalMemory
{
    std::map<uint64_t, uint64_t> words{
        {root, 0x801}, {middle, 0xc01}, {leaf, 0x2000 | rw}};
    unsigned reads = 0;
    unsigned updates = 0;
    bool writable = true;
    std::optional<uint64_t> concurrent;

    bool read64(uint64_t address, uint64_t &value) override
    {
        ++reads;
        if (!words.count(address))
            return false;
        value = words.at(address);
        return true;
    }

    bool compare_exchange64(uint64_t address, uint64_t expected,
                            uint64_t desired, uint64_t &observed) override
    {
        ++updates;
        if (!writable)
            return false;
        auto &pte = words.at(address);
        if (concurrent) {
            pte = *concurrent;
            concurrent.reset();
        }
        observed = pte;
        if (expected == observed)
            pte = desired;
        return true;
    }
};

struct Fixture
{
    Memory memory;
    protea::MmuModel model{2};
    TranslationContext ctx{va, Access::Load, 1, sv39, 0};

    TranslationResult run(Fault expected = Fault::None)
    {
        auto result = model.translate(ctx, memory);
        check(result.fault == expected, "unexpected translation fault");
        return result;
    }

    void flush() { model.invalidate(0, 0, true, true); }
};

void translation()
{
    Fixture f;
    auto &ctx = f.ctx;
    auto &mem = f.memory;
    ctx.satp = 0;
    check(f.run().physical == va, "Bare");
    ctx.satp = sv39;
    ctx.privilege = 3;
    check(f.run().physical == va && !mem.reads, "machine bypass");
    ctx.status = (1 << 17) | (1 << 11);
    ctx.access = Access::Fetch;
    check(f.run().physical == va, "MPRV must not affect fetch");
    ctx.access = Access::Load;
    ctx.functional = true;
    check(f.run().physical == 0x8123 && !mem.updates, "functional walk");
    ctx.functional = false;
    check(f.run().lookup == Lookup::Miss && mem.reads == 6, "MPRV, no functional fill");
    check(mem.words[leaf] == (0x2000 | rw | a), "load sets only A");
    check(f.run().lookup == Lookup::Hit && mem.reads == 6, "cached load");
    ctx.access = Access::Store;
    check(f.run().physical == 0x8123 && mem.updates == 2, "dirty rewalk");
    check(mem.words[leaf] == (0x2000 | rw | a | d), "store sets A/D");
    check(f.run().lookup == Lookup::Hit, "dirty store hit");
    mem.words[leaf] = 0x2400 | rw;
    ctx.functional = true;
    check(f.run().physical == 0x9123 && mem.updates == 2, "functional bypass");
    ctx.functional = false;
    check(f.run().physical == 0x8123, "functional probe preserved cached translation");
    f.flush();
    check(f.run().physical == 0x9123, "full invalidation");
}

void permissions()
{
    Fixture f;
    auto &ctx = f.ctx;
    f.memory.words[leaf] = 0x2019; // U, X, V
    ctx.privilege = 0;
    f.run(Fault::Page);
    ctx.status = 1 << 19; // MXR
    check(f.run().physical == 0x8123, "read executable page");
    ctx.status = 0;
    check(f.run(Fault::Page).lookup == Lookup::Hit, "MXR rechecked on hit");
    ctx.access = Access::Fetch;
    f.run();
    ctx.privilege = 1;
    ctx.status = (1 << 19) | (1 << 18); // MXR, SUM
    f.run(Fault::Page);
    ctx.access = Access::Load;
    f.run();
    ctx.status = 1 << 19;
    f.run(Fault::Page);
    ctx.access = Access::Store;
    ctx.privilege = 0;
    f.run(Fault::Page);
    f.flush();
    f.memory.words[leaf] = 0x2000 | rw;
    f.run(Fault::Page);
    ctx.privilege = 1;
    ctx.access = Access::Fetch;
    f.run(Fault::Page);
    check(f.memory.updates == 1, "denied accesses must not set A/D");
}

void walks()
{
    Fixture f;
    auto &words = f.memory.words;
    f.ctx.address = 1ULL << 38;
    f.run(Fault::Page);
    check(!f.memory.reads, "noncanonical address");
    f.ctx.address = 0xffffffc000000123ULL;
    words[0x1800] = 0x20000003;
    check(f.run().physical == 0x80000123, "sign extension");
    f.ctx.address = va;
    for (uint64_t invalid : {0ULL, 5ULL, 0x403ULL, 0x811ULL, 0x841ULL,
                             0x881ULL, (1ULL << 54) | 3}) {
        words[root] = invalid;
        f.run(Fault::Page);
    }
    words[root] = 0x801;
    words[leaf] = 1;
    f.run(Fault::Page); // no leaf at the last level
    words[middle] = 0x403;
    f.run(Fault::Page); // unaligned 2 MiB page
    words[middle] = 0x100003;
    f.ctx.address += 0x12000;
    check(f.run().physical == 0x412123, "2 MiB offset");
    f.model.invalidate(va, 0, false, true);
    words[root] = 0x20000003;
    check(f.run().physical == 0x80012123, "1 GiB offset and range invalidation");
    f.flush();
    words.erase(root);
    f.run(Fault::Access);
    words[root] = 0x20000003;
    f.memory.writable = false;
    f.run(Fault::Access);
    f.memory.writable = true;
    f.memory.concurrent = 0x10000003;
    check(f.run().physical == 0x40012123, "restart on concurrent PTE change");
}

void highBits()
{
    Fixture f;
    // Use all three nonzero VPN fields and the top implemented PPN bit.
    constexpr uint64_t high = 1ULL << 55;
    f.ctx.satp = sv39 | (high >> 12);
    f.ctx.address = va | (511ULL << 21) | (510ULL << 12);
    f.memory.words = {
        {high + root, 0x801},
        {middle + 511 * 8, 0xc01},
        {leaf + 510 * 8, (high >> 2) | rw}
    };
    check(f.run().physical == high + 0x123, "44-bit physical page number");
    f.ctx.satp |= 1ULL << 60;
    f.run(Fault::Page); // unsupported translation mode
}

void tags()
{
    Fixture f;
    auto select = [&](unsigned asid) { f.ctx.satp = sv39 | (uint64_t(asid) << 44); };
    select(0);
    f.run();
    select(1);
    check(f.run().lookup == Lookup::Miss, "ASID tag");
    select(0);
    check(f.run().lookup == Lookup::Hit, "ASID reuse");
    select(2);
    f.run();
    select(0);
    check(f.run().lookup == Lookup::Hit, "LRU kept newest");
    select(1);
    check(f.run().lookup == Lookup::Miss, "LRU evicted oldest");
    f.model.invalidate(va + 4096, 1, false, false);
    check(f.run().lookup == Lookup::Hit, "unrelated address");
    f.model.invalidate(va, 1, false, false);
    check(f.run().lookup == Lookup::Miss, "address and ASID fence");
    f.model.invalidate(0, 0, true, false);
    select(0);
    check(f.run().lookup == Lookup::Miss, "explicit ASID zero");
    f.flush();
    f.memory.words[root] |= 32;
    f.run();
    select(0xffff);
    f.model.invalidate(0, 0, true, false);
    check(f.run().lookup == Lookup::Hit, "inherited global mapping");
    f.model.invalidate(va, 0, false, true);
    check(f.run().lookup == Lookup::Miss, "global mapping invalidated");
}

// Drive the same entry points as the timing adapter without a gem5 event loop.
void continuations()
{
    using Walk = protea::MmuModel::Walk;
    Fixture f;
    auto read = [&](Walk &walk, uint64_t address, uint64_t value) {
        const auto &op = walk.request.operation();
        check(op.operation == MemoryOperation::Read64 && op.address == address,
              "wrong next PTE read");
        f.model.resumeWalk(walk, true, value);
    };
    Walk load(f.ctx);
    f.model.beginWalk(load);
    read(load, root, 0x801);

    // Independent context snapshots must survive an interleaved probe.
    f.ctx.address += 4096;
    f.ctx.access = Access::Store;
    f.ctx.satp |= 7ULL << 44;
    Walk store(f.ctx);
    f.model.beginWalk(store);
    read(store, root, 0x801);
    read(store, middle, 0xc01);
    read(load, middle, 0xc01);
    read(store, leaf + 8, 0x2400 | rw);
    const auto &swap = store.request.operation();
    check(swap.operation == MemoryOperation::CompareExchange64 &&
          swap.address == leaf + 8 && swap.expected == (0x2400 | rw) &&
          swap.desired == (0x2400 | rw | a | d), "store CAS payload");
    read(load, leaf, 0x2000 | rw | a);
    check(!load.request.waiting() && load.request.outcome().physical == 0x8123,
          "load continuation lost its context");

    // A competing PTE replacement requires a fresh walk from the root.
    f.model.resumeWalk(store, true, 0x2800 | rw | a | d);
    read(store, root, 0x801);
    read(store, middle, 0xc01);
    read(store, leaf + 8, 0x2800 | rw | a | d);
    check(!store.request.waiting() && store.request.outcome().physical == 0xa123,
          "stale mapping after failed compare/exchange");
    check(f.run().lookup == Lookup::Hit, "new mapping was not cached");
    f.ctx = {va, Access::Load, 1, sv39, 0};
    check(f.run().lookup == Lookup::Hit, "interleaved load was not cached");

    // Fail each of the three reads and the A/D write in turn.
    for (unsigned fail = 0; fail < 4; ++fail) {
        f.flush();
        Walk walk(f.ctx);
        f.model.beginWalk(walk);
        if (fail > 0) read(walk, root, 0x801);
        if (fail > 1) read(walk, middle, 0xc01);
        if (fail > 2) read(walk, leaf, 0x2000 | rw);
        check(walk.request.waiting(), "failure injection missed the operation");
        f.model.resumeWalk(walk, false, 0);
        check(!walk.request.waiting() && walk.request.outcome().fault == Fault::Access,
              "failed memory request did not end the walk");
        f.memory.words[leaf] = 0x2000 | rw;
        check(f.run().lookup == Lookup::Miss, "failed walk filled TLB");
    }
}
} // namespace

int main()
{
    translation();
    permissions();
    walks();
    highBits();
    tags();
    continuations();
    std::cout << "Portable RV64 MMU checks passed\n";
}
