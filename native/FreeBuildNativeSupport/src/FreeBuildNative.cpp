#include <FreeBuildNativeSupport/BuildContract.hpp>
#include <FreeBuildNativeSupport/InstallSequence.hpp>
#include <FreeBuildNativeSupport/ResultPolicy.hpp>

#include <safetyhook/inline_hook.hpp>
#include <safetyhook/mid_hook.hpp>

#include <Windows.h>
#include <Psapi.h>

#include <algorithm>
#include <array>
#include <atomic>
#include <charconv>
#include <cstddef>
#include <cstdint>
#include <memory>
#include <mutex>
#include <span>
#include <string>
#include <string_view>
#include <system_error>
#include <utility>
#include <vector>

struct lua_State;

namespace
{
void InitializeNativeSupport();
void StoreTerminalFailure() noexcept;
void ReplayStatusLogLocked() noexcept;

SRWLOCK statusLogLock = SRWLOCK_INIT;
}

extern "C" __declspec(dllexport)
int __cdecl luaopen_FreeBuildNative(lua_State*) noexcept
{
    static std::once_flag once;
    static std::atomic<bool> callOnceFailed = false;

    AcquireSRWLockExclusive(&statusLogLock);
    if (!callOnceFailed.load(std::memory_order_acquire))
    {
        try
        {
            std::call_once(once, [] {
                try
                {
                    InitializeNativeSupport();
                }
                catch (...)
                {
                    StoreTerminalFailure();
                }
            });
        }
        catch (...)
        {
            callOnceFailed.store(true, std::memory_order_release);
            StoreTerminalFailure();
        }
    }
    ReplayStatusLogLocked();
    ReleaseSRWLockExclusive(&statusLogLock);
    return 0;
}

namespace
{
using InstallCheckFunction = std::uint8_t(__fastcall*)(void*);

constexpr std::size_t MaximumModulePath = 32768;
constexpr std::uint8_t PendingTerminalStatus = 0xFF;
constexpr std::wstring_view StatusLogName = L"FreeBuildNative.status.log";
constexpr std::string_view TargetFlushWarning =
    "[FreeBuildNativeSupport] NATIVE_WARNING=TARGET_CACHE_FLUSH_FAILED";

static_assert(FreeBuild::ExpectedFileSize == 158141000);
static_assert(
    FreeBuild::ExpectedSha256 ==
    "034664F448E5F425A3BC6418E333DFAE04671A861B9DFB699BB87E4BDB3AE1C2");
static_assert(FreeBuild::CheckerRva == 0x2E8D9C0);
static_assert(FreeBuild::BuildObjectCheckRva == 0x2C304BF);
static_assert(FreeBuild::AuthorityOverlapDecisionRva == 0x310F42F);
static_assert(FreeBuild::AuthorityFinalResultRva == 0x310FC4F);
static_assert(FreeBuild::ConnectivitySupportReturnRva == 0x3162778);

constexpr std::size_t AuthorityOverlapInstructionSpan = 7;
constexpr std::size_t AuthorityFinalResultStackOffset = 0x50;

constinit std::byte moduleAddressAnchor{};
std::array<wchar_t, MaximumModulePath> statusLogPath{};
bool statusLogPathReady = false;
std::atomic<std::uint8_t> terminalStatus = PendingTerminalStatus;
std::atomic<bool> targetCacheFlushFailed = false;
std::atomic<bool> hooksArmed = false;
std::atomic<InstallCheckFunction> originalInstallCheck = nullptr;
std::atomic<std::uint64_t> conversionCount = 0;
std::atomic<std::uint64_t> authorityOverlapCount = 0;
std::atomic<std::uint64_t> authorityFinalResultCount = 0;
std::atomic<std::uint64_t> connectivitySupportConversionCount = 0;

class ScopedHandle
{
public:
    explicit ScopedHandle(HANDLE handle) noexcept : handle_(handle) {}

    ~ScopedHandle()
    {
        if (handle_ != INVALID_HANDLE_VALUE)
        {
            CloseHandle(handle_);
        }
    }

    ScopedHandle(const ScopedHandle&) = delete;
    ScopedHandle& operator=(const ScopedHandle&) = delete;

    [[nodiscard]] HANDLE Get() const noexcept
    {
        return handle_;
    }

private:
    HANDLE handle_ = INVALID_HANDLE_VALUE;
};

[[nodiscard]] LPCWSTR ModuleAddress() noexcept
{
    return reinterpret_cast<LPCWSTR>(&moduleAddressAnchor);
}

[[nodiscard]] bool GetModulePath(HMODULE module, std::wstring& path) noexcept
{
    try
    {
        std::size_t capacity = 260;
        for (;;)
        {
            std::vector<wchar_t> buffer(capacity);
            const auto characters = GetModuleFileNameW(
                module, buffer.data(), static_cast<DWORD>(buffer.size()));
            if (characters == 0)
            {
                return false;
            }
            if (characters < buffer.size())
            {
                path.assign(buffer.data(), characters);
                return true;
            }
            if (capacity == MaximumModulePath)
            {
                return false;
            }
            capacity = std::min(capacity * 2, MaximumModulePath);
        }
    }
    catch (...)
    {
        return false;
    }
}

[[nodiscard]] bool ResolveStatusLogPathLocked() noexcept
{
    try
    {
        if (statusLogPathReady)
        {
            return true;
        }

        HMODULE helper = nullptr;
        if (!GetModuleHandleExW(
                GET_MODULE_HANDLE_EX_FLAG_FROM_ADDRESS |
                    GET_MODULE_HANDLE_EX_FLAG_UNCHANGED_REFCOUNT,
                ModuleAddress(),
                &helper))
        {
            return false;
        }

        std::wstring path;
        if (!GetModulePath(helper, path))
        {
            return false;
    }
    const auto separator = path.find_last_of(L"\\/");
    if (separator == std::wstring::npos)
    {
        return false;
    }
    const auto fileNameOffset = separator + 1;
        path.replace(fileNameOffset, std::wstring::npos, StatusLogName);
        if (path.size() + 1 > statusLogPath.size())
        {
            return false;
        }

        std::copy(path.begin(), path.end(), statusLogPath.begin());
        statusLogPath[path.size()] = L'\0';
        statusLogPathReady = true;
        return true;
    }
    catch (...)
    {
        return false;
    }
}

[[nodiscard]] bool WriteRecord(HANDLE file, std::string_view line) noexcept
{
    std::array<char, 192> record{};
    if (line.size() + 2 > record.size())
    {
        return false;
    }
    std::copy(line.begin(), line.end(), record.begin());
    record[line.size()] = '\r';
    record[line.size() + 1] = '\n';

    DWORD written = 0;
    const auto requested = static_cast<DWORD>(line.size() + 2);
    return WriteFile(
        file,
        record.data(),
        requested,
        &written,
        nullptr) != FALSE &&
           written == requested;
}

[[nodiscard]] std::string_view StatusLine(FreeBuild::NativeStatus status) noexcept
{
    switch (status)
    {
    case FreeBuild::NativeStatus::HookActive:
        return "[FreeBuildNativeSupport] NATIVE_STATUS=HOOK_ACTIVE";
    case FreeBuild::NativeStatus::UnsupportedBuild:
        return "[FreeBuildNativeSupport] NATIVE_STATUS=UNSUPPORTED_BUILD";
    case FreeBuild::NativeStatus::PinFailed:
        return "[FreeBuildNativeSupport] NATIVE_STATUS=PIN_FAILED";
    case FreeBuild::NativeStatus::HookFailed:
        return "[FreeBuildNativeSupport] NATIVE_STATUS=HOOK_FAILED";
    }
    return "[FreeBuildNativeSupport] NATIVE_STATUS=HOOK_FAILED";
}

void StoreTerminalStatus(FreeBuild::NativeStatus status) noexcept
{
    terminalStatus.store(static_cast<std::uint8_t>(status), std::memory_order_release);
}

void StoreTerminalFailure() noexcept
{
    auto expected = PendingTerminalStatus;
    static_cast<void>(terminalStatus.compare_exchange_strong(
        expected,
        static_cast<std::uint8_t>(FreeBuild::NativeStatus::HookFailed),
        std::memory_order_release,
        std::memory_order_relaxed));
}

[[nodiscard]] FreeBuild::NativeStatus LoadTerminalStatus() noexcept
{
    const auto value = terminalStatus.load(std::memory_order_acquire);
    if (value > static_cast<std::uint8_t>(FreeBuild::NativeStatus::HookActive))
    {
        return FreeBuild::NativeStatus::HookFailed;
    }
    return static_cast<FreeBuild::NativeStatus>(value);
}

void ReplayStatusLogLocked() noexcept
{
    if (!ResolveStatusLogPathLocked())
    {
        return;
    }

    const ScopedHandle file(CreateFileW(
        statusLogPath.data(),
        GENERIC_WRITE,
        FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
        nullptr,
        CREATE_ALWAYS,
        FILE_ATTRIBUTE_NORMAL,
        nullptr));
    if (file.Get() == INVALID_HANDLE_VALUE)
    {
        return;
    }

    if (!WriteRecord(file.Get(), StatusLine(LoadTerminalStatus())))
    {
        return;
    }
    if (targetCacheFlushFailed.load(std::memory_order_acquire))
    {
        static_cast<void>(WriteRecord(file.Get(), TargetFlushWarning));
    }
}

void AppendGateLogLocked(std::string_view line) noexcept
{
    if (!statusLogPathReady)
    {
        return;
    }

    const ScopedHandle file(CreateFileW(
        statusLogPath.data(),
        FILE_APPEND_DATA,
        FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
        nullptr,
        OPEN_ALWAYS,
        FILE_ATTRIBUTE_NORMAL,
        nullptr));
    if (file.Get() != INVALID_HANDLE_VALUE)
    {
        static_cast<void>(WriteRecord(file.Get(), line));
    }
}

void LogGateConversion(std::uint64_t count) noexcept
{
    constexpr std::string_view prefix =
        "[FreeBuildNativeSupport] NATIVE_GATE original=25 override=60 count=";
    std::array<char, 128> line{};
    std::copy(prefix.begin(), prefix.end(), line.begin());
    const auto converted = std::to_chars(
        line.data() + prefix.size(), line.data() + line.size(), count);
    if (converted.ec != std::errc{})
    {
        return;
    }

    AcquireSRWLockExclusive(&statusLogLock);
    AppendGateLogLocked(std::string_view(
        line.data(), static_cast<std::size_t>(converted.ptr - line.data())));
    ReleaseSRWLockExclusive(&statusLogLock);
}

void LogAuthorityOverlap(bool before, std::uint64_t count) noexcept
{
    constexpr std::string_view prefix =
        "[FreeBuildNativeSupport] NATIVE_AUTH_OVERLAP before=";
    constexpr std::string_view suffix = " after=0 count=";
    std::array<char, 160> line{};
    auto* position = std::copy(prefix.begin(), prefix.end(), line.data());
    *position++ = before ? '1' : '0';
    position = std::copy(suffix.begin(), suffix.end(), position);
    const auto converted =
        std::to_chars(position, line.data() + line.size(), count);
    if (converted.ec != std::errc{})
    {
        return;
    }

    AcquireSRWLockExclusive(&statusLogLock);
    AppendGateLogLocked(std::string_view(
        line.data(), static_cast<std::size_t>(converted.ptr - line.data())));
    ReleaseSRWLockExclusive(&statusLogLock);
}

void LogAuthorityFinalResult(std::uint8_t result, std::uint64_t count) noexcept
{
    constexpr std::string_view prefix =
        "[FreeBuildNativeSupport] NATIVE_AUTH_FINAL result=";
    constexpr std::string_view suffix = " count=";
    std::array<char, 160> line{};
    auto converted = std::to_chars(
        line.data() + prefix.size(),
        line.data() + line.size(),
        static_cast<unsigned>(result));
    if (converted.ec != std::errc{})
    {
        return;
    }
    std::copy(prefix.begin(), prefix.end(), line.begin());
    auto* position = std::copy(suffix.begin(), suffix.end(), converted.ptr);
    converted = std::to_chars(position, line.data() + line.size(), count);
    if (converted.ec != std::errc{})
    {
        return;
    }

    AcquireSRWLockExclusive(&statusLogLock);
    AppendGateLogLocked(std::string_view(
        line.data(), static_cast<std::size_t>(converted.ptr - line.data())));
    ReleaseSRWLockExclusive(&statusLogLock);
}

void LogConnectivitySupportConversion(std::uint64_t count) noexcept
{
    constexpr std::string_view prefix =
        "[FreeBuildNativeSupport] NATIVE_CONNECTIVITY original=0 override=1 count=";
    std::array<char, 160> line{};
    std::copy(prefix.begin(), prefix.end(), line.begin());
    const auto converted = std::to_chars(
        line.data() + prefix.size(), line.data() + line.size(), count);
    if (converted.ec != std::errc{})
    {
        return;
    }

    AcquireSRWLockExclusive(&statusLogLock);
    AppendGateLogLocked(std::string_view(
        line.data(), static_cast<std::size_t>(converted.ptr - line.data())));
    ReleaseSRWLockExclusive(&statusLogLock);
}

[[nodiscard]] std::uint8_t __fastcall HookedInstallCheck(void* checker) noexcept
{
    const auto originalFunction =
        originalInstallCheck.load(std::memory_order_acquire);
    if (originalFunction == nullptr)
    {
        return FreeBuild::LackSupport;
    }

    const auto original = originalFunction(checker);
    if (!hooksArmed.load(std::memory_order_acquire))
    {
        return original;
    }
    const auto translated = FreeBuild::TranslateInstallResult(original);
    if (original == FreeBuild::LackSupport)
    {
        const auto count = conversionCount.fetch_add(1, std::memory_order_relaxed) + 1;
        if (FreeBuild::ShouldLogConversionCount(count))
        {
            LogGateConversion(count);
        }
    }
    return translated;
}

void SuppressAuthorityOverlap(safetyhook::Context& context) noexcept
{
    if (!hooksArmed.load(std::memory_order_acquire))
    {
        return;
    }
    const auto before = (context.rax & std::uintptr_t{0xFF}) != 0;
    const auto count =
        authorityOverlapCount.fetch_add(1, std::memory_order_relaxed) + 1;
    if (FreeBuild::ShouldLogDiagnosticCount(count))
    {
        LogAuthorityOverlap(before, count);
    }
    context.rax = FreeBuild::ClearAuthorityOverlapBoolean(context.rax);
}

void ObserveAuthorityFinalResult(safetyhook::Context& context) noexcept
{
    if (!hooksArmed.load(std::memory_order_acquire))
    {
        return;
    }
    const auto result = *reinterpret_cast<const std::uint8_t*>(
        context.rsp + AuthorityFinalResultStackOffset);
    const auto count =
        authorityFinalResultCount.fetch_add(1, std::memory_order_relaxed) + 1;
    if (FreeBuild::ShouldLogDiagnosticCount(count))
    {
        LogAuthorityFinalResult(result, count);
    }
}

void RaiseConnectivitySupportLevel(safetyhook::Context& context) noexcept
{
    if (!hooksArmed.load(std::memory_order_acquire))
    {
        return;
    }
    const auto raised =
        FreeBuild::RaiseZeroConnectivitySupportLevel(context.rsi);
    if (raised == context.rsi)
    {
        return;
    }

    context.rsi = raised;
    const auto count =
        connectivitySupportConversionCount.fetch_add(
            1, std::memory_order_relaxed) +
        1;
    if (FreeBuild::ShouldLogDiagnosticCount(count))
    {
        LogConnectivitySupportConversion(count);
    }
}

class InstallationOperations
{
public:
    [[nodiscard]] bool Validate() noexcept
    {
        try
        {
            const HMODULE mainModule = GetModuleHandleW(nullptr);
            if (mainModule == nullptr)
            {
                return false;
            }

            std::wstring executablePath;
            if (!GetModulePath(mainModule, executablePath))
            {
                return false;
            }

            const ScopedHandle identityGuard(CreateFileW(
                executablePath.c_str(),
                GENERIC_READ | FILE_READ_ATTRIBUTES,
                FILE_SHARE_READ,
                nullptr,
                OPEN_EXISTING,
                FILE_ATTRIBUTE_NORMAL | FILE_FLAG_SEQUENTIAL_SCAN,
                nullptr));
            if (identityGuard.Get() == INVALID_HANDLE_VALUE)
            {
                return false;
            }

            LARGE_INTEGER fileSize{};
            if (!GetFileSizeEx(identityGuard.Get(), &fileSize) ||
                fileSize.QuadPart != static_cast<LONGLONG>(FreeBuild::ExpectedFileSize))
            {
                return false;
            }

            const auto digest = FreeBuild::Sha256File(executablePath);
            if (!digest || *digest != FreeBuild::ExpectedSha256)
            {
                return false;
            }

            MODULEINFO moduleInformation{};
            if (!K32GetModuleInformation(
                    GetCurrentProcess(),
                    mainModule,
                    &moduleInformation,
                    sizeof(moduleInformation)) ||
                moduleInformation.lpBaseOfDll != mainModule ||
                moduleInformation.SizeOfImage == 0)
            {
                return false;
            }

            const auto image = std::span<const std::byte>(
                reinterpret_cast<const std::byte*>(moduleInformation.lpBaseOfDll),
                moduleInformation.SizeOfImage);
            if (!FreeBuild::ValidateLoadedImage(image))
            {
                return false;
            }

            target_ = reinterpret_cast<std::byte*>(moduleInformation.lpBaseOfDll) +
                      FreeBuild::CheckerRva;
            authorityOverlapTarget_ =
                reinterpret_cast<std::byte*>(moduleInformation.lpBaseOfDll) +
                FreeBuild::AuthorityOverlapDecisionRva;
            authorityFinalResultTarget_ =
                reinterpret_cast<std::byte*>(moduleInformation.lpBaseOfDll) +
                FreeBuild::AuthorityFinalResultRva;
            connectivitySupportReturnTarget_ =
                reinterpret_cast<std::byte*>(moduleInformation.lpBaseOfDll) +
                FreeBuild::ConnectivitySupportReturnRva;
            return true;
        }
        catch (...)
        {
            return false;
        }
    }

    [[nodiscard]] bool Pin() noexcept
    {
        HMODULE pinnedHelper = nullptr;
        return GetModuleHandleExW(
                   GET_MODULE_HANDLE_EX_FLAG_FROM_ADDRESS |
                       GET_MODULE_HANDLE_EX_FLAG_PIN,
                   ModuleAddress(),
                   &pinnedHelper) != FALSE;
    }

    [[nodiscard]] bool CreateDisabledHook() noexcept
    {
        try
        {
            auto created = safetyhook::InlineHook::create(
                target_,
                &HookedInstallCheck,
                safetyhook::InlineHook::StartDisabled);
            if (!created)
            {
                return false;
            }
            candidate_ =
                std::make_unique<safetyhook::InlineHook>(std::move(*created));

            auto authorityOverlapCreated = safetyhook::MidHook::create(
                authorityOverlapTarget_,
                &SuppressAuthorityOverlap,
                safetyhook::MidHook::StartDisabled);
            if (!authorityOverlapCreated)
            {
                candidate_.reset();
                return false;
            }
            authorityOverlapCandidate_ =
                std::make_unique<safetyhook::MidHook>(
                    std::move(*authorityOverlapCreated));

            auto authorityFinalResultCreated = safetyhook::MidHook::create(
                authorityFinalResultTarget_,
                &ObserveAuthorityFinalResult,
                safetyhook::MidHook::StartDisabled);
            if (!authorityFinalResultCreated)
            {
                authorityOverlapCandidate_.reset();
                candidate_.reset();
                return false;
            }
            authorityFinalResultCandidate_ =
                std::make_unique<safetyhook::MidHook>(
                    std::move(*authorityFinalResultCreated));

            auto connectivitySupportCreated = safetyhook::MidHook::create(
                connectivitySupportReturnTarget_,
                &RaiseConnectivitySupportLevel,
                safetyhook::MidHook::StartDisabled);
            if (!connectivitySupportCreated)
            {
                authorityFinalResultCandidate_.reset();
                authorityOverlapCandidate_.reset();
                candidate_.reset();
                return false;
            }
            connectivitySupportCandidate_ =
                std::make_unique<safetyhook::MidHook>(
                    std::move(*connectivitySupportCreated));
            return true;
        }
        catch (...)
        {
            connectivitySupportCandidate_.reset();
            authorityFinalResultCandidate_.reset();
            authorityOverlapCandidate_.reset();
            candidate_.reset();
            return false;
        }
    }

    [[nodiscard]] bool PrepareTrampoline() noexcept
    {
        if (!candidate_ || !candidate_->trampoline() ||
            !authorityOverlapCandidate_ || !authorityFinalResultCandidate_ ||
            !connectivitySupportCandidate_)
        {
            return false;
        }

        constexpr std::array<std::uint8_t, AuthorityOverlapInstructionSpan>
            expectedAuthorityOverlapBytes{0x84, 0xC0, 0x74, 0x03, 0x40, 0xB7, 0x1E};
        const auto& authorityOverlapOriginal =
            authorityOverlapCandidate_->original_bytes();
        if (authorityOverlapOriginal.size() != expectedAuthorityOverlapBytes.size() ||
            !std::equal(
                authorityOverlapOriginal.begin(),
                authorityOverlapOriginal.end(),
                expectedAuthorityOverlapBytes.begin()))
        {
            return false;
        }

        constexpr std::array<std::uint8_t, 7> expectedAuthorityFinalResultBytes{
            0x49, 0x8B, 0x87, 0xA0, 0x00, 0x00, 0x00};
        const auto& authorityFinalResultOriginal =
            authorityFinalResultCandidate_->original_bytes();
        if (authorityFinalResultOriginal.size() !=
                expectedAuthorityFinalResultBytes.size() ||
            !std::equal(
                authorityFinalResultOriginal.begin(),
                authorityFinalResultOriginal.end(),
                expectedAuthorityFinalResultBytes.begin()))
        {
            return false;
        }

        constexpr std::array<std::uint8_t, 7> expectedConnectivitySupportBytes{
            0x8B, 0xC6, 0x0F, 0x28, 0x74, 0x24, 0x50};
        const auto& connectivitySupportOriginal =
            connectivitySupportCandidate_->original_bytes();
        if (connectivitySupportOriginal.size() !=
                expectedConnectivitySupportBytes.size() ||
            !std::equal(
                connectivitySupportOriginal.begin(),
                connectivitySupportOriginal.end(),
                expectedConnectivitySupportBytes.begin()))
        {
            return false;
        }

        const auto& trampoline = candidate_->trampoline();
        return FlushInstructionCache(
                   GetCurrentProcess(), trampoline.data(), trampoline.size()) != FALSE &&
               FlushInstructionCache(GetCurrentProcess(), nullptr, 0) != FALSE;
    }

    [[nodiscard]] bool PublishOriginal() noexcept
    {
        if (!candidate_)
        {
            return false;
        }
        const auto original = candidate_->original<InstallCheckFunction>();
        if (original == nullptr)
        {
            return false;
        }
        originalInstallCheck.store(original, std::memory_order_release);
        return true;
    }

    [[nodiscard]] bool EnableHook() noexcept
    {
        if (!candidate_ || !authorityOverlapCandidate_ ||
            !authorityFinalResultCandidate_ || !connectivitySupportCandidate_)
        {
            return false;
        }
        try
        {
            hooksArmed.store(false, std::memory_order_release);
            if (!candidate_->enable())
            {
                return false;
            }
            if (!authorityOverlapCandidate_->enable())
            {
                static_cast<void>(candidate_->disable());
                return false;
            }
            if (!authorityFinalResultCandidate_->enable())
            {
                static_cast<void>(authorityOverlapCandidate_->disable());
                static_cast<void>(candidate_->disable());
                return false;
            }
            if (!connectivitySupportCandidate_->enable())
            {
                static_cast<void>(authorityFinalResultCandidate_->disable());
                static_cast<void>(authorityOverlapCandidate_->disable());
                static_cast<void>(candidate_->disable());
                return false;
            }
            const auto process = GetCurrentProcess();
            if (!FlushInstructionCache(
                    process, target_, FreeBuild::CheckerBytes.size()) ||
                !FlushInstructionCache(
                    process,
                    authorityOverlapTarget_,
                    AuthorityOverlapInstructionSpan) ||
                !FlushInstructionCache(
                    process,
                    authorityFinalResultTarget_,
                    FreeBuild::AuthorityFinalResultInstructionBytes.size()) ||
                !FlushInstructionCache(
                    process,
                    connectivitySupportReturnTarget_,
                    FreeBuild::ConnectivitySupportReturnBytes.size()))
            {
                static_cast<void>(connectivitySupportCandidate_->disable());
                static_cast<void>(authorityFinalResultCandidate_->disable());
                static_cast<void>(authorityOverlapCandidate_->disable());
                static_cast<void>(candidate_->disable());
                return false;
            }
            hooksArmed.store(true, std::memory_order_release);
            return true;
        }
        catch (...)
        {
            hooksArmed.store(false, std::memory_order_release);
            if (connectivitySupportCandidate_)
            {
                static_cast<void>(connectivitySupportCandidate_->disable());
            }
            if (authorityFinalResultCandidate_)
            {
                static_cast<void>(authorityFinalResultCandidate_->disable());
            }
            if (authorityOverlapCandidate_)
            {
                static_cast<void>(authorityOverlapCandidate_->disable());
            }
            if (candidate_)
            {
                static_cast<void>(candidate_->disable());
            }
            return false;
        }
    }

    void ClearOriginal() noexcept
    {
        hooksArmed.store(false, std::memory_order_release);
        originalInstallCheck.store(nullptr, std::memory_order_release);
    }

    void DiscardHook() noexcept
    {
        hooksArmed.store(false, std::memory_order_release);
        connectivitySupportCandidate_.reset();
        authorityFinalResultCandidate_.reset();
        authorityOverlapCandidate_.reset();
        candidate_.reset();
    }

    void CommitActiveHook() noexcept
    {
        // The self-PIN makes this stable owner process-lifetime state. Releasing
        // it avoids hook teardown during module/process shutdown.
        static_cast<void>(candidate_.release());
        static_cast<void>(authorityOverlapCandidate_.release());
        static_cast<void>(authorityFinalResultCandidate_.release());
        static_cast<void>(connectivitySupportCandidate_.release());
        const auto process = GetCurrentProcess();
        if (!FlushInstructionCache(
                process, target_, FreeBuild::CheckerBytes.size()) ||
            !FlushInstructionCache(
                process,
                authorityOverlapTarget_,
                AuthorityOverlapInstructionSpan) ||
            !FlushInstructionCache(
                process,
                authorityFinalResultTarget_,
                FreeBuild::AuthorityFinalResultInstructionBytes.size()) ||
            !FlushInstructionCache(
                process,
                connectivitySupportReturnTarget_,
                FreeBuild::ConnectivitySupportReturnBytes.size()))
        {
            targetCacheFlushFailed.store(true, std::memory_order_release);
        }
    }

private:
    void* target_ = nullptr;
    void* authorityOverlapTarget_ = nullptr;
    void* authorityFinalResultTarget_ = nullptr;
    void* connectivitySupportReturnTarget_ = nullptr;
    std::unique_ptr<safetyhook::InlineHook> candidate_;
    std::unique_ptr<safetyhook::MidHook> authorityOverlapCandidate_;
    std::unique_ptr<safetyhook::MidHook> authorityFinalResultCandidate_;
    std::unique_ptr<safetyhook::MidHook> connectivitySupportCandidate_;
};

void InitializeNativeSupport()
{
    InstallationOperations operations;
    StoreTerminalStatus(FreeBuild::RunInstallSequence(operations));
}
}
