# Palworld FreeBuild Native Support Detour Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Add a build-locked standalone Win64 helper that makes only `FailLackSupportedLevel (25)` pass as `Success (60)` on the shared native install-checker path used by both preview UI and click-time `BuildObject` validation.

**Architecture:** Keep the existing PalSchema settings and Lua diagnostics. The existing `FreeBuildProbe` Lua mod resolves `FreeBuildNative` through `package.searchpath`, loads `luaopen_FreeBuildNative` through `package.loadlib`, and explicitly invokes it. The standalone helper links only pinned SafetyHook and Windows libraries. After exact-build validation it first pins itself until process exit, then creates and publishes one fail-closed detour at the shared checker. A PIN failure cannot call the hook factory; a hook failure leaves only an inert pinned helper. The DLL is manifest-tracked inside the existing probe tree.

**Tech Stack:** C++23, MSVC x64, CMake >= 3.22, SafetyHook commit `8a975dee560c424329dcb0e151f3649fa4b19146`, Windows BCrypt/Kernel32, PowerShell 7, Lua 5.4 standard `package` loader provided by UE4SS `experimental-palworld-4`.

## Global Constraints

- Target only Steam build ID `24088745` and executable SHA-256 `5A0009A2D429CF7B84FF22FD99B318FF7E512A91F40F463C4A7476DB9C066755`.
- Transform exactly result `25` to `60`; preserve every other byte value.
- Never suppress error `26`, `28`, `58`, or any material, permission, collision, region, or server error.
- Never edit the executable, pak files, saves, `Game.ini`, `PalModSettings.ini`, `mods.txt`, or `mods.json`.
- Runtime validation is fail-closed; no validated target means no hook.
- The installer owns only `FreeBuildClient` and `FreeBuildProbe`; the native DLL is a tracked file inside `FreeBuildProbe`.
- The native helper must not link to or import UE4SS, Lua, Unreal, or UEPseudo.
- Hook installation must occur only from the explicit exported initializer, never from `DllMain`.
- The exported initializer must be `noexcept`, catch every internal exception, and be idempotent.
- After validation, PIN must succeed before the hook factory is called. PIN failure is terminal and fail-closed; hook failure publishes no active detour. A successful PIN cannot be undone.
- Every MSVC target, including SafetyHook, Zydis, tests, and the helper, must inherit `/MT` in non-Debug configurations and `/MTd` in Debug from the root before any `add_subdirectory` call.
- Do not modify the unrelated stale `UnlockBuildingLimits` directory.
- Do not deploy while a Palworld process is running.

---

### Task 1: Bootstrap the pinned native build environment

**Files:**
- Create: `CMakeLists.txt`
- Create: `.gitmodules`
- Create: `scripts/invoke-native-cmake.ps1`
- Modify: `.gitignore`

**Interfaces:**
- Consumes: Visual Studio 2022 Build Tools with MSVC >= 19.43, CMake >= 3.22, and exact public SafetyHook source.
- Produces: a pinned, recursively initialized SafetyHook dependency, a clean-environment CMake launcher, and a successful x64 configure/build baseline.

- [ ] **Step 1: Install required toolchain components**

Use the official Visual Studio Build Tools bootstrapper with:

```powershell
vs_BuildTools.exe --quiet --wait --norestart --nocache `
  --add Microsoft.VisualStudio.Workload.VCTools `
  --includeRecommended `
  --add Microsoft.VisualStudio.Component.VC.CMake.Project
```

After installation, locate the instance with `vswhere.exe`, then verify `cl.exe`, `cmake.exe`, MSBuild, VC targets, Windows SDK, and MSVC toolset version `14.43` or newer. Rust is not a dependency of the standalone helper.

- [ ] **Step 2: Add the exact SafetyHook commit as a submodule**

Run:

```powershell
git submodule add https://github.com/cursey/safetyhook.git third_party/safetyhook
git -C third_party/safetyhook checkout 8a975dee560c424329dcb0e151f3649fa4b19146
git submodule update --init --recursive third_party/safetyhook
```

Do not use `--remote`. Verify the URL/commit against the local PalSchema pin, and require `git -C third_party/safetyhook rev-parse HEAD` to print the exact commit. Do not substitute an unknown fork.

- [ ] **Step 3: Write the root CMake topology and clean-environment launcher**

`CMakeLists.txt` must contain:

```cmake
cmake_minimum_required(VERSION 3.22)
project(PalworldFreeBuildNative LANGUAGES CXX)
set(CMAKE_CXX_STANDARD 23)
set(CMAKE_CXX_STANDARD_REQUIRED ON)
if(MSVC)
    set(CMAKE_MSVC_RUNTIME_LIBRARY "MultiThreaded$<$<CONFIG:Debug>:Debug>")
endif()
add_subdirectory(third_party/safetyhook)
```

`scripts/invoke-native-cmake.ps1` must locate the Visual Studio CMake executable with `vswhere -version '[17.0,18.0)'` while requiring both `Microsoft.VisualStudio.Component.VC.Tools.x86.x64` and `Microsoft.VisualStudio.Component.VC.CMake.Project`. It launches through `System.Diagnostics.ProcessStartInfo`, coalesces inherited `Path`/`PATH` into one `Path` key, preserves stdout/stderr and the exact exit code, and enables `core.longpaths=true` only in that child process. It must not change the system, user, or global Git environment.

- [ ] **Step 4: Verify configure failure/success states**

Run once with an invalid generator to confirm CMake reports the missing generator, verify the temporary directory resolves inside this worktree before removing it, then configure the pinned SafetyHook baseline:

```powershell
pwsh -NoProfile -File scripts/invoke-native-cmake.ps1 -- -S . -B build-native-bootstrap -G "Visual Studio 17 2022" -A x64
pwsh -NoProfile -File scripts/invoke-native-cmake.ps1 -- --build build-native-bootstrap --config Release --target safetyhook --verbose
```

Expected: CMake generation succeeds, the cache records `CMAKE_GENERATOR_PLATFORM=x64`, and the pinned SafetyHook target builds. Generated projects and verbose compiler/build evidence must show `MultiThreaded`/`/MT` for Release across SafetyHook, Zydis, and Zycore. No FreeBuild production source exists yet.

- [ ] **Step 5: Commit**

```powershell
git add .gitmodules .gitignore CMakeLists.txt scripts/invoke-native-cmake.ps1 third_party/safetyhook
git commit -m "build: add pinned native helper toolchain"
```

---

### Task 2: Implement the one-result policy with exhaustive TDD

**Files:**
- Create: `native/CMakeLists.txt`
- Create: `native/FreeBuildNativeSupport/CMakeLists.txt`
- Create: `native/FreeBuildNativeSupport/include/FreeBuildNativeSupport/ResultPolicy.hpp`
- Create: `native/FreeBuildNativeSupport/tests/ResultPolicyTests.cpp`

**Interfaces:**
- Produces: `constexpr std::uint8_t TranslateInstallResult(std::uint8_t value) noexcept`.
- Consumed by: the native detour in Task 4.

- [ ] **Step 1: Write the exhaustive failing test**

`ResultPolicyTests.cpp` must loop over all `0..255`, expecting only `25` to become `60`:

```cpp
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
    return EXIT_SUCCESS;
}
```

- [ ] **Step 2: Define the test-only CMake target**

`native/CMakeLists.txt` must contain `add_subdirectory(FreeBuildNativeSupport)`, and the mod CMake file must initially contain only:

```cmake
add_executable(FreeBuildResultPolicyTests tests/ResultPolicyTests.cpp)
target_include_directories(FreeBuildResultPolicyTests PRIVATE include)
enable_testing()
add_test(NAME FreeBuildResultPolicyTests COMMAND FreeBuildResultPolicyTests)
```

Add `add_subdirectory(native)` to the root CMake file.

- [ ] **Step 3: Run the test and verify RED**

Build the test target. Expected: compilation fails because `ResultPolicy.hpp` or `TranslateInstallResult` does not exist.

- [ ] **Step 4: Implement the minimal policy**

```cpp
#pragma once
#include <cstdint>

namespace FreeBuild
{
inline constexpr std::uint8_t LackSupport = 25;
inline constexpr std::uint8_t Success = 60;

[[nodiscard]] constexpr std::uint8_t TranslateInstallResult(std::uint8_t value) noexcept
{
    return value == LackSupport ? Success : value;
}
}
```

- [ ] **Step 5: Run GREEN**

Run `ctest --test-dir build-native -C Release --output-on-failure`. Expected: `100% tests passed`.

- [ ] **Step 6: Commit**

```powershell
git add CMakeLists.txt native
git commit -m "test: lock native support result policy"
```

---

### Task 3: Implement build fingerprint validation with TDD

**Files:**
- Create: `native/FreeBuildNativeSupport/include/FreeBuildNativeSupport/BuildContract.hpp`
- Create: `native/FreeBuildNativeSupport/src/BuildContract.cpp`
- Create: `native/FreeBuildNativeSupport/tests/BuildContractTests.cpp`
- Modify: `native/FreeBuildNativeSupport/CMakeLists.txt`

**Interfaces:**
- Produces: locked constants, `ValidateLoadedImage(std::span<const std::byte>)`, and `Sha256File(std::wstring_view)`.
- Consumed by: `dllmain.cpp` before hook installation.

- [ ] **Step 1: Write failing contract tests**

Tests must create a synthetic byte vector large enough for both RVAs, populate exact bytes, and assert:

```text
valid image -> true
one prologue byte changed -> false
one BuildObject byte changed -> false
truncated image -> false
non-executable target section -> false
```

The PE fixture must contain DOS, NT, and `.text` headers; validation must not merely index a raw vector.

Add a separate `FreeBuildBuildContractTests` executable so both test files may own their own `main()`:

```cmake
add_executable(FreeBuildBuildContractTests tests/BuildContractTests.cpp src/BuildContract.cpp)
target_include_directories(FreeBuildBuildContractTests PRIVATE include)
target_link_libraries(FreeBuildBuildContractTests PRIVATE bcrypt)
add_test(NAME FreeBuildBuildContractTests COMMAND FreeBuildBuildContractTests)
```

- [ ] **Step 2: Run RED**

Expected: build fails because `BuildContract.hpp` is absent.

- [ ] **Step 3: Add exact constants**

`BuildContract.hpp` must expose:

```cpp
inline constexpr std::size_t ExpectedFileSize = 161343488;
inline constexpr std::uintptr_t CheckerRva = 0x2DE74D0;
inline constexpr std::uintptr_t BuildObjectCheckRva = 0x2BD342F;
inline constexpr std::array<std::byte, 15> CheckerBytes{
    std::byte{0x48}, std::byte{0x89}, std::byte{0x5C}, std::byte{0x24}, std::byte{0x10},
    std::byte{0x48}, std::byte{0x89}, std::byte{0x74}, std::byte{0x24}, std::byte{0x18},
    std::byte{0x48}, std::byte{0x89}, std::byte{0x7C}, std::byte{0x24}, std::byte{0x20}
};
inline constexpr std::array<std::byte, 17> BuildObjectCheckBytes{
    std::byte{0xE8}, std::byte{0x9C}, std::byte{0x40}, std::byte{0x21}, std::byte{0x00},
    std::byte{0x0F}, std::byte{0xB6}, std::byte{0xF8}, std::byte{0x48}, std::byte{0x8B},
    std::byte{0xCE}, std::byte{0x40}, std::byte{0x80}, std::byte{0xFF}, std::byte{0x3C},
    std::byte{0x74}, std::byte{0x36}
};
inline constexpr std::string_view ExpectedSha256 = "5A0009A2D429CF7B84FF22FD99B318FF7E512A91F40F463C4A7476DB9C066755";
```

- [ ] **Step 4: Implement PE and hash validation**

`ValidateLoadedImage` must verify `MZ`, `PE\0\0`, x64 machine type, image bounds, an executable `.text` section, both RVA ranges, and exact bytes. `Sha256File` must use BCrypt in 1 MiB chunks, close every handle on every path, and return uppercase hex or an error.

- [ ] **Step 5: Run GREEN and mutation checks**

Run CTest, then mutate each locked byte in a temporary fixture and require all mutations to fail.

- [ ] **Step 6: Commit**

```powershell
git add native/FreeBuildNativeSupport/include/FreeBuildNativeSupport/BuildContract.hpp native/FreeBuildNativeSupport/src/BuildContract.cpp native/FreeBuildNativeSupport/tests/BuildContractTests.cpp
git commit -m "test: lock build fingerprint validation"
```

---

### Task 4: Install the fail-closed SafetyHook detour

**Files:**
- Create: `native/FreeBuildNativeSupport/src/FreeBuildNative.cpp`
- Create: `native/FreeBuildNativeSupport/include/FreeBuildNativeSupport/InstallSequence.hpp`
- Create: `native/FreeBuildNativeSupport/tests/InstallSequenceTests.cpp`
- Modify: `native/FreeBuildNativeSupport/CMakeLists.txt`
- Modify: `scripts/validate.ps1`

**Interfaces:**
- Consumes: `TranslateInstallResult`, `ValidateLoadedImage`, `Sha256File`, pinned SafetyHook, and Win32 APIs.
- Produces: standalone export `luaopen_FreeBuildNative`, a process-lifetime detour, and runtime diagnostics.

- [ ] **Step 1: Add failing static contract assertions**

Extend `validate.ps1` so the absent native source fails validation unless it contains the exact helper name, expected hash, both RVAs, `NATIVE_STATUS=HOOK_ACTIVE`, `NATIVE_STATUS=PIN_FAILED`, export `luaopen_FreeBuildNative`, `GET_MODULE_HANDLE_EX_FLAG_PIN`, and the single `TranslateInstallResult(original)` call. Reject source containing broad jump-patch primitives, transformations of `26`, `28`, or `58`, Lua-stack calls, UE4SS/Unreal headers, or UE4SS C++ entry points.

Add injected PIN and hook-factory contract tests. With validated input: PIN failure must produce `PIN_FAILED`, call the hook factory zero times, and publish no hook; PIN success plus hook-factory failure must produce `HOOK_FAILED` and publish no active detour; only both successes may publish `HOOK_ACTIVE`. Tests must never install a real hook.

- [ ] **Step 2: Verify RED**

Run `pwsh -NoProfile -File scripts/validate.ps1`. Expected: failure naming the missing native mod source.

- [ ] **Step 3: Implement the standalone helper**

SafetyHook is already pinned by the root submodule. Define a standalone target:

```cmake
add_library(FreeBuildNative SHARED src/FreeBuildNative.cpp src/BuildContract.cpp)
target_include_directories(FreeBuildNative PRIVATE include)
target_link_libraries(FreeBuildNative PRIVATE safetyhook bcrypt)
set_target_properties(FreeBuildNative PROPERTIES OUTPUT_NAME FreeBuildNative)
```

The production source must forward-declare Lua state without including or linking Lua:

```cpp
struct lua_State;

extern "C" __declspec(dllexport)
int __cdecl luaopen_FreeBuildNative(lua_State*) noexcept;
```

The explicit initializer, not `DllMain`, performs installation. It must wrap `std::call_once` in a catch-all, return `0` on every path, and never dereference the state pointer or touch the Lua stack. Installation resolves the main module/path, requires file size and SHA, and validates the loaded PE image before any lifetime or hook mutation. It then PINs the helper; only a successful PIN may call the pinned SafetyHook API on `moduleBase + CheckerRva`. `HookedInstallCheck` calls the trampoline first and passes its byte result through `TranslateInstallResult` exactly once.

- [ ] **Step 4: Add rate-limited logging**

Log the first conversion, then counts `10`, `100`, and every `1000`, using:

```text
[FreeBuildNativeSupport] NATIVE_GATE original=25 override=60 count=<n>
```

Never log non-25 calls. Log one of `NATIVE_STATUS=HOOK_ACTIVE`, `NATIVE_STATUS=UNSUPPORTED_BUILD`, `NATIVE_STATUS=PIN_FAILED`, or `NATIVE_STATUS=HOOK_FAILED` to a dedicated fresh status log using Win32 file APIs; do not link UE4SS output facilities.

- [ ] **Step 5: Pin before hook creation and make reload idempotent**

After and only after all executable validation succeeds, call `GetModuleHandleExW` with `GET_MODULE_HANDLE_EX_FLAG_FROM_ADDRESS | GET_MODULE_HANDLE_EX_FLAG_PIN` using `luaopen_FreeBuildNative`'s address. On failure, log `PIN_FAILED` and return without calling the hook factory. On success, create the hook; publish the hook-active state only if construction succeeds. If construction fails, log `HOOK_FAILED` and leave the pinned module inert. Use `std::once_flag` and atomics so repeated Lua reloads never retry or install a second hook. PIN cannot be undone and the process is the only unload boundary.

- [ ] **Step 6: Run GREEN**

Run unit tests, including the injected failure ordering cases, `validate.ps1`, and a Release build. Inspect compile evidence for `/MT` and imports for absence of dynamic CRT, UE4SS, Lua, or Unreal dependencies. Expected: all pass and no real hook is executed during tests.

- [ ] **Step 7: Commit**

```powershell
git add native/FreeBuildNativeSupport/src/FreeBuildNative.cpp native/FreeBuildNativeSupport/CMakeLists.txt scripts/validate.ps1
git commit -m "feat: load standalone native support detour"
```

---

### Task 5: Stage and verify the native DLL artifact

**Files:**
- Create: `scripts/build-native.ps1`
- Create: `scripts/verify-native-binary.ps1`
- Create after build: `src/Probe/FreeBuildProbe/Scripts/FreeBuildNative.dll`
- Modify: `scripts/validate.ps1`
- Modify: `.gitignore`

**Interfaces:**
- Produces: the exact deployable x64 DLL and verification output consumed by packaging and installation.

- [ ] **Step 1: Write failing binary verifier tests**

The verifier must reject a missing file, a text fixture named `.dll`, an x86 PE, missing or extra project exports, any UE4SS/Lua/Unreal import, and a DLL with a different staged hash than the build output.

- [ ] **Step 2: Verify RED against the absent artifact**

Expected: `Native DLL is missing`.

- [ ] **Step 3: Implement PE/export verification**

`verify-native-binary.ps1` must parse PE headers itself or use a pinned Microsoft tool, require machine `0x8664`, require the exact project export `luaopen_FreeBuildNative`, and reject `start_mod`/`uninstall_mod`. It must enforce an explicit Windows-system import allowlist, reject every UE4SS/Lua/Unreal import, and specifically reject dynamic CRT imports matching `VCRUNTIME*.dll`, `MSVCP*.dll`, or `UCRTBASE.dll`. It prints SHA-256 and compares the staged DLL with the Release build output byte-for-byte.

- [ ] **Step 4: Add the build wrapper**

`scripts/build-native.ps1` must reuse `scripts/invoke-native-cmake.ps1`, configure x64 Release, build the helper and all test targets, run CTest, and copy only the built DLL to `src/Probe/FreeBuildProbe/Scripts/FreeBuildNative.dll`. It must require verbose/build evidence of `/MT`, reject an x86 output or missing tests, and never copy PDB/OBJ files into `src`.

- [ ] **Step 5: Build and stage**

Run `scripts/build-native.ps1`, then `scripts/verify-native-binary.ps1`. Record the resulting DLL SHA-256 in `tests/expected-settings.json` under a new `nativeRuntime` object.

- [ ] **Step 6: Allow only the exact staged DLL**

Replace the validator's blanket `.dll` ban with an allowlist containing only `src/Probe/FreeBuildProbe/Scripts/FreeBuildNative.dll`; keep `.exe`, `.pak`, `.utoc`, and `.ucas` forbidden. Require the DLL hash to match the contract.

- [ ] **Step 7: Commit**

```powershell
git add .gitignore scripts/build-native.ps1 scripts/verify-native-binary.ps1 scripts/validate.ps1 tests/expected-settings.json src/Probe/FreeBuildProbe/Scripts/FreeBuildNative.dll
git commit -m "build: stage verified native helper"
```

---

### Task 6: Extend transactional coverage to the native helper

**Files:**
- Modify: `scripts/install.ps1`
- Modify: `scripts/uninstall.ps1`
- Modify: `scripts/test-install.ps1`

**Interfaces:**
- Consumes: staged `FreeBuildNative.dll` inside the existing `FreeBuildProbe` tree.
- Produces: schema-1 manifest with exactly two installations and atomic two-target rollback that hashes the native DLL.

- [ ] **Step 1: Update fixture expectations first**

Add a fake `Scripts/FreeBuildNative.dll` to the isolated `FreeBuildProbe` fixture. Add missing-DLL, DLL-tamper, backup, rollback, restore, and staged-hash mismatch cases while preserving the existing two-target manifest count.

- [ ] **Step 2: Run RED**

Run `pwsh -NoProfile -File scripts/test-install.ps1`. Expected: failure because the current fixture/installer contract does not require or verify the helper DLL.

- [ ] **Step 3: Track the DLL inside the existing probe target**

The exact destination must be:

```text
<Mods>/NativeMods/UE4SS/Mods/FreeBuildProbe/Scripts/FreeBuildNative.dll
```

Keep destination maps, stash names, manifest count validation, and transaction loops at two roots. Require the DLL to appear in the source-tree hash list and installed manifest for `FreeBuildProbe`; do not add another mod or touch `mods.txt`/`mods.json`.

- [ ] **Step 4: Run GREEN and fault injection**

Run the full install fixture suite and require every preflight/tamper/rollback test to pass for both roots and the nested DLL.

- [ ] **Step 5: Commit**

```powershell
git add scripts/install.ps1 scripts/uninstall.ps1 scripts/test-install.ps1
git commit -m "feat: install native helper transactionally"
```

---

### Task 7: Integrate diagnostics, documentation, packaging, and deployment

**Files:**
- Modify: `src/Probe/FreeBuildProbe/Scripts/main.lua`
- Modify: `tests/expected-settings.json`
- Modify: `README.md`
- Modify: `outputs/palworld-freebuild-deployment-status.md` outside the repository after packaging

**Interfaces:**
- Produces: fifth-stage package and an installed game build ready for user validation.

- [ ] **Step 1: Keep the Lua fallback targeted**

Require `INSTALLABLE_RESULT=60`, preserve the `actual == 25` guard, keep one return override, and log de-duplicated `CLIENT_GATE observed=<raw>` values. Before probing, remove the helper's stale status log, resolve exactly `package.searchpath("FreeBuildNative", package.cpath)`, load exactly `luaopen_FreeBuildNative` with `package.loadlib`, call it under `pcall`, and mirror the fresh initial `NATIVE_STATUS` into UE4SS logging. Do not expose native memory/address APIs to Lua.

- [ ] **Step 2: Run the complete repository verification**

```powershell
pwsh -NoProfile -File .\scripts\validate.ps1
pwsh -NoProfile -File .\scripts\test-validate.ps1
pwsh -NoProfile -File .\scripts\test-install.ps1
pwsh -NoProfile -File .\scripts\build-native.ps1
pwsh -NoProfile -File .\scripts\verify-native-binary.ps1
```

Also parse Lua, run `ctest`, run `git diff --check`, and require a clean worktree after commits.

- [ ] **Step 3: Request independent review**

Review must explicitly check `lua_CFunction` calling convention, no Lua-state access, exception containment, PIN/once lifetime, absence of `DllMain` work, PE bounds, SHA implementation, failure-close behavior, result-code allowlist, imports, installer ownership, and rollback.

- [ ] **Step 4: Build and verify the distribution archive**

Create a new zip from committed files plus the verified DLL, extract it into a fresh workspace directory, and rerun validation, mutation, install fixture, CTest/binary verification, and Lua parsing against the extracted package. Record package and DLL SHA-256.

- [ ] **Step 5: Wait for Palworld to exit, then upgrade transactionally**

Run the current uninstaller, confirm all old hashes first, install the fifth stage, and independently verify both deployed trees, the nested DLL, and the manifest. Never overwrite the existing manifest directly.

- [ ] **Step 6: Stop at the user validation gate**

Ask the user to enter a disposable single-player world only after logs show:

```text
NATIVE_STATUS=HOOK_ACTIVE
STATUS=READY_FOR_BUILD_TEST
```

Test normal foundation, four upward stairs, four horizontal roof tiles, one unrelated overlap failure, and reload persistence. After exit, inspect `NATIVE_GATE`, `BUILD_ACTION`, `BUILD_REQUEST`, `INSTALL_RESULT`, and `AUTH_BUILD_RESULT`. If server result `FailedServerValidationFloating (58)` appears, stop and begin a separate root-cause investigation; do not bypass it in this plan.

- [ ] **Step 7: Commit final integration**

```powershell
git add README.md src tests scripts
git commit -m "feat: package native freebuild support prototype"
```
