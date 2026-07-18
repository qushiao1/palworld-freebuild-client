#include <FreeBuildNativeSupport/InstallSequence.hpp>

#include <cstdlib>
#include <initializer_list>
#include <iostream>
#include <string_view>
#include <vector>

namespace
{
using FreeBuild::NativeStatus;

enum class FailurePoint
{
    None,
    Validation,
    Pin,
    Factory,
    Prepare,
    Publish,
    Enable
};

struct FakeOperations
{
    FailurePoint failure = FailurePoint::None;
    std::vector<std::string_view> calls;
    bool candidate = false;
    bool originalPublished = false;
    bool active = false;

    [[nodiscard]] bool Validate() noexcept
    {
        calls.emplace_back("validate");
        return failure != FailurePoint::Validation;
    }

    [[nodiscard]] bool Pin() noexcept
    {
        calls.emplace_back("pin");
        return failure != FailurePoint::Pin;
    }

    [[nodiscard]] bool CreateDisabledHook() noexcept
    {
        calls.emplace_back("factory");
        candidate = failure != FailurePoint::Factory;
        return candidate;
    }

    [[nodiscard]] bool PublishOriginal() noexcept
    {
        calls.emplace_back("publish");
        if (failure == FailurePoint::Publish)
        {
            return false;
        }
        originalPublished = true;
        return true;
    }

    [[nodiscard]] bool PrepareTrampoline() noexcept
    {
        calls.emplace_back("prepare");
        return failure != FailurePoint::Prepare;
    }

    [[nodiscard]] bool EnableHook() noexcept
    {
        calls.emplace_back("enable");
        return failure != FailurePoint::Enable;
    }

    void ClearOriginal() noexcept
    {
        calls.emplace_back("clear");
        originalPublished = false;
    }

    void DiscardHook() noexcept
    {
        calls.emplace_back("discard");
        candidate = false;
    }

    void CommitActiveHook() noexcept
    {
        calls.emplace_back("commit");
        candidate = false;
        active = true;
    }
};

[[noreturn]] void Fail(std::string_view message)
{
    std::cerr << "FAIL: " << message << '\n';
    std::exit(EXIT_FAILURE);
}

void Require(bool condition, std::string_view message)
{
    if (!condition)
    {
        Fail(message);
    }
}

void RequireCalls(
    const FakeOperations& operations,
    std::initializer_list<std::string_view> expected,
    std::string_view context)
{
    if (operations.calls != std::vector<std::string_view>(expected))
    {
        Fail(context);
    }
}

void TestValidationFailure()
{
    FakeOperations operations{FailurePoint::Validation};
    Require(
        FreeBuild::RunInstallSequence(operations) == NativeStatus::UnsupportedBuild,
        "validation failure must report unsupported build");
    RequireCalls(operations, {"validate"}, "validation failure ordering");
    Require(!operations.candidate && !operations.originalPublished && !operations.active,
            "validation failure must publish nothing");
}

void TestPinFailure()
{
    FakeOperations operations{FailurePoint::Pin};
    Require(
        FreeBuild::RunInstallSequence(operations) == NativeStatus::PinFailed,
        "PIN failure must report PIN_FAILED");
    RequireCalls(operations, {"validate", "pin"}, "PIN failure ordering");
    Require(!operations.candidate && !operations.originalPublished && !operations.active,
            "PIN failure must call the hook factory zero times and publish nothing");
}

void TestFactoryFailure()
{
    FakeOperations operations{FailurePoint::Factory};
    Require(
        FreeBuild::RunInstallSequence(operations) == NativeStatus::HookFailed,
        "factory failure must report HOOK_FAILED");
    RequireCalls(
        operations,
        {"validate", "pin", "factory"},
        "factory failure ordering");
    Require(!operations.candidate && !operations.originalPublished && !operations.active,
            "factory failure must publish nothing");
}

void TestOriginalPublicationFailure()
{
    FakeOperations operations{FailurePoint::Publish};
    Require(
        FreeBuild::RunInstallSequence(operations) == NativeStatus::HookFailed,
        "trampoline publication failure must report HOOK_FAILED");
    RequireCalls(
        operations,
        {"validate", "pin", "factory", "prepare", "publish", "discard"},
        "publication failure ordering");
    Require(!operations.candidate && !operations.originalPublished && !operations.active,
            "publication failure must destroy the disabled candidate and stay inactive");
}

void TestTrampolinePreparationFailure()
{
    FakeOperations operations{FailurePoint::Prepare};
    Require(
        FreeBuild::RunInstallSequence(operations) == NativeStatus::HookFailed,
        "trampoline preparation failure must report HOOK_FAILED");
    RequireCalls(
        operations,
        {"validate", "pin", "factory", "prepare", "discard"},
        "trampoline preparation failure ordering");
    Require(!operations.candidate && !operations.originalPublished && !operations.active,
            "trampoline preparation failure must destroy the disabled candidate");
}

void TestEnableFailure()
{
    FakeOperations operations{FailurePoint::Enable};
    Require(
        FreeBuild::RunInstallSequence(operations) == NativeStatus::HookFailed,
        "enable failure must report HOOK_FAILED");
    RequireCalls(
        operations,
        {"validate", "pin", "factory", "prepare", "publish", "enable", "clear", "discard"},
        "enable failure ordering");
    Require(!operations.candidate && !operations.originalPublished && !operations.active,
            "enable failure must clear the trampoline and destroy the candidate");
}

void TestSuccess()
{
    FakeOperations operations;
    Require(
        FreeBuild::RunInstallSequence(operations) == NativeStatus::HookActive,
        "complete installation must report HOOK_ACTIVE");
    RequireCalls(
        operations,
        {"validate", "pin", "factory", "prepare", "publish", "enable", "commit"},
        "success ordering");
    Require(!operations.candidate && operations.originalPublished && operations.active,
            "only the complete sequence may publish an active hook");
}

void TestRateLimit()
{
    for (const auto count : {1ULL, 10ULL, 100ULL, 1000ULL, 2000ULL, 999000ULL})
    {
        Require(FreeBuild::ShouldLogConversionCount(count), "required log milestone rejected");
    }
    for (const auto count : {0ULL, 2ULL, 9ULL, 11ULL, 99ULL, 101ULL, 999ULL, 1001ULL})
    {
        Require(!FreeBuild::ShouldLogConversionCount(count), "non-milestone was logged");
    }

    for (const auto count : {1ULL, 10ULL, 100ULL, 1000ULL})
    {
        Require(FreeBuild::ShouldLogDiagnosticCount(count),
                "required bounded diagnostic milestone rejected");
    }
    for (const auto count :
         {0ULL, 2ULL, 9ULL, 11ULL, 99ULL, 101ULL, 999ULL, 1001ULL, 2000ULL,
          999000ULL})
    {
        Require(!FreeBuild::ShouldLogDiagnosticCount(count),
                "bounded diagnostic logger accepted a non-milestone");
    }
}
}

int main()
{
    TestValidationFailure();
    TestPinFailure();
    TestFactoryFailure();
    TestTrampolinePreparationFailure();
    TestOriginalPublicationFailure();
    TestEnableFailure();
    TestSuccess();
    TestRateLimit();
    return EXIT_SUCCESS;
}
