#pragma once

#include <cstdint>

namespace protea::device
{

using TimerId = std::uint32_t;
using Nanoseconds = std::uint64_t;

class Time
{
  public:
    virtual ~Time() = default;

    // Monotonic simulation time, rounded down to whole nanoseconds.
    virtual Nanoseconds now() const = 0;
    // Schedule relative to the current time, replacing any pending firing.
    virtual void arm(TimerId timer, Nanoseconds delay) = 0;
    // Cancelling a timer that is not pending has no effect.
    virtual void cancel(TimerId timer) = 0;
};

// Absolute deadlines use an opaque, monotonically increasing clock tick.
class CycleTime
{
  public:
    using Deadline = std::uint64_t;

    virtual ~CycleTime() = default;
    virtual Deadline deadline_after(std::uint64_t cycles) const = 0;
    virtual void arm_at(TimerId timer, Deadline deadline) = 0;
    virtual void cancel(TimerId timer) = 0;
};

} // namespace protea::device
