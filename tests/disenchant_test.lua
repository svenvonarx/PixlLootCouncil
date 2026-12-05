-- Run from the addon folder: luajit tests/disenchant_test.lua
--
-- The real Loot/Trade.lua: the one-click Disenchant button only ever names the raid's own copy of an
-- item. A master looter with the same wand equipped, and another in the bags, lost his own.
local out = print
local printed = {}
_G.print = function(text) printed[#printed + 1] = tostring(text) end
_G.wipe = function(t) for k in pairs(t) do t[k] = nil end return t end
_G.LibStub = function() return { GetLocale = function() return setmetatable({}, { __index = function(_, k) return k end }) end } end
_G.NUM_BAG_SLOTS = 4
_G.MAX_TRADE_ITEMS = 7
_G.C_Spell = { GetSpellName = function() return "Disenchant" end }
local ME = "guid-me"
_G.UnitGUID = function() return ME end
local inCombat = false
_G.InCombatLockdown = function() return inCombat end

-- The bags: bags[bag][slot] = { id, guid, status }.
local bags = {}
_G.C_Container = {
	GetContainerNumSlots = function() return 16 end,
	GetContainerItemID = function(bag, slot) return bags[bag] and bags[bag][slot] and bags[bag][slot].id end,
	PickupContainerItem = function() end,
}
local equipped = {}
_G.GetInventoryItemID = function(_, slot) return equipped[slot] end

local events, onEnable = {}, {}
local PLC = { Loot = {}, Events = { RegisterHandler = function(_, event, fn) events[event] = fn end } }
function PLC:RegisterOnEnable(fn) onEnable[#onEnable + 1] = fn end
local bagWatcher
function PLC:RegisterBucketEvent(_, _, fn) bagWatcher = fn end
function PLC:ScheduleTimer() end
local traded = {}
PLC.Session = { items = {}, preview = false, IsOwner = function() return true end,
	MarkItemTraded = function(_, idx) traded[#traded + 1] = idx end }
PLC.Loot.BagTracker = {
	FindByGUID = function(_, guid)
		for bag, slots in pairs(bags) do
			for slot, entry in pairs(slots) do
				if entry.guid == guid then return bag, slot end
			end
		end
	end,
	GetTradeStatus = function(_, bag, slot) return bags[bag][slot].status end,
}
assert(loadfile("Loot/Trade.lua"))("PixlLootCouncil", PLC)
for _, fn in ipairs(onEnable) do fn() end
local Trade = PLC.Loot.Trade

local passed, failed = 0, 0
local function check(id, ok, detail)
	if ok then passed = passed + 1 else failed = failed + 1 end
	out(string.format("%-4s %-5s %s", id, ok and "pass" or "FAIL", detail or ""))
end
local function newButton()
	local button = { attributes = {}, hooks = {} }
	function button:SetAttribute(name, value) self.attributes[name] = value end
	function button:HookScript(name, fn) self.hooks[name] = fn end
	return button
end
local function macro(button) return button.attributes.macrotext end

-- The wand ---------------------------------------------------------------------------------------------------
-- Not unique: one equipped, his own in the bags, and the raid's copy to disenchant.
local WAND = 30000
equipped[18] = WAND
bags = {
	[0] = { [3] = { id = WAND, guid = "OWN", status = "bound" } },
	[1] = { [2] = { id = WAND, guid = "RAID", status = "timer" } },
}
PLC.Session.items = { [1] = { idx = 1, itemString = "item:" .. WAND, link = "[Wand]", itemGUID = "RAID", awarded = ME, awardReason = "disenchant" } }
local button = newButton()
Trade:ConfigureDisenchantButton(button, 1)
check("D1", macro(button) == "/cast Disenchant\n/use 1 2", "the button names the bag slot of the raid's copy: " .. tostring(macro(button)):gsub("\n", " | "))
check("D2", not macro(button):find("item:", 1, true), "never the item by its ID, which would take the equipped one first")

bags[1][2], bags[2] = nil, { [5] = { id = WAND, guid = "RAID", status = "timer" } } -- moved in the bags
button.hooks.PreClick(button)
check("D3", macro(button) == "/cast Disenchant\n/use 2 5", "moved a moment before the click, it's found again as the button is pressed")

bags[2][5] = nil -- the raid's copy is gone; his own two are still there
button.hooks.PreClick(button)
button.hooks.PostClick(button)
check("D4", macro(button) == "" and printed[#printed]:find("TRADE_DISENCHANT_UNSURE", 1, true) ~= nil,
	"with the raid's copy gone the button does nothing, and says so, whatever else he owns")
bagWatcher()
check("D5", traded[1] == 1, "and the row counts as done, though the same item is still equipped and in the bags")

-- No tracked copy (it joined a stack, or was added by hand) ------------------------------------------------------
PLC.Session.items[1].itemGUID = nil
bags = { [0] = { [3] = { id = WAND, guid = "OWN", status = "bound" } }, [1] = { [2] = { id = WAND, guid = "X", status = "timer" } } }
Trade:ConfigureDisenchantButton(button, 1)
check("U1", macro(button) == "/cast Disenchant\n/use 1 2", "without a tracked copy, the one that can still be traded is the raid's: his own is soulbound")
bags[1][7] = { id = WAND, guid = "Y", status = "free" }
Trade:ConfigureDisenchantButton(button, 1)
check("U2", macro(button) == "", "two it could be: it doesn't guess")
bags[1][7], bags[1][2] = nil, nil
Trade:ConfigureDisenchantButton(button, 1)
check("U3", macro(button) == "", "only his own soulbound copy left: nothing")

-- Combat, and previews ------------------------------------------------------------------------------------------
PLC.Session.items[1].itemGUID = "RAID"
bags = { [1] = { [2] = { id = WAND, guid = "RAID", status = "timer" } } }
Trade:ConfigureDisenchantButton(button, 1)
events.PLAYER_REGEN_DISABLED()
check("C1", macro(button) == "", "as combat starts every button is emptied: a slot named before can't be used on what's there later")
inCombat = true
Trade:ConfigureDisenchantButton(button, 1)
button.hooks.PreClick(button)
check("C2", macro(button) == "", "and stays empty through the fight")
inCombat = false
Trade:ConfigureDisenchantButton(button, 1)
check("C3", macro(button) == "/cast Disenchant\n/use 1 2", "after it, the button works again")
PLC.Session.preview = true
Trade:ConfigureDisenchantButton(button, 1)
check("C4", macro(button) == "", "a preview never disenchants anything")

out(string.format("\n%d passed, %d failed", passed, failed))
os.exit(failed == 0 and 0 or 1)
