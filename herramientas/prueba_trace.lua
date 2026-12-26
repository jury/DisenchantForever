-- Offline diagnostic tests. Run from repository root with lua5.1 or texlua.
--
-- These tests exercise observation and formatting with simulated WoW APIs.
-- They do not establish that the APIs behave the same way in the live game.
-- The learning stub intentionally fails if diagnostics attempt to add samples.
local here = arg[0]:match("^(.*)/") or "."
local ns = { learn = { Add = function() error("diagnostic must not learn") end } }
-- Minimum UI/event-frame stubs needed to load the real module outside WoW.
-- Track registrations to verify that a disabled observer has no listeners.
local frame = { events = {} }
function frame:SetScript(_, fn) self.handler = fn end
function frame:RegisterEvent(event) self.events[event] = true end
function frame:RegisterUnitEvent(event, unit) assert(unit == "player"); self.events[event] = true end
function frame:UnregisterAllEvents() self.events = {} end
function CreateFrame() return frame end
SlashCmdList = {}
DEFAULT_CHAT_FRAME = { AddMessage = function() end }
-- Controlled clock and build metadata make the event sequence repeatable.
local time = 0
function GetTime() return time end
function GetBuildInfo() return "1.60.1", "71619", "", 16001 end
assert(loadfile(here .. "/../DisenchantForever/Trace.lua"))("DisenchantForever", ns)
local checks = 0
local function check(value, label) checks = checks + 1; assert(value, label) end
local function has(s, part) return s:find(part, 1, true) ~= nil end
-- Both instances intentionally share an item ID and exact hyperlink. Only
-- their GUID distinguishes them, reproducing the suspected mailbox bug.
local function gear(slot) return { id=123, link="private-item-link", level=56, quality=2, class=4, bag=0, slot=slot } end
local function snap(items) return { items=items, total=1 } end
local state = snap({["raw-guid-A"]=gear(1)})
local loot = { slots=1, sourceAPI=true, entries={{slot=1,id=16204,quantity=3,sourceCount=1,sources={{guid="raw-guid-A",quantity=3}}}} }
local env = { Now=GetTime, Snapshot=function() return state end, Loot=function() return loot end,
    Buff=function() return true end, Build=function() return "test" end,
    GUIDAPI=function() return true end, SourceAPI=function() return true end }
-- Lifecycle and primary regression scenario: external DE cast, replacement
-- in the same slot before the bag notification, then loot for the old GUID.
local trace = ns.trace.New(env)
trace.Event("BAG_UPDATE_DELAYED")
check(trace.Export()==nil, "no trace before start")
check(trace.Start(), "start")
check(not trace.Start(), "double start")
trace.Event("UNIT_SPELLCAST_START","player","raw-cast",999)
trace.Event("UNIT_SPELLCAST_START","player","raw-cast",13262)
state = snap({["raw-guid-B"]=gear(1)})
time = 1
trace.Event("BAG_UPDATE",0)
trace.Event("BAG_UPDATE_DELAYED")
trace.Event("UNIT_SPELLCAST_SUCCEEDED","player","raw-cast",13262)
trace.Event("LOOT_READY")
trace.Event("LOOT_OPENED")
trace.Event("LOOT_CLOSED")
-- Moving the replacement later must not look like another consumed item.
state = snap({["raw-guid-B"]=gear(2)})
trace.Event("BAG_UPDATE_DELAYED")
check(trace.Stop(), "stop")
-- Verify identity, correlation, cast filtering, privacy and immutability
-- after Stop. These assertions validate diagnostic output, not learner totals.
local out = trace.Export()
check(has(out,"INITIAL_ITEM I1/L1"),"initial identity")
check(has(out,"BAG_DIFF - I1/L1"),"old item disappeared despite equal count")
check(has(out,"BAG_DIFF + I2/L1"),"same link replacement has distinct GUID")
check(has(out,"LOOT_SOURCE I1/L1") and has(out,"beforeCast=yes"),"source matches original item")
check(has(out,"BAG_DIFF move I2/L1") and has(out,"-> 0:2"),"move is not a deletion")
check(has(out,"UNIT_SPELLCAST_START=1"),"non-DE cast ignored")
check(not has(out,"raw-guid") and not has(out,"raw-cast") and not has(out,"private-item-link"),"private IDs not exported")
trace.Event("BAG_UPDATE_DELAYED")
check(trace.Export()==out,"stop is passive")
check(has(out,"errors=0"),"no errors")
-- Force truncation with a tiny limit; summary must disclose omitted lines.
local tiny = ns.trace.New(env,2)
tiny.Start(); tiny.Event("BAG_UPDATE_DELAYED"); tiny.Stop()
check(has(tiny.Status(),"lines=2") and not has(tiny.Status(),"omitted=0"),"bounded trace")
-- Exercise the real API adapter separately from the injected trace core.
-- Mock one missing GUID to ensure incomplete snapshots are visible.
local adapter=ns.trace.clientEnv
C_Container = { GetContainerNumSlots=function(bag) return bag==0 and 2 or 0 end,
  GetContainerItemInfo=function(_,slot) return {itemID=123,quality=2,hyperlink="private-item-link"} end }
C_Item = { GetItemInfoInstant=function() return nil,nil,nil,nil,nil,4 end,
 GetItemGUID=function(loc) return loc.slot==1 and "raw-guid-A" or nil end,
 GetDetailedItemLevelInfo=function() return 56 end }
ItemLocation = { CreateFromBagAndSlot=function(_,bag,slot) return {bag=bag,slot=slot} end }
local s=adapter.Snapshot()
check(s.total==2 and s.missing==1 and s.items["raw-guid-A"].level==56,"adapter GUID and missing GUID")
-- Mock a loot slot with multiple source contributions and a nil GUID
-- between valid pairs; the variable-return parser must retain later pairs.
GetNumLootItems=function() return 1 end
GetLootSlotLink=function() return "|Hitem:16204:0|h[Dust]|h" end
GetLootSlotInfo=function() return nil,nil,3 end
GetLootSourceInfo=function() return "raw-guid-A",2,nil,1,"raw-guid-B",0 end
local l=adapter.Loot()
check(l.entries[1].id==16204 and l.entries[1].quantity==3,"material parsing")
check(l.entries[1].sourceCount==3 and l.entries[1].sources[3].guid=="raw-guid-B","preserves source pairs across nil")
-- API absence should be observable without substituting made-up identities.
GetLootSourceInfo=nil; C_Item.GetItemGUID=nil
check(not adapter.SourceAPI() and not adapter.GUIDAPI(),"missing API detection")
check(adapter.Snapshot().missing==2 and adapter.Loot().entries[1].sourceCount==0,"adapter survives unavailable APIs")
-- Finally exercise the actual slash command's listener lifecycle. Export
-- rendering is intentionally not exercised by these minimal frame stubs.
local slash=SlashCmdList.DISENCHANTFOREVERTRACE
check(next(frame.events)==nil,"disabled at load")
slash("start")
check(frame.events.LOOT_OPENED and frame.events.UNIT_SPELLCAST_START,"register on start")
slash("stop")
check(next(frame.events)==nil,"unregister on stop")
print("PASS: "..checks.." diagnostic checks")
