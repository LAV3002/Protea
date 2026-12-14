#pragma once

#include <cstdint>

namespace protea::device {

enum class Access { Fetch, Load, Store };
enum class TranslationFault { None, Page, Access };
enum class Lookup { Bypass, Hit, Miss };

struct TranslationContext {
    uint64_t address;
    Access access;
    uint8_t privilege;
    uint64_t satp;
    uint64_t status;
    bool functional = false;
};

struct TranslationResult {
    uint64_t physical = 0;
    TranslationFault fault = TranslationFault::Access;
    Lookup lookup = Lookup::Bypass;
};

// Scoped to a single translation. A false return means a physical access
// failed. A successful compare/exchange returns the old word even on mismatch.
struct PhysicalMemory {
    virtual ~PhysicalMemory() = default;
    virtual bool read64(uint64_t address, uint64_t &value) = 0;
    virtual bool compare_exchange64(uint64_t address, uint64_t expected,
                                    uint64_t desired, uint64_t &observed) = 0;
};

enum class MemoryOperation { None, Read64, CompareExchange64 };

struct MemoryRequest {
    MemoryOperation operation = MemoryOperation::None;
    uint64_t address = 0;
    uint64_t expected = 0;
    uint64_t desired = 0;
};

class TranslationRequest {
    TranslationContext context;
    MemoryRequest pending;
    TranslationResult result;
    bool restart = false;

  public:
    explicit TranslationRequest(const TranslationContext &ctx) : context(ctx) {}

    uint64_t address() const { return context.address; }
    uint64_t satp() const { return context.satp; }
    uint64_t status() const { return context.status; }
    uint8_t privilege() const { return context.privilege; }
    bool fetch() const { return context.access == Access::Fetch; }
    bool store() const { return context.access == Access::Store; }
    bool functional() const { return context.functional; }

    // A handler emits at most one memory operation and then returns.
    void read64(uint64_t address) {
        pending = {MemoryOperation::Read64, address};
    }
    void compare_exchange64(uint64_t address, uint64_t expected, uint64_t desired) {
        pending = {MemoryOperation::CompareExchange64, address, expected, desired};
    }
    const MemoryRequest &operation() const { return pending; }
    bool waiting() const { return pending.operation != MemoryOperation::None; }
    void consume() { pending = {}; }
    void reset() { pending = {}; result = {}; restart = false; }

    void hit() { result.lookup = Lookup::Hit; }
    void miss() { result.lookup = Lookup::Miss; }
    void success(uint64_t address) {
        result.physical = address;
        result.fault = TranslationFault::None;
    }
    void page_fault() { result.fault = TranslationFault::Page; }
    void access_fault() { result.fault = TranslationFault::Access; }
    void retry() { restart = true; }

    bool retrying() const { return restart; }
    TranslationResult outcome() const { return result; }
};

// Both synchronous and timing adapters drive the same generated callbacks.
// Each walk owns its CSR snapshot and model-defined continuation state.
template<class State>
struct TranslationWalk {
    TranslationRequest request;
    State state{};

    explicit TranslationWalk(const TranslationContext &ctx) : request(ctx) {}
};

template<class Model>
TranslationResult runTranslation(Model &model, const TranslationContext &context,
                                 PhysicalMemory &memory)
{
    typename Model::Walk walk(context);
    model.beginWalk(walk);
    while (walk.request.waiting()) {
        const auto op = walk.request.operation();
        uint64_t value = 0;
        bool ok = op.operation == MemoryOperation::Read64
            ? memory.read64(op.address, value)
            : memory.compare_exchange64(op.address, op.expected, op.desired, value);
        model.resumeWalk(walk, ok, value);
    }
    return walk.request.outcome();
}

} // namespace protea::device
