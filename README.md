# Palworld 1.0 FreeBuild Client

这是一个面向《幻兽帕鲁》Steam 1.0 特定构建的纯客户端 Mod。PalSchema 放宽 `BP_PalGameSetting_C` 的放置模拟参数，UE4SS Lua 在内存中开启结构支撑能力；随 Mod 部署的 `FreeBuildNative.dll` detour 游戏实际调用的共享支撑检查器，只把 `FailLackSupportedLevel=25` 翻译为显式成功值 `Success=60`，并在权威建造流程的专用重叠判定返回点清除布尔结果。针对已定位的连接图重算链，DLL 还在公共支撑等级返回点仅把 `0` 提升为最低有效等级 `1`，保留原有 `1/2`；同一结果同时供首次安装和后续坍塌重算使用。DLL 另在权威公共完成点只读记录真实结果，不伪造最终结果码。安装 hook 前会验证目标 EXE 的固定大小、SHA-256、已加载映像和四处目标指令。

当前固定环境：

- Steam App ID：`1623730`
- Steam build ID：`24181527`
- PalSchema：`0.6.0`
- UE4SS：`experimental-palworld-5`（UE4SS Git SHA `b50986bd`）
- 目标模式：单人世界或房主本机；远程专用服务器仍可能以服务器判定为准
- 实机验收：连续向上楼梯、水平延伸超过两格的屋顶、无材料退款，以及返回标题后重新进入世界的结构持久性均已通过

> [!WARNING]
> 本项目不是 Pocketpair、UE4SS 或 PalSchema 的官方项目，只兼容上面锁定的精确游戏与依赖版本。游戏更新后安装器会 fail closed；不要绕过版本检查，并请先备份存档。

## Mod 修改了什么

| 属性 | 1.0 基线 | Mod 值 | 预期作用 |
|---|---:|---:|---|
| `BuildSimulationVerticalMinLength` | `80` | `0` | 移除建造预览的最小垂直间距 |
| `BuildSimulationFoundationFloatingAllowance` | `10` | `100000` | 大幅放宽地基离开地形/支撑面的距离 |
| `BuildSimulationFoundationCheckCollisionScale[Foundation]` | `1.5,1.5,1.5` | `0.01,0.01,0.01` | 缩小地基建造模拟的碰撞检查体积 |
| `BuildSimulationFoundationCheckCollisionScale[Stairs]` | `1.5,1.5,1.5` | `0.01,0.01,0.01` | 缩小楼梯建造模拟的碰撞检查体积 |
| `BuildSimulationLeanAngleMax` | `30` | `180` | 放宽斜面角度限制 |
| `PlayerRecord_BuildingObjectMaxNum` | `10` | `1000000` | 放宽名义上的玩家建筑记录上限；是否控制实际世界建筑总数尚未证实 |
| `BuildingMaxZ` | `80000` | `10000000` | 放宽世界高度上限 |
| `BuilderModeInstallableRange` | `1000` | `10000` | 将名义建造距离从约 10 米放宽到约 100 米 |
| `PalDebugSetting.bInfiniteBuildObjectSupportAbility` | `false` | `true` | 保持无限结构支撑能力，用于验证建成后的连接器传播与坍塌 |
| `PalBuilderComponent.IsEnableBuild()` Lua fallback | `FailLackSupportedLevel=25` | 仅该结果改为 `Success=60` | 保留 UFunction 路径的定向 fallback 与诊断；错误 26、碰撞、材料及区域限制保持原样 |
| native 共享安装检查器（RVA `0x2DE7370`） | 原函数结果 | 调用原函数恰好一次，仅将 `25 -> 60` | 覆盖点击建造实际走的 native 直调路径；不把 `None=0` 当成功，也不放行 overlap、未连接或服务器拒绝 |
| authority overlap 判定（RVA `0x3046CF9`） | 几何谓词布尔值 | 仅清除该谓词的 `AL` | 进入游戏原有的非重叠分支；不改其他权威结果码 |
| authority final 诊断（RVA `0x30472DD`） | `[rsp+0x50]` 的真实结果 | 只读、限频记录 | 区分权威失败与成功生成后被处置，不修改寄存器或栈 |
| connectivity support 返回（RVA `0x30A2938`） | 连接图计算的 `0/1/2` | 仅将低 32 位 `0 -> 1` | 首次安装与坍塌重算都以 `level > 0` 为有效；阻止无邻接时排入 `ConnectivityCollapse + DropBuildMaterials`，保留已有等级差异 |

前六个标量与支撑设置的基线来自 1.0 ModdingKit 的 native 构造值；碰撞 TMap 的 `1.5` 是从 1.0 cooked `BP_PalGameSetting` 导出值。PalSchema 只按 key 更新 `Foundation=4` 与 `Stairs=6`，不会清空 TMap 的其他策略。早期实验已证明 `IgnoreInstallErrors` 虽能写入并回读，却不影响当前门禁；把 `25` 改为 `None=0` 也只得到未本地化键 `MAPOBJECT_OPERATION_None`。对 build `24181527` 的反汇编确认点击路径在 RVA `0x2BD327F` 直接调用共享检查器 `0x2DE7370`，随后只接受 `AL == 0x3C`。进一步追踪确认 `0x30A2800` 的支撑计算被首次安装与连接图重算共同调用；返回 `0` 后，重算链写入 `Connector.SupportedLevel` 并排入 option `11=ConnectivityCollapse` 与 `6=DropBuildMaterials`，处置链随后执行建材掉落。这与早期实测的“静默无法建造、材料掉在空中”一致。因此当前实现只在唯一公共返回点做最小 `0 -> 1` 提升，并已通过对应的游戏内验收；它不是“所有限制清零”。

这不是“所有限制一次性清零”。以下检查仍可能位于 Blueprint 函数或 native 代码中，需要后续实验才能处理：

- 非地基/楼梯策略的其他碰撞检查，以及尚未识别的生成后处置
- 地牢、特殊区域、禁建区域与领地所有权
- 吸附规则、连接点兼容性和建筑类型白名单
- 拆除后触发的连锁倒塌与已经保存结构的重算规则
- 远程服务器的权威校验与位置回滚

## 文件布局

```text
src/
├─ PalSchema/FreeBuildClient/blueprints/pal_game_setting.jsonc
└─ Probe/FreeBuildProbe/
   ├─ enabled.txt
   └─ Scripts/
      ├─ main.lua
      └─ FreeBuildNative.dll
native/FreeBuildNativeSupport/
├─ include/FreeBuildNativeSupport/
├─ src/
└─ tests/
scripts/
├─ build-native.ps1
├─ test-build-native.ps1
├─ verify-native-binary.ps1
├─ test-verify-native-binary.ps1
├─ validate.ps1
├─ test-validate.ps1
├─ test-install.ps1
├─ install.ps1
└─ uninstall.ps1
tests/
├─ expected-settings.json
└─ lua-loader-contract.lua
LICENSE
THIRD_PARTY_NOTICES.md
LICENSES/
```

Lua 部分只有一项游戏对象属性写入：把 `bInfiniteBuildObjectSupportAbility` 设为 `true` 并写后回读。它先把 `package.searchpath` 的结果绑定到当前 `FreeBuildProbe/Scripts/FreeBuildNative.dll`，清除旧状态、通过 `package.loadlib` 调用唯一导出 `luaopen_FreeBuildNative`，再把新的 allowlisted `NATIVE_STATUS` 镜像进 UE4SS 日志。只有 `HOOK_ACTIVE` 才允许报告 `READY_FOR_BUILD_TEST`。Lua 还保留一个仅对结果 25 生效的 UFunction fallback；六个诊断 hook 记录点击结果、建造 RPC、客户端安装警告、权威回调原始参数、建造完成与结构处置，不修改其他参数或返回值。脚本不会执行进程命令、写配置文件或写存档。

## 安全边界

安装器只管理两个目录：

```text
<Palworld>/Mods/NativeMods/UE4SS/Mods/PalSchema/mods/FreeBuildClient
<Palworld>/Mods/NativeMods/UE4SS/Mods/FreeBuildProbe
```

它不会修改：

- `Pal-Windows.pak`、游戏 EXE 或其他二进制
- 存档
- `PalModSettings.ini`
- UE4SS 的 `mods.txt` 或 `mods.json`
- 其他 Mod

若同名目标已存在，安装器会先写入 `<Palworld>/Mods/.freebuild-backups/<timestamp>/`，验证整棵目录的 SHA-256，再部署。schema 2 安装清单位于 `<Palworld>/Mods/.freebuild-prototype/install-manifest.json`，以固定 contract ID、DLL 大小与 SHA-256 锚定 native 产物；卸载器也保留受限的 schema 1 兼容路径，用于清理本 Mod 的早期版本。卸载前会同时验证当前部署与备份，并使用同卷 transaction stash；失败时逐项尽力回滚并同时保留原始错误与回滚错误。

所有递归路径都会拒绝 junction、symbolic link 或其他 reparse point。事务期间会用 Windows 目录/文件句柄锁定稳定路径，拒绝 rename/delete 共享，并通过最终句柄路径复核身份；已验证的 native 源句柄会一直保持到部署提交。游戏运行时安装/卸载会被拒绝。

原生模块会在 `FreeBuildProbe/Scripts/FreeBuildNative.status.log` 写入诊断。这是 schema 2 唯一允许的可变运行时文件：卸载器只接受普通、限长文件以及 allowlisted `NATIVE_STATUS`、`NATIVE_WARNING`、`NATIVE_GATE`、`NATIVE_CONNECTIVITY`、`NATIVE_AUTH_OVERLAP`、`NATIVE_AUTH_FINAL` 行；其他新增文件或任意内容仍会 fail closed。该文件随部署 transaction stash 一起清理。

即便如此，Pocketpair 官方资料明确提醒旧 Mod 可能导致崩溃、进度异常或存档损坏。请先备份存档，并只在可丢弃的本地世界做第一次验证。

## 获取源码与运行前提

```powershell
git clone --recurse-submodules https://github.com/princeAndRose/palworld-freebuild-client.git
Set-Location .\palworld-freebuild-client
```

安装运行时 Mod 前需要：

- Windows x64 与 PowerShell 7 (`pwsh`)
- Steam 版 Palworld build `24181527`
- [UE4SS Palworld 分支](https://github.com/Okaetsu/RE-UE4SS/releases/tag/experimental-palworld) 的 `experimental-palworld-5`
- [PalSchema `0.6.0`](https://github.com/Okaetsu/PalSchema/releases/tag/0.6.0)

请先按 UE4SS 与 PalSchema 各自的说明完成依赖安装。`install.ps1` 会检查 Steam manifest、游戏 EXE、ManagedMods 布局以及已部署的依赖 `Info.json`；任何版本或路径不匹配都会拒绝安装。安装前应完全退出游戏并备份存档。

## 静态验证

在仓库根目录运行：

```powershell
pwsh -NoProfile -File .\scripts\test-build-native.ps1
pwsh -NoProfile -File .\scripts\test-verify-native-binary.ps1
pwsh -NoProfile -File .\scripts\validate.ps1
pwsh -NoProfile -File .\scripts\test-validate.ps1
pwsh -NoProfile -File .\scripts\test-install.ps1
```

需要从源码重新生成已暂存 DLL 时，还需要 Visual Studio 2022 或 Build Tools 2022，并安装 Desktop development with C++、MSVC x64、CMake tools 与 Windows SDK。构建过程需要联网下载固定版本的 SafetyHook/Zydis/Zycore 源码归档。

构建目录必须是仓库的全新同级目录，不能位于仓库、worktree 或 `.git` 内。脚本会验证依赖 commit、archive hash 与 tree hash，使用 MSVC x64 `/MT`、运行三个 CTest，并在原子替换暂存 DLL 前调用独立 PE verifier：

```powershell
pwsh -NoProfile -File .\scripts\build-native.ps1 `
  -BuildDirectory ..\build-native-release
```

当前 reviewed DLL 为 `542208` bytes，SHA-256 `3552FAAFB3F38BC58D33E2A4D0181BD0B38C78C9E71DBB5BC3258F965974906D`，唯一导出为 `luaopen_FreeBuildNative`，导入集合恰为 `BCRYPT.dll,KERNEL32.dll`。

预期输出：

```text
PASS: 8 PalSchema changes plus one support flag, one targeted client-gate override, and six diagnostics for BP_PalGameSetting_C.
PASS: native runtime validator mutation tests
PASS: validator mutation tests
PASS: install/uninstall fixture tests
```

`test-validate.ps1` 在系统 TEMP 的仓库夹具中破坏 DLL 契约、C++ 词法/调用序列、Lua 原生加载身份、返回值覆盖和诊断回调，确认验证器逐项拒绝。`tests/lua-loader-contract.lua` 可在 Lua 5.4 下执行，覆盖 active、非异常 I/O 失败、同名 DLL 路径劫持与 inactive 状态。`test-install.ps1` 只操作 TEMP 下带 GUID 的假 Steam/package 目录；fault hook 仅注入该临时脚本副本，生产安装器不包含测试开关。

## 安装与卸载

先完全退出游戏，再运行：

```powershell
pwsh -NoProfile -File .\scripts\install.ps1 `
  -GameRoot "D:\Program Files (x86)\Steam\steamapps\common\Palworld"
```

卸载：

```powershell
pwsh -NoProfile -File .\scripts\uninstall.ps1 `
  -GameRoot "D:\Program Files (x86)\Steam\steamapps\common\Palworld"
```

如果部署文件在测试后被手动修改，卸载器会拒绝删除，避免覆盖未知改动。此时先保留清单与 `.freebuild-backups`，检查差异后再处理。

## 运行时日志

UE4SS 日志路径：

```text
D:\Program Files (x86)\Steam\steamapps\common\Palworld\Mods\NativeMods\UE4SS\UE4SS.log
```

退出游戏后查看本次探针结果：

```powershell
Select-String `
  -Path "D:\Program Files (x86)\Steam\steamapps\common\Palworld\Mods\NativeMods\UE4SS\UE4SS.log" `
  -Pattern '\[FreeBuildProbe\]|PalSchema'

Get-Content `
  -Path "D:\Program Files (x86)\Steam\steamapps\common\Palworld\Mods\NativeMods\UE4SS\Mods\FreeBuildProbe\Scripts\FreeBuildNative.status.log"
```

状态含义：

- `NATIVE_STATUS=HOOK_ACTIVE` / `NATIVE_LOADER=ACTIVE`：EXE 身份与加载映像通过验证，native 共享检查器 detour 已启用
- `NATIVE_STATUS=UNSUPPORTED_BUILD`：EXE 大小、SHA、映像或目标指令与 reviewed build 不符；不会安装 hook
- `NATIVE_STATUS=PIN_FAILED`：DLL 无法固定到进程生命周期；不会安装 hook
- `NATIVE_STATUS=HOOK_FAILED`：hook 创建、trampoline、原函数发布或启用失败
- `NATIVE_CONNECTIVITY original=0 override=1`：至少一次公共连接支撑计算返回了 `0`，Mod 已把该次结果提升为最低有效等级 `1`
- `NATIVE_LOADER=UNTRUSTED_PATH`：`package.cpath` 先找到了当前 Mod 目录之外的同名 DLL，已 fail closed
- `STATUS=SUPPORT_OVERRIDE_ACTIVE`：支撑开关写入后回读为 `true`
- `CLIENT_GATE_HOOK=REGISTERED`：`IsEnableBuild()` 原生 UFunction 的前置与后置 callback 已注册
- `CLIENT_GATE original=25 override=60`：至少一次经由 UFunction 的客户端支撑门禁已被定向改写为枚举的显式 `Success`
- `STATUS=READY_FOR_BUILD_TEST`：native hook 为 `HOOK_ACTIVE`，且 6 个标量和 2 个碰撞策略全部与 Mod 值一致
- `STATUS=NATIVE_INACTIVE`：属性值已匹配，但 native hook 未激活；不要进入世界测试楼梯/屋顶
- `STATUS=PARTIAL`：找到了 CDO，但至少一个属性、Map key 或向量值不一致/不可读
- `STATUS=FAILED_TO_FIND_GAME_SETTING`：约 18 秒内未找到目标 CDO
- `STATUS=FAILED_TO_APPLY_SUPPORT_OVERRIDE`：约 18 秒内未能找到或修改 `PalDebugSetting` CDO

诊断 hook 会写入 `BUILD_ACTION result=...`、`BUILD_REQUEST count=...`、客户端 `INSTALL_RESULT`、权威回调入口 `AUTH_CALLBACK_ENTER`、建造完成 `BUILD_COMPLETE_ENTER` 与结构处置 `BUILD_DISPOSE_ENTER`。native 状态文件会记录 `NATIVE_GATE original=25 override=60` 与 `NATIVE_CONNECTIVITY original=0 override=1`，并在计数 1/10/100/1000 记录 `NATIVE_AUTH_OVERLAP before=... after=0` 与公共完成点的 `NATIVE_AUTH_FINAL result=...`。相关枚举为 `0=None`、`25=FailLackSupportedLevel`（支撑等级不足）、`26=FailNotConnectToOther`（没有有效连接）、`28=FailOverlap`（重叠）、`60=Success`。`NATIVE_CONNECTIVITY` 是本轮是否命中根因链的直接证据；不能把 `BUILD_ACTION=true`、其他转换计数或进入 RPC 边界单独视为权威建造成功。

出现 `PARTIAL` 或 `FAILED` 时先不要用重要存档测试；保存完整 `UE4SS.log`。

## Build 24181527 实机验收记录

早期版本已确认浮空地基、远距放置和陡坡限制被解除，但楼梯、屋顶仍返回错误码 25；`IgnoreInstallErrors` 没有放行，把 25 改为 0 也只把 UI 变成 `MAPOBJECT_OPERATION_None`。共享检查器与 overlap 绕过使预览变蓝后，仍曾出现静默失败并在空中返还材料。反汇编把该表现闭合到连接图 `SupportedLevel=0 -> ConnectivityCollapse -> DropBuildMaterials` 链，因此最终新增行为变量是公共连接支撑结果 `0 -> 1`。

| 测试 | 结果 |
|---|---|
| 启动并进入单人世界 | 通过，无崩溃 |
| 普通地基、远距离浮空与陡坡放置 | 通过 |
| 从一个地基连续向上搭建楼梯 | 通过，建筑实际生成且不再掉落/返还材料 |
| 从连接点水平延伸屋顶超过两格 | 通过，建筑实际生成且不再静默失败 |
| 返回标题后重新进入同一世界 | 通过，已建楼梯与屋顶仍然存在 |

如果启动崩溃或世界行为异常：退出游戏，运行卸载脚本，保留 `UE4SS.log` 和崩溃 dump，不要反复加载重要存档。

## Steam 创意工坊

本仓库当前提供源码、经过验证的运行时 DLL 与手工安装/卸载器，但不是可以直接上传的 Workshop staging 目录。不要把整个 Git 仓库原样上传至创意工坊。Workshop 包应只包含运行时 payload、使用说明、`THIRD_PARTY_NOTICES.md` 和 `LICENSES/`，并正确声明 UE4SS 与 PalSchema 依赖；正式发布前还需验证订阅、更新、取消订阅、依赖缺失以及游戏升级后的 fail-closed 行为。

发布与使用时请遵守 [Pocketpair Mod Usage Guidelines](https://guideline.palworldgame.com/palworld-mod-guideline) 以及 Steam Workshop 的适用条款。

## 许可

本项目源代码采用 [MIT License](LICENSE)。`FreeBuildNative.dll` 使用的 SafetyHook、Zydis 与 Zycore 仍分别受其原始许可约束，详见 [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md) 与 [`LICENSES/`](LICENSES/)。重新分发包含 DLL 的 GitHub Release 或 Workshop 包时也应携带这些文件。

Palworld 及相关商标和游戏内容归 Pocketpair, Inc. 及其权利人所有。本项目不包含游戏 EXE、pak、资产或存档。

## 研究依据与可复现性

- 1.0 字段/构造值：[PalGameSetting.h](https://github.com/localcc/PalworldModdingKit/blob/98ee60de4e562ab61d6a113cf8025586937f0ad0/Source/Pal/Public/PalGameSetting.h#L884-L947)、[PalGameSetting.cpp](https://github.com/localcc/PalworldModdingKit/blob/98ee60de4e562ab61d6a113cf8025586937f0ad0/Source/Pal/Private/PalGameSetting.cpp#L253-L270)
- 结构支撑开关与默认值：[PalDebugSetting.h](https://github.com/localcc/PalworldModdingKit/blob/62fad4130238cb0aadf024b87496e7387d5f4bf5/Source/Pal/Public/PalDebugSetting.h#L258)、[PalDebugSetting.cpp](https://github.com/localcc/PalworldModdingKit/blob/62fad4130238cb0aadf024b87496e7387d5f4bf5/Source/Pal/Private/PalDebugSetting.cpp#L68)
- 客户端门禁与结果枚举：[PalBuilderComponent.h](https://github.com/localcc/PalworldModdingKit/blob/62fad4130238cb0aadf024b87496e7387d5f4bf5/Source/Pal/Public/PalBuilderComponent.h#L115-L124)、[EPalMapObjectOperationResult.h](https://github.com/localcc/PalworldModdingKit/blob/62fad4130238cb0aadf024b87496e7387d5f4bf5/Source/Pal/Public/EPalMapObjectOperationResult.h#L5-L66)
- 复制的支撑等级：[PalMapObjectModelConnectorBase.h](https://github.com/localcc/PalworldModdingKit/blob/62fad4130238cb0aadf024b87496e7387d5f4bf5/Source/Pal/Public/PalMapObjectModelConnectorBase.h#L13)、[PalMapObjectModelConnectorBase.cpp](https://github.com/localcc/PalworldModdingKit/blob/62fad4130238cb0aadf024b87496e7387d5f4bf5/Source/Pal/Private/PalMapObjectModelConnectorBase.cpp#L5-L11)
- 枚举值：[EPalBuildObjectInstallStrategy.h](https://github.com/localcc/PalworldModdingKit/blob/98ee60de4e562ab61d6a113cf8025586937f0ad0/Source/Pal/Public/EPalBuildObjectInstallStrategy.h#L6-L36)
- PalSchema：[0.6.0 release](https://github.com/Okaetsu/PalSchema/releases/tag/0.6.0)、[Blueprint editing](https://okaetsu.github.io/PalSchema/docs/guides/blueprints/intro)、[MapProperty](https://okaetsu.github.io/PalSchema/docs/types/mapproperty)、[JSONC support](https://okaetsu.github.io/PalSchema/docs/gettingstarted)
- UE4SS：[FindObject](https://docs.ue4ss.com/dev/lua-api/global-functions/findobject.html)、[RegisterHook](https://docs.ue4ss.com/dev/lua-api/global-functions/registerhook.html)、[native 直调不会经过 UFunction hook](https://github.com/UE4SS-RE/RE-UE4SS/issues/626)、[TMap](https://docs.ue4ss.com/dev/lua-api/classes/tmap.html)、[`enabled.txt` alternative](https://docs.ue4ss.com/guides/installing-a-c%2B%2B-mod.html)
- UE4SS `b50986bd` 的 Lua 环境：[执行 `main.lua` 前打开标准库](https://github.com/UE4SS-RE/RE-UE4SS/blob/b50986bd114f4cb187d9309846b003419c38b73b/UE4SS/src/Mod/LuaMod.cpp#L5748-L5755)、[为当前 Mod 追加 `Scripts/?.dll`](https://github.com/UE4SS-RE/RE-UE4SS/blob/b50986bd114f4cb187d9309846b003419c38b73b/UE4SS/src/Mod/LuaMod.cpp#L1065-L1110)
- Lua 5.4：[官方 I/O 返回语义](https://www.lua.org/manual/5.4/manual.html#6.8)、[`pcall`](https://www.lua.org/manual/5.4/manual.html#pdf-pcall)、[5.4.8 源码与 SHA-256](https://www.lua.org/ftp/)
- native hook 依赖固定到 [SafetyHook `8a975dee`](https://github.com/cursey/safetyhook/commit/8a975dee560c424329dcb0e151f3649fa4b19146)，构建脚本同时固定传递依赖的 archive 与 tree hash
- 官方风险说明：[Pocketpair Mod guideline](https://guideline.palworldgame.com/palworld-mod-guideline)
- 1.0 mapping 固定到 [PalworldModding/UsefulFiles `42cf396`](https://github.com/PalworldModding/UsefulFiles/commit/42cf396e714c166f17950a9c964583e0cadf2a15)

本机研究指纹：

```text
Palworld-Win64-Shipping.exe SHA-256
2FF94A03BC777661BE100249B4940242F70661D890C6B8F8ACA4D6DCE79EE5A5

BP_PalGameSetting.uasset SHA-256
7C868C5B5E507ADA81977016E951D359260D4445ADF83FF9CC59075BC3AA638A

BP_PalGameSetting.uexp SHA-256
A7D8F8752E64AAE4623EECEA9ADCB7F110AC619023DCDC074071B3AC7D6904BA

Palworld1.usmap SHA-256
241C45DE9D5B55B246CD4B39D62B9209FAF7758CE0637E1F7A545AA0F75F71F0
```

`localcc/PalworldModdingKit` 是 1.0 的 Editor/UHT mirror，不是带 ABI 偏移的官方 SDK；公开资料也没有可核验的 1.0 Blueprint CDO 全量默认值。因此本项目把公开 native 字段、1.0 mapping 和本机 cooked 资产交叉核对，并在进游戏后对所有目标值进行写后回读。
