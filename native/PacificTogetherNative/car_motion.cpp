// Binary unreliable car motion (tunnel frame type 4) + native C++ Hermite interpolation buffer.
// Moves car pose parsing, jitter-buffer delay estimation, clock-drift PLL and Hermite spline evaluation
// out of Lua so guest car motion stays smooth without Lua GC spikes or ASCII parse overhead.
#define NOMINMAX
#define WIN32_LEAN_AND_MEAN
#include <Windows.h>

#include <algorithm>
#include <cmath>
#include <cstdint>
#include <cstdio>
#include <cstring>
#include <mutex>
#include <string>

#ifndef PT_CARMOTION_SELF_TEST
#include "transport.hpp"
using RC::LuaMadeSimple::Lua;
#endif

namespace
{

#pragma pack(push, 1)
struct CarMotionWire
{
    uint32_t world_hash;
    uint32_t seq;
    double host_time;
    float x, y, z;
    float pitch, yaw, roll;
    float vx, vy, vz;
};
#pragma pack(pop)
static_assert(sizeof(CarMotionWire) == 52, "CarMotionWire must stay compact and packed");

struct CarSample
{
    double recv_time;
    double motion_time;
    double host_time;
    double x, y, z;
    double pitch, yaw, roll;
    double vx, vy, vz;
};

struct CarPose
{
    double x, y, z;
    double pitch, yaw, roll;
    bool settled;
    bool valid;
};

static constexpr size_t BUF_CAP = 64;
static constexpr size_t GAP_CAP = 60;
static constexpr double MIN_DELAY = 0.06;
static constexpr double MAX_DELAY = 0.25;
static constexpr double MAX_EXTRAP = 0.25;
static constexpr double SETTLE_AFTER = 0.30;
static constexpr double MAX_COORD = 1e8;

static auto fnv1a_32(const char* s, size_t len) -> uint32_t
{
    uint32_t h = 2166136261u;
    for (size_t i = 0; i < len; ++i)
    {
        h ^= static_cast<uint8_t>(s[i]);
        h *= 16777619u;
    }
    return h ? h : 1u;
}

static auto wrap_deg(double a) -> double
{
    double r = std::fmod(a + 180.0, 360.0);
    if (r < 0.0) r += 360.0;
    return r - 180.0;
}

static auto finite_bounded(double v, double limit) -> bool
{
    return std::isfinite(v) && std::fabs(v) <= limit;
}

static auto qpc_seconds() -> double
{
    static LARGE_INTEGER freq = [] {
        LARGE_INTEGER f{};
        QueryPerformanceFrequency(&f);
        return f;
    }();
    LARGE_INTEGER now{};
    QueryPerformanceCounter(&now);
    return freq.QuadPart ? static_cast<double>(now.QuadPart) / static_cast<double>(freq.QuadPart) : 0.0;
}

class CarMotionEngine
{
  public:
    auto reset(uint32_t world_hash) -> void
    {
        world_hash_ = world_hash;
        last_rx_seq_ = 0;
        has_rx_seq_ = false;
        tx_seq_ = 0;
        buf_count_ = 0;
        buf_head_ = 0;
        gap_count_ = 0;
        gap_head_ = 0;
        has_clock_ = false;
        clock_offset_ = 0.0;
        last_host_time_ = 0.0;
        delay_ = 0.10;
        target_delay_ = 0.10;
    }

    auto set_world_hash(uint32_t world_hash) -> void
    {
        if (world_hash != 0 && world_hash != world_hash_) reset(world_hash);
    }

    auto next_tx_packet(uint32_t world_hash, double host_time,
                        double x, double y, double z,
                        double pitch, double yaw, double roll,
                        double vx, double vy, double vz) -> CarMotionWire
    {
        if (world_hash != 0 && world_hash != tx_world_hash_)
        {
            tx_world_hash_ = world_hash;
            tx_seq_ = 0;
        }
        CarMotionWire pkt{};
        pkt.world_hash = world_hash;
        pkt.seq = ++tx_seq_;
        pkt.host_time = host_time;
        pkt.x = static_cast<float>(x);
        pkt.y = static_cast<float>(y);
        pkt.z = static_cast<float>(z);
        pkt.pitch = static_cast<float>(pitch);
        pkt.yaw = static_cast<float>(yaw);
        pkt.roll = static_cast<float>(roll);
        pkt.vx = static_cast<float>(vx);
        pkt.vy = static_cast<float>(vy);
        pkt.vz = static_cast<float>(vz);
        ++stat_sent_;
        return pkt;
    }

    auto ingest_wire(const CarMotionWire& pkt, double recv_time, double jitter_s = 0.0) -> bool
    {
        if (world_hash_ != 0 && pkt.world_hash != world_hash_)
        {
            ++stat_dropped_;
            return false;
        }
        if (has_rx_seq_ && pkt.seq <= last_rx_seq_)
        {
            ++stat_dropped_;
            return false;
        }
        if (!push_sample(pkt.host_time, recv_time,
                         pkt.x, pkt.y, pkt.z,
                         pkt.pitch, pkt.yaw, pkt.roll,
                         pkt.vx, pkt.vy, pkt.vz, jitter_s))
        {
            ++stat_dropped_;
            return false;
        }
        last_rx_seq_ = pkt.seq;
        has_rx_seq_ = true;
        ++stat_recv_;
        return true;
    }

    auto push_sample(double host_time, double recv_time,
                     double x, double y, double z,
                     double pitch, double yaw, double roll,
                     double vx, double vy, double vz,
                     double jitter_s = 0.0) -> bool
    {
        if (!finite_bounded(host_time, 1e12) || !finite_bounded(recv_time, 1e12) ||
            !finite_bounded(x, MAX_COORD) || !finite_bounded(y, MAX_COORD) || !finite_bounded(z, MAX_COORD) ||
            !finite_bounded(pitch, 3600.0) || !finite_bounded(yaw, 3600.0) || !finite_bounded(roll, 3600.0) ||
            !finite_bounded(vx, MAX_COORD) || !finite_bounded(vy, MAX_COORD) || !finite_bounded(vz, MAX_COORD))
        {
            return false;
        }
        if (has_clock_ && host_time <= last_host_time_) return false;

        const double offset = recv_time - host_time;
        if (!has_clock_)
        {
            clock_offset_ = offset;
            has_clock_ = true;
            delay_ = target_delay_;
        }
        else
        {
            // Follow clock drift slowly; a delayed packet must not move the presentation clock abruptly.
            const double step = std::clamp((offset - clock_offset_) * 0.01, -0.0005, 0.0005);
            clock_offset_ += step;
        }
        last_host_time_ = host_time;

        double motion_time = host_time + clock_offset_;
        if (buf_count_ > 0)
        {
            const CarSample& prev = at(buf_count_ - 1);
            const double gap = std::max(0.0, recv_time - prev.recv_time);
            gaps_[gap_head_] = gap;
            gap_head_ = (gap_head_ + 1) % GAP_CAP;
            if (gap_count_ < GAP_CAP) ++gap_count_;

            double tmp[GAP_CAP];
            for (size_t i = 0; i < gap_count_; ++i) tmp[i] = gaps_[i];
            size_t p95_idx = std::min(gap_count_ - 1, static_cast<size_t>(std::ceil(gap_count_ * 0.95)) - 1);
            std::nth_element(tmp, tmp + p95_idx, tmp + gap_count_);
            const double p95 = tmp[p95_idx];
            const double jitter_floor = std::max(0.0, jitter_s) * 1.5;
            target_delay_ = std::clamp(std::max(1.5 * p95 + 0.015, jitter_floor + 0.06), MIN_DELAY, MAX_DELAY);

            if (motion_time <= prev.motion_time) motion_time = prev.motion_time + 1e-4;
        }

        CarSample s{recv_time, motion_time, host_time, x, y, z, pitch, yaw, roll, vx, vy, vz};
        if (buf_count_ < BUF_CAP)
        {
            buf_[(buf_head_ + buf_count_) % BUF_CAP] = s;
            ++buf_count_;
        }
        else
        {
            buf_[buf_head_] = s;
            buf_head_ = (buf_head_ + 1) % BUF_CAP;
        }
        return true;
    }

    auto sample(double now) -> CarPose
    {
        CarPose out{};
        if (buf_count_ == 0) return out;

        delay_ += (target_delay_ - delay_) * 0.01;
        const double r = now - delay_;

        for (size_t i = buf_count_ - 1; i > 0; --i)
        {
            const CarSample& a = at(i - 1);
            const CarSample& b = at(i);
            if (a.motion_time <= r && r < b.motion_time)
            {
                const double h = b.motion_time - a.motion_time;
                const double s = h > 1e-9 ? (r - a.motion_time) / h : 0.0;
                const double s2 = s * s;
                const double s3 = s2 * s;
                const double h00 = 2.0 * s3 - 3.0 * s2 + 1.0;
                const double h10 = s3 - 2.0 * s2 + s;
                const double h01 = -2.0 * s3 + 3.0 * s2;
                const double h11 = s3 - s2;
                out.x = h00 * a.x + h10 * h * a.vx + h01 * b.x + h11 * h * b.vx;
                out.y = h00 * a.y + h10 * h * a.vy + h01 * b.y + h11 * h * b.vy;
                out.z = h00 * a.z + h10 * h * a.vz + h01 * b.z + h11 * h * b.vz;
                out.pitch = a.pitch + wrap_deg(b.pitch - a.pitch) * s;
                out.yaw = a.yaw + wrap_deg(b.yaw - a.yaw) * s;
                out.roll = a.roll + wrap_deg(b.roll - a.roll) * s;
                out.settled = false;
                out.valid = true;
                return out;
            }
        }

        const CarSample& first = at(0);
        const CarSample& last = at(buf_count_ - 1);
        const CarSample& z = (r < first.motion_time) ? first : last;
        const double dt = std::clamp(r - z.motion_time, 0.0, MAX_EXTRAP);
        out.x = z.x + z.vx * dt;
        out.y = z.y + z.vy * dt;
        out.z = z.z + z.vz * dt;
        out.pitch = z.pitch;
        out.yaw = z.yaw;
        out.roll = z.roll;
        out.settled = (r > last.motion_time + SETTLE_AFTER);
        out.valid = true;
        return out;
    }

    auto stats_str() const -> std::string
    {
        char b[256];
        snprintf(b, sizeof(b), "sent=%llu recv=%llu dropped=%llu samples=%zu delayMs=%.1f targetMs=%.1f",
                 stat_sent_, stat_recv_, stat_dropped_, buf_count_, delay_ * 1000.0, target_delay_ * 1000.0);
        return b;
    }

    auto delay_ms() const -> double { return delay_ * 1000.0; }
    auto target_delay_ms() const -> double { return target_delay_ * 1000.0; }
    auto sample_count() const -> size_t { return buf_count_; }
    auto last_rx(double now, double& age_out, double& vx, double& vy, double& vz) const -> bool
    {
        if (buf_count_ == 0) return false;
        const CarSample& last = at(buf_count_ - 1);
        age_out = std::max(0.0, now - last.recv_time);
        vx = last.vx;
        vy = last.vy;
        vz = last.vz;
        return true;
    }

  private:
    auto at(size_t i) const -> const CarSample& { return buf_[(buf_head_ + i) % BUF_CAP]; }

    uint32_t world_hash_{};
    uint32_t tx_world_hash_{};
    uint32_t tx_seq_{};
    uint32_t last_rx_seq_{};
    bool has_rx_seq_{};
    CarSample buf_[BUF_CAP]{};
    size_t buf_count_{};
    size_t buf_head_{};
    double gaps_[GAP_CAP]{};
    size_t gap_count_{};
    size_t gap_head_{};
    bool has_clock_{};
    double clock_offset_{};
    double last_host_time_{};
    double delay_{0.10};
    double target_delay_{0.10};
    uint64_t stat_sent_{};
    uint64_t stat_recv_{};
    uint64_t stat_dropped_{};
};

static std::mutex g_car_mx;
static CarMotionEngine g_car;

} // namespace

#ifndef PT_CARMOTION_SELF_TEST

static auto lua_num_arg(const Lua& l, bool& ok) -> double
{
    if (l.get_stack_size() < 1 || !l.is_number())
    {
        ok = false;
        return 0.0;
    }
    return l.get_number();
}

auto car_motion_on_packet(uint64_t /*from_key*/, const uint8_t* payload, uint32_t size) -> void
{
    if (!payload || size != sizeof(CarMotionWire)) return;
    CarMotionWire pkt{};
    memcpy(&pkt, payload, sizeof(pkt));
    uint64_t rtt = 0, avg = 0, jitter = 0;
    // Note: called from transport.cpp::deliver() while transport mutex is held; do not re-enter transport_rtt_info here.
    (void)rtt;
    (void)avg;
    (void)jitter;
    const double now = qpc_seconds();
    std::lock_guard lock(g_car_mx);
    g_car.ingest_wire(pkt, now, 0.0);
}

auto car_motion_register(const Lua& lua) -> void
{
    // PTNative_CarMotionReset([worldToken]): clear Hermite buffer and bind expected world token hash
    lua.register_function("PTNative_CarMotionReset", [](const Lua& l) -> int {
        auto tok = lua_str_arg(l);
        uint32_t h = tok.empty() ? 0u : fnv1a_32(tok.data(), tok.size());
        std::lock_guard lock(g_car_mx);
        g_car.reset(h);
        return 0;
    });

    // PTNative_CarMotionSend(worldToken, x, y, z, pitch, yaw, roll, vx, vy, vz) -> bool
    // Sends a 52-byte binary frame (type 4) over the unreliable tunnel to all mapped peers.
    lua.register_function("PTNative_CarMotionSend", [](const Lua& l) -> int {
        auto tok = lua_str_arg(l);
        bool ok = !tok.empty();
        double x = lua_num_arg(l, ok), y = lua_num_arg(l, ok), z = lua_num_arg(l, ok);
        double pitch = lua_num_arg(l, ok), yaw = lua_num_arg(l, ok), roll = lua_num_arg(l, ok);
        double vx = lua_num_arg(l, ok), vy = lua_num_arg(l, ok), vz = lua_num_arg(l, ok);
        if (!ok)
        {
            l.set_bool(false);
            return 1;
        }
        uint32_t h = fnv1a_32(tok.data(), tok.size());
        CarMotionWire pkt{};
        {
            std::lock_guard lock(g_car_mx);
            pkt = g_car.next_tx_packet(h, qpc_seconds(), x, y, z, pitch, yaw, roll, vx, vy, vz);
        }
        bool sent = transport_send_raw_unreliable_all(4, reinterpret_cast<const uint8_t*>(&pkt), sizeof(pkt));
        l.set_bool(sent);
        return 1;
    });

    // PTNative_CarMotionPush(hostTime, x, y, z, pitch, yaw, roll, vx, vy, vz) -> bool
    // Fallback / guestauth ingestion into the same C++ Hermite buffer.
    lua.register_function("PTNative_CarMotionPush", [](const Lua& l) -> int {
        bool ok = true;
        double host_time = lua_num_arg(l, ok);
        double x = lua_num_arg(l, ok), y = lua_num_arg(l, ok), z = lua_num_arg(l, ok);
        double pitch = lua_num_arg(l, ok), yaw = lua_num_arg(l, ok), roll = lua_num_arg(l, ok);
        double vx = lua_num_arg(l, ok), vy = lua_num_arg(l, ok), vz = lua_num_arg(l, ok);
        if (!ok)
        {
            l.set_bool(false);
            return 1;
        }
        uint64_t rtt = 0, avg = 0, jitter = 0;
        transport_rtt_info(rtt, avg, jitter);
        std::lock_guard lock(g_car_mx);
        bool accepted = g_car.push_sample(host_time, qpc_seconds(), x, y, z, pitch, yaw, roll, vx, vy, vz,
                                          static_cast<double>(jitter) * 0.001);
        l.set_bool(accepted);
        return 1;
    });

    // PTNative_CarMotionSample() -> x, y, z, pitch, yaw, roll, settled (or nil if no samples yet)
    lua.register_function("PTNative_CarMotionSample", [](const Lua& l) -> int {
        transport_pump_now();
        CarPose pose{};
        {
            std::lock_guard lock(g_car_mx);
            pose = g_car.sample(qpc_seconds());
        }
        if (!pose.valid) return 0;
        l.set_number(pose.x);
        l.set_number(pose.y);
        l.set_number(pose.z);
        l.set_number(pose.pitch);
        l.set_number(pose.yaw);
        l.set_number(pose.roll);
        l.set_bool(pose.settled);
        return 7;
    });

    // PTNative_CarMotionLastRx() -> ageSec, vx, vy, vz (or nil if no sample)
    lua.register_function("PTNative_CarMotionLastRx", [](const Lua& l) -> int {
        transport_pump_now();
        double age = 0, vx = 0, vy = 0, vz = 0;
        bool has = false;
        {
            std::lock_guard lock(g_car_mx);
            has = g_car.last_rx(qpc_seconds(), age, vx, vy, vz);
        }
        if (!has) return 0;
        l.set_number(age);
        l.set_number(vx);
        l.set_number(vy);
        l.set_number(vz);
        return 4;
    });

    // PTNative_CarMotionStats() -> diagnostic string
    lua.register_function("PTNative_CarMotionStats", [](const Lua& l) -> int {
        std::lock_guard lock(g_car_mx);
        l.set_string(g_car.stats_str());
        return 1;
    });
}

#else

#include <cassert>
#include <iostream>

int main()
{
    CarMotionEngine eng;
    const uint32_t world = fnv1a_32("epoch-1", 7);
    eng.reset(world);

    // 1. Constant-velocity Hermite interpolation at exact midpoint
    auto p1 = eng.next_tx_packet(world, 10.00, 0.0, 0.0, 0.0, 0.0, 179.0, 0.0, 100.0, 0.0, 0.0);
    auto p2 = eng.next_tx_packet(world, 10.05, 5.0, 0.0, 0.0, 0.0, -179.0, 0.0, 100.0, 0.0, 0.0);
    auto p3 = eng.next_tx_packet(world, 10.10, 10.0, 0.0, 0.0, 0.0, -177.0, 0.0, 100.0, 0.0, 0.0);
    assert(eng.ingest_wire(p1, 20.00));
    assert(eng.ingest_wire(p2, 20.05));
    assert(eng.ingest_wire(p3, 20.10));

    // Reject wrong world hash & out-of-order seq
    auto bad_world = p3;
    bad_world.world_hash = fnv1a_32("epoch-2", 7);
    bad_world.seq = 99;
    assert(!eng.ingest_wire(bad_world, 20.15));
    assert(!eng.ingest_wire(p2, 20.16)); // stale seq

    // Delay starts at ~0.10s; at now=20.125, r=20.025 -> midpoint between p1 (20.00) and p2 (20.05)
    CarPose mid = eng.sample(20.125);
    assert(mid.valid && !mid.settled);
    assert(std::fabs(mid.x - 2.5) < 0.25);
    // Shortest arc between 179 and -179 passes through +-180 (not 0!)
    assert(std::fabs(std::fabs(mid.yaw) - 180.0) < 2.0);

    // 2. Extrapolation cap at 0.25s and settled flag after 0.30s
    CarPose ext = eng.sample(21.00);
    assert(ext.valid && ext.settled);
    // Last sample at x=10, vx=100; max extrap 0.25s -> x=35
    assert(std::fabs(ext.x - 35.0) < 1e-3);

    // 3. NaN rejection
    auto nan_pkt = eng.next_tx_packet(world, 10.20, NAN, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0);
    assert(!eng.ingest_wire(nan_pkt, 20.20));

    std::cout << "PASS car_motion self-test: " << eng.stats_str() << "\n";
    return 0;
}

#endif
