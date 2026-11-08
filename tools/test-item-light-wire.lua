local function section(file, first, last)
    local f = assert(io.open(file, 'rb')); local s = f:read('*a'); f:close()
    local a = assert(s:find(first, 1, true)); local b = assert(s:find(last, a + #first, true))
    return s:sub(a, b - 1)
end
local pc = { GetAddress = function() return 1 end, IsValid = function() return true end }
local supported, sent = false, nil
local M = { hostSupports = function() return supported end, peerSupports = function() return supported end }
local function send(_, kind, data) sent = { kind, data }; return true end
local env = setmetatable({
    M = M, localPC = function() return pc end, protected = function() return false end,
    legacyItems = function(data) return data end,
    PTNative_MsgToHost = send, PTNative_MsgToGuest = send,
    byKind = {}, byAt = 0, os = { clock = function() return 0 end, getenv = function() return 'noflow' end },
}, { __index = _G })
assert(load(section('mod/PacificTogether/Scripts/net.lua', 'function M.toHost', '-- Host -> guest flow control'), 'toHost', 't', env))()
assert(load(section('mod/PacificTogether/Scripts/net.lua', 'function M.toGuest', '-- queued messages also go out'), 'toGuest', 't', env))()
local payload = 'N|/Game/Items/Flare|1|2|3|/Game/Items/Flare:d42:l1'
for _, feature in ipairs({ false, true }) do
    supported = feature
    M.toHost('g.loot.b', payload)
    assert(sent[2] == (feature and payload or payload:gsub(':l1', '')), 'guest sent an unnegotiated light property')
    M.toGuest(pc, 'g.loot.b', payload)
    assert(sent[2] == (feature and payload or payload:gsub(':l1', '')), 'host sent an unnegotiated light property')
end
supported = false
M.toGuest(pc, 'g.radio.s', 'title:l1'); assert(sent[2] == 'title:l1', 'non-item payload changed')
local validate = section('mod/PacificTogether/Scripts/loot.lua', 'validItemSpec=function', 'local function validLayout')
local valid = assert(load(validate .. 'return validItemSpec'))()
local base = '/Game/Items/Flare'
assert(valid(base .. ':d42:l0', base) and valid(base .. ':d42:l1', base))
assert(not valid(base .. ':l2', base) and not valid(base .. ':l1:l0', base) and not valid(base .. ':l1e999', base))
print('PASS item light wire: capability filtering, unrelated payloads, bool validation and duplicates')
