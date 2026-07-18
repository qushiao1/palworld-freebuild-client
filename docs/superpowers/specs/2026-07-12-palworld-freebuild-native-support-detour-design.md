# Palworld FreeBuild Standalone Native Support Detour Design

## Context

The Steam 1.0 build `24088745` uses `EPalMapObjectOperationResult::Success` (`60`) as the only successful result from the final install checker. The fourth-stage Lua UFunction hook changed `FailLackSupportedLevel` (`25`) to `None` (`0`), which explains the visible `MAPOBJECT_OPERATION_None` warning but cannot pass the final comparison.

Static analysis of the exact local executable also shows two call paths:

- reflected UI calls enter `UPalBuilderComponent::IsEnableBuild` at RVA `0x2BC85C0`;
- `UPalUIBuildingModel::BuildObject` loads the install checker itself and directly calls the shared native checker at RVA `0x2DE74D0`, then accepts only `AL == 0x3C`.

The direct call bypasses UE4SS UFunction hooks. A Lua return override can change the preview warning but cannot reliably change the click-time native recheck.

Evidence is locked to:

- Steam build ID: `24088745`
- executable size: `161343488` bytes
- executable SHA-256: `5A0009A2D429CF7B84FF22FD99B318FF7E512A91F40F463C4A7476DB9C066755`
- shared checker RVA: `0x2DE74D0`
- shared checker first 15 bytes: `48 89 5C 24 10 48 89 74 24 18 48 89 7C 24 20`
- `BuildObject` call/check RVA: `0x2BD342F`
- `BuildObject` call/check bytes: `E8 9C 40 21 00 0F B6 F8 48 8B CE 40 80 FF 3C 74 36`

## Objective

Build a pure-client standalone Win64 helper DLL that changes only the shared install-checker result `25` to `60`. Existing UE4SS Lua code loads the helper through Lua's standard C-library loader; the helper does not link to UE4SS, Lua, Unreal, or private UEPseudo sources. Every other result, including disconnect, overlap, materials, permissions, region restrictions, and server validation failures, remains unchanged.

The prototype must refuse to install its hook on any executable that does not match the locked build and machine-code evidence. It must not edit the game executable, pak files, saves, `Game.ini`, `PalModSettings.ini`, `mods.txt`, or `mods.json`.

## Non-goals

- Bypassing `FailNotConnectToOther` (`26`) without new runtime evidence.
- Bypassing server result `FailedServerValidationFloating` (`58`).
- Disabling overlap, collision, material, guild, base, raid, dungeon, or height checks beyond the existing reflected settings.
- Patching the game's executable on disk.
- Supporting any build other than Steam build `24088745` in this prototype.
- Depending on UE4SS C++ ABI, Unreal headers, Lua import libraries, or private UEPseudo source access.

## Considered approaches

### 1. Lua-loaded standalone helper detouring the shared checker — selected

The pinned Palworld UE4SS fork calls `luaL_openlibs`, and its Windows Lua loader uses `LoadLibraryExA`. During Lua-mod initialization UE4SS also appends the mod's `Scripts/?.dll` path to `package.cpath`. The existing probe therefore resolves and loads the helper explicitly:

```lua
local nativePath, searchError = package.searchpath("FreeBuildNative", package.cpath)
assert(nativePath, searchError)
local nativeOpen, loadError = package.loadlib(nativePath, "luaopen_FreeBuildNative")
assert(nativeOpen, loadError)
nativeOpen()
```

The exported initializer is deliberately compatible with `lua_CFunction` without consuming any Lua ABI:

```cpp
struct lua_State;

extern "C" __declspec(dllexport)
int __cdecl luaopen_FreeBuildNative(lua_State*) noexcept;
```

It never dereferences `lua_State`, never reads or writes the Lua stack, catches every exception before it crosses the C boundary, installs the hook during this explicit call rather than from `DllMain`, and returns zero Lua results.

Advantages:

- covers both reflected UI queries and the direct `BuildObject` recheck;
- preserves all unrelated result codes;
- avoids loader-lock work in `DllMain`;
- avoids the private UEPseudo dependency and UE4SS binary ABI entirely;
- keeps the existing Lua mod as the only loader and diagnostic coordinator.

Trade-off: after all executable validation succeeds, the helper pins itself for the rest of the process before it creates any hook. This removes the window in which Lua-state teardown could unload code used by an active detour. If `GetModuleHandleExW(GET_MODULE_HANDLE_EX_FLAG_FROM_ADDRESS | GET_MODULE_HANDLE_EX_FLAG_PIN, ...)` fails, installation stops before the hook factory is called. If hook creation then fails, the already pinned helper remains inert until process exit. Windows offers no unpin operation, so the design never claims rollback of a successful PIN. Installation is guarded by `std::once_flag`/atomics and is idempotent across Lua reloads.

### 2. UE4SS C++ user mod

This was the original design, but the exact Palworld fork recursively requires the private `Re-UE4SS/UEPseudo` fork network. A local build cannot be reproduced without an Epic-linked GitHub identity. The detour does not need Unreal objects or UE4SS C++ APIs, so taking that dependency adds access and ABI risk without functional value.

### 3. Mid-function hook after the `BuildObject` call

Intercept the call result near RVA `0x2BD3434` and rewrite `AL` only when it equals `25`.

This is narrower but depends on transient register and stack layout, does not fix preview queries by itself, and is more brittle across compiler changes. It is retained only as a fallback if the shared entry cannot be hooked safely.

### 4. Patch the success branch or reflected entry

Changing `je` to an unconditional jump would allow every failure and is rejected. Detouring only the reflected `IsEnableBuild` entry is also rejected because `BuildObject` bypasses it.

## Architecture

### Native helper

Stage the standalone DLL beside the existing probe script:

```text
FreeBuildProbe/Scripts/FreeBuildNative.dll
```

The helper links only the exact public SafetyHook commit `8a975dee560c424329dcb0e151f3649fa4b19146` and Windows system libraries such as BCrypt/Kernel32. It installs an x64 trampoline at `moduleBase + 0x2DE74D0`. Its hook has the logical contract:

```cpp
std::uint8_t HookedInstallCheck(void* checker)
{
    const auto original = OriginalInstallCheck(checker);
    return original == 25 ? 60 : original;
}
```

No other result transformation is allowed.

### Runtime validation

Before installing the hook, the helper must:

1. resolve the main executable module and on-disk image path;
2. require an image size of `161343488` bytes;
3. compute and require the locked SHA-256;
4. parse the loaded PE image and require RVA `0x2DE74D0` to lie inside executable `.text` memory;
5. compare the first 15 bytes at the target with the locked original bytes;
6. cross-check the `BuildObject` call/check byte sequence at RVA `0x2BD342F`;
7. pin its own module with `GetModuleHandleExW(FROM_ADDRESS | PIN)` only if every validation check succeeds;
8. return `NATIVE_STATUS=PIN_FAILED` without calling the hook factory if PIN fails;
9. create and publish the trampoline only after PIN succeeds.

Any validation mismatch is fail-closed: log `NATIVE_STATUS=UNSUPPORTED_BUILD` or a specific validation error and leave game behavior untouched. PIN failure logs `NATIVE_STATUS=PIN_FAILED`, never calls the hook factory, and leaves behavior untouched. Hook creation failure logs `NATIVE_STATUS=HOOK_FAILED`; the helper remains pinned but no active hook is published and behavior remains untouched.

### Lifetime and boundary safety

- `DllMain` performs no hook installation, hashing, logging, allocation, or synchronization.
- `luaopen_FreeBuildNative` is `noexcept`, catches all internal exceptions, and returns `0` on every path.
- `std::once_flag` and atomics make repeated Lua loads idempotent.
- After validation, `GET_MODULE_HANDLE_EX_FLAG_PIN` succeeds before hook construction, so Lua's C-library registry finalizer can never unload live hook code.
- PIN failure cannot reach the hook factory. Hook-factory failure cannot publish an active detour.
- A successful PIN cannot be undone; both an active helper and a pinned-but-inert helper intentionally live until process exit. Disk uninstall occurs only after Palworld exits.

### Diagnostics

Runtime logging must emit:

```text
NATIVE_STATUS=HOOK_ACTIVE
NATIVE_GATE original=25 override=60 count=<n>
```

The conversion log is rate-limited: the first conversion is always logged, then only sparse count milestones. No per-frame logging is allowed. Because the helper does not link UE4SS or Lua, it writes a dedicated status log using Win32 file APIs. The Lua probe reads the fresh status after explicit initialization and mirrors the initial `NATIVE_STATUS` into UE4SS logging; stale status is removed before loading.

### Installer ownership

The installer continues to own exactly two destination roots:

```text
PalSchema/mods/FreeBuildClient
FreeBuildProbe
```

`FreeBuildNative.dll` is a manifest-tracked file inside the existing `FreeBuildProbe` tree. Upgrade and uninstall remain transactional: validate both currently deployed trees first, move both to a same-volume transaction stash, restore prior backups when applicable, and commit only after every target succeeds. An unrelated stale `UnlockBuildingLimits` directory is outside ownership and must not be modified.

## Testing strategy

### Unit and static tests

- Exhaustively test result translation across all byte values: only `25` becomes `60`.
- Test PE/RVA bounds and byte-equality validation using synthetic fixtures.
- Inject PIN and hook-factory seams: PIN failure must make zero hook-factory calls; hook-factory failure after PIN must publish no active detour.
- Run an exact-build verifier against the local executable without modifying it.
- Require the production source to contain the locked build constants, `luaopen_FreeBuildNative`, `GET_MODULE_HANDLE_EX_FLAG_PIN`, and the targeted mapping; reject broad branch patches or other result allowlists.
- Verify the DLL imports no UE4SS/Lua/Unreal libraries, no dynamic MSVC CRT (`VCRUNTIME*.dll`, `MSVCP*.dll`, or `UCRTBASE.dll`), and exports only the intended initializer plus normal toolchain exports.
- Extend install/uninstall fixture tests so the existing probe tree covers native-DLL hash, backup, tamper detection, rollback, and restore.

### Build verification

- Build x64 Release with pinned SafetyHook and one root-level MSVC runtime policy: `/MT` for non-Debug configurations and `/MTd` for Debug, applied before any dependency target is created.
- Inspect verbose compiler/build evidence for `/MT`, then inspect PE architecture, export `luaopen_FreeBuildNative`, explicit Windows-system import allowlist, and SHA-256.
- Load only through the existing UE4SS Lua mod; do not inject the DLL independently.

### Game validation

After deployment to a disposable single-player world:

1. require `NATIVE_STATUS=HOOK_ACTIVE` before testing;
2. build a normal foundation to check for regressions;
3. build at least four stairs upward from one foundation;
4. extend a roof at least four tiles horizontally;
5. verify an overlap or unrelated restriction still fails;
6. return to title and reload if unsupported structures were placed;
7. exit completely and inspect native, Lua, RPC, and authority-result logs.

If requests reach the server and result `58` appears, stop and investigate the server path separately. This design does not authorize suppressing result `58`.

## Failure handling and rollback

- Native DLL lookup/load/export failure: log the Lua error and leave behavior unchanged.
- Unsupported executable or byte mismatch: do not hook or pin.
- PIN failure: do not call the hook factory; log and leave behavior unchanged.
- Hook creation failure after PIN: publish no active hook; remain pinned and inert until process exit.
- Game crash or abnormal behavior: exit, run the transactional uninstaller, and retain UE4SS/native logs and crash dumps.
- Build update: the prototype remains disabled until a new executable is independently analyzed and all constants are updated with new tests.

## Security and safety boundaries

- No network access from the mod.
- No save or configuration writes from the mod.
- No process creation or DLL injection from the mod.
- No executable or pak writes.
- No UE4SS, Lua, Unreal, or UEPseudo link dependency.
- No generic wildcard error suppression.
- No dynamic address accepted from user-controlled configuration.
