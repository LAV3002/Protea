#pragma once

#include <cstdint>

namespace protea::device
{

class IrqLine
{
  public:
    virtual ~IrqLine() = default;

    // Repeating the current level leaves the line unchanged.
    virtual void set_level(bool asserted) = 0;
};

// Level-sensitive interrupt outputs indexed by the receiving context.
class IrqLines
{
  public:
    virtual ~IrqLines() = default;
    virtual void set_level(std::uint32_t context_id, bool asserted) = 0;
};

} // namespace protea::device
