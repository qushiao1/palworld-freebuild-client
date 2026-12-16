#pragma once

#include <array>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <optional>
#include <span>
#include <string>
#include <string_view>

namespace FreeBuild
{
namespace Detail
{
[[nodiscard]] constexpr std::optional<std::size_t> CheckedPeOffset(
    std::uint32_t rawOffset) noexcept
{
    if ((rawOffset & 0x80000000U) != 0)
    {
        return std::nullopt;
    }
    return static_cast<std::size_t>(rawOffset);
}
}

inline constexpr std::size_t ExpectedFileSize = 158141000;
inline constexpr std::uintptr_t CheckerRva = 0x2E8D9C0;
inline constexpr std::uintptr_t BuildObjectCheckRva = 0x2C304BF;
inline constexpr std::uintptr_t AuthorityOverlapCallRva = 0x310F42A;
inline constexpr std::uintptr_t AuthorityOverlapDecisionRva = 0x310F42F;
inline constexpr std::uintptr_t AuthorityOverlapPredicateRva = 0x311E680;
inline constexpr std::uintptr_t AuthorityFinalResultCheckRva = 0x310FC38;
inline constexpr std::uintptr_t AuthorityFinalResultRva = 0x310FC4F;
inline constexpr std::uintptr_t ConnectivitySupportFunctionRva = 0x3162640;
inline constexpr std::uintptr_t ConnectivitySupportReturnRva = 0x3162778;

inline constexpr std::array<std::byte, 15> CheckerBytes{
    std::byte{0x48}, std::byte{0x89}, std::byte{0x5C}, std::byte{0x24}, std::byte{0x10},
    std::byte{0x48}, std::byte{0x89}, std::byte{0x74}, std::byte{0x24}, std::byte{0x18},
    std::byte{0x48}, std::byte{0x89}, std::byte{0x7C}, std::byte{0x24}, std::byte{0x20}};

inline constexpr std::array<std::byte, 17> BuildObjectCheckBytes{
    std::byte{0xE8}, std::byte{0xFC}, std::byte{0xD4}, std::byte{0x25}, std::byte{0x00},
    std::byte{0x0F}, std::byte{0xB6}, std::byte{0xF8}, std::byte{0x48}, std::byte{0x8B},
    std::byte{0xCE}, std::byte{0x40}, std::byte{0x80}, std::byte{0xFF}, std::byte{0x3F},
    std::byte{0x74}, std::byte{0x36}};

inline constexpr std::array<std::byte, 14> AuthorityOverlapCheckBytes{
    std::byte{0xE8}, std::byte{0x51}, std::byte{0xF2}, std::byte{0x00}, std::byte{0x00},
    std::byte{0x84}, std::byte{0xC0}, std::byte{0x74}, std::byte{0x03}, std::byte{0x40},
    std::byte{0xB7}, std::byte{0x1E}, std::byte{0x33}, std::byte{0xF6}};

inline constexpr std::array<std::byte, 30> AuthorityFinalResultCheckBytes{
    std::byte{0xC6}, std::byte{0x44}, std::byte{0x24}, std::byte{0x50}, std::byte{0x3F},
    std::byte{0xEB}, std::byte{0x0B}, std::byte{0x33}, std::byte{0xC0}, std::byte{0x48},
    std::byte{0x89}, std::byte{0x45}, std::byte{0x88}, std::byte{0xC6}, std::byte{0x44},
    std::byte{0x24}, std::byte{0x50}, std::byte{0x1A}, std::byte{0x48}, std::byte{0x89},
    std::byte{0x44}, std::byte{0x24}, std::byte{0x60}, std::byte{0x49}, std::byte{0x8B},
    std::byte{0x87}, std::byte{0xA0}, std::byte{0x00}, std::byte{0x00}, std::byte{0x00}};

inline constexpr std::array<std::byte, 7> AuthorityFinalResultInstructionBytes{
    std::byte{0x49}, std::byte{0x8B}, std::byte{0x87}, std::byte{0xA0},
    std::byte{0x00}, std::byte{0x00}, std::byte{0x00}};

inline constexpr std::array<std::byte, 7> ConnectivitySupportReturnBytes{
    std::byte{0x8B}, std::byte{0xC6}, std::byte{0x0F}, std::byte{0x28},
    std::byte{0x74}, std::byte{0x24}, std::byte{0x50}};

inline constexpr std::string_view ExpectedSha256 =
    "034664F448E5F425A3BC6418E333DFAE04671A861B9DFB699BB87E4BDB3AE1C2";

enum class Sha256Error
{
    FileOpen,
    FileRead,
    CryptoProvider,
    CryptoProperty,
    CryptoHashCreate,
    CryptoHashUpdate,
    CryptoHashFinish,
    OutOfMemory,
    Unexpected
};

using Sha256Result = std::expected<std::string, Sha256Error>;

[[nodiscard]] bool ValidateLoadedImage(std::span<const std::byte> image) noexcept;
[[nodiscard]] Sha256Result Sha256File(std::wstring_view path) noexcept;
}
