#pragma once

#include <cstdint>

namespace protea::device
{

class Serial
{
  public:
    virtual ~Serial() = default;

    virtual bool rx_ready() const = 0;
    // Read one byte when rx_ready() is true.
    virtual std::uint8_t read_byte() = 0;
    virtual void write_byte(std::uint8_t byte) = 0;
};

} // namespace protea::device
