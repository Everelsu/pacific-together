// X5: tunnel UE's IpNetDriver traffic. The game exe's IAT entries for ws2_32 sendto/recvfrom are swapped: a sendto to a
// fake peer 10.77.x.y goes over the link (loopback UDP socket or Steam messages) instead of the wire, and packets from
// the link come out of the game socket's recvfrom with the peer's fake address. Each frame carries the UE source and
// destination ports, so the far side hands it to the socket bound to that port. Everything runs inside the engine's own
// socket calls (game thread), no extra thread. Shipping UE has no NetEmulation, so lag/loss emulation lives here too.
#define NOMINMAX
#define WIN32_LEAN_AND_MEAN
#include <winsock2.h>
#include <ws2tcpip.h>
#include <Windows.h>

#include <algorithm>
#include <atomic>
#include <chrono>
#include <condition_variable>
#include <deque>
#include <mutex>
#include <shared_mutex>
#include <map>
#include <string>
#include <string_view>
#include <random>
#include <thread>
#include <unordered_map>
#include <vector>

#include "transport.hpp"

using RC::LuaMadeSimple::Lua;

using SendToFn = int(WSAAPI*)(SOCKET, const char*, int, int, const sockaddr*, int);
using RecvFromFn = int(WSAAPI*)(SOCKET, char*, int, int, sockaddr*, int*);
static SendToFn g_sendto{};
static RecvFromFn g_recvfrom{};

enum class Link { None, Udp, Steam };
struct DirectPeer
{
    SOCKET sock = INVALID_SOCKET;
    uint64_t last_ue_at = 0;
    uint64_t last_rx_at = 0;
    uint64_t last_probe_at = 0;
    bool verified = false;
};
// 8-byte magic prefix ("PTM0" + golden ratio) distinguishing direct-IP sideband UDP frames from UE4 IpNetDriver packets.
static constexpr uint8_t DIRECT_MAGIC[8] = {0x50, 0x54, 0x4D, 0x30, 0x9E, 0x37, 0x79, 0xB9};
static constexpr uint64_t DIRECT_PEER_STALE_MS = 15000;
static constexpr uint64_t DIRECT_VERIFY_PROBE_MS = 250;
struct Packet
{
    uint64_t key;
    uint32_t fake_ip;
    uint16_t src, dst;
    std::vector<uint8_t> data;
    uint64_t at; // inbox: arrival, outbox: due time (ms)
};

struct RawTxFrame
{
    uint64_t skip_key;
    uint8_t frame_type;
    uint16_t size;
    uint8_t payload[1100];
};

static constexpr uint32_t FAKE_NET = 0x0A4D0000, FAKE_MASK = 0xFFFF0000; // 10.77.0.0/16
static constexpr size_t INBOX_MAX = 4096;
static constexpr size_t RAW_TX_MAX = 128;
static constexpr uint64_t INBOX_TTL_MS = 2000;

// Lock hierarchy (never invert): g_mx -> (g_map_mx | g_inbox_mx | g_tx_mx | g_motion_mx).
// Game-thread hot paths (hook_sendto, hook_recvfrom, CarSync/MotionBin TX, TunnelMotionPoll, RTT)
// NEVER acquire g_mx while g_pump_run is true, so Steam Relay / WAN send stalls NEVER hitch FPS!
static std::mutex g_mx;
static std::shared_mutex g_map_mx;
static std::mutex g_inbox_mx;
static std::mutex g_tx_mx;
static std::mutex g_motion_mx;
static std::condition_variable g_tx_cv;
static std::deque<Packet> g_tx_pending; // double-buffered UE4 sends offloaded from game thread
static std::deque<RawTxFrame> g_raw_tx_pending; // double-buffered unreliable binary motion frames (CarSync, wheels, doors, entities)
static std::atomic<bool> g_motion_out_dirty{false};
static std::atomic<Link> g_link{Link::None};
static std::atomic<bool> g_direct_enabled{false}; // orthogonal to g_link so a Steam host can also serve direct-IP guests
static SOCKET g_udp = INVALID_SOCKET;
static int g_channel{};
static std::unordered_map<uint32_t, uint64_t> g_fake_to_key;
static std::unordered_map<uint64_t, uint32_t> g_key_to_fake;
static std::unordered_map<uint64_t, DirectPeer> g_direct_peers;
static bool g_direct_active_probe = false; // only clients (after host g.net.cap) initiate PROBE_PING; host only replies to verified peers
static uint32_t g_next_fake = 0x0A4D0101; // 10.77.1.1+: peers that reach us first; Lua maps 10.77.0.x to known peers
static std::deque<Packet> g_inbox, g_outbox;
static uint32_t g_lag_ms{};
static double g_loss_pct{};
static std::mt19937 g_rng{std::random_device{}()};
static struct { uint64_t out, out_bytes, in, in_bytes, dropped, unmapped, expired, link_errors, probes, pongs, rtt, rtt_avg, rtt_max, rtt_min, rtt_prev, rtt_jitter; } g_stats{};
static std::atomic<uint64_t> g_rtt_atomic{0}, g_rtt_avg_atomic{0}, g_rtt_jitter_atomic{0};
static std::atomic<uint64_t> g_stat_in_atomic{0}, g_stat_in_bytes_atomic{0}, g_stat_unmapped_atomic{0}, g_stat_raw_dropped_atomic{0};
struct Motion { uint64_t key, sequence; std::string data; };
static std::map<std::string, Motion> g_motion_out, g_motion_in;
static uint64_t g_motion_sequence{}, g_motion_sent{}, g_motion_received{}, g_motion_replaced{};
static uint64_t g_last_probe{};
// frames with source and destination port 0 are tunnel-internal:
//   [1 ping | 2 pong][u64 send time ms]
//   [3 text motion][u64 seq][u8 kind_len][kind][payload]
//   [4 binary car motion][CarMotionWire payload]
//   [5 binary wheels][WheelMotionWire payload]
//   [6 binary cosmetics+antenna batch][CosmeticBatchWire payload]
//   [7 binary entity motion batch][EntityMotionBatch payload]
//   [8 binary car doors batch][DoorBatchWire payload]
static constexpr uint8_t PROBE_PING = 1, PROBE_PONG = 2, FRAME_MOTION_TEXT = 3,
    FRAME_MOTION_WHEELS_BIN = 5, FRAME_MOTION_COSMETIC_BIN = 6,
    FRAME_MOTION_ENTITY_BIN = 7, FRAME_MOTION_DOOR_BIN = 8, FRAME_CAR_SYNC_V3 = 10;
static constexpr uint64_t PROBE_MS = 1000;

static std::atomic<bool> g_pump_run{false};
static std::thread g_pump_thread;
static std::mutex g_pump_life_mx;
static auto pump() -> void;

struct PumpThreadGuard
{
    ~PumpThreadGuard()
    {
        g_pump_run = false;
        g_tx_cv.notify_all();
        // Never join() in DLL_PROCESS_DETACH under the Windows loader lock (deadlocks/crashes on exit).
        // transport_shutdown() already joins cleanly from ~PacificTogetherNative().
        if (g_pump_thread.joinable()) g_pump_thread.detach();
    }
};
static PumpThreadGuard g_pump_guard;

static auto ensure_pump_thread() -> void
{
    std::lock_guard life(g_pump_life_mx);
    if (g_pump_run.exchange(true)) return;
    g_pump_thread = std::thread([] {
        while (g_pump_run.load(std::memory_order_relaxed))
        {
            if (g_link.load(std::memory_order_relaxed) != Link::None || g_direct_enabled.load(std::memory_order_relaxed))
            {
                std::lock_guard lock(g_mx);
                if (g_link.load(std::memory_order_relaxed) != Link::None || g_direct_enabled.load(std::memory_order_relaxed)) pump();
            }
            std::unique_lock tx_lk(g_tx_mx);
            g_tx_cv.wait_for(tx_lk, std::chrono::milliseconds(1), [] {
                return !g_tx_pending.empty() || !g_raw_tx_pending.empty() || g_motion_out_dirty.load(std::memory_order_relaxed) || !g_pump_run.load(std::memory_order_relaxed);
            });
        }
    });
}

static auto ip_str(uint32_t ip) -> std::string
{
    char b[16];
    snprintf(b, sizeof(b), "%u.%u.%u.%u", ip >> 24, (ip >> 16) & 255, (ip >> 8) & 255, ip & 255);
    return b;
}
static auto udp_key(uint32_t ip, uint16_t port) -> uint64_t { return (uint64_t(ip) << 16) | port; }
static auto local_port(SOCKET s) -> uint16_t
{
    sockaddr_in a{};
    int n = sizeof(a);
    return getsockname(s, reinterpret_cast<sockaddr*>(&a), &n) == 0 && a.sin_family == AF_INET ? ntohs(a.sin_port) : 0;
}

static auto link_send(const Packet& p) -> void
{
    uint8_t stack_buf[1536];
    std::vector<uint8_t> heap_buf;
    const size_t total = 4 + p.data.size();
    uint8_t* f = stack_buf;
    if (total > sizeof(stack_buf))
    {
        heap_buf.resize(total);
        f = heap_buf.data();
    }
    f[0] = uint8_t(p.src >> 8), f[1] = uint8_t(p.src), f[2] = uint8_t(p.dst >> 8), f[3] = uint8_t(p.dst);
    if (!p.data.empty()) memcpy(f + 4, p.data.data(), p.data.size());
    bool ok;
    if (g_link == Link::Udp)
    {
        sockaddr_in to{};
        to.sin_family = AF_INET;
        to.sin_addr.s_addr = htonl(uint32_t(p.key >> 16));
        to.sin_port = htons(uint16_t(p.key));
        ok = sendto(g_udp, reinterpret_cast<const char*>(f), int(total), 0, reinterpret_cast<sockaddr*>(&to), sizeof(to)) >= 0;
    }
    else
    {
        // Motion/tunnel frames (dst == 0) add k_nSteamNetworkingSend_NoDelay (4) so momentary WAN stalls drop stale
        // 60 Hz car/wheel poses instead of queuing them into Steam's send buffer (eliminates bufferbloat rubberbanding).
        const int flags = (p.dst == 0) ? (1 | 4 | 32) : (1 | 32);
        ok = steam_send(p.key, g_channel, f, uint32_t(total), flags) == 1;
    }
    if (!ok) ++g_stats.link_errors;
    else if (p.dst) ++g_stats.out, g_stats.out_bytes += p.data.size();
}

// everything leaves through here, so the lag and loss emulation also applies to the probes
static auto queue_send(uint64_t key, uint16_t src, uint16_t dst, const uint8_t* data, size_t size) -> void
{
    if (g_loss_pct > 0 && std::uniform_real_distribution<double>(0, 100)(g_rng) < g_loss_pct) return void(++g_stats.dropped);
    Packet p{key, 0, src, dst, {data, data + size}, GetTickCount64() + g_lag_ms};
    if (g_lag_ms) g_outbox.push_back(std::move(p));
    else link_send(p);
}

static auto send_probe(uint64_t key, uint8_t type, uint64_t t) -> void
{
    uint8_t b[9] = {type};
    memcpy(b + 1, &t, sizeof(t));
    queue_send(key, 0, 0, b, sizeof(b));
}

static auto record_pong_rtt(uint64_t t) -> void
{
    uint64_t now = GetTickCount64();
    if (t > now) return;
    uint64_t rtt = now - t;
    if (g_stats.pongs)
    {
        uint64_t diff = rtt > g_stats.rtt_prev ? (rtt - g_stats.rtt_prev) : (g_stats.rtt_prev - rtt);
        g_stats.rtt_jitter = (g_stats.rtt_jitter * 7 + diff) / 8;
    }
    g_stats.rtt_prev = rtt;
    g_stats.rtt = rtt;
    g_stats.rtt_max = std::max(g_stats.rtt_max, rtt);
    g_stats.rtt_min = g_stats.pongs ? std::min(g_stats.rtt_min, rtt) : rtt;
    g_stats.rtt_avg = g_stats.pongs++ ? (g_stats.rtt_avg * 7 + rtt) / 8 : rtt;
    g_rtt_atomic.store(g_stats.rtt, std::memory_order_relaxed);
    g_rtt_avg_atomic.store(g_stats.rtt_avg, std::memory_order_relaxed);
    g_rtt_jitter_atomic.store(g_stats.rtt_jitter, std::memory_order_relaxed);
}

static auto send_direct_raw(SOCKET sock, uint64_t key, uint8_t frame_type, const uint8_t* payload, size_t size) -> bool
{
    if (sock == INVALID_SOCKET || !g_sendto || size > 1100) return false;
    uint8_t buf[1120];
    memcpy(buf, DIRECT_MAGIC, sizeof(DIRECT_MAGIC));
    buf[8] = frame_type;
    if (size && payload) memcpy(buf + 9, payload, size);
    sockaddr_in to{};
    to.sin_family = AF_INET;
    to.sin_addr.s_addr = htonl(uint32_t(key >> 16));
    to.sin_port = htons(uint16_t(key));
    int r = g_sendto(sock, reinterpret_cast<const char*>(buf), int(9 + size), 0, reinterpret_cast<const sockaddr*>(&to), sizeof(to));
    if (r < 0)
    {
        ++g_stats.link_errors;
        return false;
    }
    ++g_stats.out;
    g_stats.out_bytes += size;
    return true;
}

static auto touch_direct_peer(SOCKET sock, uint64_t key, uint64_t now, bool from_sideband) -> void
{
    auto& peer = g_direct_peers[key];
    bool is_new = (peer.sock == INVALID_SOCKET);
    peer.sock = sock;
    if (from_sideband)
    {
        if (!peer.verified)
            pt_log("PT|native direct-udp peer verified %s:%u", ip_str(uint32_t(key >> 16)).c_str(), uint16_t(key));
        peer.verified = true;
        peer.last_rx_at = now;
    }
    else
    {
        peer.last_ue_at = now;
        if (g_direct_active_probe && !peer.verified && (is_new || now - peer.last_probe_at >= DIRECT_VERIFY_PROBE_MS))
        {
            peer.last_probe_at = now;
            if (send_direct_raw(sock, key, PROBE_PING, reinterpret_cast<const uint8_t*>(&now), sizeof(now)))
                ++g_stats.probes;
        }
    }
}

static auto send_raw_unreliable_except_locked(uint64_t skip_key, uint8_t frame_type, const uint8_t* payload, size_t size) -> bool;

static auto handle_direct_rx(SOCKET sock, uint64_t key, uint8_t frame_type, const uint8_t* payload, uint32_t size) -> void
{
    uint64_t now = GetTickCount64();
    touch_direct_peer(sock, key, now, true);
    ++g_stats.in;
    g_stats.in_bytes += size;
    if (frame_type == PROBE_PING)
    {
        if (size >= sizeof(uint64_t)) send_direct_raw(sock, key, PROBE_PONG, payload, sizeof(uint64_t));
        return;
    }
    if (frame_type == PROBE_PONG)
    {
        if (size < sizeof(uint64_t)) return;
        uint64_t t{};
        memcpy(&t, payload, sizeof(t));
        record_pong_rtt(t);
        return;
    }
    if (frame_type == FRAME_CAR_SYNC_V3)
    {
        if (car_sync_on_packet(key, payload, size, static_cast<double>(g_stats.rtt_jitter) * 0.001))
            send_raw_unreliable_except_locked(key, FRAME_CAR_SYNC_V3, payload, size);
        return;
    }
    if (frame_type >= FRAME_MOTION_WHEELS_BIN && frame_type <= FRAME_MOTION_DOOR_BIN)
    {
        motion_bin_on_packet(frame_type, key, payload, size);
        return;
    }
    if (frame_type == FRAME_MOTION_TEXT && size >= 9)
    {
        const size_t length = payload[8];
        if (length == 0 || length > 32 || size < 9 + length || size > 1150) return;
        std::string kind(reinterpret_cast<const char*>(payload + 9), length);
        if (!kind.starts_with("g.motion.") && !kind.starts_with("t.motion.")) return;
        uint64_t sequence{};
        memcpy(&sequence, payload, sizeof(sequence));
        std::string text(reinterpret_cast<const char*>(payload + 9 + length), size - 9 - length);
        std::lock_guard mlk(g_motion_mx);
        if (!g_motion_in.contains(kind) && g_motion_in.size() >= 64) return;
        auto previous = g_motion_in.find(kind);
        if (previous != g_motion_in.end())
        {
            auto& old = previous->second;
            if (old.data.substr(0, old.data.find('|')) == text.substr(0, text.find('|')) && old.sequence >= sequence) return;
            ++g_motion_replaced;
        }
        g_motion_in[kind] = {key, sequence, std::move(text)};
        ++g_motion_received;
    }
}

static auto direct_verified_count() -> size_t
{
    size_t n = 0;
    for (const auto& [_, p] : g_direct_peers)
        if (p.verified && p.sock != INVALID_SOCKET) ++n;
    return n;
}

// a frame from the link: give its sender a fake address, queue it for the game socket bound to its destination port
static auto deliver(uint64_t key, const uint8_t* data, uint32_t size) -> void
{
    if (size < 4) return;
    const bool zero_ports = data[0] == 0 && data[1] == 0 && data[2] == 0 && data[3] == 0;
    const bool motion = zero_ports && size >= 5 && data[4] >= FRAME_MOTION_TEXT && data[4] <= FRAME_CAR_SYNC_V3;
    uint32_t fake_ip = 0;
    {
        std::shared_lock map_lk(g_map_mx);
        auto it = g_key_to_fake.find(key);
        if (it != g_key_to_fake.end()) fake_ip = it->second;
    }
    if (motion && !fake_ip) return;
    if (!fake_ip)
    {
        std::unique_lock map_lk(g_map_mx);
        auto it = g_key_to_fake.find(key);
        if (it != g_key_to_fake.end())
        {
            fake_ip = it->second;
        }
        else
        {
            fake_ip = g_next_fake++;
            g_key_to_fake[key] = fake_ip, g_fake_to_key[fake_ip] = key;
            pt_log("PT|native tunnel new peer key=%llu fake=%s", key, ip_str(fake_ip).c_str());
        }
    }
    if (zero_ports && size >= 5 && data[4] == FRAME_CAR_SYNC_V3)
    {
        if (car_sync_on_packet(key, data + 5, size - 5, static_cast<double>(g_stats.rtt_jitter) * 0.001))
            send_raw_unreliable_except_locked(key, FRAME_CAR_SYNC_V3, data + 5, size - 5);
        return;
    }
    if (zero_ports && size >= 5 && data[4] >= FRAME_MOTION_WHEELS_BIN && data[4] <= FRAME_MOTION_DOOR_BIN)
    {
        motion_bin_on_packet(data[4], key, data + 5, size - 5);
        return;
    }
    if (zero_ports && size >= 14 && data[4] == FRAME_MOTION_TEXT)
    {
        const size_t length = data[13];
        if (!fake_ip || length == 0 || length > 32 || size < 14 + length || size > 1150) return;
        std::string kind(reinterpret_cast<const char*>(data + 14), length);
        if (!kind.starts_with("g.motion.") && !kind.starts_with("t.motion.")) return;
        uint64_t sequence{}; memcpy(&sequence, data + 5, sizeof(sequence));
        std::string payload(reinterpret_cast<const char*>(data + 14 + length), size - 14 - length);
        std::lock_guard mlk(g_motion_mx);
        if (!g_motion_in.contains(kind) && g_motion_in.size() >= 64) return;
        auto previous = g_motion_in.find(kind);
        if (previous != g_motion_in.end())
        {
            auto& old = previous->second;
            if (old.data.substr(0, old.data.find('|')) == payload.substr(0, payload.find('|')) && old.sequence >= sequence) return;
            ++g_motion_replaced;
        }
        g_motion_in[kind] = {key, sequence, std::move(payload)};
        ++g_motion_received;
        return;
    }
    if (data[2] == 0 && data[3] == 0)
    {
        uint64_t t{};
        if (size < 13) return;
        memcpy(&t, data + 5, sizeof(t));
        if (data[4] == PROBE_PING) send_probe(key, PROBE_PONG, t);
        if (data[4] != PROBE_PONG) return;
        record_pong_rtt(t);
        return;
    }
    {
        std::lock_guard in_lk(g_inbox_mx);
        if (g_inbox.size() >= INBOX_MAX) g_inbox.pop_front(), ++g_stats.expired;
        g_inbox.push_back({key, fake_ip, uint16_t(data[0] << 8 | data[1]), uint16_t(data[2] << 8 | data[3]), {data + 4, data + size}, GetTickCount64()});
    }
}

// caller holds g_mx: send what the lag emulation released, pull everything waiting on the link
static auto pump() -> void
{
    uint64_t now = GetTickCount64();
    // Flush game-thread double-buffered sends under an ultra-short swap lock
    std::deque<Packet> pending;
    std::deque<RawTxFrame> raw_pending;
    {
        std::lock_guard tx_lk(g_tx_mx);
        if (!g_tx_pending.empty()) pending.swap(g_tx_pending);
        if (!g_raw_tx_pending.empty()) raw_pending.swap(g_raw_tx_pending);
    }
    for (auto& p : pending)
    {
        if (g_loss_pct > 0 && std::uniform_real_distribution<double>(0, 100)(g_rng) < g_loss_pct) { ++g_stats.dropped; continue; }
        if (g_lag_ms) { p.at = now + g_lag_ms; g_outbox.push_back(std::move(p)); }
        else link_send(p);
    }
    for (auto& r : raw_pending)
    {
        send_raw_unreliable_except_locked(r.skip_key, r.frame_type, r.payload, r.size);
    }
    std::map<std::string, Motion> motion_out;
    if (g_motion_out_dirty.exchange(false, std::memory_order_relaxed))
    {
        std::lock_guard mlk(g_motion_mx);
        motion_out.swap(g_motion_out);
    }
    if (g_direct_enabled.load(std::memory_order_relaxed))
    {
        for (auto it = g_direct_peers.begin(); it != g_direct_peers.end();)
        {
            auto& p = it->second;
            uint64_t last_seen = std::max(p.last_ue_at, p.last_rx_at);
            if (p.sock == INVALID_SOCKET || (last_seen && now > last_seen && now - last_seen > DIRECT_PEER_STALE_MS))
            {
                it = g_direct_peers.erase(it);
                continue;
            }
            if (p.verified || g_direct_active_probe)
            {
                uint64_t probe_int = p.verified ? PROBE_MS : DIRECT_VERIFY_PROBE_MS;
                if (now - p.last_probe_at >= probe_int)
                {
                    p.last_probe_at = now;
                    if (send_direct_raw(p.sock, it->first, PROBE_PING, reinterpret_cast<const uint8_t*>(&now), sizeof(now)))
                        ++g_stats.probes;
                    else
                    {
                        int wsa = WSAGetLastError();
                        if (wsa == WSAENOTSOCK || wsa == WSAEINVAL) { it = g_direct_peers.erase(it); continue; }
                    }
                }
            }
            ++it;
        }
        if (!motion_out.empty() && direct_verified_count() > 0)
        {
            for (auto& [kind, motion] : motion_out)
            {
                std::vector<uint8_t> payload(9 + kind.size() + motion.data.size());
                memcpy(payload.data(), &motion.sequence, sizeof(motion.sequence));
                payload[8] = static_cast<uint8_t>(kind.size());
                memcpy(payload.data() + 9, kind.data(), kind.size());
                memcpy(payload.data() + 9 + kind.size(), motion.data.data(), motion.data.size());
                for (auto& [peer_key, peer] : g_direct_peers)
                {
                    if (peer.verified && send_direct_raw(peer.sock, peer_key, FRAME_MOTION_TEXT, payload.data(), payload.size()))
                    {
                        std::lock_guard mlk(g_motion_mx);
                        ++g_motion_sent;
                    }
                }
            }
        }
    }
    const Link link = g_link.load(std::memory_order_relaxed);
    if (link == Link::None)
    {
        return;
    }
    if (!motion_out.empty())
    {
        std::vector<uint64_t> peer_keys;
        {
            std::shared_lock map_lk(g_map_mx);
            peer_keys.reserve(g_key_to_fake.size());
            for (const auto& [peer_key, _] : g_key_to_fake) peer_keys.push_back(peer_key);
        }
        for (auto& [kind, motion] : motion_out)
        {
            std::vector<uint8_t> data(10 + kind.size() + motion.data.size());
            data[0] = FRAME_MOTION_TEXT; memcpy(data.data() + 1, &motion.sequence, sizeof(motion.sequence));
            data[9] = static_cast<uint8_t>(kind.size());
            memcpy(data.data() + 10, kind.data(), kind.size());
            memcpy(data.data() + 10 + kind.size(), motion.data.data(), motion.data.size());
            for (uint64_t peer_key : peer_keys)
            {
                queue_send(peer_key, 0, 0, data.data(), data.size());
                std::lock_guard mlk(g_motion_mx);
                ++g_motion_sent;
            }
        }
    }
    while (!g_outbox.empty() && g_outbox.front().at <= now) link_send(g_outbox.front()), g_outbox.pop_front();
    {
        std::lock_guard in_lk(g_inbox_mx);
        while (!g_inbox.empty() && now - g_inbox.front().at > INBOX_TTL_MS) g_inbox.pop_front(), ++g_stats.expired;
    }
    // round trip and keep-alive per peer (Steam messages have no close notification)
    if (now - g_last_probe >= PROBE_MS)
    {
        g_last_probe = now;
        std::vector<uint64_t> peer_keys;
        {
            std::shared_lock map_lk(g_map_mx);
            peer_keys.reserve(g_key_to_fake.size());
            for (const auto& [key, _] : g_key_to_fake) peer_keys.push_back(key);
        }
        for (uint64_t key : peer_keys) send_probe(key, PROBE_PING, now), ++g_stats.probes;
    }
    if (link == Link::Udp)
    {
        static uint8_t buf[65536];
        sockaddr_in from{};
        int fl = sizeof(from), n;
        while ((n = recvfrom(g_udp, reinterpret_cast<char*>(buf), sizeof(buf), 0, reinterpret_cast<sockaddr*>(&from), &fl)) > 0)
        {
            deliver(udp_key(ntohl(from.sin_addr.s_addr), ntohs(from.sin_port)), buf, uint32_t(n));
            fl = sizeof(from);
        }
    }
    else
    {
        steam_receive(g_channel, deliver);
    }
}

static auto WSAAPI hook_sendto(SOCKET s, const char* buf, int len, int flags, const sockaddr* to, int tolen) -> int
{
    if (!to || tolen < int(sizeof(sockaddr_in)) || to->sa_family != AF_INET)
        return g_sendto(s, buf, len, flags, to, tolen);
    auto in = reinterpret_cast<const sockaddr_in*>(to);
    const uint32_t ip = ntohl(in->sin_addr.s_addr);
    const uint16_t port = ntohs(in->sin_port);
    const Link link = g_link.load(std::memory_order_relaxed);
    if (link != Link::None && (ip & FAKE_MASK) == FAKE_NET)
    {
        uint64_t peer_key = 0;
        {
            std::shared_lock map_lk(g_map_mx);
            auto it = g_fake_to_key.find(ip);
            // like UDP: an unknown or dropped destination still "sends"
            if (it == g_fake_to_key.end()) { g_stat_unmapped_atomic.fetch_add(1, std::memory_order_relaxed); return len; }
            peer_key = it->second;
        }
        if (g_pump_run.load(std::memory_order_relaxed))
        {
            {
                std::lock_guard tx_lk(g_tx_mx);
                g_tx_pending.push_back({peer_key, ip, local_port(s), port, {reinterpret_cast<const uint8_t*>(buf), reinterpret_cast<const uint8_t*>(buf) + size_t(len)}, 0});
            }
            g_tx_cv.notify_one();
        }
        else
        {
            std::lock_guard lock(g_mx);
            queue_send(peer_key, local_port(s), port, reinterpret_cast<const uint8_t*>(buf), size_t(len));
        }
        return len;
    }
    if (g_direct_enabled.load(std::memory_order_relaxed) && ip && port && (ip >> 24) < 224 && (ip & FAKE_MASK) != FAKE_NET)
    {
        std::lock_guard lock(g_mx);
        if (g_direct_enabled.load(std::memory_order_relaxed))
            touch_direct_peer(s, udp_key(ip, port), GetTickCount64(), false);
    }
    return g_sendto(s, buf, len, flags, to, tolen);
}

static auto WSAAPI hook_recvfrom(SOCKET s, char* buf, int len, int flags, sockaddr* from, int* fromlen) -> int
{
    const Link link = g_link.load(std::memory_order_relaxed);
    if (link != Link::None)
    {
        if (!g_pump_run.load(std::memory_order_relaxed))
        {
            std::lock_guard lock(g_mx);
            pump();
        }
        Packet pkt{};
        bool got = false;
        uint16_t port = local_port(s);
        {
            std::lock_guard in_lk(g_inbox_mx);
            if (!g_inbox.empty())
            {
                auto it = std::find_if(g_inbox.begin(), g_inbox.end(), [port](const Packet& p) { return p.dst == port; });
                if (it != g_inbox.end())
                {
                    pkt = std::move(*it);
                    g_inbox.erase(it);
                    got = true;
                }
            }
        }
        if (got)
        {
            int n = int(std::min<size_t>(pkt.data.size(), size_t(std::max(len, 0))));
            memcpy(buf, pkt.data.data(), n);
            g_stat_in_atomic.fetch_add(1, std::memory_order_relaxed);
            g_stat_in_bytes_atomic.fetch_add(static_cast<uint64_t>(n), std::memory_order_relaxed);
            if (from && fromlen && *fromlen >= int(sizeof(sockaddr_in)))
            {
                sockaddr_in a{};
                a.sin_family = AF_INET;
                a.sin_port = htons(pkt.src);
                a.sin_addr.s_addr = htonl(pkt.fake_ip);
                memcpy(from, &a, sizeof(a));
                *fromlen = sizeof(a);
            }
            return n;
        }
    }
    // Always filter DIRECT_MAGIC sideband frames out before returning to UE's IpNetDriver so a late or hybrid-host
    // PTM0 datagram can NEVER reach UE's PacketHandler and trigger Malformed_Packet disconnects.
    for (int guard = 0; guard < 128; ++guard)
    {
        sockaddr_in local_from{};
        int local_len = sizeof(local_from);
        const bool caller_from = (from && fromlen && *fromlen >= int(sizeof(sockaddr_in)));
        sockaddr* use_from = caller_from ? from : reinterpret_cast<sockaddr*>(&local_from);
        int* use_len = caller_from ? fromlen : &local_len;
        const int orig_len = *use_len;
        int r = g_recvfrom(s, buf, len, flags, use_from, use_len);
        if (r <= 0) return r;
        if (r >= 9 && memcmp(buf, DIRECT_MAGIC, sizeof(DIRECT_MAGIC)) == 0 && use_from->sa_family == AF_INET)
        {
            if (flags & MSG_PEEK)
            {
                char discard[1200];
                sockaddr_in dfrom{};
                int dlen = sizeof(dfrom);
                g_recvfrom(s, discard, sizeof(discard), flags & ~MSG_PEEK, reinterpret_cast<sockaddr*>(&dfrom), &dlen);
            }
            if (g_direct_enabled.load(std::memory_order_relaxed))
            {
                auto* in = reinterpret_cast<const sockaddr_in*>(use_from);
                uint64_t key = udp_key(ntohl(in->sin_addr.s_addr), ntohs(in->sin_port));
                std::lock_guard lock(g_mx);
                if (g_direct_enabled.load(std::memory_order_relaxed))
                    handle_direct_rx(s, key, static_cast<uint8_t>(buf[8]), reinterpret_cast<const uint8_t*>(buf + 9), static_cast<uint32_t>(r - 9));
            }
            *use_len = orig_len;
            continue;
        }
        if (g_direct_enabled.load(std::memory_order_relaxed) && use_from->sa_family == AF_INET)
        {
            auto* in = reinterpret_cast<const sockaddr_in*>(use_from);
            uint32_t ip = ntohl(in->sin_addr.s_addr);
            uint16_t port = ntohs(in->sin_port);
            if (ip && port && (ip >> 24) < 224 && (ip & FAKE_MASK) != FAKE_NET)
            {
                std::lock_guard lock(g_mx);
                if (g_direct_enabled.load(std::memory_order_relaxed))
                    touch_direct_peer(s, udp_key(ip, port), GetTickCount64(), false);
            }
        }
        return r;
    }
    WSASetLastError(WSAEWOULDBLOCK);
    return SOCKET_ERROR;
}

// swaps every slot of the game exe's import table that holds `real`; our DLL's own socket calls keep the real functions
static auto patch_iat(void* real, void* hook) -> int
{
    auto base = reinterpret_cast<uint8_t*>(GetModuleHandleW(nullptr));
    auto nt = reinterpret_cast<IMAGE_NT_HEADERS*>(base + reinterpret_cast<IMAGE_DOS_HEADER*>(base)->e_lfanew);
    auto dir = nt->OptionalHeader.DataDirectory[IMAGE_DIRECTORY_ENTRY_IMPORT];
    int n = 0;
    for (auto d = reinterpret_cast<IMAGE_IMPORT_DESCRIPTOR*>(base + dir.VirtualAddress); d->Name; ++d)
    {
        for (auto t = reinterpret_cast<IMAGE_THUNK_DATA*>(base + d->FirstThunk); t->u1.Function; ++t)
        {
            if (reinterpret_cast<void*>(t->u1.Function) != real) continue;
            DWORD old{};
            if (!VirtualProtect(&t->u1.Function, sizeof(void*), PAGE_READWRITE, &old)) continue;
            t->u1.Function = reinterpret_cast<ULONG_PTR>(hook);
            VirtualProtect(&t->u1.Function, sizeof(void*), old, &old);
            ++n;
        }
    }
    return n;
}

static auto install_hooks() -> bool
{
    if (g_sendto) return true;
    auto ws = GetModuleHandleW(L"ws2_32.dll");
    auto real_send = reinterpret_cast<SendToFn>(GetProcAddress(ws, "sendto"));
    auto real_recv = reinterpret_cast<RecvFromFn>(GetProcAddress(ws, "recvfrom"));
    g_sendto = real_send, g_recvfrom = real_recv;
    int ns = patch_iat(reinterpret_cast<void*>(real_send), reinterpret_cast<void*>(&hook_sendto));
    int nr = patch_iat(reinterpret_cast<void*>(real_recv), reinterpret_cast<void*>(&hook_recvfrom));
    pt_log("PT|native tunnel hooks sendto=%d recvfrom=%d", ns, nr);
    if (ns && nr) return true;
    pt_log("PT|error native tunnel hooks not installed");
    return false;
}

// shortcut: loopback only (no firewall prompt), for tests; peers on other machines use the Steam link
static auto open_udp(int port) -> bool
{
    std::lock_guard lock(g_mx);
    if (g_udp != INVALID_SOCKET) closesocket(g_udp);
    g_udp = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP);
    sockaddr_in a{};
    a.sin_family = AF_INET;
    a.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    a.sin_port = htons(uint16_t(port));
    u_long nonblock = 1;
    int rcv = 1 << 20;
    setsockopt(g_udp, SOL_SOCKET, SO_RCVBUF, reinterpret_cast<const char*>(&rcv), sizeof(rcv));
    if (g_udp == INVALID_SOCKET || bind(g_udp, reinterpret_cast<sockaddr*>(&a), sizeof(a)) != 0 || ioctlsocket(g_udp, FIONBIO, &nonblock) != 0)
    {
        pt_log("PT|error native tunnel udp bind 127.0.0.1:%d failed wsa=%d", port, WSAGetLastError());
        return false;
    }
    pt_log("PT|native tunnel udp link on 127.0.0.1:%u", local_port(g_udp));
    g_direct_peers.clear();
    g_link = Link::Udp;
    ensure_pump_thread();
    return true;
}

static auto stats() -> std::string
{
    std::lock_guard lock(g_mx);
    const Link link = g_link.load(std::memory_order_relaxed);
    const bool direct_on = g_direct_enabled.load(std::memory_order_relaxed);
    const size_t direct_n = direct_on ? direct_verified_count() : 0;
    size_t fake_n = 0;
    {
        std::shared_lock map_lk(g_map_mx);
        fake_n = g_key_to_fake.size();
    }
    const char* link_s = link == Link::Udp ? "udp"
        : link == Link::Steam ? (direct_n > 0 && fake_n == 0 ? "direct" : "steam")
        : direct_on ? "direct" : "none";
    const size_t peer_n = fake_n + direct_n;
    size_t inbox_sz = 0;
    {
        std::lock_guard in_lk(g_inbox_mx);
        inbox_sz = g_inbox.size();
    }
    const uint64_t total_in = g_stats.in + g_stat_in_atomic.load(std::memory_order_relaxed);
    const uint64_t total_in_bytes = g_stats.in_bytes + g_stat_in_bytes_atomic.load(std::memory_order_relaxed);
    const uint64_t total_unmapped = g_stats.unmapped + g_stat_unmapped_atomic.load(std::memory_order_relaxed);
    const uint64_t total_dropped = g_stats.dropped + g_stat_raw_dropped_atomic.load(std::memory_order_relaxed);
    char b[640];
    snprintf(b, sizeof(b), "link=%s out=%llu outBytes=%llu in=%llu inBytes=%llu dropped=%llu unmapped=%llu expired=%llu linkErrors=%llu probes=%llu pongs=%llu rtt=%llu rttAvg=%llu rttMax=%llu rttMin=%llu rttJitter=%llu peers=%zu inbox=%zu delayed=%zu lag=%u loss=%.1f",
             link_s, g_stats.out, g_stats.out_bytes, total_in, total_in_bytes,
             total_dropped, total_unmapped, g_stats.expired, g_stats.link_errors, g_stats.probes,
             g_stats.pongs, g_stats.rtt, g_stats.rtt_avg, g_stats.rtt_max, g_stats.rtt_min, g_stats.rtt_jitter, peer_n, inbox_sz, g_outbox.size(), g_lag_ms, g_loss_pct);
    return b;
}

static auto send_raw_unreliable_except_locked(uint64_t skip_key, uint8_t frame_type, const uint8_t* payload, size_t size) -> bool
{
    if (!payload || size == 0 || size > 1100) return false;
    bool any = false;
    if (g_direct_enabled.load(std::memory_order_relaxed))
    {
        for (auto it = g_direct_peers.begin(); it != g_direct_peers.end();)
        {
            if (it->first != skip_key && it->second.verified && it->second.sock != INVALID_SOCKET)
            {
                if (send_direct_raw(it->second.sock, it->first, frame_type, payload, size))
                {
                    any = true;
                }
                else
                {
                    int wsa = WSAGetLastError();
                    if (wsa == WSAENOTSOCK || wsa == WSAEINVAL) { it = g_direct_peers.erase(it); continue; }
                }
            }
            ++it;
        }
    }
    if (g_link.load(std::memory_order_relaxed) != Link::None)
    {
        std::vector<uint64_t> peer_keys;
        {
            std::shared_lock map_lk(g_map_mx);
            if (!g_key_to_fake.empty())
            {
                peer_keys.reserve(g_key_to_fake.size());
                for (const auto& [peer_key, _] : g_key_to_fake) peer_keys.push_back(peer_key);
            }
        }
        if (!peer_keys.empty())
        {
            uint8_t frame[1104];
            frame[0] = frame_type;
            memcpy(frame + 1, payload, size);
            for (uint64_t peer_key : peer_keys)
            {
                if (peer_key == skip_key) continue;
                queue_send(peer_key, 0, 0, frame, size + 1);
                any = true;
            }
        }
    }
    return any;
}

auto transport_send_raw_unreliable_except(uint64_t skip_key, uint8_t frame_type, const uint8_t* payload, size_t size) -> bool
{
    if (!payload || size == 0 || size > 1100) return false;
    if (g_link.load(std::memory_order_relaxed) == Link::None && !g_direct_enabled.load(std::memory_order_relaxed)) return false;
    if (g_pump_run.load(std::memory_order_relaxed))
    {
        {
            std::lock_guard tx_lk(g_tx_mx);
            if (g_raw_tx_pending.size() >= RAW_TX_MAX)
            {
                g_raw_tx_pending.pop_front();
                g_stat_raw_dropped_atomic.fetch_add(1, std::memory_order_relaxed);
            }
            RawTxFrame f{};
            f.skip_key = skip_key;
            f.frame_type = frame_type;
            f.size = static_cast<uint16_t>(size);
            memcpy(f.payload, payload, size);
            g_raw_tx_pending.push_back(f);
        }
        g_tx_cv.notify_one();
        return true;
    }
    std::lock_guard lock(g_mx);
    return send_raw_unreliable_except_locked(skip_key, frame_type, payload, size);
}

auto transport_send_raw_unreliable_all(uint8_t frame_type, const uint8_t* payload, size_t size) -> bool
{
    return transport_send_raw_unreliable_except(0, frame_type, payload, size);
}

auto transport_pump_now() -> void
{
    if (g_pump_run.load(std::memory_order_relaxed)) return; // background pump thread already drains every 1 ms
    if (g_link.load(std::memory_order_relaxed) == Link::None && !g_direct_enabled.load(std::memory_order_relaxed)) return;
    std::lock_guard lock(g_mx);
    if (g_link.load(std::memory_order_relaxed) != Link::None || g_direct_enabled.load(std::memory_order_relaxed)) pump();
}

auto transport_direct_reset() -> void
{
    std::lock_guard lock(g_mx);
    g_direct_active_probe = false;
    g_direct_peers.clear();
}

auto transport_rtt_info(uint64_t& rtt_ms, uint64_t& rtt_avg_ms, uint64_t& jitter_ms) -> void
{
    rtt_ms = g_rtt_atomic.load(std::memory_order_relaxed);
    rtt_avg_ms = g_rtt_avg_atomic.load(std::memory_order_relaxed);
    jitter_ms = g_rtt_jitter_atomic.load(std::memory_order_relaxed);
}

// LAN discovery uses a separate socket. Direct IP and Steam still carry gameplay.
namespace {
constexpr uint16_t LAN_DISCOVERY_PORT = 37779;
constexpr std::string_view LAN_QUERY = "PTLAN/1?";
constexpr std::string_view LAN_REPLY = "PTLAN/1!";
SOCKET lan_host = INVALID_SOCKET;
SOCKET lan_scan = INVALID_SOCKET;

void close_lan(SOCKET& s)
{
    if (s != INVALID_SOCKET) closesocket(s);
    s = INVALID_SOCKET;
}

SOCKET open_lan(bool host)
{
    SOCKET s = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP);
    if (s == INVALID_SOCKET) return s;
    u_long nonblocking = 1;
    BOOL broadcast = TRUE;
    sockaddr_in local{};
    local.sin_family = AF_INET;
    local.sin_port = htons(host ? LAN_DISCOVERY_PORT : 0);
    if (ioctlsocket(s, FIONBIO, &nonblocking) != 0 ||
        (!host && setsockopt(s, SOL_SOCKET, SO_BROADCAST, reinterpret_cast<const char*>(&broadcast), sizeof(broadcast)) != 0) ||
        bind(s, reinterpret_cast<const sockaddr*>(&local), sizeof(local)) != 0)
        close_lan(s);
    return s;
}
}

auto transport_shutdown() -> void
{
    {
        std::lock_guard life(g_pump_life_mx);
        g_pump_run.store(false, std::memory_order_relaxed);
        g_tx_cv.notify_all();
        if (g_pump_thread.joinable()) g_pump_thread.join();
    }
    std::lock_guard lock(g_mx);
    g_direct_enabled.store(false, std::memory_order_relaxed);
    g_direct_active_probe = false;
    g_direct_peers.clear();
    g_link.store(Link::None, std::memory_order_relaxed);
    close_lan(lan_host);
    close_lan(lan_scan);
}

auto transport_register(const Lua& lua) -> void
{
    lua.register_function("PTNative_LanAdvertise", [](const Lua& l) -> int {
        const auto info = lua_str_arg(l);
        if (info.empty()) { close_lan(lan_host); l.set_bool(true); return 1; }
        if (info.size() > 144) { l.set_bool(false); return 1; }
        if (lan_host == INVALID_SOCKET) lan_host = open_lan(true);
        if (lan_host == INVALID_SOCKET) { l.set_bool(false); return 1; }
        const auto reply = std::string(LAN_REPLY) + info;
        for (int i = 0; i < 12; ++i)
        {
            sockaddr_in source{};
            int length = sizeof(source);
            char packet[64];
            int bytes = recvfrom(lan_host, packet, sizeof(packet), 0, reinterpret_cast<sockaddr*>(&source), &length);
            if (bytes < 0) break;
            if (std::string_view(packet, bytes) != LAN_QUERY) continue;
            sendto(lan_host, reply.data(), static_cast<int>(reply.size()), 0, reinterpret_cast<sockaddr*>(&source), length);
        }
        l.set_bool(true);
        return 1;
    });
    lua.register_function("PTNative_LanSearch", [](const Lua& l) -> int {
        const bool include_loopback = l.get_stack_size() < 2 || l.get_bool(2);
        if (l.get_stack_size() >= 1 && !l.get_bool())
        {
            close_lan(lan_scan);
            l.set_bool(true);
            return 1;
        }
        if (lan_scan == INVALID_SOCKET) lan_scan = open_lan(false);
        if (lan_scan == INVALID_SOCKET) { l.set_bool(false); return 1; }
        sockaddr_in to{};
        to.sin_family = AF_INET;
        to.sin_port = htons(LAN_DISCOVERY_PORT);
        to.sin_addr.s_addr = htonl(INADDR_BROADCAST);
        const auto send_query = [&] {
            return sendto(lan_scan, LAN_QUERY.data(), static_cast<int>(LAN_QUERY.size()), 0,
                          reinterpret_cast<const sockaddr*>(&to), sizeof(to));
        };
        bool sent = send_query() >= 0;
        // Limited broadcast often goes out only on the preferred interface (for example a VPN).
        INTERFACE_INFO interfaces[64]{};
        DWORD bytes = 0;
        if (WSAIoctl(lan_scan, SIO_GET_INTERFACE_LIST, nullptr, 0,
                     interfaces, sizeof(interfaces), &bytes, nullptr, nullptr) == 0)
        {
            for (size_t i = 0; i < bytes / sizeof(INTERFACE_INFO); ++i)
            {
                const auto& iface = interfaces[i];
                if (!(iface.iiFlags & IFF_UP) || !(iface.iiFlags & IFF_BROADCAST) ||
                    (iface.iiFlags & IFF_LOOPBACK)) continue;
                const auto address = iface.iiAddress.AddressIn.sin_addr.s_addr;
                const auto mask = iface.iiNetmask.AddressIn.sin_addr.s_addr;
                if (!mask || mask == INADDR_BROADCAST) continue;
                to.sin_addr.s_addr = address | ~mask;
                sent = (send_query() >= 0) || sent;
            }
        }
        if (include_loopback)
        {
            to.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
            sent = (send_query() >= 0) || sent;
        }
        l.set_bool(sent);
        return 1;
    });
    lua.register_function("PTNative_LanPoll", [](const Lua& l) -> int {
        if (lan_scan == INVALID_SOCKET) return 0;
        for (int i = 0; i < 12; ++i)
        {
            sockaddr_in source{};
            int length = sizeof(source);
            char packet[160];
            int bytes = recvfrom(lan_scan, packet, sizeof(packet), 0, reinterpret_cast<sockaddr*>(&source), &length);
            if (bytes <= 0) break;
            const std::string_view row(packet, bytes);
            if (ntohs(source.sin_port) != LAN_DISCOVERY_PORT || !row.starts_with(LAN_REPLY)) continue;
            char address[INET_ADDRSTRLEN]{};
            if (!InetNtopA(AF_INET, &source.sin_addr, address, sizeof(address))) continue;
            l.set_string(std::string(address));
            l.set_string(std::string(row.substr(LAN_REPLY.size())));
            return 2;
        }
        return 0;
    });

    // Optional datagrams on the existing tunnel link (1..N peers); no extra socket, port or PT1/PT1A change.
    lua.register_function("PTNative_TunnelMotionSend", [](const Lua& l) -> int {
        auto kind = lua_str_arg(l), data = lua_str_arg(l);
        const bool direct_on = g_direct_enabled.load(std::memory_order_relaxed);
        const bool link_on = g_link.load(std::memory_order_relaxed) != Link::None;
        bool has_peers = direct_on;
        if (!has_peers && link_on)
        {
            std::shared_lock map_lk(g_map_mx);
            has_peers = !g_key_to_fake.empty();
        }
        const bool ok = (link_on || direct_on) && has_peers && data.size() <= 1050 && kind.size() <= 32 &&
            (kind.starts_with("g.motion.") || kind.starts_with("t.motion."));
        if (ok)
        {
            {
                std::lock_guard mlk(g_motion_mx);
                if (!g_motion_out.contains(kind) && g_motion_out.size() >= 64) { l.set_bool(false); return 1; }
                if (g_motion_out.contains(kind)) ++g_motion_replaced;
                g_motion_out[kind] = {0, ++g_motion_sequence, std::move(data)};
            }
            g_motion_out_dirty.store(true, std::memory_order_relaxed);
            g_tx_cv.notify_one();
        }
        l.set_bool(ok); return 1;
    });
    lua.register_function("PTNative_TunnelMotionPoll", [](const Lua& l) -> int {
        auto prefix = lua_str_arg(l);
        const bool direct_on = g_direct_enabled.load(std::memory_order_relaxed);
        const bool link_on = g_link.load(std::memory_order_relaxed) != Link::None;
        if (!link_on && !direct_on) return 0;
        if (!g_pump_run.load(std::memory_order_relaxed))
        {
            std::lock_guard lock(g_mx);
            pump();
        }
        std::lock_guard mlk(g_motion_mx);
        for (auto it = g_motion_in.begin(); it != g_motion_in.end(); ++it)
        {
            if (!it->first.starts_with(prefix)) continue;
            l.set_string(it->first); l.set_string(it->second.data); l.set_integer(static_cast<int64_t>(it->second.sequence));
            g_motion_in.erase(it); return 3;
        }
        return 0;
    });
    lua.register_function("PTNative_TunnelRtt", [](const Lua& l) -> int {
        uint64_t rtt = 0, avg = 0, jitter = 0;
        transport_rtt_info(rtt, avg, jitter);
        l.set_integer(static_cast<int64_t>(rtt));
        l.set_integer(static_cast<int64_t>(avg));
        l.set_integer(static_cast<int64_t>(jitter));
        return 3;
    });
    lua.register_function("PTNative_TunnelMotionReset", [](const Lua&) -> int {
        std::lock_guard lock(g_mx);
        {
            std::lock_guard mlk(g_motion_mx);
            g_motion_in.clear();
            g_motion_out.clear();
        }
        g_motion_out_dirty.store(false, std::memory_order_relaxed);
        g_direct_peers.clear();
        return 0;
    });
    // PTNative_TunnelDirect(enable[, activeProbe]): enables/disables direct-IP UDP sideband on the game's own socket.
    // Runs orthogonally alongside Link::Steam so a Steam-hosted session can seamlessly accept direct-IP guests too.
    lua.register_function("PTNative_TunnelDirect", [](const Lua& l) -> int {
        bool want = l.get_stack_size() >= 1 && l.get_bool();
        bool active_probe = l.get_stack_size() >= 1 && l.get_bool();
        if (want)
        {
            // Do not activate direct active probing on a client that is already tunneling via Steam/UDP.
            if (active_probe && g_link.load(std::memory_order_relaxed) != Link::None)
            {
                l.set_bool(false);
                return 1;
            }
            if (g_direct_enabled.load(std::memory_order_relaxed))
            {
                std::lock_guard lock(g_mx);
                g_direct_active_probe = active_probe;
                l.set_bool(true);
                return 1;
            }
            bool ok = install_hooks();
            if (ok)
            {
                {
                    std::lock_guard lock(g_mx);
                    g_direct_peers.clear();
                    g_direct_active_probe = active_probe;
                    g_direct_enabled.store(true, std::memory_order_relaxed);
                    pt_log("PT|native tunnel direct-udp sideband enabled probe=%d", active_probe ? 1 : 0);
                }
                ensure_pump_thread();
            }
            l.set_bool(ok && g_direct_enabled.load(std::memory_order_relaxed));
            return 1;
        }
        std::lock_guard lock(g_mx);
        if (g_direct_enabled.load(std::memory_order_relaxed) || g_direct_active_probe || !g_direct_peers.empty())
        {
            g_direct_enabled.store(false, std::memory_order_relaxed);
            g_direct_active_probe = false;
            g_direct_peers.clear();
            pt_log("PT|native tunnel direct-udp sideband disabled");
        }
        l.set_bool(true);
        return 1;
    });
    lua.register_function("PTNative_TunnelLink", [](const Lua& l) -> int {
        std::lock_guard lock(g_mx);
        const Link link = g_link.load(std::memory_order_relaxed);
        const bool direct_on = g_direct_enabled.load(std::memory_order_relaxed);
        bool fake_empty = true;
        {
            std::shared_lock map_lk(g_map_mx);
            fake_empty = g_key_to_fake.empty();
        }
        const char* s = link == Link::Udp ? "udp"
            : link == Link::Steam ? (direct_on && direct_verified_count() > 0 && fake_empty ? "direct" : "steam")
            : direct_on ? "direct" : "none";
        l.set_string(s);
        return 1;
    });
    lua.register_function("PTNative_TunnelDirectPeers", [](const Lua& l) -> int {
        std::lock_guard lock(g_mx);
        l.set_integer(static_cast<int64_t>(direct_verified_count()));
        return 1;
    });
    lua.register_function("PTNative_TunnelMotionStats", [](const Lua& l) -> int {
        std::lock_guard mlk(g_motion_mx);
        l.set_string("sent=" + std::to_string(g_motion_sent) + " received=" + std::to_string(g_motion_received) + " replaced=" + std::to_string(g_motion_replaced));
        return 1;
    });
    // PTNative_TunnelUdp(port): link = loopback UDP socket on 127.0.0.1:port (0 = any free port); turns the tunnel on
    lua.register_function("PTNative_TunnelUdp", [](const Lua& l) -> int {
        int port = l.get_stack_size() >= 1 && l.is_number() ? int(l.get_number()) : 0;
        l.set_bool(install_hooks() && open_udp(port));
        return 1;
    });
    // PTNative_TunnelSteam(channel): link = ISteamNetworkingMessages on that channel (needs PTNative_SteamEnable(true))
    lua.register_function("PTNative_TunnelSteam", [](const Lua& l) -> int {
        int channel = l.get_stack_size() >= 1 && l.is_number() ? int(l.get_number()) : 0;
        bool ok = install_hooks();
        if (ok)
        {
            std::lock_guard lock(g_mx);
            g_channel = channel, g_link = Link::Steam;
            pt_log("PT|native tunnel steam link channel=%d", channel);
        }
        if (ok) ensure_pump_thread();
        l.set_bool(ok);
        return 1;
    });
    // PTNative_TunnelPeer("10.77.0.1", "127.0.0.1:8811" | "steam:<steamid64>"): UE traffic to the fake address goes to that peer
    lua.register_function("PTNative_TunnelPeer", [](const Lua& l) -> int {
        auto fake_s = lua_str_arg(l), peer = lua_str_arg(l);
        in_addr fa{}, pa{};
        uint64_t key = 0;
        auto colon = peer.rfind(':');
        if (peer.starts_with("steam:")) key = strtoull(peer.c_str() + 6, nullptr, 10);
        else if (colon != std::string::npos && inet_pton(AF_INET, peer.substr(0, colon).c_str(), &pa) == 1)
            key = udp_key(ntohl(pa.s_addr), uint16_t(atoi(peer.c_str() + colon + 1)));
        bool ok = key && inet_pton(AF_INET, fake_s.c_str(), &fa) == 1 && (ntohl(fa.s_addr) & FAKE_MASK) == FAKE_NET;
        if (ok)
        {
            std::unique_lock map_lk(g_map_mx);
            uint32_t fake = ntohl(fa.s_addr);
            if (auto old = g_fake_to_key.find(fake); old != g_fake_to_key.end()) g_key_to_fake.erase(old->second);
            g_fake_to_key[fake] = key, g_key_to_fake[key] = fake;
        }
        pt_log("PT|native tunnel peer %s -> %s ok=%d", fake_s.c_str(), peer.c_str(), ok);
        l.set_bool(ok);
        return 1;
    });
    // PTNative_TunnelEmulate(lagMs, lossPercent): delay and drop our outgoing tunnel packets (both sides set it, like PktLag/PktLoss)
    lua.register_function("PTNative_TunnelEmulate", [](const Lua& l) -> int {
        double lag = l.get_stack_size() >= 1 && l.is_number() ? l.get_number() : 0;
        double loss = l.get_stack_size() >= 1 && l.is_number() ? l.get_number() : 0;
        std::lock_guard lock(g_mx);
        g_lag_ms = uint32_t(std::max(lag, 0.0)), g_loss_pct = std::clamp(loss, 0.0, 100.0);
        pt_log("PT|native tunnel emulate lag=%u loss=%.1f", g_lag_ms, g_loss_pct);
        return 0;
    });
    lua.register_function("PTNative_TunnelStats", [](const Lua& l) -> int {
        l.set_string(stats());
        return 1;
    });
}
