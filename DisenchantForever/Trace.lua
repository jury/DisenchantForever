-- Optional diagnostic-only observer for WoW Forever's disenchant events.
--
-- Purpose: determine how the live client reports a disenchant when an addon
-- such as Disenchanting Suite immediately refills the emptied bag slot with
-- an identical item. Item counts alone can conceal this replacement.
--
-- Keep this module independent of the production learner: observations are
-- evidence for a future implementation, not accepted disenchant samples.
-- No calls to Learn.Add, secure actions, mail functions, or saved variables.
--
-- Architecture:
--   1. Trace.New: session state, event correlation, and export formatting.
--   2. Client adapter: read-only access to bag, loot, aura, and build APIs.
--   3. Event frame and slash command: opt-in lifecycle and copyable output.
local _, ns = ...
local Trace = {}
ns.trace = Trace

-- Limit the size of the temporary export. The two spell IDs distinguish
-- disenchant casts and the Arcane Salvager aura from unrelated activity.
local MAX_LINES = 2000
local DE_SPELL = 13262
local SALVAGER = 1283701
-- Some client API values may be restricted ("secret"). Check accessibility
-- before inspecting, comparing, or converting them; this is defensive until
-- the behavior of each API is confirmed in the live Forever client.
local function readable(value)
    return not (issecretvalue and issecretvalue(value))
end
local function str(value)
    if not readable(value) then return "secret" end
    local t = type(value)
    if t == "nil" then return "nil" end
    if t == "string" or t == "number" or t == "boolean" then return tostring(value) end
    return t
end
local function usableGUID(guid)
    return readable(guid) and type(guid) == "string" and guid ~= ""
end

-- A bounded, session-local trace. The environment is injectable for tests.
function Trace.New(env, limit)
    local T = { active = false }
    local maximum = limit or MAX_LINES
    local lines, aliases, linkAliases, castAliases, serial, linkSerial, castSerial
    local previous, context, started, omitted, errors, counts
    -- Use three independent alias namespaces to preserve relationships without
    -- exposing raw identifiers: I = item instance GUID, L = exact item link,
    -- C = cast GUID. Two identical items should share L but have distinct I.
    -- Alias assignments last only for this recording, not across sessions.
    local function alias(map, key, prefix)
        if not usableGUID(key) then return str(key) end
        if not map[key] then
            if prefix == "I" then serial = serial + 1; map[key] = prefix .. serial
            elseif prefix == "L" then linkSerial = linkSerial + 1; map[key] = prefix .. linkSerial
            else castSerial = castSerial + 1; map[key] = prefix .. castSerial end
        end
        return map[key]
    end
    local function ident(guid) return alias(aliases, guid, "I") end
    -- Include the metadata and location needed to identify the item level band
    -- and distinguish a slot move from a replacement in the trace.
    local function desc(guid, item)
        return string.format("%s/%s/id=%s/ilvl=%s/q=%s/class=%s@%s:%s",
            ident(guid), alias(linkAliases, item.link, "L"), str(item.id), str(item.level),
            str(item.quality), str(item.class), str(item.bag), str(item.slot))
    end
    -- Timestamp relative to Start so event ordering can be examined without
    -- exposing wall-clock time. Keep counting discarded lines after the cap
    -- is reached so a truncated export cannot be mistaken for a complete one.
    local function emit(event, detail)
        if #lines >= maximum then omitted = omitted + 1; return end
        lines[#lines + 1] = string.format("%.3f %s %s", env.Now() - started, event, detail or "")
    end
    local function bump(key) counts[key] = (counts[key] or 0) + 1 end
    -- Compare consecutive snapshots by instance GUID, never by item counts
    -- or bag slot alone. The pre-cast snapshot is also retained separately
    -- in context, so later bag updates cannot erase the original identity.
    local function snapshot(label)
        local now = env.Snapshot()
        if not now or not now.items then
            emit(label, "snapshot unavailable")
            return nil
        end
        emit(label, ("gear=%d missingGUID=%d duplicateGUID=%d unknown=%d"):format(
            now.total or 0, now.missing or 0, now.duplicates or 0, now.unknown or 0))
        -- An absent GUID is a disappearance, not proof of disenchanting;
        -- a retained GUID in a new location is a move. An identical link with
        -- a newly appearing GUID is precisely the mailbox-refill case we need
        -- to investigate.
        if previous then
            local changes = {}
            for guid, item in pairs(previous.items) do
                local after = now.items[guid]
                if not after then changes[#changes + 1] = "- " .. desc(guid, item)
                elseif after.bag ~= item.bag or after.slot ~= item.slot then
                    changes[#changes + 1] = "move " .. desc(guid, item) .. " -> " .. after.bag .. ":" .. after.slot
                end
            end
            for guid, item in pairs(now.items) do
                if not previous.items[guid] then changes[#changes + 1] = "+ " .. desc(guid, item) end
            end
            table.sort(changes)
            for _, change in ipairs(changes) do emit("BAG_DIFF", change) end
        else
            -- Establish a baseline including aliases even for gear that never
            -- moves. This lets us match a later loot source to an earlier item.
            local initial = {}
            for guid, item in pairs(now.items) do initial[#initial + 1] = desc(guid, item) end
            table.sort(initial)
            for _, item in ipairs(initial) do emit("INITIAL_ITEM", item) end
        end
        previous = now
        return now
    end
    -- The 20-second context window is a diagnostic heuristic, not a statement
    -- that any loot in that window belongs to this cast. Record all returned
    -- sources and show whether each matches a pre-cast inventory GUID.
    -- LOOT_READY and LOOT_OPENED may both describe the same loot; deliberately
    -- report both observations instead of deduplicating or learning from them.
    local function inspectLoot(event)
        if not context or env.Now() - context.time > 20 then return end
        local loot = env.Loot()
        emit(event, "cast=" .. context.id .. " slots=" .. str(loot.slots) ..
            " sourceAPI=" .. str(loot.sourceAPI))
        for _, slot in ipairs(loot.entries or {}) do
            emit("LOOT_SLOT", "slot=" .. str(slot.slot) .. " material=" .. str(slot.id) ..
                " qty=" .. str(slot.quantity) .. " sources=" .. str(slot.sourceCount))
            for _, source in ipairs(slot.sources or {}) do
                local guid = source.guid
                local before = usableGUID(guid) and context.before and context.before.items[guid]
                local known = before and desc(guid, before) or ident(guid)
                emit("LOOT_SOURCE", known .. " qty=" .. str(source.quantity) ..
                    " beforeCast=" .. (before and "yes" or "no"))
            end
        end
    end
    -- Start a clean session, resetting aliases, timestamps and counters.
    -- Capture the client/API capabilities before collecting any cast events.
    function T.Start()
        if T.active then return false end
        lines, aliases, linkAliases, castAliases = {}, {}, {}, {}
        serial, linkSerial, castSerial = 0, 0, 0
        previous, context, omitted, errors, counts = nil, nil, 0, 0, {}
        started = env.Now()
        T.active = true
        emit("TRACE_START", env.Build() .. " guidAPI=" .. str(env.GUIDAPI()) ..
            " lootSourceAPI=" .. str(env.SourceAPI()) .. " salvager=" .. str(env.Buff()))
        snapshot("INITIAL_BAGS")
        return true
    end
    -- Take one final snapshot before freezing the recording. Leave the
    -- in-memory export available until the next Start or UI reload.
    function T.Stop()
        if not T.active then return false end
        snapshot("FINAL_BAGS")
        emit("TRACE_STOP", "salvager=" .. str(env.Buff()))
        T.active = false
        return true
    end
    -- Map external client notifications to observations; this does not require
    -- our addon to initiate a cast. The event frame below filters unit spell
    -- events to the player. No event here triggers an in-game action.
    function T.Event(event, a, b, c)
        if not T.active then return end
        -- Raw bag notifications show timing; delayed updates trigger a scan
        -- of all carried bags. Avoid a full scan for every raw notification.
        if event == "BAG_UPDATE" then
            if context and env.Now() - context.time <= 20 then
                bump(event); emit(event, "bag=" .. str(a))
            end
        elseif event == "BAG_UPDATE_DELAYED" then
            bump(event); snapshot(event)
        elseif event == "LOOT_READY" or event == "LOOT_OPENED" then
            if context and env.Now() - context.time <= 20 then
                bump(event); inspectLoot(event)
            end
        elseif event == "LOOT_CLOSED" then
            if context and env.Now() - context.time <= 20 then
                bump(event); emit(event, "cast=" .. context.id)
            end
        elseif event == "UNIT_SPELLCAST_START" or event == "UNIT_SPELLCAST_SUCCEEDED"
            or event == "UNIT_SPELLCAST_FAILED" or event == "UNIT_SPELLCAST_INTERRUPTED" then
            if not readable(c) or not readable(b) or c ~= DE_SPELL then return end
            bump(event)
            local id = alias(castAliases, b, "C")
            -- Start anchors the comparison to the original inventory state.
            -- Later matching spell events refresh the observation window.
            -- A new cast replaces the diagnostic context; overlapping casts
            -- and event timing still need live-client validation.
            if event == "UNIT_SPELLCAST_START" then
                local before = snapshot("CAST_BAGS")
                context = { id = id, time = env.Now(), before = before }
            elseif context and context.id == id then
                context.time = env.Now()
            end
            emit(event, "cast=" .. id .. " salvager=" .. str(env.Buff()))
        end
    end
    -- Record capture failures without dumping API values or error messages.
    -- Errors and omissions make the trace incomplete, not negative evidence.
    function T.Error(event)
        errors = (errors or 0) + 1
        if T.active then emit("TRACE_ERROR", event) end
    end
    -- Summarize counts independently of the bounded line buffer. This makes
    -- it possible to detect truncation and compare notifications with known
    -- cast counts. Event counts are not counts of learned disenchant results.
    function T.Status()
        if not lines then return "No trace yet." end
        local summary = {}
        for event, count in pairs(counts) do summary[#summary + 1] = event .. "=" .. count end
        table.sort(summary)
        return ("active=%s lines=%d omitted=%d errors=%d %s"):format(
            str(T.active), #lines, omitted, errors, table.concat(summary, " "))
    end
    -- Version the plain-text format so future readers can distinguish changes
    -- to field names or structure. Export includes the final quality summary.
    function T.Export()
        if not lines then return nil end
        return "DFTRACE 1\n" .. table.concat(lines, "\n") .. "\nSUMMARY " .. T.Status()
    end
    return T
end

-- Client API adapter. All game APIs are read-only.
-- Keep client-specific calls here so the recorder can be exercised offline
-- using injected test data. Presence of a function is not proof that its
-- results are useful in Forever; the trace reports both capability and data.
local function guidAPI()
    return C_Item and type(C_Item.GetItemGUID) == "function" and
        ItemLocation and type(ItemLocation.CreateFromBagAndSlot) == "function" or false
end
local function sourceAPI() return type(GetLootSourceInfo) == "function" end
local function snapshot()
    local out = { items = {}, total = 0, missing = 0, duplicates = 0, unknown = 0 }
    if not C_Container or not C_Container.GetContainerNumSlots or not C_Container.GetContainerItemInfo then
        return nil
    end
    -- Include the backpack (bag 0) and equipped bag slots, accounting for
    -- clients that expose a separate reagent bag. Bank/mail are not scanned.
    local lastBag = NUM_TOTAL_EQUIPPED_BAG_SLOTS or ((NUM_BAG_SLOTS or 4) + (NUM_REAGENTBAG_SLOTS or 0))
    if type(lastBag) ~= "number" then lastBag = 4 end
    for bag = 0, lastBag do
        for slot = 1, C_Container.GetContainerNumSlots(bag) or 0 do
            local info = C_Container.GetContainerItemInfo(bag, slot)
            if info then
                local id, quality = info.itemID, info.quality
                local class
                if readable(id) and type(id) == "number" and C_Item and C_Item.GetItemInfoInstant then
                    local _, _, _, _, _, classID = C_Item.GetItemInfoInstant(id)
                    if readable(classID) then class = classID end
                end
                -- Only known uncommon-or-higher weapons/armor are candidates.
                -- Unknown metadata is counted rather than assumed to be gear.
                if not readable(quality) or type(quality) ~= "number" or class == nil then
                    out.unknown = out.unknown + 1
                elseif quality >= 2 and (class == 2 or class == 4) then
                    out.total = out.total + 1
                    local guid
                    -- Resolve identity through the actual bag/slot ItemLocation.
                    -- A missing or duplicate GUID is an explicit deficiency
                    -- in the snapshot, not a reason to invent an identifier.
                    if guidAPI() then
                        local ok, value = pcall(function()
                            return C_Item.GetItemGUID(ItemLocation:CreateFromBagAndSlot(bag, slot))
                        end)
                        if ok and usableGUID(value) then guid = value end
                    end
                    if not guid then out.missing = out.missing + 1
                    elseif out.items[guid] then out.duplicates = out.duplicates + 1
                    else
                        -- The item hyperlink distinguishes item variants; the
                        -- detailed item level is diagnostic metadata, not the
                        -- character's required level used for buying targets.
                        local level
                        local link = info.hyperlink
                        if readable(link) and type(link) == "string" and C_Item.GetDetailedItemLevelInfo then
                            local ok, value = pcall(C_Item.GetDetailedItemLevelInfo, link)
                            if ok and readable(value) then level = value end
                        end
                        out.items[guid] = { id = id, link = readable(link) and link or nil,
                            level = level, class = class, quality = quality, bag = bag, slot = slot }
                    end
                end
            end
        end
    end
    return out
end
-- GetLootSourceInfo returns a variable number of GUID/quantity pairs.
-- Preserve the explicit return count: Lua's length operator can lose trailing
-- values or skip holes when a source GUID is absent.
local function pack(...) return { n = select("#", ...), ... } end
local function loot()
    local out = { slots = 0, entries = {}, sourceAPI = sourceAPI() }
    if not GetNumLootItems or not GetLootSlotInfo or not GetLootSlotLink then return out end
    local slots = GetNumLootItems()
    if not readable(slots) or type(slots) ~= "number" then return out end
    out.slots = slots
    -- Capture each loot slot independently, including its total quantity and
    -- all source contributions. This tests whether the source identity is
    -- actually the consumed item rather than assuming that it is.
    for i = 1, slots do
        local link = GetLootSlotLink(i)
        local _, _, quantity = GetLootSlotInfo(i)
        local id
        if readable(link) and type(link) == "string" then id = tonumber(link:match("item:(%d+)")) end
        local entry = { slot = i, id = id, quantity = quantity, sources = {}, sourceCount = 0 }
        if out.sourceAPI then
            local result = pack(pcall(GetLootSourceInfo, i))
            if result[1] then
                for j = 2, result.n, 2 do
                    local guid = result[j]
                    if usableGUID(guid) then
                        entry.sources[#entry.sources + 1] = { guid = guid, quantity = result[j+1] }
                    else
                        entry.sources[#entry.sources + 1] = { guid = nil, quantity = result[j+1] }
                    end
                end
                entry.sourceCount = #entry.sources
            else entry.sourceCount = "error" end
        end
        out.entries[#out.entries + 1] = entry
    end
    return out
end
-- Inaccessible aura data is unknown (nil), not false. Record the observed
-- aura at trace/cast boundaries; do not infer uninterrupted buff uptime.
local function buff()
    if not C_UnitAuras or not C_UnitAuras.GetPlayerAuraBySpellID or
        (InCombatLockdown and InCombatLockdown()) then return nil end
    local ok, aura = pcall(C_UnitAuras.GetPlayerAuraBySpellID, SALVAGER)
    if not ok or not readable(aura) then return nil end
    return aura ~= nil
end
local function build()
    local version, number, _, interface = GetBuildInfo()
    return "version=" .. str(version) .. " build=" .. str(number) .. " interface=" .. str(interface)
end
-- Bind the real client adapter to the same interface used by the offline
-- tests. Build/capability details are included in the first trace line.
local env = { Now = GetTime, Snapshot = snapshot, Loot = loot, Buff = buff, Build = build,
    GUIDAPI = guidAPI, SourceAPI = sourceAPI }
Trace.clientEnv = env

-- Register only while enabled. The module never alters the existing recorder.
local observer = Trace.New(env)
Trace.observer = observer
local frame = CreateFrame("Frame")
local unitEvents = { "UNIT_SPELLCAST_START", "UNIT_SPELLCAST_SUCCEEDED",
    "UNIT_SPELLCAST_FAILED", "UNIT_SPELLCAST_INTERRUPTED" }
local events = { "BAG_UPDATE", "BAG_UPDATE_DELAYED", "LOOT_READY", "LOOT_OPENED", "LOOT_CLOSED" }
-- Isolate diagnostic failures from the normal addon event handling. Record
-- only the failing event name; tracing must not stop normal gameplay.
frame:SetScript("OnEvent", function(_, event, ...)
    local ok = pcall(observer.Event, event, ...)
    if not ok then pcall(observer.Error, event) end
end)
local function say(message) DEFAULT_CHAT_FRAME:AddMessage("Disenchant Forever trace: " .. message) end
local window
-- Build the copy window lazily, only on explicit export. Reuse it for later
-- exports; this UI is for copying an in-memory report, not saving data.
local function showExport(value)
    if not window then
        window = CreateFrame("Frame", nil, UIParent)
        window:SetSize(620, 410); window:SetPoint("CENTER"); window:EnableMouse(true)
        window:SetFrameStrata("FULLSCREEN_DIALOG"); window:SetClampedToScreen(true)
        local bg = window:CreateTexture(nil, "BACKGROUND")
        bg:SetAllPoints(); bg:SetColorTexture(0.06, 0.07, 0.09, 0.98)
        local title = window:CreateFontString(nil, "OVERLAY", "GameFontNormal")
        title:SetPoint("TOPLEFT", 16, -14); title:SetText("DF diagnostic trace - Ctrl+A, Ctrl+C")
        local close = CreateFrame("Button", nil, window)
        close:SetSize(28, 28); close:SetPoint("TOPRIGHT", -8, -8)
        local mark = close:CreateFontString(nil, "OVERLAY", "GameFontNormal")
        mark:SetPoint("CENTER"); mark:SetText("X")
        close:SetScript("OnClick", function() window:Hide() end)
        -- A multiline edit box permits direct Ctrl+A/C copying of the entire
        -- report, with scrolling and Escape available for longer traces.
        local scroll = CreateFrame("ScrollFrame", nil, window)
        scroll:SetPoint("TOPLEFT", 16, -45); scroll:SetPoint("BOTTOMRIGHT", -16, 16)
        local box = CreateFrame("EditBox", nil, scroll)
        box:SetMultiLine(true); box:SetAutoFocus(false); box:SetFontObject("ChatFontSmall")
        box:SetWidth(580); scroll:SetScrollChild(box)
        box:SetScript("OnEscapePressed", function() window:Hide() end)
        scroll:EnableMouseWheel(true)
        scroll:SetScript("OnMouseWheel", function(self, delta)
            self:SetVerticalScroll(math.min(math.max(self:GetVerticalScroll() - delta * 30, 0),
                self:GetVerticalScrollRange()))
        end)
        window.box = box
    end
    window:Show(); window.box:SetText(value); window.box:SetFocus(); window.box:HighlightText()
end
-- Use a separate slash namespace from the existing /dis commands. Register
-- event listeners only after a successful Start and unregister before Stop,
-- so the diagnostic observer does no bag/loot work during normal gameplay.
SLASH_DISENCHANTFOREVERTRACE1 = "/dftrace"
SlashCmdList.DISENCHANTFOREVERTRACE = function(message)
    local command = (message or ""):match("^%s*(%S+)") or "status"
    command = command:lower()
    if command == "start" then
        if observer.active then return say("already running") end
        local ok = pcall(observer.Start)
        if not ok then
            observer.active = false
            return say("unable to start trace")
        end
        for _, event in ipairs(unitEvents) do frame:RegisterUnitEvent(event, "player") end
        for _, event in ipairs(events) do frame:RegisterEvent(event) end
        say("started (local, temporary, diagnostics only)")
    elseif command == "stop" then
        frame:UnregisterAllEvents()
        if observer.active then
            local ok = pcall(observer.Stop)
            if not ok then observer.active = false; pcall(observer.Error, "stop") end
        end
        say(observer.Status())
    elseif command == "export" then
        local value = observer.Export()
        if value then showExport(value) else say("no trace yet") end
    elseif command == "status" then say(observer.Status())
    else say("/dftrace start | stop | export | status") end
end
