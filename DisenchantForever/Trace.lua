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
local MAX_LINES = 20000
local CAST_WINDOW = 20
local EARLY_LOOT_WINDOW = 1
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
    local previous, started, omitted, errors, counts
    local items, removals, casts, successes, results, materialNames
    local lastCastTime, sequence, lootWindow, unresolvedSlots, snapshotIssues
    local learnerBefore, learnerAfter
    -- The trace and results are independent of the line cap. A full raw log
    -- does not stop the per-item evidence collection. No data is persisted.
    local function recent() return lastCastTime and env.Now() - lastCastTime <= CAST_WINDOW end
    local function learnerCount()
        if not env.Learned then return {} end
        local ok, all, near = pcall(env.Learned)
        return ok and { all = all, near = near } or {}
    end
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
    -- Record the exact in-game name alongside the stable ID; preserve both
    -- item level and required character level. Raw links remain private.
    -- %q escapes quotes and special characters in the human-readable name.
    local function desc(guid, item)
        return string.format("%s/%s/id=%s/ilvl=%s/q=%s/class=%s@%s:%s",
            ident(guid), alias(linkAliases, item.link, "L"), str(item.id), str(item.level),
            str(item.quality), str(item.class), str(item.bag), str(item.slot)) ..
            " req=" .. str(item.required) .. " subclass=" .. str(item.subclass) ..
            " name=" .. string.format("%q", str(item.name))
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
    -- or bag slot alone. Keep a session registry, because loot can arrive
    -- after an item has gone. A later snapshot can enrich missing metadata.
    local function snapshot(label)
        local now = env.Snapshot()
        if not now or not now.items then
            emit(label, "snapshot unavailable")
            snapshotIssues = snapshotIssues + 1
            return nil
        end
        emit(label, ("gear=%d missingGUID=%d duplicateGUID=%d unknown=%d"):format(
            now.total or 0, now.missing or 0, now.duplicates or 0, now.unknown or 0))
        if (now.missing or 0) > 0 or (now.duplicates or 0) > 0 or (now.unknown or 0) > 0 then
            snapshotIssues = snapshotIssues + 1
        end
        for guid, item in pairs(now.items) do
            local known = items[guid] or {}
            for key, value in pairs(item) do known[key] = value end
            items[guid] = known
        end
        -- An absent GUID is a disappearance, not proof of disenchanting;
        -- a retained GUID in a new location is a move. An identical link with
        -- a newly appearing GUID is precisely the mailbox-refill case we need
        -- to investigate.
        if previous then
            local changes = {}
            for guid, item in pairs(previous.items) do
                local after = now.items[guid]
                if not after then
                    removals[guid] = env.Now()
                    changes[#changes + 1] = "- " .. desc(guid, item)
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
    -- A loot snapshot can be repeated (READY/OPENED) or shrink as slots
    -- are auto-looted. Sum source quantities within ONE observation, then
    -- retain the largest consistent snapshot per GUID instead of summing
    -- repeated events. Incomparable snapshots are flagged, not guessed at.
    local function mergeMaterials(record, observed)
        local oldSubset, newSubset = true, true
        for id, qty in pairs(record.materials) do
            if qty > (observed[id] or 0) then oldSubset = false end
        end
        for id, qty in pairs(observed) do
            if qty > (record.materials[id] or 0) then newSubset = false end
        end
        if oldSubset then record.materials = observed
        elseif not newSubset then record.conflict = true end
    end
    local function positiveInt(value)
        return readable(value) and type(value) == "number" and value > 0 and value % 1 == 0
    end
    -- A cast is only an association candidate after SUCCEEDED, never just
    -- because it started. Keep source attribution separate from cast
    -- attribution: the GUID is direct evidence of the material's source.
    local function candidateCast(record, cast)
        return cast.before and cast.before.items[record.guid] and cast.startSequence <= record.sequence
            and cast.successTime >= record.time - CAST_WINDOW
            and cast.successTime <= record.time + EARLY_LOOT_WINDOW
    end
    local function inspectLoot(event)
        local loot = env.Loot()
        if not lootWindow then lootWindow = { records = {}, closed = false } end
        emit(event, "slots=" .. str(loot.slots) .. " sourceAPI=" .. str(loot.sourceAPI))
        local observed, bad = {}, {}
        local incomplete = false
        for _, slot in ipairs(loot.entries or {}) do
            emit("LOOT_SLOT", "slot=" .. str(slot.slot) .. " material=" .. str(slot.id) ..
                " qty=" .. str(slot.quantity) .. " sources=" .. str(slot.sourceCount) ..
                " name=" .. string.format("%q", str(slot.name)))
            local sum, valid, slotGUIDs = 0, positiveInt(slot.id) and positiveInt(slot.quantity), {}
            if positiveInt(slot.id) and usableGUID(slot.name) then materialNames[slot.id] = slot.name end
            for _, source in ipairs(slot.sources or {}) do
                local guid = source.guid
                local known = usableGUID(guid) and items[guid]
                -- Report the actual source immediately; no assumption about
                -- the most recently started cast (which may be interrupted).
                local before = false
                for _, cast in ipairs(successes) do
                    if usableGUID(guid) and cast.before and cast.before.items[guid] and env.Now() - cast.successTime <= CAST_WINDOW then
                        before = true; break
                    end
                end
                emit("LOOT_SOURCE", (known and desc(guid, known) or ident(guid)) ..
                    " qty=" .. str(source.quantity) .. " beforeCast=" .. (before and "yes" or "no"))
                if usableGUID(guid) then
                    slotGUIDs[guid] = true
                    observed[guid] = observed[guid] or {}
                    if positiveInt(slot.id) and positiveInt(source.quantity) then
                        observed[guid][slot.id] = (observed[guid][slot.id] or 0) + source.quantity
                        sum = sum + source.quantity
                    else valid = false end
                else valid = false end
            end
            if not valid or sum ~= slot.quantity then
                incomplete = true
                unresolvedSlots = unresolvedSlots + 1
                for guid in pairs(slotGUIDs) do bad[guid] = true end
            end
        end
        -- Unknown or inconsistent sources are never silently distributed to
        -- other GUIDs. Mark the entire window incomplete, including records
        -- seen in an earlier notification for the same window.
        if incomplete then lootWindow.incomplete = true end
        for guid, materials in pairs(observed) do
            local record = results[guid]
            if not record then
                record = { guid = guid, time = env.Now(), sequence = sequence, materials = {},
                    window = lootWindow, buff = env.Buff() }
                results[guid] = record
            elseif record.window ~= lootWindow then
                -- A physical item should not yield new loot in a second
                -- window. Keep the evidence but do not count it as confirmed.
                record.conflict = true
            end
            lootWindow.records[guid] = record
            if bad[guid] then record.conflict = true end
            mergeMaterials(record, materials)
        end
        if lootWindow.incomplete then
            for _, record in pairs(lootWindow.records) do record.incomplete = true end
        end
    end
    -- Reconcile from original observations, without mutating the events or
    -- the existing learner. Process first loot observations chronologically.
    -- Only an unclaimed success with pre-cast GUID evidence is eligible;
    -- if several could match, leave the cast ambiguous. Equal-time multiple
    -- sources are treated as a group so iteration order cannot claim a cast.
    local function reconcile()
        local rows, assigned, successful = {}, {}, {}
        for _, record in pairs(results) do rows[#rows + 1] = record end
        table.sort(rows, function(a,b)
            if a.sequence == b.sequence then return ident(a.guid) < ident(b.guid) end
            return a.sequence < b.sequence
        end)
        local i = 1
        while i <= #rows do
            local j = i
            local choices, claims = {}, {}
            while j <= #rows and rows[j].sequence == rows[i].sequence do
                local record, options = rows[j], {}
                for _, cast in ipairs(successes) do
                    if not assigned[cast.id] and candidateCast(record, cast) then options[#options+1] = cast end
                end
                choices[record] = options
                -- A cast that is an option for another source is not unique,
                -- even when that other source has additional options.
                for _, cast in ipairs(options) do claims[cast.id] = (claims[cast.id] or 0) + 1 end
                j = j + 1
            end
            for k = i, j-1 do
                local record, options = rows[k], choices[rows[k]]
                local cast = #options == 1 and options[1] or nil
                local match = cast and claims[cast.id] == 1 and cast or nil
                successful[record.guid] = { cast = match, candidates = #options }
                if match then assigned[match.id] = true end
            end
            i = j
        end
        local summary = { matched=0, confirmed=0, ambiguous=0, incomplete=0, removed=0,
            unmatchedRemoved=0, unmatchedCasts=0, missingMetadata=0, totals={}, confirmedTotals={}, bandTotals={} }
        for _, record in ipairs(rows) do
            local guid = record.guid
            local match = successful[guid]
            local item, cast = items[guid], match.cast
            local absent = removals[guid] and previous and not previous.items[guid]
            local status, reason = "confirmed", ""
            -- Keep evidence failures explicit. Missing descriptive metadata
            -- does not invalidate a proven GUID match, but it is counted
            -- separately and excluded from level-band analysis if absent.
            local metadataComplete = item and item.name and item.id and item.required ~= nil
                and item.level and item.class and item.subclass ~= nil
            if not metadataComplete then summary.missingMetadata = summary.missingMetadata + 1 end
            if record.conflict then status, reason = "ambiguous", "conflicting loot observations"
            elseif match.candidates > 1 or (match.candidates == 1 and not cast) then
                status, reason = "ambiguous", "non-unique successful cast"
            elseif not item then status, reason = "incomplete", "source not observed in bags"
            elseif not absent then status, reason = "incomplete", "item disappearance not verified"
            elseif not cast then status, reason = "incomplete", "no eligible successful cast"
            elseif not next(record.materials) or record.incomplete then
                status, reason = "incomplete", "missing or inconsistent loot source quantities"
            elseif not record.window.closed then status, reason = "incomplete", "loot close not observed"
            elseif cast.buff == nil then status, reason = "incomplete", "salvager state unknown"
            end
            if cast then summary.matched = summary.matched + 1 end
            summary[status] = summary[status] + 1
            match.status, match.reason, match.absent = status, reason, absent
            match.metadataComplete = not not metadataComplete
            for id, qty in pairs(record.materials) do
                summary.totals[id] = (summary.totals[id] or 0) + qty
                if status == "confirmed" then
                    summary.confirmedTotals[id] = (summary.confirmedTotals[id] or 0) + qty
                end
            end
            if status == "confirmed" then
                local band = item.required and item.required > 0 and
                    (math.floor((item.required-1)/5)*5+1) or nil
                local label = band and (band .. "-" .. (band+4)) or "unknown"
                summary.bandTotals[label] = (summary.bandTotals[label] or 0) + 1
            end
        end
        for guid in pairs(removals) do
            if previous and not previous.items[guid] then
                summary.removed = summary.removed + 1
                if not results[guid] then summary.unmatchedRemoved = summary.unmatchedRemoved + 1 end
            end
        end
        for _, cast in ipairs(successes) do
            if not assigned[cast.id] then summary.unmatchedCasts = summary.unmatchedCasts + 1 end
        end
        return rows, successful, summary, assigned
    end
    -- RFC 4180-style escaping: preserve suffix names and quotes or commas in
    -- text fields. Missing metadata is blank, rather than a fabricated value.
    local function csv(...)
        local values = {}
        for n=1,select("#", ...) do
            local value = select(n, ...)
            local field = value == nil and "" or str(value)
            values[n] = '"' .. field:gsub('"', '""') .. '"'
        end
        return table.concat(values, ",")
    end
    function T.Results()
        if not lines then return nil end
        local rows, matches, _, assigned = reconcile()
        local report = {csv("item_guid_alias","item_id","item_name","required_level","item_level",
            "quality","class_id","subclass_id","cast_guid_alias","loot_time_seconds","salvager",
            "material_id","material_name","quantity","attribution","status","reason","cast_candidates",
            "metadata_complete","source_removed","cast_success_seconds","loot_salvager")}
        local function add(record, guid, match, id, qty)
            local item = items[guid] or {}
            local cast = match.cast
            local aura
            if cast then aura = cast.buff end
            local lootAura, removed
            if record then lootAura = record.buff; removed = not not match.absent end
            report[#report+1] = csv(guid and ident(guid), item.id, item.name, item.required, item.level,
                item.quality, item.class, item.subclass, cast and cast.id,
                record and string.format("%.3f",record.time-started), aura,
                id, materialNames[id], qty, record and "loot_source_guid" or "none",
                match.status, match.reason, match.candidates, match.metadataComplete,
                removed,
                cast and string.format("%.3f",cast.successTime-started), lootAura)
        end
        for _, record in ipairs(rows) do
            local ids = {}
            for id in pairs(record.materials) do ids[#ids+1] = id end
            table.sort(ids)
            if #ids == 0 then add(record,record.guid,matches[record.guid]) end
            for _, id in ipairs(ids) do add(record,record.guid,matches[record.guid],id,record.materials[id]) end
        end
        -- Also emit unaccounted removals and successful casts so omissions
        -- can be inspected without reading the full raw event trace.
        for guid in pairs(removals) do
            if previous and not previous.items[guid] and not results[guid] then
                add(nil,guid,{status="incomplete",reason="removed without observed loot source"})
            end
        end
        for _, cast in ipairs(successes) do
            if not assigned[cast.id] then
                add(nil,nil,{cast=cast,status="incomplete",reason="successful cast without unique loot match"})
            end
        end
        return table.concat(report,"\n")
    end
    function T.Summary()
        if not lines then return nil end
        local rows, _, totals = reconcile()
        local report = { "DFTRACE SUMMARY 2", T.Status(),
            "unique_successful_casts=" .. #successes .. " unique_loot_sources=" .. #rows ..
            " removed_items=" .. totals.removed .. " matched_casts=" .. totals.matched,
            "confirmed=" .. totals.confirmed .. " ambiguous=" .. totals.ambiguous ..
            " incomplete=" .. totals.incomplete .. " unmatched_removed=" .. totals.unmatchedRemoved ..
            " unmatched_casts=" .. totals.unmatchedCasts,
            "unresolved_slot_observations=" .. unresolvedSlots .. " snapshot_issue_observations=" .. snapshotIssues,
            "loot_sources_missing_metadata=" .. totals.missingMetadata }
        local after = learnerAfter or learnerCount()
        if type(learnerBefore.all) == "number" and type(after.all) == "number" then
            report[#report+1] = "legacy_learned_delta=" .. (after.all-learnerBefore.all)
            if type(learnerBefore.near) == "number" and type(after.near) == "number" then
                report[#report+1] = "legacy_salvager_delta=" .. (after.near-learnerBefore.near)
            end
        end
        local ids = {}
        for id in pairs(totals.totals) do ids[#ids+1] = id end
        table.sort(ids)
        for _,id in ipairs(ids) do
            report[#report+1] = ("MATERIAL id=%d name=%q observed=%d confirmed=%d"):format(id,
                materialNames[id] or "", totals.totals[id], totals.confirmedTotals[id] or 0)
        end
        local bands = {}
        for band in pairs(totals.bandTotals) do bands[#bands+1] = band end
        table.sort(bands)
        for _,band in ipairs(bands) do
            report[#report+1] = "REQUIRED_LEVEL " .. band .. " confirmed=" .. totals.bandTotals[band]
        end
        return table.concat(report,"\n")
    end
    -- Start a clean session, resetting aliases, timestamps and counters.
    -- Capture the client/API capabilities before collecting any cast events.
    function T.Start()
        if T.active then return false end
        lines, aliases, linkAliases, castAliases = {}, {}, {}, {}
        serial, linkSerial, castSerial = 0, 0, 0
        previous, omitted, errors, counts = nil, 0, 0, {}
        items, removals, casts, successes, results, materialNames = {}, {}, {}, {}, {}, {}
        lastCastTime, sequence, lootWindow, unresolvedSlots, snapshotIssues = nil, 0, nil, 0, 0
        learnerBefore, learnerAfter = learnerCount(), nil
        if env.Reset then env.Reset() end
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
        learnerAfter = learnerCount()
        T.active = false
        return true
    end
    -- Map external client notifications to observations; this does not require
    -- our addon to initiate a cast. The event frame below filters unit spell
    -- events to the player. No event here triggers an in-game action.
    function T.Event(event, a, b, c)
        if not T.active then return end
        sequence = sequence + 1
        -- Raw bag notifications show timing; delayed updates trigger a scan
        -- of all carried bags. Avoid a full scan for every raw notification.
        if event == "BAG_UPDATE" then
            if recent() then
                bump(event); emit(event, "bag=" .. str(a))
            end
        elseif event == "BAG_UPDATE_DELAYED" then
            bump(event); snapshot(event)
        elseif event == "LOOT_READY" or event == "LOOT_OPENED" then
            if recent() then
                bump(event); inspectLoot(event)
            end
        elseif event == "LOOT_CLOSED" then
            if recent() then
                bump(event); emit(event, "")
                if lootWindow then lootWindow.closed = true; lootWindow = nil end
            end
        elseif event == "UNIT_SPELLCAST_START" or event == "UNIT_SPELLCAST_SUCCEEDED"
            or event == "UNIT_SPELLCAST_FAILED" or event == "UNIT_SPELLCAST_INTERRUPTED" then
            if not readable(c) or not readable(b) or c ~= DE_SPELL then return end
            bump(event)
            if not usableGUID(b) then
                emit("CAST_ID_UNAVAILABLE", event)
                errors = errors + 1
                return
            end
            local id = alias(castAliases, b, "C")
            -- Keep each cast independently. Repeated failures or interrupted
            -- attempts must not discard the last successful cast or its snapshot.
            local aura = env.Buff()
            lastCastTime = env.Now()
            if event == "UNIT_SPELLCAST_START" then
                if not casts[id] then
                    casts[id] = { id=id, before=snapshot("CAST_BAGS"), startSequence=sequence, buff=aura }
                end
            elseif event == "UNIT_SPELLCAST_SUCCEEDED" then
                local cast = casts[id] or {id=id, startSequence=sequence, buff=aura}
                casts[id] = cast
                if not cast.successTime then
                    cast.successTime, cast.buff = env.Now(), aura
                    successes[#successes+1] = cast
                end
            end
            emit(event, "cast=" .. id .. " salvager=" .. str(aura))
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
    -- to field names or structure. Export includes the reconciliation summary.
    function T.Export()
        if not lines then return nil end
        return "DFTRACE 2\n" .. table.concat(lines, "\n") .. "\n" .. T.Summary()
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
-- Cache complete item metadata by full link for the duration of a trace.
-- Identical links share descriptive metadata; instance identity never does.
-- Retry missing data on later scans rather than forcing an item-cache load.
local metadataCache = {}
local function metadata(link, id)
    local key = usableGUID(link) and link or nil
    if key and metadataCache[key] then return metadataCache[key] end
    local result = {}
    local get = (C_Item and C_Item.GetItemInfo) or _G.GetItemInfo
    if get then
        local ok, name, _, _, level, required = pcall(get, key or id)
        if ok then
            if usableGUID(name) then result.name = name end
            if readable(level) and type(level) == "number" then result.level = level end
            if readable(required) and type(required) == "number" then result.required = required end
        end
    end
    -- The hyperlink display text preserves random suffixes where available.
    if key then result.name = key:match("|h%[([^%]]+)%]|h") or result.name end
    if key and C_Item and C_Item.GetDetailedItemLevelInfo then
        local ok, value = pcall(C_Item.GetDetailedItemLevelInfo, key)
        if ok and readable(value) and type(value) == "number" then result.level = value end
    end
    if key and result.name and result.level and result.required then metadataCache[key] = result end
    return result
end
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
                local class, subclass
                if readable(id) and type(id) == "number" and C_Item and C_Item.GetItemInfoInstant then
                    local _, _, _, _, _, classID, subclassID = C_Item.GetItemInfoInstant(id)
                    if readable(classID) then class = classID end
                    if readable(subclassID) then subclass = subclassID end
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
                        local link = info.hyperlink
                        local meta = metadata(link, id)
                        out.items[guid] = { id=id, link=readable(link) and link or nil,
                            name=meta.name, required=meta.required, level=meta.level,
                            class=class, subclass=subclass, quality=quality, bag=bag, slot=slot }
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
        local _, name, quantity = GetLootSlotInfo(i)
        local id
        if readable(link) and type(link) == "string" then
            id = tonumber(link:match("item:(%d+)"))
            if not usableGUID(name) then name = link:match("|h%[([^%]]+)%]|h") end
        end
        local entry = { slot = i, id = id, name = readable(name) and name or nil,
            quantity = quantity, sources = {}, sourceCount = 0 }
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
    GUIDAPI = guidAPI, SourceAPI = sourceAPI, Reset = function() metadataCache = {} end,
    Learned = function() if ns.learn and ns.learn.Count then return ns.learn.Count() end end }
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
        -- Disable configurable length caps for full-session exports.
        if box.SetMaxLetters then pcall(box.SetMaxLetters, box, 0) end
        if box.SetMaxBytes then pcall(box.SetMaxBytes, box, 0) end
        box:SetScript("OnEscapePressed", function() window:Hide() end)
        scroll:EnableMouseWheel(true)
        scroll:SetScript("OnMouseWheel", function(self, delta)
            self:SetVerticalScroll(math.min(math.max(self:GetVerticalScroll() - delta * 30, 0),
                self:GetVerticalScrollRange()))
        end)
        window.box = box
    end
    window:Show(); window.box:SetText(value); window.box:SetFocus(); window.box:HighlightText()
    if window.box:GetText() ~= value then
        say("export text differs from source; use numbered pages and report this warning")
    end
end
-- Use a separate slash namespace from the existing /dis commands. Register
-- event listeners only after a successful Start and unregister before Stop,
-- so the diagnostic observer does no bag/loot work during normal gameplay.
SLASH_DISENCHANTFOREVERTRACE1 = "/dftrace"
SlashCmdList.DISENCHANTFOREVERTRACE = function(message)
    local command, page = (message or ""):match("^%s*(%S+)%s*(%d*)")
    command = command or "status"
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
    elseif command == "export" or command == "results" or command == "summary" then
        local value = command == "export" and observer.Export() or
            (command == "results" and observer.Results() or observer.Summary())
        if not value then return say("no trace yet") end
        -- Automatically page very large reports instead of making the UI
        -- lay out hundreds of kilobytes at once. Explicit page numbers also
        -- provide a fallback if the client or clipboard has a smaller limit.
        -- Split on line boundaries; page 1 contains the file header.
        if (page and page ~= "") or #value > 80000 then
            local pages, current = {}, ""
            for line in (value .. "\n"):gmatch("(.-)\n") do
                if #current > 0 and #current + #line + 1 > 24000 then
                    pages[#pages+1] = current; current = ""
                end
                current = current .. line .. "\n"
            end
            if #current > 0 then pages[#pages+1] = current end
            local n = tonumber(page) or 1
            if not pages[n] then return say("valid page range: 1-" .. #pages) end
            say(command .. " page " .. n .. "/" .. #pages)
            value = pages[n]
        end
        showExport(value)
    elseif command == "status" then say(observer.Status())
    else say("/dftrace start | stop | export [page] | results [page] | summary | status") end
end
