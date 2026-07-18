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
// IMAGE_DOS_HEADER::e_lfanew is a signed Windows LONG. Reject negative bit
// patterns before converting the PE header offset to the host size type.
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

inline constexpr std::size_t ExpectedFileSize = 161348096;
inline constexpr std::uintptr_t CheckerRva = 0x2DE7370;
inline constexpr std::uintptr_t BuildObjectCheckRva = 0x2BD327F;
inline constexpr std::uintptr_t AuthorityOverlapCallRva = 0x3046CF4;
inline constexpr std::uintptr_t AuthorityOverlapDecisionRva = 0x3046CF9;
inline constexpr std::uintptr_t AuthorityOverlapPredicateRva = 0x3058C30;
inline constexpr std::uintptr_t AuthorityFinalResultCheckRva = 0x30472C7;
inline constexpr std::uintptr_t AuthorityFinalResultRva = 0x30472DD;
inline constexpr std::uintptr_t ConnectivitySupportFunctionRva = 0x30A2800;
inline constexpr std::uintptr_t ConnectivitySupportReturnRva = 0x30A2938;
inline constexpr std::array<std::byte, 15> CheckerBytes{
    std::byte{0x48}, std::byte{0x89}, std::byte{0x5C}, std::byte{0x24}, std::byte{0x10},
    std::byte{0x48}, std::byte{0x89}, std::byte{0x74}, std::byte{0x24}, std::byte{0x18},
    std::byte{0x48}, std::byte{0x89}, std::byte{0x7C}, std::byte{0x24}, std::byte{0x20}};
inline constexpr std::array<std::byte, 17> BuildObjectCheckBytes{
    std::byte{0xE8}, std::byte{0xEC}, std::byte{0x40}, std::byte{0x21}, std::byte{0x00},
    std::byte{0x0F}, std::byte{0xB6}, std::byte{0xF8}, std::byte{0x48}, std::byte{0x8B},
    std::byte{0xCE}, std::byte{0x40}, std::byte{0x80}, std::byte{0xFF}, std::byte{0x3C},
    std::byte{0x74}, std::byte{0x36}};
inline constexpr std::array<std::byte, 13> AuthorityOverlapCheckBytes{
    std::byte{0xE8}, std::byte{0x37}, std::byte{0x1F}, std::byte{0x01}, std::byte{0x00},
    std::byte{0x84}, std::byte{0xC0}, std::byte{0x74}, std::byte{0x41}, std::byte{0xB0},
    std::byte{0x1C}, std::byte{0xEB}, std::byte{0x6B}};
inline constexpr std::array<std::byte, 29> AuthorityFinalResultCheckBytes{
    std::byte{0xC6}, std::byte{0x44}, std::byte{0x24}, std::byte{0x50},
    std::byte{0x3C}, std::byte{0xEB}, std::byte{0x0F}, std::byte{0xC6},
    std::byte{0x44}, std::byte{0x24}, std::byte{0x50}, std::byte{0x18},
    std::byte{0x48}, std::byte{0x89}, std::byte{0x74}, std::byte{0x24},
    std::byte{0x78}, std::byte{0x48}, std::byte{0x89}, std::byte{0x74},
    std::byte{0x24}, std::byte{0x60}, std::byte{0x49}, std::byte{0x8B},
    std::byte{0x86}, std::byte{0xA0}, std::byte{0x00}, std::byte{0x00},
    std::byte{0x00}};
inline constexpr std::array<std::byte, 7> AuthorityFinalResultInstructionBytes{
    std::byte{0x49}, std::byte{0x8B}, std::byte{0x86}, std::byte{0xA0},
    std::byte{0x00}, std::byte{0x00}, std::byte{0x00}};
inline constexpr std::array<std::byte, 7> ConnectivitySupportReturnBytes{
    std::byte{0x8B}, std::byte{0xC6}, std::byte{0x0F}, std::byte{0x28},
    std::byte{0x74}, std::byte{0x24}, std::byte{0x50}};
inline constexpr std::string_view ExpectedSha256 =
    "2FF94A03BC777661BE100249B4940242F70661D890C6B8F8ACA4D6DCE79EE5A5";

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
