// Drops chosen UFunction calls on chosen objects before they run. The game's single-player managers broadcast to every
// character in the process (e.g. BP_MainCharacterManager.CommandEnterCar), so without this the other player's character
// on each side runs the local player's enter-car, storm and feedback code. Lua passes object addresses (UObject:GetAddress()).
//   PTNative_Mute(address, "Fn A|Fn B")   short UFunction names, exact match
//   PTNative_Unmute(address)
//   PTNative_MuteClear()                  e.g. before a map change, so a reused address is never muted by accident
//   PTNative_MuteCount() -> calls dropped so far (for tests)
//   PTNative_MediaTime(player) -> ms   UMediaPlayer::GetTime / Seek(FTimespan): Lua cannot read or build an FTimespan (no reflected
//   PTNative_MediaSeek(player, ms)     properties), the shared radio needs the song position (radio.lua)
#include <LuaMadeSimple/LuaMadeSimple.hpp>
#include <Unreal/Hooks/Hooks.hpp>
#include <Unreal/UObject.hpp>
#include <Unreal/CoreUObject/UObject/Class.hpp>
#include <Unreal/NameTypes.hpp>
#include <Unreal/UObjectGlobals.hpp>

#include <algorithm>
#include <atomic>
#include <cstdint>
#include <cstring>
#include <mutex>
#include <string>
#include <unordered_map>
#include <vector>

#include "transport.hpp"

using namespace RC;
using namespace RC::Unreal;

namespace
{
std::mutex g_mutex;
std::unordered_map<UObject*, std::vector<int32_t>> g_muted;
// Lock-free fast filter for the 99.99% of ProcessEvent calls on unmuted objects (typically 1-6 muted objects total).
static constexpr size_t FAST_CAP = 16;
std::atomic<UObject*> g_fast_objs[FAST_CAP]{};
std::atomic<size_t> g_fast_count{0};
std::atomic<bool> g_fast_overflow{false};
std::atomic<bool> g_any{false};
long long g_dropped = 0;
Hook::GlobalCallbackId g_id = 0;

auto sync_fast_locked() -> void
{
    size_t n = 0;
    bool overflow = false;
    for (const auto& [obj, _] : g_muted)
    {
        if (n < FAST_CAP) g_fast_objs[n++].store(obj, std::memory_order_relaxed);
        else { overflow = true; break; }
    }
    for (size_t i = n; i < FAST_CAP; ++i) g_fast_objs[i].store(nullptr, std::memory_order_relaxed);
    g_fast_count.store(n, std::memory_order_relaxed);
    g_fast_overflow.store(overflow, std::memory_order_relaxed);
    g_any.store(!g_muted.empty(), std::memory_order_relaxed);
}

auto on_pre(Hook::TCallbackIterationData<void>& data, UObject* context, UFunction* function, void*) -> void
{
    if (pt_is_shutting_down() || !g_any.load(std::memory_order_relaxed) || !context || !function) return;
    if (!g_fast_overflow.load(std::memory_order_relaxed))
    {
        const size_t n = g_fast_count.load(std::memory_order_relaxed);
        bool hit = false;
        for (size_t i = 0; i < n; ++i)
        {
            if (g_fast_objs[i].load(std::memory_order_relaxed) == context) { hit = true; break; }
        }
        if (!hit) return;
    }
    const int32_t fn_idx = static_cast<int32_t>(function->GetNamePrivate().GetComparisonIndex().ToUnstableInt());
    std::lock_guard lock(g_mutex);
    auto it = g_muted.find(context);
    if (it == g_muted.end()) return;
    for (int32_t idx : it->second)
    {
        if (idx == fn_idx) { data.PreventOriginalFunctionCall(); ++g_dropped; return; }
    }
}

auto ensure_hook() -> void
{
    if (!g_id) g_id = Hook::RegisterProcessEventPreCallback(on_pre, {false, false, STR("PacificTogether"), STR("Mute")});
}
// UMediaPlayer: GetTime() has no parameters (the FTimespan return value, in ticks of 100 ns, is at offset 0); Seek(FTimespan) is
// the first parameter at offset 0 followed by a bool return value
auto media_call(uintptr_t address, const wchar_t* name, int64_t* ticks) -> bool
{
    auto* mp = reinterpret_cast<UObject*>(address);
    auto* fn = address ? UObjectGlobals::StaticFindObject<UFunction*>(nullptr, nullptr, name) : nullptr;
    if (!mp || !fn) return false;
    std::vector<unsigned char> parms(std::max<size_t>(fn->GetStructureSize(), 16), 0);
    if (*ticks >= 0) std::memcpy(parms.data(), ticks, sizeof(int64_t));
    mp->ProcessEvent(fn, parms.data());
    if (*ticks < 0) std::memcpy(ticks, parms.data(), sizeof(int64_t));
    return true;
}
} // namespace

auto pt_mute_shutdown() -> void
{
    std::lock_guard lock(g_mutex);
    g_muted.clear();
    sync_fast_locked();
}

auto pt_register_mute(const LuaMadeSimple::Lua& lua) -> void
{
    lua.register_function("PTNative_Mute", [](const LuaMadeSimple::Lua& l) -> int {
        auto address = static_cast<uintptr_t>(l.get_integer());
        auto names = std::string(l.get_string());
        std::vector<int32_t> list;
        size_t pos = 0;
        while (pos <= names.size())
        {
            auto bar = names.find('|', pos);
            auto part = names.substr(pos, bar == std::string::npos ? std::string::npos : bar - pos);
            if (!part.empty())
            {
                std::wstring wp(part.begin(), part.end());
                list.push_back(static_cast<int32_t>(FName(wp, FNAME_Add).GetComparisonIndex().ToUnstableInt()));
            }
            if (bar == std::string::npos) break;
            pos = bar + 1;
        }
        bool ok = address != 0 && !list.empty();
        if (ok)
        {
            std::lock_guard lock(g_mutex);
            g_muted[reinterpret_cast<UObject*>(address)] = std::move(list);
            sync_fast_locked();
            ensure_hook();
        }
        l.set_bool(ok);
        return 1;
    });
    lua.register_function("PTNative_Unmute", [](const LuaMadeSimple::Lua& l) -> int {
        auto address = static_cast<uintptr_t>(l.get_integer());
        std::lock_guard lock(g_mutex);
        bool had = g_muted.erase(reinterpret_cast<UObject*>(address)) > 0;
        sync_fast_locked();
        l.set_bool(had);
        return 1;
    });
    lua.register_function("PTNative_MuteClear", [](const LuaMadeSimple::Lua& l) -> int {
        std::lock_guard lock(g_mutex);
        g_muted.clear();
        sync_fast_locked();
        l.set_bool(true);
        return 1;
    });
    lua.register_function("PTNative_MediaTime", [](const LuaMadeSimple::Lua& l) -> int {
        int64_t t = -1;
        if (media_call(static_cast<uintptr_t>(l.get_integer()), STR("/Script/MediaAssets.MediaPlayer:GetTime"), &t)) l.set_integer(t / 10000);
        else l.set_integer(-1);
        return 1;
    });
    lua.register_function("PTNative_MediaSeek", [](const LuaMadeSimple::Lua& l) -> int {
        auto address = static_cast<uintptr_t>(l.get_integer());
        int64_t t = l.get_integer() * 10000;
        l.set_bool(t >= 0 && media_call(address, STR("/Script/MediaAssets.MediaPlayer:Seek"), &t));
        return 1;
    });
    lua.register_function("PTNative_MuteCount", [](const LuaMadeSimple::Lua& l) -> int {
        std::lock_guard lock(g_mutex);
        l.set_integer(g_dropped);
        return 1;
    });
}
