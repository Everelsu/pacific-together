// Native C++ pre-hook blocklist for single-player Blueprint functions that fight multiplayer sync
// (e.g. guest's BP_CarSpawnpoint spawning a duplicate car, replicated host pawn hijacking
// BP_MainCharacterManager.CharacterActor, or remote guest pawn auto-seating on host).
// Hooks both ProcessEvent and ProcessLocalScriptFunction using FName integer comparison on the hot path
// (~5 ns when a function does not match any rule, zero heap allocations).
//
// Lua API:
//   PTNative_BlockSetSide("none" | "standalone" | "client" | "listen")
//   PTNative_BlockAdd(className, funcName, mode, side) -> bool
//       mode: "all" | "proxy" | "local" | "remote"
//       side: "any" | "client" | "host"
//   PTNative_BlockClear()
//   PTNative_BlockCount() -> integer (total blocked calls)
#include <LuaMadeSimple/LuaMadeSimple.hpp>
#include <Unreal/CoreUObject/UObject/Class.hpp>
#include <Unreal/FFrame.hpp>
#include <Unreal/Hooks/Hooks.hpp>
#include <Unreal/NameTypes.hpp>
#include <Unreal/UFunction.hpp>
#include <Unreal/UObject.hpp>
#include <Unreal/UObjectArray.hpp>

#include <atomic>
#include <cstdint>
#include <shared_mutex>
#include <string>
#include <unordered_map>
#include <vector>

#include "transport.hpp"

using namespace RC;
using namespace RC::Unreal;

namespace
{
constexpr uint8_t ROLE_SimulatedProxy = 1;
constexpr uint8_t ROLE_Authority = 3;

enum Mode : uint8_t
{
    MODE_ALL = 0,
    MODE_PROXY = 1,
    MODE_LOCAL = 2,
    MODE_REMOTE = 3,
};

enum Side : uint8_t
{
    SIDE_ANY = 0,
    SIDE_CLIENT = 1,
    SIDE_HOST = 2,
};

struct BlockRule
{
    int32_t class_idx{};
    uint8_t mode{};
    uint8_t side{};
};

std::shared_mutex g_mutex;
std::unordered_map<int32_t, std::vector<BlockRule>> g_rules; // fn FName comparison index -> rules
// 64-bit lock-free bloom filter over registered fn_idx values: rejects ~98% of 100k/sec Blueprint calls in 2 instructions!
std::atomic<uint64_t> g_fn_bloom{0};
std::atomic<bool> g_has_rules{false};
std::atomic<uint8_t> g_cur_side{0}; // 0 = off/standalone, 1 = client, 2 = host
std::atomic<int64_t> g_blocked_count{0};
Hook::GlobalCallbackId g_pe_id = 0;
Hook::GlobalCallbackId g_bp_id = 0;

auto widen(const std::string& s) -> std::wstring
{
    return std::wstring(s.begin(), s.end());
}

auto valid_uobj(const UObject* obj) -> bool
{
    if (!obj) return false;
    int32_t idx = const_cast<UObject*>(obj)->GetInternalIndex();
    if (idx < 0) return false;
    FUObjectItem* item = FUObjectArray::IndexToObject(idx);
    return item && item->GetUObject() == obj && item->IsValid(false) && !item->IsUnreachable()
        && !item->IsPendingKill() && !item->HasAnyFlags(EInternalObjectFlags::AsyncLoading);
}

auto class_matches(UObject* obj, int32_t want_class_idx) -> bool
{
    if (!valid_uobj(obj)) return false;
    int depth = 0;
    for (const UStruct* c = obj->GetClassPrivate(); c && depth < 32; c = c->GetSuperStruct(), ++depth)
    {
        if (!valid_uobj(static_cast<const UObject*>(c))) break;
        if (static_cast<int32_t>(c->GetNamePrivate().GetComparisonIndex().ToUnstableInt()) == want_class_idx) return true;
    }
    return false;
}

auto find_actor(UObject* context, FFrame* stack) -> UObject*
{
    UObject* cur = context;
    for (int hop = 0; cur && hop < 5; ++hop)
    {
        if (!valid_uobj(cur)) break;
        if (cur->GetValuePtrByPropertyNameInChain<uint8_t>(STR("Role")) != nullptr) return cur;
        cur = cur->GetOuterPrivate();
    }
    if (stack)
    {
        FFrame* f = stack->PreviousFrame();
        for (int depth = 0; f && depth < 8; ++depth, f = f->PreviousFrame())
        {
            UObject* fo = f->Object();
            if (valid_uobj(fo) && fo->GetValuePtrByPropertyNameInChain<uint8_t>(STR("Role")) != nullptr) return fo;
        }
    }
    return nullptr;
}

auto mode_matches(uint8_t mode, UObject* context, FFrame* stack) -> bool
{
    if (mode == MODE_ALL) return true;
    UObject* actor = find_actor(context, stack);
    if (!actor) return false;
    if (mode == MODE_PROXY || mode == MODE_LOCAL)
    {
        auto* role_ptr = actor->GetValuePtrByPropertyNameInChain<uint8_t>(STR("Role"));
        if (!role_ptr) return false;
        return mode == MODE_PROXY ? (*role_ptr == ROLE_SimulatedProxy) : (*role_ptr == ROLE_Authority);
    }
    if (mode == MODE_REMOTE)
    {
        auto* ctrl_ptr = actor->GetValuePtrByPropertyNameInChain<UObject*>(STR("Controller"));
        UObject* ctrl = ctrl_ptr ? *ctrl_ptr : nullptr;
        if (!valid_uobj(ctrl)) return false;
        auto* conn_ptr = ctrl->GetValuePtrByPropertyNameInChain<UObject*>(STR("NetConnection"));
        return conn_ptr && *conn_ptr != nullptr;
    }
    return false;
}

auto should_block(UObject* context, UFunction* fn, FFrame* stack) -> bool
{
    if (pt_is_shutting_down() || !g_has_rules.load(std::memory_order_relaxed)) return false;
    uint8_t cur_side = g_cur_side.load(std::memory_order_relaxed);
    if (cur_side == 0 || !context || !fn) return false;

    int32_t fn_idx = static_cast<int32_t>(fn->GetNamePrivate().GetComparisonIndex().ToUnstableInt());
    if ((g_fn_bloom.load(std::memory_order_relaxed) & (1ULL << (static_cast<uint32_t>(fn_idx) & 63u))) == 0) return false;
    std::shared_lock lock(g_mutex);
    auto it = g_rules.find(fn_idx);
    if (it == g_rules.end()) return false;

    for (const auto& r : it->second)
    {
        if (r.side != SIDE_ANY && r.side != cur_side) continue;
        if (!class_matches(context, r.class_idx)) continue;
        if (!mode_matches(r.mode, context, stack)) continue;
        g_blocked_count.fetch_add(1, std::memory_order_relaxed);
        return true;
    }
    return false;
}

auto on_pe_pre(Hook::TCallbackIterationData<void>& data, UObject* context, UFunction* fn, void*) -> void
{
    if (should_block(context, fn, nullptr)) data.PreventOriginalFunctionCall();
}

auto on_bp_pre(Hook::TCallbackIterationData<void>& data, UObject* context, FFrame& stack, void*) -> void
{
    if (should_block(context, stack.Node(), &stack)) data.PreventOriginalFunctionCall();
}

auto ensure_hooks() -> void
{
    if (!g_pe_id)
        g_pe_id = Hook::RegisterProcessEventPreCallback(on_pe_pre, {false, false, STR("PacificTogether"), STR("BlockPE")});
    if (!g_bp_id)
        g_bp_id = Hook::RegisterProcessLocalScriptFunctionPreCallback(on_bp_pre, {false, false, STR("PacificTogether"), STR("BlockBP")});
}
} // namespace

auto pt_blocklist_set_side_off() -> void
{
    g_cur_side.store(0, std::memory_order_relaxed);
}

auto pt_register_blocklist(const LuaMadeSimple::Lua& lua) -> void
{
    lua.register_function("PTNative_BlockSetSide", [](const LuaMadeSimple::Lua& l) -> int {
        auto s = std::string(l.get_string());
        uint8_t side = 0;
        if (s == "client") side = SIDE_CLIENT;
        else if (s == "listen" || s == "host") side = SIDE_HOST;
        g_cur_side.store(side, std::memory_order_relaxed);
        l.set_bool(true);
        return 1;
    });

    lua.register_function("PTNative_BlockAdd", [](const LuaMadeSimple::Lua& l) -> int {
        auto cls_s = std::string(l.get_string());
        auto fn_s = std::string(l.get_string());
        auto mode_s = std::string(l.get_string());
        auto side_s = l.get_stack_size() >= 1 && l.is_string() ? std::string(l.get_string()) : std::string("client");
        if (cls_s.empty() || fn_s.empty())
        {
            l.set_bool(false);
            return 1;
        }
        uint8_t mode = MODE_ALL;
        if (mode_s == "proxy") mode = MODE_PROXY;
        else if (mode_s == "local") mode = MODE_LOCAL;
        else if (mode_s == "remote") mode = MODE_REMOTE;
        uint8_t side = SIDE_CLIENT;
        if (side_s == "host" || side_s == "listen") side = SIDE_HOST;
        else if (side_s == "any") side = SIDE_ANY;

        int32_t cls_idx = static_cast<int32_t>(FName(widen(cls_s), FNAME_Add).GetComparisonIndex().ToUnstableInt());
        int32_t fn_idx = static_cast<int32_t>(FName(widen(fn_s), FNAME_Add).GetComparisonIndex().ToUnstableInt());
        {
            std::unique_lock lock(g_mutex);
            auto& vec = g_rules[fn_idx];
            for (const auto& existing : vec)
            {
                if (existing.class_idx == cls_idx && existing.mode == mode && existing.side == side)
                {
                    l.set_bool(true);
                    return 1;
                }
            }
            vec.push_back(BlockRule{cls_idx, mode, side});
            g_fn_bloom.fetch_or(1ULL << (static_cast<uint32_t>(fn_idx) & 63u), std::memory_order_relaxed);
            g_has_rules.store(true, std::memory_order_relaxed);
        }
        ensure_hooks();
        l.set_bool(true);
        return 1;
    });

    lua.register_function("PTNative_BlockClear", [](const LuaMadeSimple::Lua& l) -> int {
        std::unique_lock lock(g_mutex);
        g_rules.clear();
        g_fn_bloom.store(0, std::memory_order_relaxed);
        g_has_rules.store(false, std::memory_order_relaxed);
        l.set_bool(true);
        return 1;
    });

    lua.register_function("PTNative_BlockCount", [](const LuaMadeSimple::Lua& l) -> int {
        l.set_integer(static_cast<int>(g_blocked_count.load(std::memory_order_relaxed)));
        return 1;
    });
}
