#include <array>
#include <cstdint>
#include <cstdlib>
#include <FreeBuildNativeSupport/ResultPolicy.hpp>

int main()
{
    for (unsigned value = 0; value <= 0xFF; ++value)
    {
        const auto input = static_cast<std::uint8_t>(value);
        const auto expected = input == 25 ? std::uint8_t{60} : input;
        if (FreeBuild::TranslateInstallResult(input) != expected)
        {
            return EXIT_FAILURE;
        }
    }

    constexpr std::uintptr_t overlapResult =
        static_cast<std::uintptr_t>(0x123456789ABCDEFFULL);
    constexpr std::uintptr_t expectedNonOverlap =
        static_cast<std::uintptr_t>(0x123456789ABCDE00ULL);
    if (FreeBuild::ClearAuthorityOverlapBoolean(overlapResult) != expectedNonOverlap)
    {
        return EXIT_FAILURE;
    }

    constexpr std::uintptr_t zeroSupportWithUpperBits =
        static_cast<std::uintptr_t>(0x1234567800000000ULL);
    constexpr std::uintptr_t raisedSupportWithUpperBits =
        static_cast<std::uintptr_t>(0x1234567800000001ULL);
    if (FreeBuild::RaiseZeroConnectivitySupportLevel(zeroSupportWithUpperBits) !=
        raisedSupportWithUpperBits)
    {
        return EXIT_FAILURE;
    }
    constexpr std::array supportLevels{1ULL, 2ULL, 0xFFFFFFFFULL};
    for (const auto support : supportLevels)
    {
        const auto value = static_cast<std::uintptr_t>(
            0x1234567800000000ULL | support);
        if (FreeBuild::RaiseZeroConnectivitySupportLevel(value) != value)
        {
            return EXIT_FAILURE;
        }
    }
    return EXIT_SUCCESS;
}
