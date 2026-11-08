local function context(mode, intents, clockFeature)
    local s = { time = 0, mode = mode, active = false, clockReady = true, sent = {}, warnings = {}, pre = {}, post = {}, tasks = {}, hooks = {} }
    local function object(t)
        t = t or {}; t.IsValid = function() return true end; t.HasAnyInternalFlags = function() return false end
        return t
    end
    local ls = object({ FadeGoal = 0, viewport = false })
    ls.StatusBox = { SetRenderOpacity = function(_, n) ls.opacity = n end }
    ls.CurrentStatusSwitcher = { SetActiveWidgetIndex = function() end }
    ls.CurrentStateText = { SetText = function(_, v) ls.text = v end }
    function ls:IsInViewport() return self.viewport end
    function ls:AddToViewport() self.viewport = true end
    function ls:RemoveFromParent() self.viewport = false end
    function ls:K2_OnBeginLoad() end
    local pawn = object({ IsA = function() return true end })
    local pc = object({ Pawn = pawn, PlayerCameraManager = object({ StartCameraFade = function() end }) })
    local world = object({ NetDriver = object({ ServerConnection = object() }), GetFullName = function() return 'world' end })
    local handlers, net = {}, {}
    function net.guests() return s.noGuest and {} or { pc } end
    function net.peerSupports(_, feature) return feature == 'world-clock' and clockFeature end
    function net.hostSupports(feature) return feature == 'intents' and intents end
    function net.lifecycle() return s.active and 'active' or 'loading' end
    function net.on(k, fn) handlers[k] = fn end
    function net.toGuests(_, data) s.sent[#s.sent + 1] = data end
    function net.toGuest(_, _, data) s.sent[#s.sent + 1] = data end
    local common = { log = function() end, first = function() return { LoadingScreenUserWidget = ls } end,
        netMode = function() return s.mode end, resolve = function(o) return o end, lease = function(o) return o end,
        defer = function(_, fn) s.tasks[#s.tasks + 1] = fn end }
    local modules = { common = common, net = net, safety = {}, worldclock = {
        ready = function() return s.clockReady end, begin = function() s.clockStarted = true end },
        overlay = { other = function() return 'Partner' end, transition = function() end,
            post = function(message, kind) if kind == 'warn' then s.warnings[#s.warnings + 1] = message end end },
        UEHelpers = { GetWorld = function() return world end, GetPlayerController = function() return pc end,
            GetGameplayStatics = function() return { GetCurrentLevelName = function() return { ToString = function() return 'Zone' end } end } end } }
    local env = setmetatable({ require = function(name) return assert(modules[name]) end,
        os = { clock = function() return s.time end, getenv = function() end },
        package = { loaded = { session = { wanted = function() return true end } } },
        FText = function(v) return v end, EInternalObjectFlags = { PendingKill = 1 }, StaticFindObject = function() return {} end,
        RegisterHook = function(path, fn) s.hooks[path] = fn end,
        RegisterLoadMapPreHook = function(fn) s.pre[#s.pre + 1] = fn end,
        RegisterLoadMapPostHook = function(fn) s.post[#s.post + 1] = fn end,
        LoopInGameThreadWithDelay = function(_, fn) s.tick = fn end }, { __index = _G })
    s.module = assert(loadfile('mod/PacificTogether/Scripts/transition.lua', 't', env))()
    function s.load() for _, fn in ipairs(s.pre) do fn() end; for _, fn in ipairs(s.post) do fn() end end
    function s.deferred() local tasks = s.tasks; s.tasks = {}; for _, fn in ipairs(tasks) do fn() end end
    function s.levelReady() s.hooks['/Game/UI/System/LoadingScreen.LoadingScreen_C:K2_OnLevelReady']({ get = function() return ls end }) end
    function s.go() handlers['g.trans'](pc, 'go') end
    function s.ready() net.ready(pc) end
    s.screen = ls
    return s
end

local s = context('listen', true, false)
s.tick(); s.load(); s.active = true; s.ready()
assert(s.sent[#s.sent] == 'load', 'ready before the host level must not release the guest')
s.levelReady(); s.tick()
assert(not s.module.state().holding and s.sent[#s.sent] == 'go', 'early baseline stranded host loading screen')

s = context('listen', true, false)
s.tick(); s.load(); s.levelReady(); s.time = 61; s.tick()
assert(s.module.state().holding and s.screen.FadeGoal == 1, 'released an incomplete world at the old 60-second timeout')
s.active = true; s.tick(); assert(not s.module.state().holding)

s = context('listen', true, true)
s.tick(); s.load(); s.levelReady(); s.clockReady = false; s.time = 151; s.tick()
assert(not s.module.state().holding and #s.warnings == 1, 'timeout must warn and release even without clock acknowledgement')

s = context('listen', true, false)
s.tick(); s.load(); s.levelReady(); s.noGuest = true; s.time = 151; s.tick()
assert(not s.module.state().holding and #s.warnings == 1, 'disconnected guest stranded host')

s = context('client', true, false)
s.load(); s.go(); s.deferred()
assert(not s.screen.viewport and s.module.state().phase == nil, 'delayed post-load task reopened a released screen')
s.load(); s.deferred(); s.active = true; s.tick(); s.time = 4; s.tick()
assert(s.screen.viewport and s.module.state().phase == 'load', 'guest released before host go')
s.go(); assert(not s.screen.viewport)
s.load(); s.load(); s.go(); s.deferred()
assert(not s.screen.viewport, 'old load task reopened the screen in the next world')

s = context('client', false, false)
s.load(); s.deferred(); s.tick(); s.time = 4; s.tick()
assert(not s.screen.viewport, 'legacy host fallback stopped working')
print('PASS transition: early baseline, long baseline, bounded timeout/disconnect, ordered release and stale deferred tasks')

local f = assert(io.open('mod/PacificTogether/Scripts/visual.lua', 'rb')); local source = f:read('*a'); f:close()
local code = assert(source:match('(local function hostTick%(%).-)%s*local helloFor'))
local sent, queue, active = 0, {}, false
for i = 1, 8 do queue[i] = 'A\nprop' .. i end
local env = setmetatable({ beat = 11, M = { ready = true, zone = false }, queue = queue,
    hookPaint = function() end, mapName = function() return 'Zone' end,
    net = { guests = function() return { {} } end, lifecycle = function() return active and 'active' or 'loading' end,
        toGuests = function() sent = sent + 1 end } }, { __index = _G })
local tick = assert(load(code .. '\nreturn hostTick', 'visual host tick', 't', env))()
tick(); assert(sent == 4 and #queue == 4, 'initial baseline should use four bounded batches')
active = true; tick(); assert(sent == 4, 'runtime traffic budget changed')
tick(); assert(sent == 5 and #queue == 3, 'runtime should retain one batch per 500 ms')
print('PASS visual: initial batch throughput and unchanged runtime rate')
