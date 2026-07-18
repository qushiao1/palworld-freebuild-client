#pragma once

#include <concepts>
#include <cstdint>

namespace FreeBuild
{
enum class NativeStatus : std::uint8_t
{
    UnsupportedBuild,
    PinFailed,
    HookFailed,
    HookActive
};

template <typename Operations>
concept InstallOperations = requires(Operations& operations) {
    { operations.Validate() } noexcept -> std::same_as<bool>;
    { operations.Pin() } noexcept -> std::same_as<bool>;
    { operations.CreateDisabledHook() } noexcept -> std::same_as<bool>;
    { operations.PrepareTrampoline() } noexcept -> std::same_as<bool>;
    { operations.PublishOriginal() } noexcept -> std::same_as<bool>;
    { operations.EnableHook() } noexcept -> std::same_as<bool>;
    { operations.ClearOriginal() } noexcept -> std::same_as<void>;
    { operations.DiscardHook() } noexcept -> std::same_as<void>;
    { operations.CommitActiveHook() } noexcept -> std::same_as<void>;
};

template <InstallOperations Operations>
[[nodiscard]] NativeStatus RunInstallSequence(Operations& operations) noexcept
{
    if (!operations.Validate())
    {
        return NativeStatus::UnsupportedBuild;
    }
    if (!operations.Pin())
    {
        return NativeStatus::PinFailed;
    }
    if (!operations.CreateDisabledHook())
    {
        return NativeStatus::HookFailed;
    }
    if (!operations.PrepareTrampoline())
    {
        operations.DiscardHook();
        return NativeStatus::HookFailed;
    }
    if (!operations.PublishOriginal())
    {
        operations.DiscardHook();
        return NativeStatus::HookFailed;
    }
    if (!operations.EnableHook())
    {
        operations.ClearOriginal();
        operations.DiscardHook();
        return NativeStatus::HookFailed;
    }

    operations.CommitActiveHook();
    return NativeStatus::HookActive;
}

[[nodiscard]] constexpr bool ShouldLogConversionCount(std::uint64_t count) noexcept
{
    return count == 1 || count == 10 || count == 100 ||
           (count >= 1000 && count % 1000 == 0);
}

[[nodiscard]] constexpr bool ShouldLogDiagnosticCount(std::uint64_t count) noexcept
{
    return count == 1 || count == 10 || count == 100 || count == 1000;
}
}
