#include <FreeBuildNativeSupport/BuildContract.hpp>

#include <Windows.h>

#include <array>
#include <bit>
#include <cstddef>
#include <cstdint>
#include <cstdlib>
#include <cstring>
#include <expected>
#include <filesystem>
#include <fstream>
#include <iostream>
#include <span>
#include <string>
#include <string_view>
#include <system_error>
#include <type_traits>
#include <vector>

namespace
{
constexpr std::size_t DosPePointerOffset = 0x3C;
constexpr std::uint32_t PeOffset = 0x80;
constexpr std::size_t PeSignatureSize = 4;
constexpr std::size_t CoffOffset = PeOffset + 4;
constexpr std::size_t OptionalOffset = CoffOffset + 20;
constexpr std::uint16_t OptionalSize = 0xF0;
constexpr std::size_t SectionOffset = OptionalOffset + OptionalSize;
constexpr std::uint32_t TextRva = 0x2BD3000;
constexpr std::uint32_t ImageSize = 0x30B0000;
constexpr std::uint32_t TextSize = ImageSize - TextRva;
constexpr std::uint32_t ExecutableCode = 0x60000020;

int Failures = 0;

void Check(bool condition, std::string_view message)
{
    if (!condition)
    {
        std::cerr << "FAILED: " << message << '\n';
        ++Failures;
    }
}

template <typename T>
void Put(std::vector<std::byte>& image, std::size_t offset, T value)
{
    static_assert(std::is_integral_v<T>);
    static_assert(std::endian::native == std::endian::little);
    if (offset > image.size() || sizeof(value) > image.size() - offset)
    {
        std::abort();
    }
    std::memcpy(image.data() + offset, &value, sizeof(value));
}

template <std::size_t Size>
void PutBytes(
    std::vector<std::byte>& image,
    std::size_t offset,
    const std::array<std::byte, Size>& bytes)
{
    if (offset > image.size() || bytes.size() > image.size() - offset)
    {
        std::abort();
    }
    std::memcpy(image.data() + offset, bytes.data(), bytes.size());
}

std::vector<std::byte> MakeValidImage()
{
    std::vector<std::byte> image(ImageSize);

    image[0] = std::byte{'M'};
    image[1] = std::byte{'Z'};
    Put(image, DosPePointerOffset, PeOffset);

    image[PeOffset] = std::byte{'P'};
    image[PeOffset + 1] = std::byte{'E'};
    Put(image, PeOffset + 2, std::uint16_t{0});
    Put(image, CoffOffset, std::uint16_t{0x8664});
    Put(image, CoffOffset + 2, std::uint16_t{1});
    Put(image, CoffOffset + 16, OptionalSize);

    Put(image, OptionalOffset, std::uint16_t{0x20B});
    Put(image, OptionalOffset + 56, ImageSize);
    Put(image, OptionalOffset + 60, std::uint32_t{0x400});

    constexpr std::array<std::byte, 8> textName{
        std::byte{'.'}, std::byte{'t'}, std::byte{'e'}, std::byte{'x'},
        std::byte{'t'}, std::byte{0}, std::byte{0}, std::byte{0}};
    PutBytes(image, SectionOffset, textName);
    Put(image, SectionOffset + 8, TextSize);
    Put(image, SectionOffset + 12, TextRva);
    Put(image, SectionOffset + 16, TextSize);
    Put(image, SectionOffset + 36, ExecutableCode);

    PutBytes(image, FreeBuild::BuildObjectCheckRva, FreeBuild::BuildObjectCheckBytes);
    PutBytes(image, FreeBuild::CheckerRva, FreeBuild::CheckerBytes);
    PutBytes(
        image,
        FreeBuild::AuthorityOverlapCallRva,
        FreeBuild::AuthorityOverlapCheckBytes);
    PutBytes(
        image,
        FreeBuild::AuthorityFinalResultCheckRva,
        FreeBuild::AuthorityFinalResultCheckBytes);
    PutBytes(
        image,
        FreeBuild::ConnectivitySupportReturnRva,
        FreeBuild::ConnectivitySupportReturnBytes);
    return image;
}

template <typename T, typename Callback>
void WithChangedField(
    std::vector<std::byte>& image,
    std::size_t offset,
    T changed,
    Callback&& callback)
{
    std::array<std::byte, sizeof(T)> original{};
    std::memcpy(original.data(), image.data() + offset, original.size());
    Put(image, offset, changed);
    callback();
    std::memcpy(image.data() + offset, original.data(), original.size());
}

void ExpectInvalid(std::span<const std::byte> image, std::string_view message)
{
    Check(!FreeBuild::ValidateLoadedImage(image), message);
}

void TestLockedConstants()
{
    constexpr std::array<std::byte, 15> expectedCheckerBytes{
        std::byte{0x48}, std::byte{0x89}, std::byte{0x5C}, std::byte{0x24}, std::byte{0x10},
        std::byte{0x48}, std::byte{0x89}, std::byte{0x74}, std::byte{0x24}, std::byte{0x18},
        std::byte{0x48}, std::byte{0x89}, std::byte{0x7C}, std::byte{0x24}, std::byte{0x20}};
    constexpr std::array<std::byte, 17> expectedBuildObjectCheckBytes{
        std::byte{0xE8}, std::byte{0xEC}, std::byte{0x40}, std::byte{0x21}, std::byte{0x00},
        std::byte{0x0F}, std::byte{0xB6}, std::byte{0xF8}, std::byte{0x48}, std::byte{0x8B},
        std::byte{0xCE}, std::byte{0x40}, std::byte{0x80}, std::byte{0xFF}, std::byte{0x3C},
        std::byte{0x74}, std::byte{0x36}};
    constexpr std::array<std::byte, 13> expectedAuthorityOverlapCheckBytes{
        std::byte{0xE8}, std::byte{0x37}, std::byte{0x1F}, std::byte{0x01}, std::byte{0x00},
        std::byte{0x84}, std::byte{0xC0}, std::byte{0x74}, std::byte{0x41}, std::byte{0xB0},
        std::byte{0x1C}, std::byte{0xEB}, std::byte{0x6B}};
    constexpr std::array<std::byte, 29> expectedAuthorityFinalResultCheckBytes{
        std::byte{0xC6}, std::byte{0x44}, std::byte{0x24}, std::byte{0x50},
        std::byte{0x3C}, std::byte{0xEB}, std::byte{0x0F}, std::byte{0xC6},
        std::byte{0x44}, std::byte{0x24}, std::byte{0x50}, std::byte{0x18},
        std::byte{0x48}, std::byte{0x89}, std::byte{0x74}, std::byte{0x24},
        std::byte{0x78}, std::byte{0x48}, std::byte{0x89}, std::byte{0x74},
        std::byte{0x24}, std::byte{0x60}, std::byte{0x49}, std::byte{0x8B},
        std::byte{0x86}, std::byte{0xA0}, std::byte{0x00}, std::byte{0x00},
        std::byte{0x00}};
    constexpr std::array<std::byte, 7> expectedAuthorityFinalResultInstructionBytes{
        std::byte{0x49}, std::byte{0x8B}, std::byte{0x86}, std::byte{0xA0},
        std::byte{0x00}, std::byte{0x00}, std::byte{0x00}};
    constexpr std::array<std::byte, 7> expectedConnectivitySupportReturnBytes{
        std::byte{0x8B}, std::byte{0xC6}, std::byte{0x0F}, std::byte{0x28},
        std::byte{0x74}, std::byte{0x24}, std::byte{0x50}};

    static_assert(FreeBuild::ExpectedFileSize == 161348096);
    static_assert(FreeBuild::CheckerRva == 0x2DE7370);
    static_assert(FreeBuild::BuildObjectCheckRva == 0x2BD327F);
    static_assert(FreeBuild::AuthorityOverlapCallRva == 0x3046CF4);
    static_assert(FreeBuild::AuthorityOverlapDecisionRva == 0x3046CF9);
    static_assert(FreeBuild::AuthorityOverlapPredicateRva == 0x3058C30);
    static_assert(FreeBuild::AuthorityFinalResultCheckRva == 0x30472C7);
    static_assert(FreeBuild::AuthorityFinalResultRva == 0x30472DD);
    static_assert(FreeBuild::ConnectivitySupportFunctionRva == 0x30A2800);
    static_assert(FreeBuild::ConnectivitySupportReturnRva == 0x30A2938);
    static_assert(
        FreeBuild::AuthorityOverlapCallRva + 5 + 0x11F37 ==
        FreeBuild::AuthorityOverlapPredicateRva);
    static_assert(
        FreeBuild::AuthorityFinalResultCheckRva + 22 ==
        FreeBuild::AuthorityFinalResultRva);
    static_assert(FreeBuild::CheckerBytes == expectedCheckerBytes);
    static_assert(FreeBuild::BuildObjectCheckBytes == expectedBuildObjectCheckBytes);
    static_assert(
        FreeBuild::AuthorityOverlapCheckBytes == expectedAuthorityOverlapCheckBytes);
    static_assert(
        FreeBuild::AuthorityFinalResultCheckBytes ==
        expectedAuthorityFinalResultCheckBytes);
    static_assert(
        FreeBuild::AuthorityFinalResultInstructionBytes ==
        expectedAuthorityFinalResultInstructionBytes);
    static_assert(
        FreeBuild::ConnectivitySupportReturnBytes ==
        expectedConnectivitySupportReturnBytes);
    static_assert(FreeBuild::ExpectedSha256 ==
                  "2FF94A03BC777661BE100249B4940242F70661D890C6B8F8ACA4D6DCE79EE5A5");
}

void TestPeOffsetLongSemantics()
{
    const auto zero = FreeBuild::Detail::CheckedPeOffset(0);
    const auto normal = FreeBuild::Detail::CheckedPeOffset(PeOffset);
    const auto signedMaximum = FreeBuild::Detail::CheckedPeOffset(0x7FFFFFFF);

    Check(zero && *zero == 0, "zero is representable as a non-negative PE LONG");
    Check(normal && *normal == PeOffset, "normal PE offset must pass LONG conversion");
    Check(signedMaximum && *signedMaximum == 0x7FFFFFFF,
          "INT32_MAX PE offset must pass LONG conversion");
    Check(!FreeBuild::Detail::CheckedPeOffset(0x80000000),
          "LONG sign bit must make the PE offset invalid");
    Check(!FreeBuild::Detail::CheckedPeOffset(0xFFFFFFFF),
          "negative-one LONG bit pattern must make the PE offset invalid");
}

void TestValidImageAndLockedByteMutations()
{
    auto image = MakeValidImage();
    Check(FreeBuild::ValidateLoadedImage(image), "valid synthetic x64 PE must pass");

    for (std::size_t index = 0; index < FreeBuild::CheckerBytes.size(); ++index)
    {
        image[FreeBuild::CheckerRva + index] ^= std::byte{0xFF};
        ExpectInvalid(image, "every changed checker byte must fail");
        image[FreeBuild::CheckerRva + index] ^= std::byte{0xFF};
        Check(FreeBuild::ValidateLoadedImage(image), "checker mutation must restore cleanly");
    }

    for (std::size_t index = 0; index < FreeBuild::BuildObjectCheckBytes.size(); ++index)
    {
        image[FreeBuild::BuildObjectCheckRva + index] ^= std::byte{0xFF};
        ExpectInvalid(image, "every changed BuildObject byte must fail");
        image[FreeBuild::BuildObjectCheckRva + index] ^= std::byte{0xFF};
        Check(FreeBuild::ValidateLoadedImage(image), "BuildObject mutation must restore cleanly");
    }

    for (std::size_t index = 0; index < FreeBuild::AuthorityOverlapCheckBytes.size(); ++index)
    {
        image[FreeBuild::AuthorityOverlapCallRva + index] ^= std::byte{0xFF};
        ExpectInvalid(image, "every changed authority overlap byte must fail");
        image[FreeBuild::AuthorityOverlapCallRva + index] ^= std::byte{0xFF};
        Check(FreeBuild::ValidateLoadedImage(image),
              "authority overlap mutation must restore cleanly");
    }

    for (std::size_t index = 0;
         index < FreeBuild::AuthorityFinalResultCheckBytes.size();
         ++index)
    {
        image[FreeBuild::AuthorityFinalResultCheckRva + index] ^= std::byte{0xFF};
        ExpectInvalid(image, "every changed authority final-result byte must fail");
        image[FreeBuild::AuthorityFinalResultCheckRva + index] ^= std::byte{0xFF};
        Check(FreeBuild::ValidateLoadedImage(image),
              "authority final-result mutation must restore cleanly");
    }

    for (std::size_t index = 0;
         index < FreeBuild::ConnectivitySupportReturnBytes.size();
         ++index)
    {
        image[FreeBuild::ConnectivitySupportReturnRva + index] ^= std::byte{0xFF};
        ExpectInvalid(image, "every changed connectivity-support return byte must fail");
        image[FreeBuild::ConnectivitySupportReturnRva + index] ^= std::byte{0xFF};
        Check(FreeBuild::ValidateLoadedImage(image),
              "connectivity-support return mutation must restore cleanly");
    }
}

void TestPeHeaderAndImageBounds()
{
    auto image = MakeValidImage();
    ExpectInvalid({}, "empty image must fail");

    image.push_back(std::byte{0});
    ExpectInvalid(image, "loaded span larger than PE SizeOfImage must fail");
    image.pop_back();

    ExpectInvalid(std::span{image}.first(DosPePointerOffset + 3),
                  "truncated DOS header must fail");

    image[0] = std::byte{'N'};
    ExpectInvalid(image, "invalid DOS signature must fail");
    image[0] = std::byte{'M'};

    WithChangedField(image, DosPePointerOffset, std::uint32_t{0x20}, [&] {
        ExpectInvalid(image, "PE header overlapping DOS header must fail");
    });
    WithChangedField(image, DosPePointerOffset, std::uint32_t{0xFFFFFFFF}, [&] {
        ExpectInvalid(image, "out-of-range PE offset must fail");
    });

    ExpectInvalid(std::span{image}.first(PeOffset + PeSignatureSize - 1),
                  "truncated PE signature must fail");

    image[PeOffset] = std::byte{'X'};
    ExpectInvalid(image, "invalid PE signature must fail");
    image[PeOffset] = std::byte{'P'};

    ExpectInvalid(std::span{image}.first(CoffOffset + 20 - 1),
                  "truncated COFF header must fail");

    WithChangedField(image, CoffOffset, std::uint16_t{0x014C}, [&] {
        ExpectInvalid(image, "x86 machine must fail");
    });
    WithChangedField(image, CoffOffset + 2, std::uint16_t{0}, [&] {
        ExpectInvalid(image, "zero section count must fail");
    });
    WithChangedField(image, CoffOffset + 2, std::uint16_t{0xFFFF}, [&] {
        ExpectInvalid(image, "section table beyond image must fail");
    });
    WithChangedField(image, CoffOffset + 16, std::uint16_t{59}, [&] {
        ExpectInvalid(image, "optional header too small for image bounds must fail");
    });
    WithChangedField(image, CoffOffset + 16, std::uint16_t{0xFFFF}, [&] {
        ExpectInvalid(image, "oversized optional header must fail");
    });
    ExpectInvalid(std::span{image}.first(OptionalOffset + OptionalSize - 1),
                  "truncated optional header must fail");
    WithChangedField(image, OptionalOffset, std::uint16_t{0x10B}, [&] {
        ExpectInvalid(image, "PE32 optional header must fail");
    });
    WithChangedField(image, OptionalOffset + 56, std::uint32_t{ImageSize + 1}, [&] {
        ExpectInvalid(image, "SizeOfImage larger than supplied span must fail");
    });
    WithChangedField(image, OptionalOffset + 56, std::uint32_t{0x200}, [&] {
        ExpectInvalid(image, "SizeOfImage smaller than headers must fail");
    });
    WithChangedField(image, OptionalOffset + 60, std::uint32_t{SectionOffset + 39}, [&] {
        ExpectInvalid(image, "SizeOfHeaders cutting through section table must fail");
    });
    WithChangedField(image, OptionalOffset + 60, std::uint32_t{SectionOffset + 40}, [&] {
        Check(FreeBuild::ValidateLoadedImage(image),
              "SizeOfHeaders exactly containing the section table must pass");
    });
    WithChangedField(image, OptionalOffset + 60, std::uint32_t{ImageSize + 1}, [&] {
        ExpectInvalid(image, "SizeOfHeaders beyond image must fail");
    });

    const auto shortSectionTableSize = SectionOffset + 40 - 1;
    WithChangedField(image, OptionalOffset + 56,
                     static_cast<std::uint32_t>(shortSectionTableSize), [&] {
        WithChangedField(image, OptionalOffset + 60,
                         static_cast<std::uint32_t>(shortSectionTableSize), [&] {
            ExpectInvalid(std::span{image}.first(shortSectionTableSize),
                          "truncated section table must fail");
        });
    });

    ExpectInvalid(std::span{image}.first(image.size() - 1),
                  "truncated loaded image span must fail");
    Check(FreeBuild::ValidateLoadedImage(image), "header mutations must restore cleanly");
}

void TestExecutableTextSectionBounds()
{
    auto image = MakeValidImage();
    constexpr auto buildObjectOffset = static_cast<std::uint32_t>(
        FreeBuild::BuildObjectCheckRva - TextRva);

    image[SectionOffset + 1] = std::byte{'d'};
    ExpectInvalid(image, "non-.text section must fail");
    image[SectionOffset + 1] = std::byte{'t'};

    WithChangedField(image, SectionOffset + 36, std::uint32_t{0x40000020}, [&] {
        ExpectInvalid(image, "non-executable .text must fail");
    });
    WithChangedField(image, SectionOffset + 8, buildObjectOffset - 1, [&] {
        ExpectInvalid(image,
                      "raw bytes must not extend loaded .text past VirtualSize");
    });
    WithChangedField(image, SectionOffset + 8, buildObjectOffset, [&] {
        ExpectInvalid(image,
                      "a target beginning exactly at the loaded .text end must fail");
    });
    WithChangedField(image, SectionOffset + 8, std::uint32_t{0}, [&] {
        ExpectInvalid(image,
                      "zero VirtualSize must fail even when raw bytes cover both targets");
    });
    WithChangedField(image, SectionOffset + 12, std::uint32_t{0xFFFFFFF0}, [&] {
        ExpectInvalid(image, "overflowing section RVA span must fail");
    });
    WithChangedField(image, SectionOffset + 8, std::uint32_t{ImageSize}, [&] {
        ExpectInvalid(image, "section extending beyond SizeOfImage must fail");
    });
    WithChangedField(image, SectionOffset + 16, std::uint32_t{ImageSize}, [&] {
        Check(FreeBuild::ValidateLoadedImage(image),
              "SizeOfRawData must not define the loaded .text extent");
    });
    constexpr auto exactTextStart = static_cast<std::uint32_t>(FreeBuild::BuildObjectCheckRva);
    constexpr auto exactTextEnd = static_cast<std::uint32_t>(
        FreeBuild::ConnectivitySupportReturnRva +
        FreeBuild::ConnectivitySupportReturnBytes.size());
    static_assert(exactTextEnd <= ImageSize);

    Put(image, SectionOffset + 12, exactTextStart);
    Put(image, SectionOffset + 8, exactTextEnd - exactTextStart);
    Put(image, SectionOffset + 16, std::uint32_t{0});
    Check(FreeBuild::ValidateLoadedImage(image),
          "targets exactly touching .text boundaries must pass");

    constexpr auto lateTextStart = exactTextStart + 1;
    Put(image, SectionOffset + 12, lateTextStart);
    Put(image, SectionOffset + 8, exactTextEnd - lateTextStart);
    ExpectInvalid(image, "BuildObject target below a valid .text lower bound must fail");

    Put(image, SectionOffset + 12, exactTextStart);
    Put(image, SectionOffset + 8, exactTextEnd - exactTextStart - 1);
    ExpectInvalid(image, "connectivity-support target crossing .text end must fail");

    Put(image, SectionOffset + 8, TextSize);
    Put(image, SectionOffset + 12, TextRva);
    Put(image, SectionOffset + 16, TextSize);

    Check(FreeBuild::ValidateLoadedImage(image), "section mutations must restore cleanly");
}

class TemporaryDirectory
{
public:
    TemporaryDirectory()
    {
        const auto unique = std::to_wstring(GetCurrentProcessId()) + L"-" +
                            std::to_wstring(GetTickCount64());
        path_ = std::filesystem::temp_directory_path() /
                (L"FreeBuildBuildContractTests-" + unique);
        std::filesystem::create_directory(path_);
    }

    ~TemporaryDirectory()
    {
        std::error_code ignored;
        std::filesystem::remove_all(path_, ignored);
    }

    TemporaryDirectory(const TemporaryDirectory&) = delete;
    TemporaryDirectory& operator=(const TemporaryDirectory&) = delete;

    [[nodiscard]] const std::filesystem::path& Path() const noexcept
    {
        return path_;
    }

private:
    std::filesystem::path path_;
};

void WriteFile(const std::filesystem::path& path, std::span<const std::byte> bytes)
{
    std::ofstream output(path, std::ios::binary | std::ios::trunc);
    output.write(reinterpret_cast<const char*>(bytes.data()),
                 static_cast<std::streamsize>(bytes.size()));
    if (!output)
    {
        std::abort();
    }
}

void TestSha256File()
{
    TemporaryDirectory temporary;

    const auto abcPath = temporary.Path() / L"abc.bin";
    constexpr std::array abc{
        std::byte{'a'}, std::byte{'b'}, std::byte{'c'}};
    WriteFile(abcPath, abc);

    const auto nativePath = abcPath.native();
    std::wstring nonNullTerminated = nativePath + L"-must-not-be-opened";
    const std::wstring_view exactView(nonNullTerminated.data(), nativePath.size());
    const auto abcHash = FreeBuild::Sha256File(exactView);
    Check(abcHash.has_value(), "abc hash must succeed for a non-NUL-terminated view");
    Check(abcHash && *abcHash ==
                         "BA7816BF8F01CFEA414140DE5DAE2223B00361A396177A9CB410FF61F20015AD",
          "abc hash must match the independent uppercase SHA-256 oracle");

    const auto missingHash = FreeBuild::Sha256File((temporary.Path() / L"missing.bin").native());
    Check(!missingHash.has_value(), "missing file must return an error");
    Check(!missingHash || missingHash.error() == FreeBuild::Sha256Error::FileOpen,
          "missing file must report FileOpen");

    constexpr std::size_t largeSize = 1024 * 1024 + 12345;
    std::vector<std::byte> large(largeSize);
    for (std::size_t index = 0; index < large.size(); ++index)
    {
        large[index] = static_cast<std::byte>(index % 251);
    }
    const auto largePath = temporary.Path() / L"multi-chunk.bin";
    WriteFile(largePath, large);
    const auto largeHash = FreeBuild::Sha256File(largePath.native());
    Check(largeHash.has_value(), "multi-chunk hash must succeed");
    Check(largeHash && *largeHash ==
                           "25725F5D46DBBC848B97EE51F503E4E7A7F93767CE57BC49011215DFA94CC6D8",
          "multi-chunk hash must match the fixed independent oracle");
}
}

int main()
{
    TestLockedConstants();
    TestPeOffsetLongSemantics();
    TestValidImageAndLockedByteMutations();
    TestPeHeaderAndImageBounds();
    TestExecutableTextSectionBounds();
    TestSha256File();
    return Failures == 0 ? EXIT_SUCCESS : EXIT_FAILURE;
}
