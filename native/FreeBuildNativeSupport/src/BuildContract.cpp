#include <FreeBuildNativeSupport/BuildContract.hpp>

#include <Windows.h>
#include <bcrypt.h>

#include <algorithm>
#include <array>
#include <cstddef>
#include <cstdint>
#include <limits>
#include <new>
#include <optional>
#include <string>
#include <type_traits>
#include <utility>
#include <vector>

namespace
{
constexpr std::size_t DosPePointerOffset = 0x3C;
constexpr std::size_t DosHeaderSize = 0x40;
constexpr std::size_t PeSignatureSize = 4;
constexpr std::size_t CoffHeaderSize = 20;
constexpr std::size_t SectionHeaderSize = 40;
constexpr std::size_t MinimumPe32PlusOptionalHeaderSize = 112;
constexpr std::size_t OptionalMagicOffset = 0;
constexpr std::size_t OptionalSizeOfImageOffset = 56;
constexpr std::size_t OptionalSizeOfHeadersOffset = 60;
constexpr std::uint16_t Amd64Machine = 0x8664;
constexpr std::uint16_t Pe32PlusMagic = 0x20B;
constexpr std::uint32_t SectionExecutable = 0x20000000;
constexpr std::size_t HashChunkSize = 1024 * 1024;

[[nodiscard]] bool ContainsRange(
    std::size_t containerSize,
    std::size_t offset,
    std::size_t length) noexcept
{
    return offset <= containerSize && length <= containerSize - offset;
}

[[nodiscard]] std::optional<std::size_t> CheckedAdd(
    std::size_t left,
    std::size_t right) noexcept
{
    if (right > std::numeric_limits<std::size_t>::max() - left)
    {
        return std::nullopt;
    }
    return left + right;
}

[[nodiscard]] std::optional<std::size_t> CheckedMultiply(
    std::size_t left,
    std::size_t right) noexcept
{
    if (left != 0 && right > std::numeric_limits<std::size_t>::max() / left)
    {
        return std::nullopt;
    }
    return left * right;
}

template <typename Value>
[[nodiscard]] std::optional<Value> ReadLittleEndian(
    std::span<const std::byte> image,
    std::size_t offset) noexcept
{
    static_assert(std::is_unsigned_v<Value>);
    if (!ContainsRange(image.size(), offset, sizeof(Value)))
    {
        return std::nullopt;
    }

    Value value = 0;
    for (std::size_t index = 0; index < sizeof(Value); ++index)
    {
        value |= static_cast<Value>(std::to_integer<unsigned char>(image[offset + index]))
                 << (index * 8);
    }
    return value;
}

[[nodiscard]] bool HasPeSignature(
    std::span<const std::byte> image,
    std::size_t offset) noexcept
{
    constexpr std::array signature{
        std::byte{'P'}, std::byte{'E'}, std::byte{0}, std::byte{0}};
    return ContainsRange(image.size(), offset, signature.size()) &&
           std::equal(signature.begin(), signature.end(), image.begin() + offset);
}

[[nodiscard]] bool HasTextName(
    std::span<const std::byte> image,
    std::size_t offset) noexcept
{
    constexpr std::array name{
        std::byte{'.'}, std::byte{'t'}, std::byte{'e'}, std::byte{'x'},
        std::byte{'t'}, std::byte{0}, std::byte{0}, std::byte{0}};
    return ContainsRange(image.size(), offset, name.size()) &&
           std::equal(name.begin(), name.end(), image.begin() + offset);
}

[[nodiscard]] bool TargetInsideSection(
    std::uintptr_t targetRva,
    std::size_t targetSize,
    std::uint64_t sectionStart,
    std::uint64_t sectionEnd) noexcept
{
    const auto targetStart = static_cast<std::uint64_t>(targetRva);
    if (targetStart < sectionStart || targetStart > sectionEnd)
    {
        return false;
    }
    return targetSize <= sectionEnd - targetStart;
}

class FileHandle
{
public:
    explicit FileHandle(HANDLE handle) noexcept : handle_(handle) {}

    ~FileHandle()
    {
        if (handle_ != INVALID_HANDLE_VALUE)
        {
            CloseHandle(handle_);
        }
    }

    FileHandle(const FileHandle&) = delete;
    FileHandle& operator=(const FileHandle&) = delete;

    [[nodiscard]] HANDLE Get() const noexcept
    {
        return handle_;
    }

private:
    HANDLE handle_ = INVALID_HANDLE_VALUE;
};

class AlgorithmHandle
{
public:
    AlgorithmHandle() noexcept = default;

    ~AlgorithmHandle()
    {
        if (handle_ != nullptr)
        {
            BCryptCloseAlgorithmProvider(handle_, 0);
        }
    }

    AlgorithmHandle(const AlgorithmHandle&) = delete;
    AlgorithmHandle& operator=(const AlgorithmHandle&) = delete;

    [[nodiscard]] BCRYPT_ALG_HANDLE* Address() noexcept
    {
        return &handle_;
    }

    [[nodiscard]] BCRYPT_ALG_HANDLE Get() const noexcept
    {
        return handle_;
    }

private:
    BCRYPT_ALG_HANDLE handle_ = nullptr;
};

class HashHandle
{
public:
    HashHandle() noexcept = default;

    ~HashHandle()
    {
        if (handle_ != nullptr)
        {
            BCryptDestroyHash(handle_);
        }
    }

    HashHandle(const HashHandle&) = delete;
    HashHandle& operator=(const HashHandle&) = delete;

    [[nodiscard]] BCRYPT_HASH_HANDLE* Address() noexcept
    {
        return &handle_;
    }

    [[nodiscard]] BCRYPT_HASH_HANDLE Get() const noexcept
    {
        return handle_;
    }

private:
    BCRYPT_HASH_HANDLE handle_ = nullptr;
};

[[nodiscard]] bool ReadAlgorithmProperty(
    BCRYPT_ALG_HANDLE algorithm,
    const wchar_t* property,
    ULONG& value) noexcept
{
    ULONG bytesWritten = 0;
    return BCRYPT_SUCCESS(BCryptGetProperty(
               algorithm,
               property,
               reinterpret_cast<PUCHAR>(&value),
               sizeof(value),
               &bytesWritten,
               0)) &&
           bytesWritten == sizeof(value);
}
}

namespace FreeBuild
{
bool ValidateLoadedImage(std::span<const std::byte> image) noexcept
{
    if (!ContainsRange(image.size(), 0, DosHeaderSize) ||
        image[0] != std::byte{'M'} || image[1] != std::byte{'Z'})
    {
        return false;
    }

    const auto rawPeOffset = ReadLittleEndian<std::uint32_t>(image, DosPePointerOffset);
    const auto peOffsetValue = rawPeOffset ? Detail::CheckedPeOffset(*rawPeOffset) : std::nullopt;
    if (!peOffsetValue || *peOffsetValue < DosHeaderSize)
    {
        return false;
    }
    const auto peOffset = static_cast<std::size_t>(*peOffsetValue);
    const auto coffOffset = CheckedAdd(peOffset, PeSignatureSize);
    if (!coffOffset || !HasPeSignature(image, peOffset) ||
        !ContainsRange(image.size(), *coffOffset, CoffHeaderSize))
    {
        return false;
    }

    const auto machine = ReadLittleEndian<std::uint16_t>(image, *coffOffset);
    const auto sectionCount = ReadLittleEndian<std::uint16_t>(image, *coffOffset + 2);
    const auto optionalSize = ReadLittleEndian<std::uint16_t>(image, *coffOffset + 16);
    if (!machine || *machine != Amd64Machine || !sectionCount || *sectionCount == 0 ||
        !optionalSize || *optionalSize < MinimumPe32PlusOptionalHeaderSize)
    {
        return false;
    }

    const auto optionalOffset = CheckedAdd(*coffOffset, CoffHeaderSize);
    if (!optionalOffset || !ContainsRange(image.size(), *optionalOffset, *optionalSize))
    {
        return false;
    }
    const auto magic = ReadLittleEndian<std::uint16_t>(
        image, *optionalOffset + OptionalMagicOffset);
    const auto sizeOfImage = ReadLittleEndian<std::uint32_t>(
        image, *optionalOffset + OptionalSizeOfImageOffset);
    const auto sizeOfHeaders = ReadLittleEndian<std::uint32_t>(
        image, *optionalOffset + OptionalSizeOfHeadersOffset);
    if (!magic || *magic != Pe32PlusMagic || !sizeOfImage || *sizeOfImage == 0 ||
        *sizeOfImage != image.size() || !sizeOfHeaders || *sizeOfHeaders > *sizeOfImage)
    {
        return false;
    }

    const auto sectionTableOffset = CheckedAdd(*optionalOffset, *optionalSize);
    const auto sectionTableSize = CheckedMultiply(*sectionCount, SectionHeaderSize);
    if (!sectionTableOffset || !sectionTableSize ||
        !ContainsRange(image.size(), *sectionTableOffset, *sectionTableSize) ||
        *sectionTableOffset > *sizeOfHeaders ||
        *sectionTableSize > *sizeOfHeaders - *sectionTableOffset)
    {
        return false;
    }

    bool targetsInsideExecutableText = false;
    for (std::size_t index = 0; index < *sectionCount; ++index)
    {
        const auto sectionDelta = CheckedMultiply(index, SectionHeaderSize);
        if (!sectionDelta)
        {
            return false;
        }
        const auto sectionOffset = CheckedAdd(*sectionTableOffset, *sectionDelta);
        if (!sectionOffset || !ContainsRange(image.size(), *sectionOffset, SectionHeaderSize))
        {
            return false;
        }

        const auto virtualSize = ReadLittleEndian<std::uint32_t>(image, *sectionOffset + 8);
        const auto virtualAddress = ReadLittleEndian<std::uint32_t>(image, *sectionOffset + 12);
        const auto characteristics = ReadLittleEndian<std::uint32_t>(image, *sectionOffset + 36);
        if (!virtualSize || !virtualAddress || !characteristics)
        {
            return false;
        }

        const auto sectionStart = static_cast<std::uint64_t>(*virtualAddress);
        const auto sectionEnd = sectionStart + static_cast<std::uint64_t>(*virtualSize);
        if (*virtualSize == 0 || sectionEnd > *sizeOfImage || sectionEnd > image.size())
        {
            return false;
        }

        if (HasTextName(image, *sectionOffset) &&
            (*characteristics & SectionExecutable) != 0 &&
            TargetInsideSection(
                BuildObjectCheckRva,
                BuildObjectCheckBytes.size(),
                sectionStart,
                sectionEnd) &&
            TargetInsideSection(
                CheckerRva,
                CheckerBytes.size(),
                sectionStart,
                sectionEnd) &&
            TargetInsideSection(
                AuthorityOverlapCallRva,
                AuthorityOverlapCheckBytes.size(),
                sectionStart,
                sectionEnd) &&
            TargetInsideSection(
                AuthorityFinalResultCheckRva,
                AuthorityFinalResultCheckBytes.size(),
                sectionStart,
                sectionEnd) &&
            TargetInsideSection(
                ConnectivitySupportReturnRva,
                ConnectivitySupportReturnBytes.size(),
                sectionStart,
                sectionEnd))
        {
            targetsInsideExecutableText = true;
        }
    }

    if (!targetsInsideExecutableText ||
        !ContainsRange(image.size(), BuildObjectCheckRva, BuildObjectCheckBytes.size()) ||
        !ContainsRange(image.size(), CheckerRva, CheckerBytes.size()) ||
        !ContainsRange(
            image.size(),
            AuthorityOverlapCallRva,
            AuthorityOverlapCheckBytes.size()) ||
        !ContainsRange(
            image.size(),
            AuthorityFinalResultCheckRva,
            AuthorityFinalResultCheckBytes.size()) ||
        !ContainsRange(
            image.size(),
            ConnectivitySupportReturnRva,
            ConnectivitySupportReturnBytes.size()))
    {
        return false;
    }

    return std::equal(
               BuildObjectCheckBytes.begin(),
               BuildObjectCheckBytes.end(),
               image.begin() + BuildObjectCheckRva) &&
           std::equal(
               CheckerBytes.begin(),
               CheckerBytes.end(),
               image.begin() + CheckerRva) &&
           std::equal(
               AuthorityOverlapCheckBytes.begin(),
               AuthorityOverlapCheckBytes.end(),
               image.begin() + AuthorityOverlapCallRva) &&
           std::equal(
               AuthorityFinalResultCheckBytes.begin(),
               AuthorityFinalResultCheckBytes.end(),
               image.begin() + AuthorityFinalResultCheckRva) &&
           std::equal(
               ConnectivitySupportReturnBytes.begin(),
               ConnectivitySupportReturnBytes.end(),
               image.begin() + ConnectivitySupportReturnRva);
}

Sha256Result Sha256File(std::wstring_view path) noexcept
{
    try
    {
        const std::wstring ownedPath(path);
        FileHandle file(CreateFileW(
            ownedPath.c_str(),
            GENERIC_READ,
            FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
            nullptr,
            OPEN_EXISTING,
            FILE_ATTRIBUTE_NORMAL | FILE_FLAG_SEQUENTIAL_SCAN,
            nullptr));
        if (file.Get() == INVALID_HANDLE_VALUE)
        {
            return std::unexpected(Sha256Error::FileOpen);
        }

        AlgorithmHandle algorithm;
        if (!BCRYPT_SUCCESS(BCryptOpenAlgorithmProvider(
                algorithm.Address(), BCRYPT_SHA256_ALGORITHM, nullptr, 0)))
        {
            return std::unexpected(Sha256Error::CryptoProvider);
        }

        ULONG objectSize = 0;
        ULONG digestSize = 0;
        if (!ReadAlgorithmProperty(algorithm.Get(), BCRYPT_OBJECT_LENGTH, objectSize) ||
            !ReadAlgorithmProperty(algorithm.Get(), BCRYPT_HASH_LENGTH, digestSize) ||
            digestSize != 32)
        {
            return std::unexpected(Sha256Error::CryptoProperty);
        }

        std::vector<UCHAR> hashObject(objectSize);
        HashHandle hash;
        if (!BCRYPT_SUCCESS(BCryptCreateHash(
                algorithm.Get(),
                hash.Address(),
                hashObject.data(),
                static_cast<ULONG>(hashObject.size()),
                nullptr,
                0,
                0)))
        {
            return std::unexpected(Sha256Error::CryptoHashCreate);
        }

        std::vector<UCHAR> buffer(HashChunkSize);
        for (;;)
        {
            DWORD bytesRead = 0;
            if (!ReadFile(
                    file.Get(),
                    buffer.data(),
                    static_cast<DWORD>(buffer.size()),
                    &bytesRead,
                    nullptr))
            {
                return std::unexpected(Sha256Error::FileRead);
            }
            if (bytesRead == 0)
            {
                break;
            }
            if (!BCRYPT_SUCCESS(BCryptHashData(hash.Get(), buffer.data(), bytesRead, 0)))
            {
                return std::unexpected(Sha256Error::CryptoHashUpdate);
            }
        }

        std::array<UCHAR, 32> digest{};
        if (!BCRYPT_SUCCESS(BCryptFinishHash(
                hash.Get(), digest.data(), static_cast<ULONG>(digest.size()), 0)))
        {
            return std::unexpected(Sha256Error::CryptoHashFinish);
        }

        constexpr std::string_view digits = "0123456789ABCDEF";
        std::string result(digest.size() * 2, '\0');
        for (std::size_t index = 0; index < digest.size(); ++index)
        {
            result[index * 2] = digits[digest[index] >> 4];
            result[index * 2 + 1] = digits[digest[index] & 0x0F];
        }
        return result;
    }
    catch (const std::bad_alloc&)
    {
        return std::unexpected(Sha256Error::OutOfMemory);
    }
    catch (...)
    {
        return std::unexpected(Sha256Error::Unexpected);
    }
}
}
