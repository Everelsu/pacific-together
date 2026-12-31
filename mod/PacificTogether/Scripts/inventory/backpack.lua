-- Guest backpack sync & persistence.
-- The guest's own process owns its Inventory_Player, Inventory_PlayerHand, and HotbarShortcuts.
-- The HOST persists one file per guest next to its save slot: Saved/SaveGames/odsave<slot>.pt-<guest>.txt
-- (with atomic .tmp -> .bak -> target writes) and restores it on zone transitions and rejoins.
--
-- Key guarantees:
--   * Full item fidelity via ids.spec / ids.createInstance (Durability, Fuel, Battery, Health, BreakHealth,
--     VisualDamage, Paint, Decal, ToggleableLight, AltMesh, UpgradeNode :u, RecipeNode :r, hyphenated paths)
--     while staying 100% backward-compatible with legacy .pt-*.txt files.
--   * Event-driven 200 ms sync on slot edits + immediate pre-travel flush on transition fade/load/LoadMapPre.
--   * Monotonic revision + Host ack + same-save guest shadow so items looted milliseconds before a zone
--     transition can never be rolled back by an older Host snapshot.
--   * Upgrade-aware restore: waits for progression.lua to apply g.prog.pu (T2/T3 backpack grid & 8-slot hotbar)
--     and refuses to overwrite Host's record if any item overflows before the grid expands.
--   * Strict save-slot isolation: Host clears in-memory cache on slot switch / New Game; Guest clears stale
--     shadows on RB_MainMenu or save-slot change.
local UEHelpers = require("UEHelpers")
local common = require("common")
local safety = require("safety")
local net = require("net")
local ids = require("ids")
local log = common.log
local ov = require("overlay")

local M = {}
-- test mutation: the feature off
if os.getenv("PT_MUTATE") == "nobackpack" then
    function M.died() end
    function M.pre() return nil end
    function M.flush() end
    function M.flushNow() end
    function M.markDirty() end
    function M.onPlayerUpgradesApplied() end
    function M.onMenuReset() end
    return M
end

local BAG = "/Game/Gameplay/Resources/ItemContainers/Crate/BP_Lootable_Crate_Large.BP_Lootable_Crate_Large_C"

local function valid(o) return o ~= nil and o:IsValid() and not o:HasAnyInternalFlags(EInternalObjectFlags.PendingKill) end
local function world() return UEHelpers.GetWorld() end
local function im() local m = FindFirstOf("BP_InventoryManager_C"); return valid(m) and m or nil end
local function mcm() local c = FindFirstOf("BP_MainCharacterManager_C"); return valid(c) and c or nil end

-- Escaping for wire/disk specs (ids.spec already uses /._-:~ alnum, never ,;|^, but escaping keeps it 100% safe).
local function esc(s)
    return (s:gsub("[%%,;|^%c]", function(c) return string.format("%%%02X", c:byte()) end))
end
local function unesc(s)
    return (s:gsub("%%(%x%x)", function(h) return string.char(tonumber(h, 16)) end))
end

local function readC(c)
    local r = {}
    if not valid(c) then return r end
    for i = 0, c:GetNumSlots() - 1 do
        local s = c:GetSlot(i)
        local n = valid(s) and s:GetNumItems() or 0
        if n > 0 then
            local a = s:GetCurrentArchetype()
            if valid(a) then
                local e = { a = ids.path(a), n = n, x = 0, y = 0, r = false, specs = {} }
                pcall(function()
                    local x, y = s.Location.X, s.Location.Y
                    if type(x) == "number" and type(y) == "number" then
                        e.x, e.y, e.r = x, y, s.bRotated == true
                    end
                end)
                for k = 0, n - 1 do
                    local it = s:GetItem(k)
                    if valid(it) then
                        local ok, sp = pcall(ids.spec, it)
                        e.specs[#e.specs + 1] = (ok and type(sp) == "string" and sp ~= "") and sp or e.a
                    end
                end
                e.n = #e.specs
                if e.n > 0 then r[#r + 1] = e end
            end
        end
    end
    table.sort(r, function(p, q)
        if p.y ~= q.y then return p.y < q.y end
        if p.x ~= q.x then return p.x < q.x end
        return (p.specs[1] or p.a) < (q.specs[1] or q.a)
    end)
    return r
end

local function hotbar()
    local c = mcm()
    if not valid(c) then return {} end
    local ok, sc = pcall(function() return c.HotbarShortcuts:GetShortcuts() end)
    return (ok and sc) or {}
end

local function read()
    local m = im()
    if not valid(m) then return nil end
    local rec = { bag = readC(m.Inventory_Player), hand = readC(m.Inventory_PlayerHand), hot = {} }
    local handName = valid(m.Inventory_PlayerHand) and m.Inventory_PlayerHand:GetFullName() or ""
    for i, sc in ipairs(hotbar()) do
        pcall(function()
            local item = sc:get():GetShortcutItem()
            if not valid(item) then return end
            local s = item:GetOuterSlot()
            if not valid(s) then return end
            local cont = s:GetContainer()
            if not valid(cont) then return end
            local where = cont:GetFullName() == handName and "hand" or "bag"
            local ok, x, y = pcall(function() return s.Location.X, s.Location.Y end)
            rec.hot[i] = string.format("%s@%d,%d", where, ok and x or 0, ok and y or 0)
        end)
    end
    return rec
end

-- Canonical content payload (independent of rev) so we can detect real inventory edits cleanly.
local function encodeBody(rec)
    local parts = {}
    for _, sec in ipairs({ "bag", "hand" }) do
        local es = {}
        for _, e in ipairs(rec[sec] or {}) do
            local sps = {}
            for _, sp in ipairs(e.specs or {}) do sps[#sps + 1] = esc(sp) end
            if #sps > 0 then
                es[#es + 1] = string.format("%d,%d,%d,%d,%s", e.x or 0, e.y or 0, e.r and 1 or 0, #sps, table.concat(sps, "^"))
            end
        end
        parts[#parts + 1] = sec .. ":" .. table.concat(es, ";")
    end
    local hs = {}
    for i = 1, 8 do
        if rec.hot and rec.hot[i] then hs[#hs + 1] = i .. "=" .. rec.hot[i] end
    end
    parts[#parts + 1] = "hot:" .. table.concat(hs, ";")
    return table.concat(parts, "|")
end

local function encode(rec, rev)
    return string.format("BP2|rev=%d|%s", math.floor(rev or rec.rev or 0), encodeBody(rec))
end

local function safeSpec(sp)
    if type(sp) ~= "string" or #sp == 0 or #sp > 2048 then return false end
    if sp:sub(1, 1) ~= "/" or sp:find("..", 1, true) then return false end
    return true
end

-- Parsed strictly field-by-field (crosses guest -> host and disk -> game trust boundary).
-- Supports both BP2 (full ids.spec fidelity) and legacy format (archetype + durability).
local function decode(s)
    local rec = { bag = {}, hand = {}, hot = {}, rev = 0 }
    if type(s) ~= "string" or s == "" or s == "none" then return rec end

    if s:sub(1, 4) == "BP2|" then
        rec.rev = tonumber(s:match("^BP2|rev=(%d+)|")) or 0
        local rest = s:gsub("^BP2|rev=%d+|", "")
        for sec, body in rest:gmatch("(%a+):([^|]*)") do
            for item in body:gmatch("[^;]+") do
                if sec == "hot" then
                    local i, where = item:match("^(%d)=(%a+@%-?%d+,%-?%d+)$")
                    if i then rec.hot[tonumber(i)] = where end
                elseif sec == "bag" or sec == "hand" then
                    local x, y, r, n, spBody = item:match("^(%-?%d+),(%-?%d+),([01]),(%d+),(.+)$")
                    n = tonumber(n)
                    if x and n and n >= 1 and n <= 100 and spBody then
                        local specs = {}
                        for rawSp in spBody:gmatch("[^^]+") do
                            local sp = unesc(rawSp)
                            if safeSpec(sp) then specs[#specs + 1] = sp end
                        end
                        if #specs > 0 then
                            local arch = specs[1]:match("^[^:]+")
                            rec[sec][#rec[sec] + 1] = {
                                a = arch,
                                n = #specs,
                                x = tonumber(x) or 0,
                                y = tonumber(y) or 0,
                                r = r == "1",
                                specs = specs,
                            }
                        end
                    end
                end
            end
        end
        return rec
    end

    -- Legacy format fallback: bag:arch,n,x,y,r,d1/d2;...|hand:...|hot:...
    for sec, body in s:gmatch("(%a+):([^|]*)") do
        for item in body:gmatch("[^;]+") do
            if sec == "hot" then
                local i, where = item:match("^(%d)=(%a+@%-?%d+,%-?%d+)$")
                if i then rec.hot[tonumber(i)] = where end
            elseif sec == "bag" or sec == "hand" then
                local a, n, x, y, r, ds = item:match("^([%w_/%.-]+),(%d+),(%-?%d+),(%-?%d+),([01]),([%-%d/]*)$")
                n = tonumber(n)
                if a and n and n >= 1 and n <= 100 and a:sub(1, 1) == "/" then
                    local durs = {}
                    for d in ds:gmatch("%-?%d+") do durs[#durs + 1] = tonumber(d) end
                    -- Convert legacy full path "/Game/.../IA_X.IA_X" to ids.lua short archetype path "/Game/.../IA_X"
                    local shortA = a:gsub("%.[^%./]+$", "")
                    local specs = {}
                    for k = 1, n do
                        local d = durs[k]
                        specs[k] = (d and d >= 0) and (shortA .. ":d" .. math.floor(d)) or shortA
                    end
                    rec[sec][#rec[sec] + 1] = {
                        a = shortA,
                        n = n,
                        x = tonumber(x) or 0,
                        y = tonumber(y) or 0,
                        r = r == "1",
                        specs = specs,
                    }
                end
            end
        end
    end
    return rec
end

local function count(rec)
    local n = 0
    for _, sec in ipairs({ "bag", "hand" }) do
        for _, e in ipairs(rec[sec] or {}) do n = n + (e.n or #e.specs) end
    end
    return n
end

-- Rebuild a list of slots into a container; returns placedMap, failedCount.
-- Uses ids.createInstance so Fuel, Battery, Health, VisualDamage, Paint, Decal, Light, AltMesh, :u, :r all survive!
local function writeC(c, list, emplace)
    if not valid(c) then return {}, 1 end
    c:RemoveAllItems()
    local placed, failed = {}, 0
    local w = world()
    for _, e in ipairs(list or {}) do
        local slot = nil
        for k = 1, #(e.specs or {}) do
            local sp = e.specs[k]
            local archPath = sp:match("^[^:]+")
            local it = archPath and ids.createInstance(archPath, sp, w) or nil
            if not valid(it) then
                log("PT|error bp failed to create item %s", tostring(archPath))
                failed = failed + 1
            else
                local okPlace = false
                if emplace and not slot then
                    local ok, s = pcall(function()
                        return c.Layout:EmplaceSlot(c, it, { X = e.x, Y = e.y }, e.r, false)
                    end)
                    if ok and valid(s) then
                        slot, okPlace = s, true
                    else
                        local added = false
                        pcall(function() added = c:AddItem(it, true) == true end)
                        if added then
                            okPlace = true
                            pcall(function() slot = it:GetOuterSlot() end)
                        end
                    end
                elseif emplace and valid(slot) then
                    local added = false
                    pcall(function() added = slot:AddItem(it) == true end)
                    if not added then
                        pcall(function() added = c:AddItem(it, true) == true end)
                    end
                    okPlace = added
                else
                    local added = false
                    pcall(function() added = c:AddItem(it, true) == true end)
                    okPlace = added
                end
                if not okPlace then
                    failed = failed + 1
                    log("PT|bp AddItem/EmplaceSlot refused %s at (%d,%d) (container has %d)",
                        tostring(archPath and archPath:match("[^/]+$")), e.x or 0, e.y or 0, c:GetNumItems())
                end
            end
        end
        if valid(slot) then
            placed[string.format("@%d,%d", e.x or 0, e.y or 0)] = slot
        end
    end
    return placed, failed
end

local function applyHotbar(hot, placed)
    if not hot then return end
    local shortcuts = hotbar()
    local m = im()
    for i, where in pairs(hot) do
        local sc = shortcuts[i]
        if sc then
            local sec, at = where:match("^(%a+)(@.+)$")
            local s = placed and placed[sec] and placed[sec][at]
            -- Fallback lookup directly in the live container (used when hotbar expands 4 -> 8 after restore!)
            if not valid(s) and valid(m) and sec and at then
                local tx, ty = at:match("^@(%-?%d+),(%-?%d+)$")
                tx, ty = tonumber(tx), tonumber(ty)
                local cont = sec == "hand" and m.Inventory_PlayerHand or m.Inventory_Player
                if valid(cont) and tx and ty then
                    for idx = 0, cont:GetNumSlots() - 1 do
                        local sl = cont:GetSlot(idx)
                        if valid(sl) and sl:GetNumItems() > 0 then
                            local ok, x, y = pcall(function() return sl.Location.X, sl.Location.Y end)
                            if (sec == "hand") or (ok and x == tx and y == ty) then
                                s = sl
                                break
                            end
                        end
                    end
                end
            end
            if valid(s) then
                pcall(function()
                    local it = s:GetItem(0)
                    if valid(it) then sc:get():SetShortcutItem(it) end
                end)
            end
        end
    end
end

local function write(rec)
    local m = im()
    if not valid(m) then return false, 1 end
    local bagPlaced, bagFail = writeC(m.Inventory_Player, rec.bag, true)
    local handPlaced, handFail = writeC(m.Inventory_PlayerHand, rec.hand, true)
    applyHotbar(rec.hot, { bag = bagPlaced, hand = handPlaced })
    return (bagFail + handFail) == 0, bagFail + handFail
end

local function clear()
    local m = im()
    if not valid(m) then return end
    pcall(function() if valid(m.Inventory_Player) then m.Inventory_Player:RemoveAllItems() end end)
    pcall(function() if valid(m.Inventory_PlayerHand) then m.Inventory_PlayerHand:RemoveAllItems() end end)
    for _, sc in ipairs(hotbar()) do
        pcall(function() sc:get():SetShortcutItem(CreateInvalidObject()) end)
    end
end

-- host ---------------------------------------------------------------------------------------------------------------

local stored = {} -- guest id -> record (strictly scoped to current save slot)
local slotSeen = nil
local storedSlot = nil

local function slot()
    if slotSeen ~= nil then return slotSeen end
    local mgr = FindFirstOf("BP_SaveGameManager_C")
    local ok, s = pcall(function() return valid(mgr) and mgr:GetCurrentSlot() end)
    return ok and tonumber(s) or 0
end

local function ensureSlotIsolation(curSlot)
    if storedSlot ~= nil and storedSlot ~= curSlot then
        log("PT|bp host save slot changed %d -> %d, clearing in-memory guest cache", storedSlot, curSlot)
        stored = {}
    end
    storedSlot = curSlot
end

local function filePath(s, id) return string.format("../../Saved/SaveGames/odsave%d.pt-%s.txt", s, id) end

-- S2: a guest that said hello with a SteamID is keyed by it, without Steam by its player_id.txt; fallback is login name.
local function idOf(pc)
    local info = package.loaded["session"] and package.loaded["session"].guestInfo(pc)
    local name = info and info.login or (valid(pc.PlayerState) and pc.PlayerState:GetPlayerName():ToString() or "Guest")
    local old = name:gsub("[^%w_%-]", "_")
    return info and (info.sid or info.pid and "p" .. info.pid) or old, old
end

-- Atomic write with .tmp + .bak so a crash mid-write can never corrupt a guest's saved backpack.
local function writeFile(s, id)
    local rec = stored[id]
    if not rec then return false end
    local target = filePath(s, id)
    local tmp = target .. ".tmp"
    local bak = target .. ".bak"
    local payload = encode(rec, rec.rev or 0) .. "\n"
    local f = io.open(tmp, "w")
    if not f then
        log("PT|bp cannot write %s (no save folder yet)", target)
        return false
    end
    f:write(payload)
    f:flush()
    f:close()
    -- On Windows os.rename fails if destination exists: rotate target -> .bak, then .tmp -> target.
    pcall(os.remove, bak)
    pcall(os.rename, target, bak)
    local ok = os.rename(tmp, target)
    if not ok then
        -- Fallback direct write if rename was blocked (e.g. AV scanner lock)
        local f2 = io.open(target, "w")
        if f2 then
            f2:write(payload); f2:flush(); f2:close()
            pcall(os.remove, tmp)
            return true
        end
        log("PT|error bp failed to commit %s", target)
        return false
    end
    return true
end

local function readFileRaw(p)
    local f = io.open(p, "r")
    if not f then return nil end
    local line = f:read("l")
    f:close()
    if type(line) ~= "string" or line == "" then return nil end
    return line
end

local function readFile(s, id)
    local p = filePath(s, id)
    return readFileRaw(p) or readFileRaw(p .. ".bak")
end

net.on("g.bp.hi", function(pc)
    if common.netMode() ~= "listen" then return end
    local curSlot = slot()
    ensureSlotIsolation(curSlot)
    local id, old = idOf(pc)
    local line = readFile(curSlot, id) or (stored[id] and encode(stored[id], stored[id].rev or 0))
    if not line and old ~= id then
        line = readFile(curSlot, old)
        if line then
            log("PT|bp host adopts the old backpack of %s for %s", old, id)
            stored[id] = decode(line)
            writeFile(curSlot, id)
            if readFile(curSlot, id) then
                pcall(os.remove, filePath(curSlot, old) .. ".adopted")
                pcall(os.rename, filePath(curSlot, old), filePath(curSlot, old) .. ".adopted")
            end
        end
    end
    local rec = line and decode(line) or nil
    if rec then
        stored[id] = rec
        line = encode(rec, rec.rev or 0)
    end
    local rev = rec and (rec.rev or 0) or 0
    log("PT|bp host answers %s slot=%d rev=%d %s", id, curSlot, rev, rec and (count(rec) .. " items") or "new guest")
    net.toGuest(pc, "g.bp.rec", string.format("slot=%d|rev=%d|%s", curSlot, rev, line or "none"))
end)

net.on("g.bp.save", function(pc, line)
    if common.netMode() ~= "listen" or type(line) ~= "string" then return end
    local curSlot = slot()
    ensureSlotIsolation(curSlot)
    local id = idOf(pc)
    local incoming = decode(line)
    local prev = stored[id]
    -- Reject stale out-of-order saves when both have monotonic BP2 revisions
    if prev and (prev.rev or 0) > 0 and (incoming.rev or 0) > 0 and incoming.rev < prev.rev then
        log("PT|bp host ignored stale save from %s (rev %d < %d)", id, incoming.rev, prev.rev)
        return
    end
    stored[id] = incoming
    writeFile(curSlot, id)
    net.toGuest(pc, "g.bp.ack", tostring(incoming.rev or 0))
end)

-- The guest's items as a bag at the death spot: a normal lootable of the host, loot.lua's scan finds it and tells the guest.
net.on("g.bp.death", function(pc, line)
    if common.netMode() ~= "listen" then return end
    local curSlot = slot()
    ensureSlotIsolation(curSlot)
    local rec, id = decode(line), idOf(pc)
    -- Update stored backpack to empty on death so reconnecting doesn't duplicate dropped items!
    stored[id] = { bag = {}, hand = {}, hot = {}, rev = (rec.rev or 0) + 1 }
    writeFile(curSlot, id)
    if count(rec) == 0 then return end
    local pawn = valid(pc.Pawn) and pc.Pawn or (mcm() and mcm().CharacterActor)
    if not valid(pawn) then return end
    local l = pawn:K2_GetActorLocation()
    local cls = StaticFindObject(BAG)
    if not cls:IsValid() then pcall(LoadAsset, BAG); cls = StaticFindObject(BAG) end
    local gs = UEHelpers.GetGameplayStatics()
    local xf = { Rotation = { X = 0, Y = 0, Z = 0, W = 1 }, Translation = { X = l.X, Y = l.Y, Z = l.Z + 30 }, Scale3D = { X = 1, Y = 1, Z = 1 } }
    local a = gs:BeginDeferredActorSpawnFromClass(world(), cls, xf, 1, nil)
    pcall(function() a.ForceSpawnEvenifFailedChanceToLive = true end)
    a = gs:FinishSpawningActor(a, xf)
    if not valid(a) or not valid(a.InventoryContainer) then log("PT|error bp death bag not spawned for %s", id); return end
    local all = {}
    for _, e in ipairs(rec.bag) do all[#all + 1] = e end
    for _, e in ipairs(rec.hand) do all[#all + 1] = e end
    writeC(a.InventoryContainer, all, false)
    a.RolledOnOpenItems = true -- no random loot on top of the guest's
    ov.post(ov.nameOf(pc) .. "'s death crate dropped", "warn")
    log("PT|bp death bag for %s at %.0f,%.0f,%.0f with %d items", id, l.X, l.Y, l.Z, count(rec))
end)

-- Save alongside the host's own save, and isolate memory cache whenever host switches save slots or starts a new game.
local saving
pcall(RegisterHook, "/Script/PenDriverPro.BaseSaveGameManager:SaveGame", function(_, s) saving = s:get() end, function(_, ok)
    if safety.guest() or not ok:get() or not saving then return end
    slotSeen = saving
    ensureSlotIsolation(saving)
    for id in pairs(stored) do pcall(writeFile, saving, id) end
end)
pcall(RegisterHook, "/Script/PenDriverPro.BaseSaveGameManager:LoadGame", function(_, s)
    local ns = s:get()
    if slotSeen ~= ns then stored = {} end
    slotSeen, storedSlot = ns, ns
end)
pcall(RegisterHook, "/Script/PenDriverPro.BaseSaveGameManager:UserLoadGame", function(_, s)
    local ns = s:get()
    if slotSeen ~= ns then stored = {} end
    slotSeen, storedSlot = ns, ns
end)
pcall(RegisterHook, "/Script/PenDriverPro.BaseSaveGameManager:UserNewGame", function(_, s)
    local ns = s:get()
    stored = {}
    slotSeen, storedSlot = ns, ns
end)

-- guest --------------------------------------------------------------------------------------------------------------

local synced, lastBody, lastLine, lastAsk = false, nil, nil, 0
local localRev, ackedRev = 0, 0
local unsavedLine, unsavedBody, unsavedRev = nil, nil, 0
local hadSession, leftToMenu = false, false
local lastHostSlot = nil
local dirtyAt = nil
local applyingSelf = false
local pendingRec = nil          -- { rec, line, hostSlot, hostRev, arrivedAt, retries, overflow }
local restoredHot = nil         -- remembered hotbar map to re-bind once g.prog.pu expands 4 -> 8 shortcuts
local bagAddrCache, handAddrCache = nil, nil

local function refreshContainerAddrs()
    local m = im()
    if not valid(m) then bagAddrCache, handAddrCache = nil, nil; return false end
    local okB = valid(m.Inventory_Player)
    local okH = valid(m.Inventory_PlayerHand)
    bagAddrCache = okB and m.Inventory_Player:GetAddress() or nil
    handAddrCache = okH and m.Inventory_PlayerHand:GetAddress() or nil
    return okB and okH
end

local function guestCanTouchInventory()
    if not safety.guest() then return false end
    if not refreshContainerAddrs() then return false end
    local pc = UEHelpers.GetPlayerController()
    local c = mcm()
    -- Works both on foot (PDP_MainCharacter_C) AND seated inside BP_PlayerCarNew_C during zone travel!
    return (valid(pc) and valid(pc.Pawn)) or (valid(c) and valid(c.CharacterActor))
end

local function sendSave(rec, why)
    if not rec then return false end
    local body = encodeBody(rec)
    localRev = localRev + 1
    local line = encode(rec, localRev)
    lastBody, lastLine = body, line
    unsavedLine, unsavedBody, unsavedRev = line, body, localRev
    local sent = net.toHost("g.bp.save", line)
    if why then log("PT|bp guest save (%s) rev=%d items=%d sent=%s", why, localRev, count(rec), tostring(sent)) end
    return sent
end

local function finishRestore(rec, hostSlot, hostRev, sourceLabel)
    applyingSelf = true
    local ok, allFit, failCount = pcall(write, rec)
    applyingSelf = false
    if not ok then
        log("PT|error bp restore %s", tostring(allFit))
        return false
    end
    restoredHot = rec.hot
    if failCount and failCount > 0 then
        -- Grid is likely still starter size waiting for g.prog.pu (T2/T3 Backpack):
        -- DO NOT mark synced and DO NOT overwrite Host's saved backpack with a truncated copy!
        pendingRec = {
            rec = rec,
            hostSlot = hostSlot,
            hostRev = hostRev,
            arrivedAt = pendingRec and pendingRec.arrivedAt or os.clock(),
            retries = (pendingRec and pendingRec.retries or 0) + 1,
            overflow = true,
            sourceLabel = sourceLabel,
        }
        log("PT|bp guest restore had %d overflow item(s), holding record until backpack upgrade expands grid", failCount)
        return false
    end
    pendingRec = nil
    synced = true
    hadSession = true
    leftToMenu = false
    lastHostSlot = hostSlot
    localRev = math.max(localRev, hostRev or 0)
    local cur = read()
    lastBody = cur and encodeBody(cur) or encodeBody(rec)
    lastLine = cur and encode(cur, localRev) or encode(rec, localRev)
    if sourceLabel == "shadow" then
        -- Guest had a newer pre-travel change that didn't reach Host before disconnect: push it now!
        sendSave(cur or rec, "shadow-recovery")
        ov.post("Backpack synced (kept recent items)", "good")
    else
        unsavedLine, unsavedBody, unsavedRev = nil, nil, 0
        ackedRev = localRev
        log("PT|bp guest restored %d item(s) (slot=%s rev=%d)", count(rec), tostring(hostSlot), localRev)
        ov.post("Backpack restored from the host", "good")
    end
    return true
end

local function tryApplyPending(forceNow)
    if not pendingRec or synced then return end
    if not guestCanTouchInventory() then return end
    local prog = package.loaded["progression"]
    local puReady = not (prog and prog.playerUpgradesReady) or prog.playerUpgradesReady()
    local waited = os.clock() - (pendingRec.arrivedAt or os.clock())
    if not forceNow and not puReady and waited < 3.5 then
        return -- wait cleanly for g.prog.pu so T2/T3 backpack grid & 8-slot hotbar exist first!
    end
    if pendingRec.overflow and not forceNow and waited < 15.0 then
        -- Retry at most once per second while waiting for grid expansion
        if pendingRec.lastTryAt and os.clock() - pendingRec.lastTryAt < 1.0 then return end
        pendingRec.lastTryAt = os.clock()
    end
    local p = pendingRec
    local ok = finishRestore(p.rec, p.hostSlot, p.hostRev, p.sourceLabel)
    if not ok and p.overflow and waited >= 15.0 then
        -- Give up waiting after 15 s so normal saving can resume for what fit.
        log("PT|error bp guest restore overflow persisted after 15 s; resuming sync with fitted items")
        pendingRec = nil
        synced = true
        hadSession = true
        leftToMenu = false
        lastHostSlot = p.hostSlot
        localRev = math.max(localRev, p.hostRev or 0)
        local cur = read()
        lastBody = cur and encodeBody(cur) or nil
        lastLine = cur and encode(cur, localRev) or nil
    end
end

net.on("g.bp.ack", function(_, data)
    if not safety.guest() then return end
    local r = tonumber(data) or 0
    if r > ackedRev then ackedRev = r end
    if unsavedRev > 0 and ackedRev >= unsavedRev then
        unsavedLine, unsavedBody, unsavedRev = nil, nil, 0
    end
end)

net.on("g.bp.rec", function(_, raw)
    if synced then return end
    local hostSlot, hostRev, line
    local sS, rS, rest = (raw or ""):match("^slot=(%-?%d+)|rev=(%d+)|(.*)$")
    if sS then
        hostSlot, hostRev, line = tonumber(sS), tonumber(rS) or 0, rest
    else
        hostSlot, hostRev, line = nil, 0, raw or "none"
    end

    local slotChanged = (lastHostSlot ~= nil and hostSlot ~= nil and hostSlot ~= lastHostSlot)
    if leftToMenu or slotChanged then
        unsavedLine, unsavedBody, unsavedRev = nil, nil, 0
        localRev, ackedRev = 0, 0
    end

    -- Same save-slot travel recovery: if we flushed items right before travel and Host unloaded before persisting them,
    -- our shadow (unsavedRev > hostRev) is strictly newer than Host's disk copy!
    local cur = guestCanTouchInventory() and read() or nil
    local curBody = cur and encodeBody(cur) or nil
    if unsavedLine and not leftToMenu and not slotChanged and unsavedRev > hostRev then
        local shadowRec = decode(unsavedLine)
        if curBody and curBody == unsavedBody then
            -- Current live inventory already holds our newer state; push it straight to Host!
            synced, hadSession, leftToMenu, lastHostSlot = true, true, false, hostSlot
            localRev = math.max(localRev, unsavedRev)
            sendSave(cur, "pre-travel-kept")
            log("PT|bp guest kept live newer backpack over host rev=%d (local rev=%d)", hostRev, localRev)
            return
        elseif count(shadowRec) > 0 or line == "none" then
            pendingRec = { rec = shadowRec, hostSlot = hostSlot, hostRev = unsavedRev, arrivedAt = os.clock(), sourceLabel = "shadow" }
            tryApplyPending(false)
            return
        end
    end

    if line ~= "none" and line ~= "" then
        local rec = decode(line)
        pendingRec = { rec = rec, hostSlot = hostSlot, hostRev = math.max(hostRev, rec.rev or 0), arrivedAt = os.clock(), sourceLabel = "host" }
        tryApplyPending(false)
        return
    end

    -- Host has no saved backpack for this guest on this save slot yet.
    if leftToMenu or slotChanged then
        applyingSelf = true
        pcall(clear)
        applyingSelf = false
        log("PT|bp guest cleared stale backpack for fresh save (slot=%s)", tostring(hostSlot))
    else
        log("PT|bp guest is new to this host (slot=%s)", tostring(hostSlot))
    end
    synced, hadSession, leftToMenu, lastHostSlot = true, true, false, hostSlot
    localRev, ackedRev = 0, 0
    unsavedLine, unsavedBody, unsavedRev = nil, nil, 0
    local nowRec = guestCanTouchInventory() and read() or nil
    lastBody = nowRec and encodeBody(nowRec) or nil
    lastLine = nowRec and encode(nowRec, localRev) or nil
    if nowRec and count(nowRec) > 0 then
        sendSave(nowRec, "initial")
    end
end)

-- Called by loot.lua's ItemContainer slot hooks when any slot changes: schedules an immediate ~200 ms save!
function M.markDirty(addr)
    if applyingSelf or not synced or not safety.guest() then return end
    if addr and (addr == bagAddrCache or addr == handAddrCache) then
        dirtyAt = os.clock()
    end
end

-- Called by progression.lua right after g.prog.pu applies backpack/hotbar upgrades on Guest.
function M.onPlayerUpgradesApplied()
    if not safety.guest() then return end
    if pendingRec and not synced then
        tryApplyPending(true)
    elseif synced and restoredHot then
        -- Re-bind hotbar slots 5..8 if the hotbar expanded from 4 -> 8 after restore!
        pcall(applyHotbar, restoredHot, nil)
    end
end

-- Called by progression.lua when wiping guest state on RB_MainMenu.
function M.onMenuReset()
    synced, lastBody, lastLine, dirtyAt, pendingRec, restoredHot = false, nil, nil, nil, nil, nil
    unsavedLine, unsavedBody, unsavedRev = nil, nil, 0
    localRev, ackedRev, leftToMenu, lastHostSlot = 0, 0, true, nil
end

-- Called by health.lua when the guest dies.
function M.died(pre)
    if not (safety.guest() and synced) then return end
    local rec = (type(pre) == "string" and pre ~= "") and decode(pre) or read()
    local line = rec and encode(rec, localRev + 1) or (pre or "")
    net.toHost("g.bp.death", line)
    applyingSelf = true
    pcall(clear)
    applyingSelf = false
    localRev = localRev + 1
    lastBody, lastLine = nil, nil
    unsavedLine, unsavedBody, unsavedRev = nil, nil, 0
    log("PT|bp guest dropped its backpack (%d bytes)", #line)
    ov.post("Backpack dropped as a death crate", "warn")
end

-- health.lua: snapshot from before the game's own death penalty ran on the guest.
function M.pre() return lastLine or unsavedLine end

-- Flush immediately to Host (called by transition.lua on fade/load/LoadMapPre and progression.lua on run-failure penalty).
function M.flushNow(reason)
    if not (safety.guest() and synced) then return end
    if not guestCanTouchInventory() then return end
    local rec = read()
    if not rec then return end
    local body = encodeBody(rec)
    if body ~= lastBody or unsavedLine ~= nil then
        sendSave(rec, reason or "flush")
    end
end
function M.flush() M.flushNow("penalty") end

local lastSlowPoll = 0
local function tick()
    if not safety.guest() then
        synced, lastBody, lastLine, dirtyAt, pendingRec = false, nil, nil, nil, nil
        return
    end
    if not guestCanTouchInventory() then return end
    if pendingRec and not synced then
        tryApplyPending(false)
        return
    end
    if not synced then
        if os.clock() - lastAsk >= 2.0 then
            lastAsk = os.clock()
            net.toHost("g.bp.hi", "")
        end
        return
    end
    local now = os.clock()
    local wantCheck = (dirtyAt ~= nil and now - dirtyAt >= 0.15) or (now - lastSlowPoll >= 1.0)
    if not wantCheck then return end
    dirtyAt = nil
    lastSlowPoll = now
    local rec = read()
    if not rec then return end
    local body = encodeBody(rec)
    if body ~= lastBody then
        sendSave(rec)
    end
end

-- Flush right BEFORE leaving a map as Guest so zero items picked up in the last 200 ms are lost!
RegisterLoadMapPreHook(function()
    pcall(function()
        if safety.guest() and synced then
            M.flushNow("loadmap-pre")
        end
    end)
    bagAddrCache, handAddrCache, dirtyAt = nil, nil, nil
end)

-- A map change frees what we hold; ask again once the new world's InventoryManager is ready.
RegisterLoadMapPostHook(function()
    synced, lastBody, lastLine, pendingRec, dirtyAt, lastAsk = false, nil, nil, nil, nil, 0
    bagAddrCache, handAddrCache = nil, nil
    local w = world()
    if valid(w) and w:GetFName():ToString() == "RB_MainMenu" and hadSession then
        M.onMenuReset()
    end
end)

LoopInGameThreadWithDelay(200, function()
    local ok, err = pcall(tick)
    if not ok then log("PT|error bp %s", tostring(err)) end
end)

return M
