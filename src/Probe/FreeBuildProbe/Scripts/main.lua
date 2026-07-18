local PREFIX = "[FreeBuildProbe]"
local RETRY_DELAY_MS = 1500
local MAX_ATTEMPTS = 12
local FLOAT_TOLERANCE = 0.0001
local DEBUG_SETTING_OBJECT_PATH = "/Script/Pal.Default__PalDebugSetting"
local SUPPORT_PROPERTY = "bInfiniteBuildObjectSupportAbility"
local CLIENT_GATE_HOOK_PATH = "/Script/Pal.PalBuilderComponent:IsEnableBuild"
local BUILD_ACTION_HOOK_PATH = "/Script/Pal.PalUIBuildingModel:BuildObject"
local BUILD_REQUEST_HOOK_PATH = "/Script/Pal.PalNetworkPlayerComponent:RequestBuild_ToServer"
local WARNING_HOOK_PATH = "/Script/Pal.PalUIBuildingModel:GetWarningText"
local AUTHORITY_RESULT_HOOK_PATH = "/Script/Pal.PalPlayerState:ReceiveBuildResult_ToRequestClient"
local BUILD_COMPLETE_HOOK_PATH = "/Script/Pal.PalPlayerRecordData:OnCompleteBuild_ServerInternal"
local BUILD_DISPOSE_HOOK_PATH = "/Script/Pal.PalMapObject:OnDisposeModel_ServerInternal"
local INSTALLABLE_RESULT = 60
local LACK_SUPPORT_RESULT = 25
local NOT_CONNECTED_RESULT = 26
local FILE_NOT_FOUND_ERROR_CODE = 2

local reviewedNativeStatuses = {
    ["HOOK_ACTIVE"] = true,
    ["UNSUPPORTED_BUILD"] = true,
    ["PIN_FAILED"] = true,
    ["HOOK_FAILED"] = true,
}

local expectedScalars = {
    { name = "BuildSimulationVerticalMinLength", expected = 0.0 },
    { name = "BuildSimulationFoundationFloatingAllowance", expected = 100000.0 },
    { name = "BuildSimulationLeanAngleMax", expected = 180.0 },
    { name = "PlayerRecord_BuildingObjectMaxNum", expected = 1000000 },
    { name = "BuildingMaxZ", expected = 10000000.0 },
    { name = "BuilderModeInstallableRange", expected = 10000.0 },
}

local expectedCollisionStrategies = {
    { name = "Foundation", enumValue = 4 },
    { name = "Stairs", enumValue = 6 },
}

local attemptCount = 0
local finished = false
local clientGateBypassLogged = false
local lastClientGateResult = nil
local buildRequestCount = 0
local buildCompleteCount = 0
local buildDisposeCount = 0
local lastWarningResult = nil
local lastAuthorityResult = nil
local nativeSupportActive = false
local probeOnce

local function log(message)
    print(string.format("%s %s\n", PREFIX, message))
end

local function readNativeStatusFile(nativeStatusPath)
    local statusFile, openError, openCode = io.open(nativeStatusPath, "rb")
    if statusFile == nil then
        return nil, openError, openCode
    end

    local readOk, statusText, readError, readCode = pcall(function()
        return statusFile:read("*a")
    end)
    local closeOk, closeResult, closeError, closeCode = pcall(function()
        return statusFile:close()
    end)
    if not readOk then
        return nil, statusText, nil
    end
    if statusText == nil then
        return nil, readError, readCode
    end
    if not closeOk then
        return nil, closeResult, nil
    end
    if closeResult == nil then
        return nil, closeError, closeCode
    end
    return statusText, nil, nil
end

local function loadNativeSupport()
    local searchOk, nativePath, searchError = pcall(function()
        return package.searchpath("FreeBuildNative", package.cpath)
    end)
    if not searchOk or nativePath == nil then
        log(string.format(
            "NATIVE_LOADER=SEARCH_FAILED error=%s",
            tostring(searchOk and searchError or nativePath)
        ))
        return false
    end

    local slashNativePath = string.gsub(nativePath, "\\", "/")
    local normalizedNativePath = string.lower(slashNativePath)
    if string.match(normalizedNativePath, "^%a:/") == nil or
        string.match(
            normalizedNativePath,
            "/mods/nativemods/ue4ss/mods/freebuildprobe/scripts/freebuildnative%.dll$"
        ) == nil then
        log(string.format("NATIVE_LOADER=UNTRUSTED_PATH path=%s", tostring(nativePath)))
        return false
    end

    local nativeDirectory = string.match(slashNativePath, "^(.*[/])[^/]+$")
    if nativeDirectory == nil then
        log(string.format("NATIVE_LOADER=INVALID_PATH path=%s", tostring(nativePath)))
        return false
    end
    local nativeStatusPath = nativeDirectory .. "FreeBuildNative.status.log"

    local staleStatusText, staleStatusError, staleStatusCode = readNativeStatusFile(nativeStatusPath)
    if staleStatusText ~= nil then
        local removed, removeError = os.remove(nativeStatusPath)
        if not removed then
            log(string.format(
                "NATIVE_LOADER=STALE_STATUS_REMOVE_FAILED error=%s",
                tostring(removeError)
            ))
            return false
        end
    elseif staleStatusCode ~= FILE_NOT_FOUND_ERROR_CODE then
        log(string.format(
            "NATIVE_LOADER=STALE_STATUS_READ_FAILED error=%s code=%s",
            tostring(staleStatusError),
            tostring(staleStatusCode)
        ))
        return false
    end

    local loadOk, nativeOpen, loadError = pcall(function()
        return package.loadlib(nativePath, "luaopen_FreeBuildNative")
    end)
    if not loadOk or nativeOpen == nil then
        log(string.format(
            "NATIVE_LOADER=LOAD_FAILED error=%s",
            tostring(loadOk and loadError or nativeOpen)
        ))
        return false
    end

    local nativeCallOk, nativeCallError = pcall(nativeOpen)
    if not nativeCallOk then
        log(string.format("NATIVE_LOADER=CALL_FAILED error=%s", tostring(nativeCallError)))
        return false
    end

    local nativeStatusText, statusReadError, statusReadCode = readNativeStatusFile(nativeStatusPath)
    if nativeStatusText == nil then
        log(string.format(
            "NATIVE_LOADER=STATUS_READ_FAILED error=%s code=%s",
            tostring(statusReadError),
            tostring(statusReadCode)
        ))
        return false
    end
    local nativeStatus = string.match(nativeStatusText, "NATIVE_STATUS=([A-Z_]+)")
    if reviewedNativeStatuses[nativeStatus] ~= true then
        log("NATIVE_LOADER=STATUS_INVALID")
        return false
    end

    local nativeActive = nativeStatus == "HOOK_ACTIVE"
    log("NATIVE_STATUS=" .. nativeStatus)
    log("NATIVE_LOADER=" .. (nativeActive and "ACTIVE" or "INACTIVE"))
    return nativeActive
end

local function safeAccess(label, callback)
    local ok, value = pcall(callback)
    if not ok then
        log(string.format("%s ERROR=%s", label, tostring(value)))
        return false, nil
    end
    return true, value
end

local function unwrapParameter(value)
    local ok, unwrapped = pcall(function()
        return value:get()
    end)
    if ok then
        return unwrapped
    end
    return value
end

local function valuesMatch(actual, expected)
    return type(actual) == "number" and math.abs(actual - expected) <= FLOAT_TOLERANCE
end

local function findGameSettingDefaultObject()
    local objectName = "Default__BP_PalGameSetting_C"
    local ok, object = safeAccess("FindObject(PalGameSetting)", function()
        return FindObject(
            "BP_PalGameSetting_C",
            objectName,
            EObjectFlags.RF_ClassDefaultObject,
            EObjectFlags.RF_NoFlags
        )
    end)

    if not ok or object == nil then
        ok, object = safeAccess("FindObject(short-name fallback)", function()
            return FindObject(
                nil,
                objectName,
                EObjectFlags.RF_ClassDefaultObject,
                EObjectFlags.RF_NoFlags
            )
        end)
    end
    if not ok or object == nil then
        return nil
    end

    local validOk, isValid = safeAccess("CDO.IsValid", function()
        return object:IsValid()
    end)
    if not validOk or not isValid then
        return nil
    end

    local nameOk, fullName = safeAccess("CDO.GetFullName", function()
        return object:GetFullName()
    end)
    local expectedClassPrefix = "BP_PalGameSetting_C "
    if not nameOk
        or type(fullName) ~= "string"
        or string.sub(fullName, 1, #expectedClassPrefix) ~= expectedClassPrefix
        or not string.find(fullName, objectName, 1, true)
    then
        return nil
    end

    log(string.format("FOUND=%s", fullName))
    return object
end

local function findDebugSettingDefaultObject()
    local ok, debugSetting = safeAccess("StaticFindObject(PalDebugSetting)", function()
        return StaticFindObject(DEBUG_SETTING_OBJECT_PATH)
    end)
    if not ok or debugSetting == nil then
        return nil
    end

    local validOk, isValid = safeAccess("DebugSetting.IsValid", function()
        return debugSetting:IsValid()
    end)
    if not validOk or not isValid then
        return nil
    end

    local nameOk, fullName = safeAccess("DebugSetting.GetFullName", function()
        return debugSetting:GetFullName()
    end)
    if not nameOk
        or type(fullName) ~= "string"
        or not string.find(fullName, DEBUG_SETTING_OBJECT_PATH, 1, true)
    then
        return nil
    end

    log(string.format("FOUND_DEBUG_SETTING=%s", fullName))
    return debugSetting
end

local function applySupportOverride()
    local debugSetting = findDebugSettingDefaultObject()
    if debugSetting == nil then
        return false
    end

    local beforeOk, before = safeAccess("Read.SupportOverride.Before", function()
        return debugSetting:GetPropertyValue(SUPPORT_PROPERTY)
    end)
    before = unwrapParameter(before)
    if not beforeOk or type(before) ~= "boolean" then
        return false
    end

    local writeOk = true
    if not before then
        writeOk = safeAccess("Write.SupportOverride", function()
            debugSetting.bInfiniteBuildObjectSupportAbility = true
        end)
    end

    local afterOk, after = safeAccess("Read.SupportOverride.After", function()
        return debugSetting:GetPropertyValue(SUPPORT_PROPERTY)
    end)
    after = unwrapParameter(after)
    local active = writeOk and afterOk and after == true
    log(string.format(
        "SUPPORT_OVERRIDE before=%s after=%s result=%s",
        tostring(before),
        tostring(after),
        active and "ACTIVE" or "FAILED"
    ))
    if active then
        log("STATUS=SUPPORT_OVERRIDE_ACTIVE")
    end
    if not active then
        return false
    end
    return true
end

local function onNativeReturnPre()
end

local function onClientGateResult(_, result)
    local actual = unwrapParameter(result)
    if actual ~= lastClientGateResult then
        lastClientGateResult = actual
        log(string.format("CLIENT_GATE observed=%s", tostring(actual)))
    end
    if actual == LACK_SUPPORT_RESULT then
        if not clientGateBypassLogged then
            clientGateBypassLogged = true
            log(string.format(
                "CLIENT_GATE original=%s override=%s",
                tostring(actual),
                tostring(INSTALLABLE_RESULT)
            ))
        end
        return INSTALLABLE_RESULT
    end
end

local function onBuildActionResult(_, result)
    local actual = unwrapParameter(result)
    log(string.format("BUILD_ACTION result=%s", tostring(actual)))
end

local function onBuildRequest()
    buildRequestCount = buildRequestCount + 1
    log(string.format("BUILD_REQUEST count=%d", buildRequestCount))
end

local function onWarningText(_, result)
    local actual = unwrapParameter(result)
    if actual == lastWarningResult then
        return
    end
    lastWarningResult = actual

    local name = "Other"
    if actual == LACK_SUPPORT_RESULT then
        name = "FailLackSupportedLevel"
    elseif actual == NOT_CONNECTED_RESULT then
        name = "FailNotConnectToOther"
    end
    log(string.format("INSTALL_RESULT code=%s name=%s", tostring(actual), name))
end

local function onAuthoritativeBuildResult(_, result)
    log(string.format(
        "AUTH_CALLBACK_ENTER raw_type=%s raw=%s",
        type(result),
        tostring(result)
    ))
    local actual = unwrapParameter(result)
    if actual == lastAuthorityResult then
        return
    end
    lastAuthorityResult = actual

    local name = "Other"
    if actual == LACK_SUPPORT_RESULT then
        name = "FailLackSupportedLevel"
    elseif actual == NOT_CONNECTED_RESULT then
        name = "FailNotConnectToOther"
    end
    log(string.format("AUTH_BUILD_RESULT code=%s name=%s", tostring(actual), name))
end

local function onBuildComplete()
    if buildRequestCount > 0 and buildCompleteCount < 200 then
        buildCompleteCount = buildCompleteCount + 1
        log(string.format(
            "BUILD_COMPLETE_ENTER count=%d after_request=%d",
            buildCompleteCount,
            buildRequestCount
        ))
    end
end

local function onBuildDispose()
    if buildRequestCount > 0 and buildDisposeCount < 200 then
        buildDisposeCount = buildDisposeCount + 1
        log(string.format(
            "BUILD_DISPOSE_ENTER count=%d after_request=%d",
            buildDisposeCount,
            buildRequestCount
        ))
    end
end

local function registerHooks()
    local clientGateOk, clientGateError = pcall(function()
        RegisterHook(CLIENT_GATE_HOOK_PATH, onNativeReturnPre, onClientGateResult)
    end)
    if clientGateOk then
        log("CLIENT_GATE_HOOK=REGISTERED")
    else
        log(string.format("CLIENT_GATE_HOOK=FAILED error=%s", tostring(clientGateError)))
    end

    local buildActionOk, buildActionError = pcall(function()
        RegisterHook(BUILD_ACTION_HOOK_PATH, onNativeReturnPre, onBuildActionResult)
    end)
    if buildActionOk then
        log("BUILD_ACTION_HOOK=REGISTERED")
    else
        log(string.format("BUILD_ACTION_HOOK=FAILED error=%s", tostring(buildActionError)))
    end

    local buildRequestOk, buildRequestError = pcall(function()
        RegisterHook(BUILD_REQUEST_HOOK_PATH, onBuildRequest)
    end)
    if buildRequestOk then
        log("BUILD_REQUEST_HOOK=REGISTERED")
    else
        log(string.format("BUILD_REQUEST_HOOK=FAILED error=%s", tostring(buildRequestError)))
    end

    local warningOk, warningError = pcall(function()
        RegisterHook(WARNING_HOOK_PATH, onWarningText)
    end)
    if warningOk then
        log("WARNING_HOOK=REGISTERED")
    else
        log(string.format("WARNING_HOOK=FAILED error=%s", tostring(warningError)))
    end

    local authorityOk, authorityError = pcall(function()
        RegisterHook(AUTHORITY_RESULT_HOOK_PATH, onAuthoritativeBuildResult)
    end)
    if authorityOk then
        log("AUTHORITY_RESULT_HOOK=REGISTERED")
    else
        log(string.format("AUTHORITY_RESULT_HOOK=FAILED error=%s", tostring(authorityError)))
    end

    local completeOk, completeError = pcall(function()
        RegisterHook(BUILD_COMPLETE_HOOK_PATH, onBuildComplete)
    end)
    if completeOk then
        log("BUILD_COMPLETE_HOOK=REGISTERED")
    else
        log(string.format("BUILD_COMPLETE_HOOK=FAILED error=%s", tostring(completeError)))
    end

    local disposeOk, disposeError = pcall(function()
        RegisterHook(BUILD_DISPOSE_HOOK_PATH, onBuildDispose)
    end)
    if disposeOk then
        log("BUILD_DISPOSE_HOOK=REGISTERED")
    else
        log(string.format("BUILD_DISPOSE_HOOK=FAILED error=%s", tostring(disposeError)))
    end
    return clientGateOk and buildActionOk and buildRequestOk and warningOk and authorityOk and
        completeOk and disposeOk
end

local function inspectScalar(object, item)
    local ok, actual = safeAccess("Read." .. item.name, function()
        return object:GetPropertyValue(item.name)
    end)
    actual = unwrapParameter(actual)

    local matches = ok and valuesMatch(actual, item.expected)
    log(string.format(
        "SCALAR name=%s actual=%s expected=%s result=%s",
        item.name,
        tostring(actual),
        tostring(item.expected),
        matches and "MATCH" or "MISMATCH"
    ))
    return matches
end

local function inspectVector(strategyName, vector)
    local matchedAxes = 0
    for _, axis in ipairs({ "X", "Y", "Z" }) do
        local ok, actual = safeAccess("Collision." .. strategyName .. "." .. axis, function()
            return vector[axis]
        end)
        actual = unwrapParameter(actual)
        local matches = ok and valuesMatch(actual, 0.01)
        log(string.format(
            "COLLISION strategy=%s axis=%s actual=%s expected=0.01 result=%s",
            strategyName,
            axis,
            tostring(actual),
            matches and "MATCH" or "MISMATCH"
        ))
        if matches then
            matchedAxes = matchedAxes + 1
        end
    end
    return matchedAxes == 3
end

local function inspectCollisionStrategy(collisionMap, strategy)
    local containsOk, contains = safeAccess("Collision.Contains." .. strategy.name, function()
        return collisionMap:Contains(strategy.enumValue)
    end)
    if not containsOk or not contains then
        log(string.format(
            "COLLISION strategy=%s enum=%d result=MISSING",
            strategy.name,
            strategy.enumValue
        ))
        return false
    end

    local findOk, parameter = safeAccess("Collision.Find." .. strategy.name, function()
        return collisionMap:Find(strategy.enumValue)
    end)
    if not findOk or parameter == nil then
        return false
    end

    local vector = unwrapParameter(parameter)
    return inspectVector(strategy.name, vector)
end

local function inspectGameSetting(object)
    local matchedChecks = 0
    for _, item in ipairs(expectedScalars) do
        if inspectScalar(object, item) then
            matchedChecks = matchedChecks + 1
        end
    end

    local mapOk, collisionMap = safeAccess("Read.BuildSimulationFoundationCheckCollisionScale", function()
        return object:GetPropertyValue("BuildSimulationFoundationCheckCollisionScale")
    end)
    if mapOk and collisionMap ~= nil then
        for _, strategy in ipairs(expectedCollisionStrategies) do
            if inspectCollisionStrategy(collisionMap, strategy) then
                matchedChecks = matchedChecks + 1
            end
        end
    end

    return matchedChecks, #expectedScalars + #expectedCollisionStrategies
end

local function scheduleAttempt()
    ExecuteWithDelay(RETRY_DELAY_MS, function()
        ExecuteInGameThread(function()
            probeOnce()
        end)
    end)
end

probeOnce = function()
    if finished then
        return
    end

    attemptCount = attemptCount + 1
    log(string.format("ATTEMPT=%d/%d", attemptCount, MAX_ATTEMPTS))
    if not applySupportOverride() then
        if attemptCount < MAX_ATTEMPTS then
            scheduleAttempt()
        else
            finished = true
            log("STATUS=FAILED_TO_APPLY_SUPPORT_OVERRIDE")
        end
        return
    end

    local object = findGameSettingDefaultObject()
    if object == nil then
        if attemptCount < MAX_ATTEMPTS then
            scheduleAttempt()
        else
            finished = true
            log("STATUS=FAILED_TO_FIND_GAME_SETTING")
        end
        return
    end

    local matched, total = inspectGameSetting(object)
    log(string.format("SUMMARY matched=%d total=%d", matched, total))
    if matched == total and nativeSupportActive then
        finished = true
        log("STATUS=READY_FOR_BUILD_TEST")
    elseif matched == total then
        finished = true
        log("STATUS=NATIVE_INACTIVE")
    elseif attemptCount < MAX_ATTEMPTS then
        log("STATUS=PENDING_RETRY")
        scheduleAttempt()
    else
        finished = true
        log("STATUS=PARTIAL")
    end
end

log("START BP_PalGameSetting_C verification plus native and UFunction client gates")
nativeSupportActive = loadNativeSupport()
registerHooks()
scheduleAttempt()
