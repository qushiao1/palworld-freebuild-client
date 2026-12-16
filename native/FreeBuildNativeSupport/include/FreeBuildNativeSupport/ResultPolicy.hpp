#pragma once
#include <cstdint>

namespace FreeBuild
{
inline constexpr std::uint8_t LackSupport = 27;
inline constexpr std::uint8_t Success = 63;

[[nodiscard]] constexpr std::uint8_t TranslateInstallResult(std::uint8_t value) noexcept
{
    return value == LackSupport ? Success : value;
}

[[nodiscard]] constexpr std::uintptr_t ClearAuthorityOverlapBoolean(
    std::uintptr_t value) noexcept
{
    return value & ~std::uintptr_t{0xFF};
}

[[nodiscard]] constexpr std::uintptr_t RaiseZeroConnectivitySupportLevel(
    std::uintptr_t value) noexcept
{
    constexpr auto lowWordMask = static_cast<std::uintptr_t>(0xFFFFFFFFULL);
    return (value & lowWordMask) == 0
               ? (value & ~lowWordMask) | std::uintptr_t{1}
               : value;
}

[[nodiscard]] constexpr bool ShouldLogConversionCount(std::uint64_t count) noexcept
{
    return count == 1 || count == 10 || count == 100 || count == 1000;
}

[[nodiscard]] constexpr bool ShouldLogDiagnosticCount(std::uint64_t count) noexcept
{
    return count == 1 || count == 10 || count == 100 || count == 1000;
}
}
