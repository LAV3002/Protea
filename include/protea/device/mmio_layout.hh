#pragma once

#include <array>
#include <cstddef>
#include <cstdint>
#include <limits>
#include <stdexcept>
#include <string>

namespace protea::device
{

[[noreturn]] inline void invalid_layout(const char *block, const char *reason)
{
    throw std::invalid_argument(std::string(block) + ": " + reason);
}

template <typename Integer>
std::uint64_t layout_value(Integer value, const char *block)
{
    if constexpr (std::numeric_limits<Integer>::is_signed) {
        if (value < 0) {
            invalid_layout(block, "negative layout value");
        }
    }
    return value;
}

inline std::uint64_t layout_arithmetic(char op, std::uint64_t lhs, std::uint64_t rhs,
                                       const char *block)
{
    constexpr auto max = std::numeric_limits<std::uint64_t>::max();
    switch (op) {
      case '+': if (rhs <= max - lhs) return lhs + rhs; break;
      case '-': if (rhs <= lhs) return lhs - rhs; break;
      case '*': if (rhs == 0 || lhs <= max / rhs) return lhs * rhs; break;
      case '/': if (rhs != 0) return lhs / rhs; break;
      case '%': if (rhs != 0) return lhs % rhs; break;
    }
    invalid_layout(block, "layout arithmetic overflow or division by zero");
}

// A row-major register bank whose dimensions are fixed at model construction.
template <std::size_t Rank>
class MmioLayout
{
  public:
    struct Dimension
    {
        std::uint64_t count;
        std::uint64_t stride;
    };

    void configure(const char *name, std::uint64_t base, std::uint64_t width,
                   std::uint64_t window, std::array<Dimension, Rank> dimensions)
    {
        static_assert(Rank > 0);
        if (width == 0 || window < width ||
            window > std::numeric_limits<std::uint64_t>::max() - base) {
            invalid_layout(name, "invalid base, width or window");
        }
        std::uint64_t extent = width;
        std::uint64_t cells = 1;
        for (auto dim = dimensions.rbegin(); dim != dimensions.rend(); ++dim) {
            if (dim->count == 0 || dim->stride < extent || dim->stride % width != 0) {
                invalid_layout(name, "invalid repeat count or stride");
            }
            if (extent > window || dim->count - 1 > (window - extent) / dim->stride ||
                dim->count > std::numeric_limits<std::size_t>::max() / width / cells) {
                invalid_layout(name, "register layout exceeds its window or storage range");
            }
            extent += (dim->count - 1) * dim->stride;
            cells *= dim->count;
        }

        block = name;
        first = base;
        end = base + extent;
        byte_width = width;
        count = cells;
        dims = dimensions;
    }

    std::size_t size() const { return count; }

    bool decode(std::uint64_t offset, std::uint64_t &index) const
    {
        if (offset < first || offset >= end) {
            return false;
        }
        std::uint64_t delta = offset - first;
        index = 0;
        for (const auto &dim : dims) {
            const auto part = delta / dim.stride;
            if (part >= dim.count) {
                return false;
            }
            index = index * dim.count + part;
            delta %= dim.stride;
        }
        return delta == 0;
    }

    template <std::size_t OtherRank>
    void check_disjoint(const MmioLayout<OtherRank> &other) const
    {
        if (end <= other.first || other.end <= first) {
            return;
        }
        std::size_t lhs = 0;
        std::size_t rhs = 0;
        while (lhs < count && rhs < other.count) {
            const auto a = address(lhs);
            const auto b = other.address(rhs);
            if (a + byte_width <= b) {
                ++lhs;
            } else if (b + other.byte_width <= a) {
                ++rhs;
            } else {
                throw std::invalid_argument(std::string(block) + " overlaps " + other.block);
            }
        }
    }

  private:
    template <std::size_t> friend class MmioLayout;

    std::uint64_t address(std::uint64_t index) const
    {
        auto result = first;
        for (auto dim = dims.rbegin(); dim != dims.rend(); ++dim) {
            result += (index % dim->count) * dim->stride;
            index /= dim->count;
        }
        return result;
    }

    const char *block = nullptr;
    std::uint64_t first = 0;
    std::uint64_t end = 0;
    std::uint64_t byte_width = 0;
    std::size_t count = 0;
    std::array<Dimension, Rank> dims{};
};

} // namespace protea::device
