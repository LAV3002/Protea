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

} // namespace protea::device
