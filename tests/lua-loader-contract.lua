local probePath = assert(arg[1], "usage: lua-loader-contract.lua <main.lua>")
local reviewedNativePath =
    "C:/fixture/Mods/NativeMods/UE4SS/Mods/FreeBuildProbe/Scripts/FreeBuildNative.dll"

local function contains(lines, expected)
    for _, line in ipairs(lines) do
        if string.find(line, expected, 1, true) ~= nil then
            return true
        end
    end
    return false
end

local function runScenario(specification)
    local lines = {}
    local state = {
        fresh = false,
        loadCalls = 0,
        removeCalls = 0,
        registerHookCalls = 0,
        hooks = {},
    }
    local environment = setmetatable({}, { __index = _G })
    environment.print = function(message)
        table.insert(lines, message)
    end
    environment.package = {
        cpath = "fixture-cpath",
        searchpath = function()
            return specification.nativePath or reviewedNativePath
        end,
        loadlib = function()
            state.loadCalls = state.loadCalls + 1
            return function()
                state.fresh = true
            end
        end,
    }
    environment.io = {
        open = function(path, mode)
            assert(mode == "rb")
            return specification.open(state, path)
        end,
    }
    environment.os = {
        remove = function()
            state.removeCalls = state.removeCalls + 1
            return true
        end,
    }
    environment.RegisterHook = function(path, ...)
        state.registerHookCalls = state.registerHookCalls + 1
        state.hooks[path] = { ... }
        return 1, 2
    end
    environment.ExecuteWithDelay = function()
        -- The loader runs synchronously; property probing is outside this contract test.
    end
    environment.ExecuteInGameThread = function(callback)
        callback()
    end

    local chunk, loadError = loadfile(probePath, "t", environment)
    assert(chunk, loadError)
    local executed, executeError = pcall(chunk)
    assert(executed, executeError)
    return lines, state
end

local activeLines, activeState = runScenario({
    open = function(state)
        if not state.fresh then
            return nil, "not found", 2
        end
        return {
            read = function()
                return "[FreeBuildNativeSupport] NATIVE_STATUS=HOOK_ACTIVE\r\n"
            end,
            close = function()
                return true
            end,
        }
    end,
})
assert(activeState.loadCalls == 1)
assert(activeState.registerHookCalls == 7)
assert(contains(activeLines, "NATIVE_STATUS=HOOK_ACTIVE"))
assert(contains(activeLines, "NATIVE_LOADER=ACTIVE"))

activeState.hooks["/Script/Pal.PalPlayerState:ReceiveBuildResult_ToRequestClient"][1](nil, nil)
assert(contains(activeLines, "AUTH_CALLBACK_ENTER raw_type=nil raw=nil"))
activeState.hooks["/Script/Pal.PalNetworkPlayerComponent:RequestBuild_ToServer"][1]()
activeState.hooks["/Script/Pal.PalPlayerRecordData:OnCompleteBuild_ServerInternal"][1]()
activeState.hooks["/Script/Pal.PalMapObject:OnDisposeModel_ServerInternal"][1]()
assert(contains(activeLines, "BUILD_REQUEST count=1"))
assert(contains(activeLines, "BUILD_COMPLETE_ENTER count=1 after_request=1"))
assert(contains(activeLines, "BUILD_DISPOSE_ENTER count=1 after_request=1"))

local staleReadLines, staleReadState = runScenario({
    open = function()
        return {
            read = function()
                return nil, "access denied", 5
            end,
            close = function()
                return true
            end,
        }
    end,
})
assert(staleReadState.loadCalls == 0)
assert(contains(staleReadLines, "NATIVE_LOADER=STALE_STATUS_READ_FAILED"))

local closeFailureLines = runScenario({
    open = function(state)
        if not state.fresh then
            return nil, "not found", 2
        end
        return {
            read = function()
                return "[FreeBuildNativeSupport] NATIVE_STATUS=HOOK_ACTIVE\r\n"
            end,
            close = function()
                return nil, "close failed", 5
            end,
        }
    end,
})
assert(contains(closeFailureLines, "NATIVE_LOADER=STATUS_READ_FAILED"))
assert(not contains(closeFailureLines, "NATIVE_LOADER=ACTIVE"))

local hijackLines, hijackState = runScenario({
    nativePath = "C:/fixture/FreeBuildNative.dll",
    open = function()
        error("untrusted native path must fail before status I/O")
    end,
})
assert(hijackState.loadCalls == 0)
assert(contains(hijackLines, "NATIVE_LOADER=UNTRUSTED_PATH"))

local inactiveLines = runScenario({
    open = function(state)
        if not state.fresh then
            return nil, "not found", 2
        end
        return {
            read = function()
                return "[FreeBuildNativeSupport] NATIVE_STATUS=HOOK_FAILED\r\n"
            end,
            close = function()
                return true
            end,
        }
    end,
})
assert(contains(inactiveLines, "NATIVE_STATUS=HOOK_FAILED"))
assert(contains(inactiveLines, "NATIVE_LOADER=INACTIVE"))

print("PASS: Lua loader executable contract tests")
