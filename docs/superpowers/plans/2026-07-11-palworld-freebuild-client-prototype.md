# Palworld 1.0 Free-Build Client Prototype Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Build and deploy a reversible, client-only PalSchema prototype that relaxes the Palworld 1.0 building simulation limits and records the live values needed for in-game validation.

**Architecture:** A PalSchema blueprint patch changes only reflected properties on `BP_PalGameSetting_C`; it does not replace the game's 40 GB pak or patch executable code. A separate UE4SS Lua probe reads the class default object after startup, reports every targeted value, and writes no save data. The probe is enabled by its own `enabled.txt`, an officially supported UE4SS mechanism, so global `mods.txt` is untouched. PowerShell scripts validate, install, back up, and remove only the prototype-owned files.

**Tech Stack:** Palworld Steam build 24088745, Okaetsu RE-UE4SS `experimental-palworld-4`, PalSchema 0.6.0, JSONC, UE4SS Lua 5.4, PowerShell 7.

---

### Task 1: Lock the discovered 1.0 property contract

**Files:**
- Create: `tests/expected-settings.json`
- Create: `scripts/validate.ps1`

- [ ] **Step 1: Add the expected class, property names, discovered 1.0 defaults, types, and proposed values**

```json
{
  "schemaVersion": 1,
  "target": {
    "steamAppId": 1623730,
    "steamBuildId": "24088745",
    "palSchemaVersion": "0.6.0",
    "ue4ssPackageVersion": "experimental-palworld-4"
  },
  "class": "BP_PalGameSetting_C",
  "settings": {
    "BuildSimulationVerticalMinLength": { "type": "FloatProperty", "default": 80.0, "value": 0.0 },
    "BuildSimulationFoundationFloatingAllowance": { "type": "FloatProperty", "default": 10.0, "value": 100000.0 },
    "BuildSimulationLeanAngleMax": { "type": "FloatProperty", "default": 30.0, "value": 180.0 },
    "PlayerRecord_BuildingObjectMaxNum": { "type": "IntProperty", "default": 10, "value": 1000000 },
    "BuildingMaxZ": { "type": "FloatProperty", "default": 80000.0, "value": 10000000.0 },
    "BuilderModeInstallableRange": { "type": "FloatProperty", "default": 1000.0, "value": 10000.0 }
  },
  "collisionScale": {
    "property": "BuildSimulationFoundationCheckCollisionScale",
    "type": "MapProperty<EPalBuildObjectInstallStrategy,FVector>",
    "serializedDefault": 1.5,
    "value": 0.01,
    "keys": {
      "EPalBuildObjectInstallStrategy::Foundation": 4,
      "EPalBuildObjectInstallStrategy::Stairs": 6
    }
  }
}
```

- [ ] **Step 2: Write validation that strips JSONC comments, parses the patch, and asserts every expected value**

The script must compare each patch value with the nested `value` field above. It must also verify that collision-scale entries exist exactly once for `Foundation` and `Stairs`, that every axis equals the expected collision value and is in `(0, 1]`, and that no executable, DLL, or game pak is present in the package.

- [ ] **Step 3: Run validation before adding the patch**

Run: `pwsh -NoProfile -File scripts/validate.ps1`

Expected: FAIL because `src/PalSchema/FreeBuildClient/blueprints/pal_game_setting.jsonc` does not exist.

### Task 2: Add the minimal PalSchema building patch

**Files:**
- Create: `src/PalSchema/FreeBuildClient/blueprints/pal_game_setting.jsonc`

- [ ] **Step 1: Add a documented patch for six scalar limits and two collision-scale map entries**

```jsonc
{
  "BP_PalGameSetting_C": {
    "BuildSimulationVerticalMinLength": 0.0,
    "BuildSimulationFoundationFloatingAllowance": 100000.0,
    "BuildSimulationFoundationCheckCollisionScale": [
      {
        "Key": "EPalBuildObjectInstallStrategy::Foundation",
        "Value": { "X": 0.01, "Y": 0.01, "Z": 0.01 }
      },
      {
        "Key": "EPalBuildObjectInstallStrategy::Stairs",
        "Value": { "X": 0.01, "Y": 0.01, "Z": 0.01 }
      }
    ],
    "BuildSimulationLeanAngleMax": 180.0,
    "PlayerRecord_BuildingObjectMaxNum": 1000000,
    "BuildingMaxZ": 10000000.0,
    "BuilderModeInstallableRange": 10000.0
  }
}
```

PalSchema 0.6.0 updates matching map keys in place and preserves all unlisted strategy entries; the patch must therefore list only `Foundation` and `Stairs`.

- [ ] **Step 2: Run static validation**

Run: `pwsh -NoProfile -File scripts/validate.ps1`

Expected: PASS and a summary listing eight validated changes.

### Task 3: Add a read-only runtime probe

**Files:**
- Create: `src/Probe/FreeBuildProbe/enabled.txt`
- Create: `src/Probe/FreeBuildProbe/Scripts/main.lua`

- [ ] **Step 1: Locate the `BP_PalGameSetting_C` class default object without relying on an absolute object path**

Use `FindObject("PalGameSetting", "Default__BP_PalGameSetting_C", EObjectFlags.RF_NoFlags, EObjectFlags.RF_ClassDefaultObject)` and validate the returned object. Retry through chained one-shot `ExecuteWithDelay` calls, with all UObject access dispatched through `ExecuteInGameThread`. Do not use `FindAllOf`: UE4SS documents that it excludes default instances. Do not use `LoopAsync`.

- [ ] **Step 2: Log scalar values and collision-map availability**

Every UObject access must be wrapped in `pcall`. Read each scalar and compare it with the contract value. For the TMap, use its read-only `Contains`/`Find` API with enum values `Foundation=4` and `Stairs=6`, unwrap the returned parameter, and read `X/Y/Z` without mutation. Prefix all messages with `[FreeBuildProbe]`. The final status must be either `READY_FOR_BUILD_TEST`, `PARTIAL`, or `FAILED_TO_FIND_GAME_SETTING`.

- [ ] **Step 3: Extend validation to reject unsafe probe primitives**

Reject `LoopAsync`, `RegisterHook`, direct writes (`object.Property =`), process APIs, and filesystem writes in the Lua probe.

The probe's empty `enabled.txt` is intentional. Do not edit `Mods/mods.txt` or `Mods/mods.json`.

### Task 4: Add reversible install and uninstall scripts

**Files:**
- Create: `scripts/install.ps1`
- Create: `scripts/uninstall.ps1`

- [ ] **Step 1: Implement preflight checks**

Require the Palworld root, Steam `appmanifest_1623730.acf` build ID `24088745`, `Mods/ManagedMods/PalSchema/Info.json` version `0.6.0`, `Mods/ManagedMods/UE4SSExperimentalPW/Info.json` version `experimental-palworld-4`, matching deployed package roots, and a stopped Palworld process. Refuse to proceed when prerequisites are missing. Scan existing PalSchema `.json`/`.jsonc` files for the seven targeted property names and report conflicts before writing.

- [ ] **Step 2: Install only prototype-owned directories**

Copy `FreeBuildClient` to `Mods/NativeMods/UE4SS/Mods/PalSchema/mods/FreeBuildClient` and `FreeBuildProbe` to `Mods/NativeMods/UE4SS/Mods/FreeBuildProbe`. If either destination exists, copy it first to `Mods/.freebuild-backups/<timestamp>/` and record its source, backup path, and whether it existed in `Mods/.freebuild-prototype/install-manifest.json`. Record source and deployed SHA-256 hashes for the JSONC and Lua files. All path containment checks must resolve to descendants of the selected game's `Mods` directory before any recursive copy, move, or removal.

- [ ] **Step 3: Implement uninstall**

Remove only exact installed directories listed in the install manifest, after re-validating containment. Restore a backed-up destination when one existed. Remove the state directory only after successful restoration. Never edit `Pal-Windows.pak`, save files, `PalModSettings.ini`, `mods.txt`, `mods.json`, or other mods.

- [ ] **Step 4: Exercise scripts against a temporary fake game tree**

Create `scripts/test-install.ps1`. Expected: preflight rejects missing prerequisites; a complete Steam-shaped fixture installs; source/deployed hashes match; a deliberately pre-existing destination is backed up; uninstall removes the prototype and restores the prior fixture byte-for-byte. The fixture must stay under the system temporary directory and never reference the real game.

### Task 5: Document and deploy the prototype

**Files:**
- Create: `README.md`
- Create: `.gitignore`

- [ ] **Step 1: Document scope and safety boundaries**

State that the prototype targets floating foundations, steep placement, height/object caps, build distance, and reduced foundation/stair collision checks. State that generic object overlap, dungeon/special-zone checks, base ownership, snapping, and post-build structural support may still require native hooks.

Also state that this is a single-player/listen-host client prototype. A remote dedicated server remains authoritative and may reject or correct placement. Include exact uninstall and log-inspection commands and a disposable-world test matrix.

- [ ] **Step 2: Run the full static verification**

Run: `pwsh -NoProfile -File scripts/validate.ps1`

Expected: PASS.

- [ ] **Step 3: Install to the detected game**

Run: `pwsh -NoProfile -File scripts/install.ps1 -GameRoot "D:\Program Files (x86)\Steam\steamapps\common\Palworld"`

Expected: prerequisites confirmed, two directories installed, manifest written, no other game files changed.

- [ ] **Step 4: Verify deployed hashes and paths**

Compare SHA-256 hashes for the source and deployed JSONC/Lua files. Confirm Palworld is not running and stop before launching it.

- [ ] **Step 5: Ask the user to launch Palworld and enter a disposable test world**

The first in-game test checks startup stability, `READY_FOR_BUILD_TEST` in `UE4SS.log`, floating foundation placement, steep-slope placement, close/overlapping foundation placement, and building above the previous height limit.
