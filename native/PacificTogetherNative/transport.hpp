#pragma once
#include <cstdarg>
#include <cstdint>
#include <cstdio>
#include <DynamicOutput/DynamicOutput.hpp>
#include <Helpers/String.hpp>
#include <LuaMadeSimple/LuaMadeSimple.hpp>

// "[PacificTogether] " + printf-style line into UE4SS.log
inline void pt_log(const char* fmt, ...)
{
    char buf[1024];
    va_list args;
    va_start(args, fmt);
    vsnprintf(buf, sizeof(buf), fmt, args);
    va_end(args);
    RC::Output::send<RC::LogLevel::Verbose>(STR("[PacificTogether] {}\n"), RC::to_wstring(buf));
}

// Lua string argument copied out (LuaMadeSimple pops it and returns a view); "" when absent or not a string
inline std::string lua_str_arg(const RC::LuaMadeSimple::Lua& l)
{
    if (l.get_stack_size() < 1 || !l.is_string()) return {};
    return std::string(l.get_string());
}

// X5: UE's UDP traffic to fake 10.77.x.y peers goes over a link (loopback UDP or Steam) instead of the wire.
auto transport_register(const RC::LuaMadeSimple::Lua& lua) -> void;
auto transport_send_raw_unreliable_all(uint8_t frame_type, const uint8_t* payload, size_t size) -> bool;
auto transport_send_raw_unreliable_except(uint64_t skip_key, uint8_t frame_type, const uint8_t* payload, size_t size) -> bool;
auto transport_pump_now() -> void;
auto transport_direct_reset() -> void;
auto transport_shutdown() -> void;
auto transport_rtt_info(uint64_t& rtt_ms, uint64_t& rtt_avg_ms, uint64_t& jitter_ms) -> void;
// Unified CarSync v3 dual-physics engine frame (type 10, 84 bytes packed) (car_sync.cpp)
// car_sync_on_packet returns true if the host should relay the packet to all other peers (3-4P).
auto pt_register_car_sync(const RC::LuaMadeSimple::Lua& lua) -> void;
auto pt_car_sync_shutdown() -> void;
auto car_sync_on_packet(uint64_t from_key, const uint8_t* payload, uint32_t size, double jitter_s) -> bool;
// Binary wheel (type 5), cosmetic batch (type 6), and entity motion (type 7) buffers (motion_bin.cpp)
auto motion_bin_register(const RC::LuaMadeSimple::Lua& lua) -> void;
auto motion_bin_on_packet(uint8_t frame_type, uint64_t from_key, const uint8_t* payload, uint32_t size) -> void;
// Native Wwise AK::SoundEngine query/seek for stock radio sync (wwise.cpp)
auto pt_register_wwise(const RC::LuaMadeSimple::Lua& lua) -> void;
// The tunnel's Steam link (steam.cpp). steam_send returns the EResult; steam_receive calls on_msg per message.
auto steam_send(uint64_t id, int channel, const void* data, uint32_t size, int flags) -> int;
auto steam_receive(int channel, void (*on_msg)(uint64_t from, const uint8_t* data, uint32_t size)) -> void;
// X6: lobby, rich presence and ISteamNetworkingMessages through the game's own steam_api64.dll
auto steam_register(const RC::LuaMadeSimple::Lua& lua) -> void;
auto steam_shutdown() -> void;
// Unified early engine-shutdown coordination (invoked on GameInstance::ReceiveShutdown, OnUObjectArrayShutdown, and mod unload)
auto pt_begin_shutdown() -> void;
auto pt_on_uobject_array_shutdown() -> void;
auto pt_objindex_set_loading(bool loading) -> void;
auto pt_is_shutting_down() -> bool;
auto pt_mute_shutdown() -> void;
auto pt_damage_shutdown() -> void;
auto pt_msg_shutdown() -> void;
auto pt_blocklist_set_side_off() -> void;
auto pt_background_shutdown() -> void;
auto pt_register_visdmg(const RC::LuaMadeSimple::Lua& lua) -> void;
auto pt_visdmg_reset() -> void;
