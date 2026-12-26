-- C++ pre-hook blocklist (blocklist.cpp): cancels single-player Blueprint calls at the source before their body runs,
-- preventing duplicate local car spawns, replicated pawn hijacking BP_MainCharacterManager.CharacterActor, and remote
-- guest auto-seating at the wheel on travel. Inert in single player (PTNative_BlockSetSide("standalone")).
local common = require("common")
local log = common.log

local M = {}
if os.getenv("PT_MUTATE") == "noblocklist" or not PTNative_BlockAdd then return M end

local RULES = {
    -- Guest's level car spawnpoint would spawn a second local car under the host's replicated one (then destroyed by dedupe)
    { cls = "BP_CarSpawnpoint_C", fn = "ReceiveBeginPlay", mode = "all", side = "client" },
    -- Host's replicated character arriving on guest runs single-player setup and steals BP_MainCharacterManager.CharacterActor
    { cls = "PDP_MainCharacter_C", fn = "ReceiveBeginPlay", mode = "proxy", side = "client" },
    -- On listen host, a newly spawned/possessed guest character tries to auto-seat at the wheel during travel
    { cls = "PDP_MainCharacter_C", fn = "CommandEnterCar", mode = "remote", side = "host" },
}

local added = 0
for _, r in ipairs(RULES) do
    if PTNative_BlockAdd(r.cls, r.fn, r.mode, r.side) then added = added + 1 end
end
log("PT|blocklist registered %d native pre-hook rules", added)

local lastSide = ""
local function syncSide()
    local m = common.netMode()
    if m ~= lastSide then
        lastSide = m
        PTNative_BlockSetSide(m)
    end
end

RegisterLoadMapPreHook(function() lastSide = ""; pcall(syncSide) end)
RegisterLoadMapPostHook(function() lastSide = ""; pcall(syncSide) end)
LoopInGameThreadWithDelay(250, function() pcall(syncSide) end)

return M
