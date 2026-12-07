#pragma once

namespace protea::device
{

class IrqLine
{
  public:
    virtual ~IrqLine() = default;

    // Repeating the current level leaves the line unchanged.
    virtual void set_level(bool asserted) = 0;
};

} // namespace protea::device
