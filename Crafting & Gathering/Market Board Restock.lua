--[=====[
[[SND Metadata]]
version: 1.1.7
description: >-
  Check configured items on login. If any stock is low, suppress AutoRetainer and clear its queued work,
  buy through GatherBuddyReborn one item at a time, and return home before releasing AutoRetainer.
plugin_dependencies:
- AutoRetainer
- GatherBuddyReborn
- Lifestream
triggers:
- OnLogin
configs:
  Character Filter:
    description: Comma-separated characters in Name@HomeWorld format (for example, First Last@Lamia, Another Name@Kraken). Blank allows all characters.
    default: ""
  Exclude Listed Characters:
    description: Unchecked runs only for listed characters. Checked skips listed characters and runs for everyone else. A blank Character Filter allows everyone.
    default: false
  Restock List:
    description: Comma-separated itemID:threshold:target entries. When set, replaces Item ID, Low Stock Threshold, and Restock Target.
    default: ""
  Item ID:
    description: Base item ID to count and buy when Restock List is blank. Zero disables single-item restocking.
    default: 0
    min: 0
    max: 499999
  Low Stock Threshold:
    description: Submit an order only when the count is below this value.
    default: 10
    min: 1
    max: 999999
  Restock Target:
    description: Desired stock after buying. Must be at least the threshold.
    default: 99
    min: 1
    max: 999999
  Maximum Gil:
    description: Gil cap per item order including tax, excluding travel fees. Zero removes the script cap; GatherBuddyReborn's cap still applies.
    default: 0
    min: 0
    max: 999999999
  Quality:
    description: Quality to count and buy.
    default: nq
    is_choice: true
    choices: ["nq", "hq"]
  Search Scope:
    description: Cross-DC searches supported data centers in your home region. Cross-Worlds searches your home data center. Home World searches only your home world.
    default: Cross-Worlds
    is_choice: true
    choices: ["Home World", "Cross-Worlds", "Cross-DC"]
[[End Metadata]]
--]=====]

local PREFIX = "[Market Board Restock] "
local MARKET_IPC = "GatherBuddyReborn.MarketboardPurchase."
local LOGIN_TIMEOUT = 45
local HANDOFF_TIMEOUT = 30
local PURCHASE_TIMEOUT = 900
local SETTLEMENT_TIMEOUT = 90
local RETURN_TIMEOUT = 600
local MAX_IPC_GIL = 4294967295

local SearchScopes = {
    ["Home World"] = "home",
    ["Cross-Worlds"] = "world",
    ["Cross-DC"] = "dc",
}

local CharacterCondition = {
    betweenAreas = 45,
    occupiedSummoningBell = 50,
    betweenAreas51 = 51,
    loggingOut = 53,
}

local Environment = luanet.import_type("System.Environment")
local Guid = luanet.import_type("System.Guid")
local Object = luanet.import_type("System.Object")
local Type = luanet.import_type("System.Type")

local autoRetainer = IPC.AutoRetainer
local lifestream = IPC.Lifestream
local getSuppressed
local market
local jsonObject
local jsonConvert
local ownsSuppression = false
local characterId
local homeWorld
local requestId
local operationId
local startUnconfirmed = false
local orderSettled = false

local function Log(message, announce)
    local text = PREFIX .. message
    Dalamud.Log(text)
    if announce then
        pcall(function() Svc.Chat:Print(text) end)
    end
end

local function Now()
    return Environment.TickCount64 / 1000
end

local function WaitUntil(predicate, timeout, stableSeconds)
    local deadline = Now() + timeout
    local readySince
    repeat
        local value = predicate()
        if value then
            readySince = readySince or Now()
            if Now() - readySince >= (stableSeconds or 0) then
                return value
            end
        else
            readySince = nil
        end
        if Now() >= deadline then
            return nil
        end
        yield("/wait 1")
    until false
end

-- Bind typed subscribers without requiring an extra Lua file in SND's script directory.
local function Subscribe(name, types)
    local pluginInterface = Svc.PluginInterface
    local methods = pluginInterface:GetType():GetMethods()
    for index = 0, methods.Length - 1 do
        local method = methods[index]
        if method.Name == "GetIpcSubscriber" and method.IsGenericMethodDefinition
            and method:GetGenericArguments().Length == #types then
            local typedMethod = method:MakeGenericMethod(luanet.make_array(Type, types))
            local subscriber = typedMethod:Invoke(pluginInterface, luanet.make_array(Object, { name }))
            if not subscriber.HasFunction then
                error(name .. " is unavailable.")
            end
            return subscriber
        end
    end
    error("Cannot bind " .. name .. ".")
end

local function Field(json, key)
    local token = json:GetValue(key)
    return token and token:ToString() or ""
end

local function Flag(json, key)
    return Field(json, key):lower() == "true"
end

local function CallMarket(endpoint, argument)
    return pcall(function()
        return jsonObject.Parse(market[endpoint]:InvokeFunc(argument))
    end)
end

local function ReadyCharacter()
    if Player.Available and Svc.PlayerState.IsLoaded
        and not Svc.Condition[CharacterCondition.betweenAreas]
        and not Svc.Condition[CharacterCondition.betweenAreas51]
        and not Svc.Condition[CharacterCondition.loggingOut] then
        local player = Entity.Player
        if player and player.ContentId ~= 0 and player.CurrentWorld ~= 0 and player.HomeWorld ~= 0 then
            return player
        end
    end
end

local function ReadCharacterIdentity()
    local state = Svc.PlayerState
    if state.IsLoaded and state.ContentId ~= 0 and state.CharacterName ~= "" and state.HomeWorld.RowId ~= 0 then
        return {
            id = state.ContentId,
            name = state.CharacterName,
            world = state.HomeWorld.Value.Name:ToString(),
        }
    end
end

local function CharacterKey(name, world)
    -- Accept smart apostrophes pasted into SND without removing apostrophes from the name.
    local normalizedName = name:gsub("’", "'"):gsub("‘", "'"):lower()
    return normalizedName .. "@" .. world:lower()
end

local function TravelIdle()
    local ok, busy = pcall(lifestream.IsBusy)
    return ok and busy == false
end

local function TravelReady()
    local player = ReadyCharacter()
    return player and player.ContentId == characterId and TravelIdle() and not Player.IsBusy
        and not Player.IsMoving and not Player.IsInDuty
        and not Svc.Condition[CharacterCondition.occupiedSummoningBell]
        and not Addons.GetAddon("RetainerList").Ready
        and not Addons.GetAddon("ItemSearch").Ready
        and not Addons.GetAddon("ItemSearchResult").Ready
        and not Addons.GetAddon("ItemDetail").Ready
end

local function CloseInterruptedRetainerUI()
    -- Cancel only menus left open at the bell after aborting AutoRetainer.
    for _, addon in ipairs({ "RetainerSellList", "SelectString", "RetainerList" }) do
        if Svc.Condition[CharacterCondition.occupiedSummoningBell] and Addons.GetAddon(addon).Ready then
            yield("/callback " .. addon .. " true -1")
            yield("/wait 1")
        end
    end
end

local function WaitForResult(timeout, logProgress)
    local lastProgress
    local lastError
    local result = WaitUntil(function()
        local ok, reply = CallMarket("GetResult", operationId)
        if not ok then
            lastError = tostring(reply)
            return
        end
        if not Flag(reply, "found") then
            lastError = Field(reply, "errorCode")
            return
        end
        lastError = nil
        if Flag(reply, "available") then
            return reply:GetValue("result")
        end
        if logProgress then
            local statusOk, statusReply = CallMarket("GetStatus", operationId)
            local status = statusOk and statusReply:GetValue("status")
            if status then
                local progress = Field(status, "phase") .. ": " .. Field(status, "message")
                if progress ~= lastProgress then
                    Log(progress)
                    lastProgress = progress
                end
            end
        end
    end, timeout)

    if not result then
        Log("No terminal result for order " .. operationId
            .. (lastError and (": " .. lastError) or " before the deadline."))
        return false
    end

    orderSettled = true
    local outcome = Field(result, "outcome")
    local reason = Field(result, "reasonCode")
    Log(string.format("Order %s: %s (%s); confirmed %s items, %s gil; cleanup succeeded: %s.",
        operationId, outcome, reason, Field(result, "confirmedQuantity"),
        Field(result, "confirmedGil"), tostring(Flag(result, "cleanupSucceeded"))), true)
    local message = Field(result, "message")
    if outcome ~= "Completed" and message ~= "" then
        Log(message, true)
    end
    if reason == "InvalidScope" then
        Log(string.format("GatherBuddyReborn could not resolve Search Scope %q.",
            tostring(Config.Get("Search Scope"))), true)
    end
    if outcome == "Uncertain" then
        Log("A submitted stack could not be reconciled. Confirmed totals may exclude it.", true)
    end
    return result
end

local function ReturnHome()
    if not WaitUntil(TravelReady, HANDOFF_TIMEOUT, 1) then
        return false, "Character or Market Board did not become travel-ready."
    end
    if Entity.Player.CurrentWorld == homeWorld then
        return true
    end

    Log("Requesting return to home world ID " .. homeWorld .. ".")
    local ok, accepted = pcall(lifestream.ChangeWorldById, homeWorld)
    if not ok or not accepted then
        return false, "Lifestream did not accept the home-world return: " .. tostring(accepted)
    end
    if not WaitUntil(function()
        return TravelReady() and Entity.Player.CurrentWorld == homeWorld
    end, RETURN_TIMEOUT, 1) then
        return false, "Home-world arrival could not be verified before the deadline."
    end
    Log("Verified arrival on home world ID " .. homeWorld .. ".", true)
    return true
end

local function ReportBlocked(message)
    local player = ReadyCharacter()
    Log(string.format("%s Character=%s, current world=%s, home world=%s, order=%s, request=%s.",
        message, tostring(characterId), player and tostring(player.CurrentWorld) or "unavailable",
        tostring(homeWorld), tostring(operationId), tostring(requestId)), true)
    if ownsSuppression then
        Log("AutoRetainer remains suppressed. Clear suppression after resolving the blocker.", true)
    end
end

-- SND runs OnStop on normal completion, cancellation, and script errors.
function OnStop()
    if startUnconfirmed then
        ReportBlocked("Could not determine whether GatherBuddyReborn accepted the order.")
        return
    end
    if operationId and not orderSettled then
        local ok, reply = CallMarket("Cancel", operationId)
        if not ok or not Flag(reply, "accepted") then
            Log("Cancellation was not confirmed: " .. (ok and Field(reply, "errorCode") or tostring(reply)))
        end
        if not WaitForResult(SETTLEMENT_TIMEOUT, false) then
            ReportBlocked("Market Board settlement could not be verified.")
            return
        end
    end
    if operationId then
        local ok, reason = ReturnHome()
        if not ok then
            ReportBlocked(reason)
            return
        end
    end
    if ownsSuppression then
        local ok, reason = pcall(function()
            autoRetainer.SetSuppressed(false)
            if getSuppressed:InvokeFunc() then
                error("AutoRetainer still reports suppression.")
            end
        end)
        if not ok then
            ReportBlocked("Could not restore AutoRetainer suppression: " .. tostring(reason))
            return
        end
        ownsSuppression = false
        Log("Released AutoRetainer.")
    end
end

local function ReadInteger(raw, minimum, maximum, label)
    local value = tonumber(raw)
    if not value or value % 1 ~= 0 or value < minimum or value > maximum then
        error(string.format("%s must be a whole number from %d to %d; got %q.",
            label, minimum, maximum, tostring(raw)), 0)
    end
    return value
end

local function ReadItems()
    local list = tostring(Config.Get("Restock List") or ""):match("^%s*(.-)%s*$")
    if list == "" then
        local id = ReadInteger(Config.Get("Item ID"), 0, 499999, "Item ID")
        if id == 0 then
            return {}
        end
        local threshold = ReadInteger(Config.Get("Low Stock Threshold"), 1, 999999, "Low Stock Threshold")
        local target = ReadInteger(Config.Get("Restock Target"), 1, 999999, "Restock Target")
        if target < threshold then
            error(string.format("Restock Target (%d) must be at least Low Stock Threshold (%d).",
                target, threshold), 0)
        end
        return { { id = id, threshold = threshold, target = target } }
    end

    local items, seen = {}, {}
    for entry in (list .. ","):gmatch("(.-),") do
        local id, threshold, target = entry:match("^%s*(%d+)%s*:%s*(%d+)%s*:%s*(%d+)%s*$")
        if not id then
            error("Restock List must contain comma-separated itemID:threshold:target entries.", 0)
        end
        id = ReadInteger(id, 1, 499999, "Restock List item ID")
        threshold = ReadInteger(threshold, 1, 999999, "threshold for item " .. id)
        target = ReadInteger(target, 1, 999999, "target for item " .. id)
        if target < threshold then
            error(string.format("Item %d: target (%d) must be at least threshold (%d).",
                id, target, threshold), 0)
        end
        if seen[id] then
            error("Restock List contains duplicate item ID " .. id .. ".", 0)
        end
        seen[id] = true
        items[#items + 1] = { id = id, threshold = threshold, target = target }
    end
    return items
end

local function BuyItem(item, quality, scope, requestCap, budget)
    requestId = Guid.NewGuid():ToString()
    local quantity = item.target - item.count
    local request = string.format(
        '{"version":1,"caller":"SND.MarketBoardRestock","requestId":"%s","itemId":%d,'
            .. '"quantity":%d,"maximumGil":%d,"quality":"%s","scope":%s}',
        requestId, item.id, quantity, requestCap, quality, jsonConvert.SerializeObject(scope))

    Log(string.format("Item %d (%s): %d in stock; requesting %d, %s, scope %s.",
        item.id, quality, item.count, quantity, budget, scope))
    startUnconfirmed = true
    local ok, response = CallMarket("Start", request)
    if not ok then
        -- Reuse the request key if the operation was accepted but we lost the response.
        ok, response = CallMarket("Start", request)
    end
    if not ok then
        Log("Market Board Start call failed: " .. tostring(response))
        return
    end
    if not Flag(response, "accepted") then
        local code = Field(response, "errorCode")
        if code ~= "" then
            startUnconfirmed = false
            Log("Market Board order rejected: " .. code .. " — " .. Field(response, "error"), true)
        end
        return
    end

    local acceptedId = Field(response, "operationId")
    if acceptedId == "" then
        return
    end
    operationId = acceptedId
    orderSettled = false
    startUnconfirmed = false
    Log("Tracking Market Board order " .. operationId .. ".")
    return WaitForResult(PURCHASE_TIMEOUT, true)
end

local itemsOk, items = pcall(ReadItems)
if not itemsOk then
    Log(items .. " Skipping this login.", true)
    return
end
if #items == 0 then
    Log("Set Restock List or Item ID to enable restocking.")
    return
end
local maximumGil = ReadInteger(Config.Get("Maximum Gil"), 0, 999999999, "Maximum Gil")

local characterFilter = tostring(Config.Get("Character Filter") or ""):match("^%s*(.-)%s*$")
local expectedCharacterId
if characterFilter ~= "" then
    local excludeListed = Config.Get("Exclude Listed Characters") == true
    local filterMode = excludeListed and "blocklist" or "allowlist"
    local listedCharacters = {}
    for entry in (characterFilter .. ","):gmatch("(.-),") do
        local name, world = entry:match("^%s*([^@]-[^%s@])%s*@%s*([^@]-[^%s@])%s*$")
        if not name then
            Log("Character Filter must contain comma-separated Name@HomeWorld entries. Skipping this login.", true)
            return
        end
        listedCharacters[CharacterKey(name, world)] = true
    end
    -- The login event can arrive before the character identity is loaded.
    local identity = WaitUntil(ReadCharacterIdentity, LOGIN_TIMEOUT)
    if not identity then
        Log("Could not identify the character before the login deadline. Skipping this login.", true)
        return
    end
    local characterName = identity.name .. "@" .. identity.world
    local isListed = listedCharacters[CharacterKey(identity.name, identity.world)] == true
    if isListed == excludeListed then
        Log("Character Filter (" .. filterMode .. ") skipped " .. characterName .. ".")
        return
    end
    Log("Character Filter (" .. filterMode .. ") allowed " .. characterName .. ".")
    expectedCharacterId = identity.id
else
    Log("Character Filter is blank; all characters are allowed.")
end

local quality = tostring(Config.Get("Quality")):lower()
local scope = SearchScopes[Config.Get("Search Scope")]
if not scope then
    Log("Choose a Search Scope from the dropdown. Skipping this login.", true)
    return
end
if quality ~= "nq" and quality ~= "hq" then
    error("Configure a valid Quality.")
end

local player = WaitUntil(ReadyCharacter, LOGIN_TIMEOUT, 2)
if not player then
    Log("Login did not finish before the deadline.", true)
    return
end
if expectedCharacterId and player.ContentId ~= expectedCharacterId then
    Log("The character changed after matching Character Filter. Skipping this login.", true)
    return
end
characterId = player.ContentId
homeWorld = player.HomeWorld
local countItem = quality == "hq" and Inventory.GetHqItemCount or Inventory.GetItemCount
local shortages = {}
for _, item in ipairs(items) do
    local countOk, count = pcall(countItem, item.id)
    if not countOk or type(count) ~= "number" or count < 0 then
        Log("Could not read inventory for item " .. item.id .. ": " .. tostring(count), true)
        return
    end
    if count < item.threshold then
        item.count = count
        shortages[#shortages + 1] = item
    else
        Log(string.format("Item %d (%s): %d in stock; threshold %d.", item.id, quality, count, item.threshold))
    end
end
if #shortages == 0 then
    Log("No restock needed; AutoRetainer was left alone.")
    return
end

if not IPC.IsInstalled("Lifestream") or not lifestream.ChangeWorldById or not TravelIdle() then
    Log("Lifestream is unavailable or still travelling. Skipping this login.", true)
    return
end
local stringType = Type.GetType("System.String")
if Subscribe(MARKET_IPC .. "Version", { Type.GetType("System.Int32") }):InvokeFunc() ~= 1 then
    error("Unsupported GatherBuddyReborn Market Board IPC version.")
end
market = {}
for _, endpoint in ipairs({ "Start", "GetStatus", "GetResult", "Cancel" }) do
    market[endpoint] = Subscribe(MARKET_IPC .. endpoint, { stringType, stringType })
end
luanet.load_assembly("Newtonsoft.Json")
jsonObject = luanet.import_type("Newtonsoft.Json.Linq.JObject")
jsonConvert = luanet.import_type("Newtonsoft.Json.JsonConvert")

getSuppressed = Subscribe("AutoRetainer.GetSuppressed", { Type.GetType("System.Boolean") })
if not getSuppressed:InvokeFunc() then
    ownsSuppression = true
    autoRetainer.SetSuppressed(true)
    if not getSuppressed:InvokeFunc() then
        error("Could not suppress AutoRetainer.")
    end
    Log("Suppressed AutoRetainer for restock.")
end

if autoRetainer.IsBusy() then
    Log("Aborting AutoRetainer's queued work before restocking.")
    autoRetainer.AbortAllTasks()
    CloseInterruptedRetainerUI()
end

-- The purchase IPC requires a positive uint even without a script-side cap.
local requestCap = maximumGil == 0 and MAX_IPC_GIL or maximumGil
local budget = maximumGil == 0 and "no script gil cap" or string.format("up to %d gil", maximumGil)
for _, item in ipairs(shortages) do
    if not WaitUntil(function() return TravelReady() and not autoRetainer.IsBusy() end, HANDOFF_TIMEOUT, 1) then
        Log("AutoRetainer or the character did not become idle. Ending restock.", true)
        return
    end
    if not getSuppressed:InvokeFunc() then
        Log("AutoRetainer suppression was released before the order. Ending restock.", true)
        return
    end

    local result = BuyItem(item, quality, scope, requestCap, budget)
    if not result or not Flag(result, "cleanupSucceeded") then
        break
    end
    -- An item with no affordable covering plan shouldn't block unrelated items.
    if Field(result, "outcome") ~= "Completed" and Field(result, "reasonCode") ~= "NoCoveringPlan" then
        break
    end
end
