--[=====[
 [[SND Metadata]]
description: Open the context menu for the first matching stack and optionally select a native option.
configs:
  Item ID:
    description: Base item ID to find in your bags.
    default: 0
    min: 0
    max: 999999
  Context Option:
    description: Exact in-game label of a native menu option. Leave blank to only open the menu.
    default: ""
[[End Metadata]]
--]=====]

local ITEM_ID = tonumber(Config.Get("Item ID"))
local option = (Config.Get("Context Option") or ""):match("^%s*(.-)%s*$")
if not ITEM_ID or ITEM_ID <= 0 then
    yield("/echo [Item Context] Set Item ID in this macro's SND config.")
    return
end

luanet.load_assembly("FFXIVClientStructs")
luanet.load_assembly("System.Private.CoreLib")

local importType = luanet.import_type
local agentNamespace = "FFXIVClientStructs.FFXIV.Client.UI.Agent."
local InventoryType = importType("FFXIVClientStructs.FFXIV.Client.Game.InventoryType")
local Agent = luanet.ctype(importType(agentNamespace .. "AgentInventoryContext"))
local AgentId = luanet.ctype(importType(agentNamespace .. "AgentId"))
local DynamicMethod = importType("System.Reflection.Emit.DynamicMethod")
local Op = importType("System.Reflection.Emit.OpCodes")
local gui = importType("ECommons.DalamudServices.Svc").GameGui

local function getAgent(name)
    return gui:GetAgentById(AgentId:GetField(name):GetRawConstantValue())
end

local inventoryAgent = getAgent("Inventory")
local ownerId = inventoryAgent.AddonId
assert(ownerId ~= 0 and inventoryAgent.Addon.IsVisible, "Open your main inventory.")
local contextAgent = getAgent("InventoryContext")
assert(not contextAgent.IsNull, "The inventory context menu agent is unavailable.")
assert(not contextAgent.Addon.IsVisible, "Close the existing inventory context menu first.")

local function findStack()
    for bag = 0, 3 do
        local container = luanet.enum(InventoryType, bag)
        for slot = 0, Inventory.GetInventoryContainer(container).Count - 1 do
            local item = Inventory.GetInventoryItemBySlot(container, slot)
            if item and item.Count > 0 and item.BaseItemId == ITEM_ID then
                return bag, slot
            end
        end
    end
end

local bag, slot = findStack()
assert(bag ~= nil, ("Item %d not found in your bags."):format(ITEM_ID))

-- Bridge the boxed IntPtr to the native instance call.
local parameterTypes = luanet.make_array(importType("System.Type"), {
    luanet.ctype(importType("System.IntPtr")),
})
local open = DynamicMethod("OpenBagItemContextMenu", nil, parameterTypes)
local il = open:GetILGenerator()
local emitInt = luanet.get_method_bysig(il, "Emit", "System.Reflection.Emit.OpCode", "System.Int32")

il:Emit(Op.Ldarg_0)
emitInt(Op.Ldc_I4, bag)
emitInt(Op.Ldc_I4, slot)
il:Emit(Op.Ldc_I4_0)
emitInt(Op.Ldc_I4, ownerId)
il:Emit(Op.Call, Agent:GetMethod("OpenForItemSlot"))
il:Emit(Op.Ret)
open:Invoke(nil, luanet.make_array(importType("System.Object"), { contextAgent.Address }))

if option == "" then
    return
end

-- Resolve and select on the same framework tick as the open request.
local addon = contextAgent.Addon
if not addon.IsVisible or not addon.IsReady or addon.Name ~= "ContextMenu" then
    yield("/echo [Item Context] The inventory context menu was not ready for selection.")
    return
end

local ContextMenu = importType("ECommons.UIHelpers.AddonMasterImplementations.AddonMaster+ContextMenu")
local newMenu = luanet.get_constructor_bysig(ContextMenu, "System.IntPtr")
local menu = newMenu(addon.Address)
local entries = menu.Entries
local match
for index = 0, entries.Length - 1 do
    local entry = entries:GetValue(index)
    if entry.IsNativeEntry and entry.Text:match("^%s*(.-)%s*$") == option then
        if match then
            yield("/echo [Item Context] More than one native option matches that label.")
            return
        end
        match = entry
    end
end

-- ECommons fires ContextMenu (0, entry index, 0) only for an enabled native entry.
if not match or match.Index >= menu.ListItems.Count or not match:Select() then
    yield("/echo [Item Context] No enabled native option matched Context Option.")
end
