// Native Wwise AK::SoundEngine query & seek for millisecond-accurate stock radio synchronization.
// Dynamically resolves decorated C++ exports from the running game executable; fails soft (-1 / false) if absent.
#define NOMINMAX
#define WIN32_LEAN_AND_MEAN
#include <Windows.h>

#include <cstdint>
#include <string>

#include "transport.hpp"

using RC::LuaMadeSimple::Lua;

namespace
{
using GetPlayingIDsFn = int (*)(uint64_t gameObject, uint32_t& count, uint32_t* out);
using GetEventIDFn = uint32_t (*)(uint32_t pid);
using GetPosFn = int (*)(uint32_t pid, int32_t* outMs, bool extrapolate);
using SeekFn = int (*)(uint32_t eventId, uint64_t gameObject, int32_t ms, bool nearestMarker, uint32_t pid);

static GetPlayingIDsFn g_playing = nullptr;
static GetEventIDFn g_event_of = nullptr;
static GetPosFn g_pos = nullptr;
static SeekFn g_seek = nullptr;
static bool g_resolved = false;

static auto resolve_wwise() -> void
{
    if (g_resolved) return;
    g_resolved = true;
    HMODULE exe = GetModuleHandleW(nullptr);
    if (!exe) return;
    g_playing = reinterpret_cast<GetPlayingIDsFn>(
        GetProcAddress(exe, "?GetPlayingIDsFromGameObject@Query@SoundEngine@AK@@YA?AW4AKRESULT@@_KAEAIPEAI@Z"));
    g_event_of = reinterpret_cast<GetEventIDFn>(
        GetProcAddress(exe, "?GetEventIDFromPlayingID@Query@SoundEngine@AK@@YAII@Z"));
    g_pos = reinterpret_cast<GetPosFn>(
        GetProcAddress(exe, "?GetSourcePlayPosition@SoundEngine@AK@@YA?AW4AKRESULT@@IPEAH_N@Z"));
    g_seek = reinterpret_cast<SeekFn>(
        GetProcAddress(exe, "?SeekOnEvent@SoundEngine@AK@@YA?AW4AKRESULT@@I_KH_NI@Z"));
    pt_log("PT|native wwise resolved playing=%d event=%d pos=%d seek=%d",
           g_playing != nullptr, g_event_of != nullptr, g_pos != nullptr, g_seek != nullptr);
}
} // namespace

auto pt_register_wwise(const Lua& lua) -> void
{
    lua.register_function("PTNative_WwiseAvailable", [](const Lua& l) -> int {
        resolve_wwise();
        l.set_bool(g_playing != nullptr && g_event_of != nullptr && g_pos != nullptr && g_seek != nullptr);
        return 1;
    });

    // PTNative_AkPlaying(akComponentAddr) -> "pid eventId\n..."
    lua.register_function("PTNative_AkPlaying", [](const Lua& l) -> int {
        resolve_wwise();
        uint64_t go = (l.get_stack_size() >= 1 && l.is_number()) ? static_cast<uint64_t>(l.get_integer()) : 0;
        std::string out;
        if (g_playing && g_event_of && go)
        {
            uint32_t ids[64]{};
            uint32_t n = 64;
            if (g_playing(go, n, ids) == 1)
            {
                for (uint32_t i = 0; i < n && i < 64; ++i)
                    out += std::to_string(ids[i]) + " " + std::to_string(g_event_of(ids[i])) + "\n";
            }
        }
        l.set_string(out);
        return 1;
    });

    // PTNative_AkPos(pid) -> ms | nil, akResult
    lua.register_function("PTNative_AkPos", [](const Lua& l) -> int {
        resolve_wwise();
        uint32_t pid = (l.get_stack_size() >= 1 && l.is_number()) ? static_cast<uint32_t>(l.get_integer()) : 0;
        if (!g_pos || pid == 0)
        {
            l.set_nil();
            l.set_integer(-1);
            return 2;
        }
        int32_t ms = 0;
        int r = g_pos(pid, &ms, true);
        if (r == 1) l.set_integer(ms);
        else l.set_nil();
        l.set_integer(r);
        return 2;
    });

    // PTNative_AkSeek(eventId, akComponentAddr, ms[, pid]) -> akResult (1 = AK_Success)
    lua.register_function("PTNative_AkSeek", [](const Lua& l) -> int {
        resolve_wwise();
        if (!g_seek || l.get_stack_size() < 3 || !l.is_number())
        {
            l.set_integer(-1);
            return 1;
        }
        auto ev = static_cast<uint32_t>(l.get_integer());
        if (!l.is_number()) { l.set_integer(-1); return 1; }
        auto go = static_cast<uint64_t>(l.get_integer());
        if (!l.is_number()) { l.set_integer(-1); return 1; }
        auto ms = static_cast<int32_t>(l.get_integer());
        auto pid = (l.get_stack_size() >= 1 && l.is_number()) ? static_cast<uint32_t>(l.get_integer()) : 0u;
        l.set_integer(go ? g_seek(ev, go, ms, false, pid) : -1);
        return 1;
    });
}
