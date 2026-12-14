#pragma once

#include <cstdint>
#include <string>

#include "dev/serial/serial.hh"
#include "params/ProteaTestSerial.hh"

namespace gem5
{

// In-process terminal for the bare-metal guests. It replies to '>' with 'Z'.
class ProteaTestSerial : public SerialDevice
{
  public:
    explicit ProteaTestSerial(const ProteaTestSerialParams &params) : SerialDevice(params) {}

    bool dataAvailable() const override { return input_ready; }

    std::uint8_t readData() override
    {
        input_ready = false;
        return 'Z';
    }

    void writeData(std::uint8_t byte) override
    {
        output += static_cast<char>(byte);
        if (byte == '>') {
            input_ready = true;
            notifyInterface();
        }
    }

    std::string transcript() const { return output; }

  private:
    bool input_ready = false;
    std::string output;
};

} // namespace gem5
