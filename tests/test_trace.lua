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


-- Phase 2A: reproduce the ordering observed in the actual Forever trace:
-- success, new cast start, repeated interruption, then previous cast loot.
-- A single GUID can yield several material slots, and repeated loot events
-- must never multiply the outcome. The original learner remains untouched.
local function namedGear(slot)
    return { id=123, name='Armor, "of the Bear"', link="private-item-link",
        required=53, level=58, quality=2, class=4, subclass=3, bag=0, slot=slot }
end
local function slot(n,id,name,qty,guid)
    return {slot=n,id=id,name=name,quantity=qty,sourceCount=1,sources={{guid=guid,quantity=qty}}}
end
local function spell(t,event,guid) t.Event("UNIT_SPELLCAST_"..event,"player",guid,13262) end
local function remove(t,newItems)
    state=snap(newItems); t.Event("BAG_UPDATE_DELAYED")
end
local function materialReport(t,id,quantity)
    return has(t.Summary(),"MATERIAL id="..id) and has(t.Summary(),"observed="..quantity.." confirmed="..quantity)
end
local function countRows(text)
    local n=0
    for _ in text:gmatch("[^\n]+") do n=n+1 end
    return n
end
time=100; state=snap({A=namedGear(1)})
local learned=326
env.Learned=function() return learned,320 end
local run=ns.trace.New(env)
run.Start()
spell(run,"START","ok"); time=time+3; spell(run,"SUCCEEDED","ok")
spell(run,"SUCCEEDED","ok") -- duplicate success notification
spell(run,"START","interrupted"); spell(run,"INTERRUPTED","interrupted"); spell(run,"INTERRUPTED","interrupted")
loot={slots=2,sourceAPI=true,entries={slot(1,16204,"Illusion Dust",3,"A"),slot(2,16203,"Greater Eternal Essence",1,"A")}}
run.Event("LOOT_READY"); run.Event("LOOT_OPENED")
-- Autoloot can shrink the second snapshot; do not count it twice.
loot={slots=1,sourceAPI=true,entries={slot(2,16203,"Greater Eternal Essence",1,"A")}}
run.Event("LOOT_OPENED"); run.Event("LOOT_CLOSED"); run.Event("LOOT_CLOSED")
remove(run,{B=namedGear(1)}); learned=327; run.Stop()
local summary,results=run.Summary(),run.Results()
check(has(summary,"unique_successful_casts=1 unique_loot_sources=1 removed_items=1 matched_casts=1"),"unique cast despite duplicate and interrupted start")
check(has(summary,"confirmed=1 ambiguous=0 incomplete=0"),"one confirmed item")
check(materialReport(run,16203,1) and materialReport(run,16204,3),"multi-material dedup totals")
check(has(summary,"legacy_learned_delta=1") and has(summary,"legacy_salvager_delta=0"),"read-only learner delta")
check(has(summary,"REQUIRED_LEVEL 51-55 confirmed=1"),"required level band")
check(countRows(results)==3,"one CSV row per material plus header")
check(has(results,'"Armor, ""of the Bear"""') and has(results,'"53","58"'),"quoted name and both level types")
check(has(results,'"C1"') and not has(results,'"C2"'),"loot assigned to successful not interrupted cast")
check(has(results,'"Illusion Dust","3","loot_source_guid","confirmed"'),"material ID and quantity in CSV")
check(has(results,'"true","true","3.000","true"'),"metadata, removal, cast time and loot buff recorded")
check(not has(results,"private-item-link"),"CSV does not leak item links")
local frozen=run.Results(); learned=400; check(run.Results()==frozen and has(run.Summary(),"legacy_learned_delta=1"),"stop freezes report")

-- Loot can appear before SUCCEEDED in other client ordering. Match only if
-- the cast had already started and the success arrives within the tolerance.
time=200; state=snap({A=namedGear(1)})
local early=ns.trace.New(env); early.Start(); spell(early,"START","early")
time=203; loot={slots=1,sourceAPI=true,entries={slot(1,16204,"Illusion Dust",1,"A")}}
early.Event("LOOT_READY"); time=203.1; spell(early,"SUCCEEDED","early")
early.Event("LOOT_CLOSED"); remove(early,{}); early.Stop()
check(has(early.Summary(),"confirmed=1"),"loot before success")

-- If evidence conflicts, preserve observations but mark them ambiguous. If
-- a source is missing or its contribution cannot sum to the slot total,
-- do not attribute the missing quantity to a known item.
time=300; state=snap({A=namedGear(1)})
local conflict=ns.trace.New(env); conflict.Start(); spell(conflict,"START","one")
time=303; spell(conflict,"SUCCEEDED","one")
loot={slots=1,sourceAPI=true,entries={slot(1,16204,"Illusion Dust",3,"A")}}
conflict.Event("LOOT_READY")
loot={slots=1,sourceAPI=true,entries={slot(1,16203,"Greater Eternal Essence",1,"A")}}
conflict.Event("LOOT_OPENED"); conflict.Event("LOOT_CLOSED"); remove(conflict,{}); conflict.Stop()
check(has(conflict.Summary(),"confirmed=0 ambiguous=1"),"incomparable observations are ambiguous")
time=400; state=snap({A=namedGear(1)})
local missing=ns.trace.New(env); missing.Start(); spell(missing,"START","one")
time=403; spell(missing,"SUCCEEDED","one")
loot={slots=1,sourceAPI=true,entries={{slot=1,id=16204,name="Illusion Dust",quantity=3,
    sources={{guid="A",quantity=1},{quantity=2}}}}}
missing.Event("LOOT_READY"); missing.Event("LOOT_CLOSED"); remove(missing,{}); missing.Stop()
check(has(missing.Summary(),"confirmed=0 ambiguous=1") and has(missing.Summary(),"unresolved_slot_observations=1"),"incomplete source quantities rejected")
check(has(missing.Summary(),"observed=1 confirmed=0"),"unattributed quantity never invented")

-- Two successes could both have targeted the same item; do not guess.
time=500; state=snap({A=namedGear(1)})
local ambiguous=ns.trace.New(env); ambiguous.Start()
spell(ambiguous,"START","first"); time=503; spell(ambiguous,"SUCCEEDED","first")
spell(ambiguous,"START","second"); time=506; spell(ambiguous,"SUCCEEDED","second")
loot={slots=1,sourceAPI=true,entries={slot(1,16204,"Illusion Dust",2,"A")}}
ambiguous.Event("LOOT_READY"); ambiguous.Event("LOOT_CLOSED"); remove(ambiguous,{}); ambiguous.Stop()
check(has(ambiguous.Summary(),"confirmed=0 ambiguous=1") and has(ambiguous.Summary(),"unmatched_casts=2"),"ambiguous cast attribution not guessed")
check(has(ambiguous.Results(),"non-unique successful cast"),"explicit ambiguity reason")

-- Unbuffed results must retain false (not blank); unknown buff must not
-- masquerade as an unbuffed result. Incomplete metadata remains explicit.
time=600; state=snap({A=gear(1)})
env.Buff=function() return false end
local unbuffed=ns.trace.New(env); unbuffed.Start(); spell(unbuffed,"START","one")
time=603; spell(unbuffed,"SUCCEEDED","one")
loot={slots=1,sourceAPI=true,entries={slot(1,16204,"Illusion Dust",2,"A")}}
unbuffed.Event("LOOT_READY"); unbuffed.Event("LOOT_CLOSED"); remove(unbuffed,{}); unbuffed.Stop()
check(has(unbuffed.Summary(),"confirmed=1") and has(unbuffed.Summary(),"loot_sources_missing_metadata=1"),"incomplete metadata reported separately")
check(has(unbuffed.Results(),'"3.000","false","16204"'),"false buff survives CSV serialization")

-- Full-length synthetic run: 265 identical links, same-slot replacements,
-- double loot events and periodic interrupted casts. Generate over 7,000
-- raw lines and verify the expanded cap and exact material reconciliation.
time=1000; env.Buff=function() return true end
state=snap({["item1"]=namedGear(1)})
local long=ns.trace.New(env); long.Start()
for i=1,265 do
    local guid="item"..i
    spell(long,"START","cast"..i)
    for j=1,20 do long.Event("BAG_UPDATE",0) end
    time=time+3
    spell(long,"SUCCEEDED","cast"..i)
    if i%4==0 then spell(long,"START","cancel"..i); spell(long,"INTERRUPTED","cancel"..i) end
    loot={slots=1,sourceAPI=true,entries={slot(1,16204,"Illusion Dust",2,guid)}}
    long.Event("LOOT_READY"); long.Event("LOOT_OPENED"); long.Event("LOOT_CLOSED")
    remove(long,i<265 and {["item"..(i+1)]=namedGear(1)} or {})
    time=time+0.2
end
long.Stop()
check(has(long.Summary(),"unique_successful_casts=265 unique_loot_sources=265 removed_items=265 matched_casts=265"),"full run reconciles 265 GUIDs and casts")
check(has(long.Summary(),"confirmed=265 ambiguous=0 incomplete=0 unmatched_removed=0 unmatched_casts=0"),"all simulated items confirmed")
check(has(long.Summary(),"omitted=0") and tonumber(long.Status():match("lines=(%d+)"))>7000,"full raw trace fits cap")
check(materialReport(long,16204,530) and countRows(long.Results())==266,"full run exact material and row totals")
check(has(long.Summary(),"REQUIRED_LEVEL 51-55 confirmed=265"),"full run band totals")

-- Verify names and required levels from the client adapter; hyperlink name
-- takes precedence over the base item name so a random suffix survives.
C_Item.GetItemGUID=function(loc) return "item-"..loc.slot end
C_Item.GetItemInfoInstant=function() return nil,nil,nil,nil,nil,4,3 end
C_Item.GetItemInfo=function() return "Base Name",nil,2,57,53 end
C_Container.GetContainerItemInfo=function() return {itemID=123,quality=2,hyperlink="|Hitem:123|h[Armor of the Bear]|h"} end
adapter.Reset()
local full=adapter.Snapshot().items["item-1"]
check(full.name=="Armor of the Bear" and full.required==53 and full.level==56 and full.subclass==3,"adapter preserves exact name and levels")
check(adapter.Loot().entries[1].name=="Dust","material name from link when slot name unavailable")
print("PASS: "..checks.." diagnostic checks")
