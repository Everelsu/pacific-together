// Binary unreliable motion lanes over transport.cpp:
//   Frame type 5: Car wheels + suspension (4 wheels x 8 floats = 144 bytes)
//   Frame type 6: Car cosmetics + antenna batch (up to 4 slots in 113 bytes)
//   Frame type 7: Universal entity motion batch (moving anomalies + loose items, up to 16/packet)
//   Frame type 8: Car doors/hood/trunk batch (up to 6 slots in 161 bytes)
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
#include <unordered_map>
#include <vector>

#ifndef PT_MOTIONBIN_SELF_TEST
#include "transport.hpp"
#include <Unreal/UObject.hpp>
#include <Unreal/UObjectGlobals.hpp>
#include <Unreal/CoreUObject/UObject/Class.hpp>
#include <Unreal/CoreUObject/UObject/UnrealType.hpp>
#include <Unreal/FWeakObjectPtr.hpp>
using RC::LuaMadeSimple::Lua;
using namespace RC::Unreal;
#endif

namespace
{

static constexpr double PI = 3.14159265358979323846;
static constexpr double TWO_PI = 2.0 * PI;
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

static auto wrap_rad(double a) -> double
{
    double r = std::fmod(a + PI, TWO_PI);
    if (r < 0.0) r += TWO_PI;
    return r - PI;
}

static auto finite_bounded(double v, double limit) -> bool
{
    return std::isfinite(v) && std::fabs(v) <= limit;
}

static auto qpc_now() -> double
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

// ---------------------------------------------------------------------------
// Frame Type 5: Binary Wheel + Suspension Motion
// ---------------------------------------------------------------------------
#pragma pack(push, 1)
struct WheelEntryWire
{
    float px, py, pz;
    float pitch, yaw, roll;
    float phase, omega;
};
struct WheelMotionWire
{
    uint32_t world_hash;
    uint32_t seq;
    double host_time;
    WheelEntryWire w[4];
};
#pragma pack(pop)
static_assert(sizeof(WheelMotionWire) == 144, "WheelMotionWire must stay packed (144 bytes)");

struct WheelSample
{
    double recv_time;
    double motion_time;
    WheelEntryWire w[4];
};

struct WheelPoseOut
{
    double px[4], py[4], pz[4];
    double pitch[4], yaw[4], roll[4];
    double phase[4];
    bool still;
    bool valid;
};

class WheelMotionEngine
{
  public:
    static constexpr size_t CAP = 32;
    static constexpr double MIN_DELAY = 0.045;
    static constexpr double MAX_DELAY = 0.25;
    static constexpr double MAX_EXTRAP = 0.25;

    auto reset(uint32_t world_hash) -> void
    {
        world_hash_ = world_hash;
        has_rx_seq_ = false;
        last_rx_seq_ = 0;
        tx_seq_ = 0;
        count_ = 0;
        head_ = 0;
        has_clock_ = false;
        clock_offset_ = 0.0;
        last_host_time_ = 0.0;
        delay_ = 0.10;
    }

    auto make_tx(uint32_t world_hash, double host_time, const WheelEntryWire w[4]) -> WheelMotionWire
    {
        if (world_hash != 0 && world_hash != tx_world_hash_)
        {
            tx_world_hash_ = world_hash;
            tx_seq_ = 0;
        }
        WheelMotionWire pkt{};
        pkt.world_hash = world_hash;
        pkt.seq = ++tx_seq_;
        pkt.host_time = host_time;
        memcpy(pkt.w, w, sizeof(pkt.w));
        ++sent_;
        return pkt;
    }

    auto ingest(const WheelMotionWire& pkt, double recv_time) -> bool
    {
        if (world_hash_ != 0 && pkt.world_hash != world_hash_) return false;
        if (has_rx_seq_ && pkt.seq <= last_rx_seq_) return false;
        if (!finite_bounded(pkt.host_time, 1e12)) return false;
        if (has_clock_ && pkt.host_time <= last_host_time_) return false;
        for (int i = 0; i < 4; ++i)
        {
            const auto& e = pkt.w[i];
            if (!finite_bounded(e.px, 1e5) || !finite_bounded(e.py, 1e5) || !finite_bounded(e.pz, 1e5) ||
                !finite_bounded(e.pitch, 3600.0) || !finite_bounded(e.yaw, 3600.0) || !finite_bounded(e.roll, 3600.0) ||
                !finite_bounded(e.phase, 1e7) || !finite_bounded(e.omega, 1e6))
                return false;
        }
        const double offset = recv_time - pkt.host_time;
        if (!has_clock_)
        {
            clock_offset_ = offset;
            has_clock_ = true;
        }
        else if (std::fabs(offset - clock_offset_) > 0.50)
        {
            // Recover immediately after host pause or long hitch instead of freezing wheels for 30 s.
            clock_offset_ = offset;
            count_ = 0;
            head_ = 0;
        }
        else
        {
            const double diff = offset - clock_offset_;
            const double step = diff < 0.0
                ? std::clamp(diff * 0.08, -0.005, 0.0)
                : std::clamp(diff * 0.005, 0.0, 0.0005);
            clock_offset_ += step;
        }
        last_host_time_ = pkt.host_time;
        double mt = pkt.host_time + clock_offset_;
        if (count_ > 0)
        {
            const auto& prev = at(count_ - 1);
            double gap = std::clamp(recv_time - prev.recv_time, 0.01, 0.25);
            double target = std::clamp(1.6 * gap + 0.02, MIN_DELAY, MAX_DELAY);
            delay_ += (target - delay_) * 0.05;
            if (mt <= prev.motion_time) mt = prev.motion_time + 1e-4;
        }
        WheelSample s{};
        s.recv_time = recv_time;
        s.motion_time = mt;
        memcpy(s.w, pkt.w, sizeof(s.w));
        if (count_ < CAP)
        {
            buf_[(head_ + count_) % CAP] = s;
            ++count_;
        }
        else
        {
            buf_[head_] = s;
            head_ = (head_ + 1) % CAP;
        }
        last_rx_seq_ = pkt.seq;
        has_rx_seq_ = true;
        ++recv_;
        return true;
    }

    auto sample(double now) const -> WheelPoseOut
    {
        WheelPoseOut out{};
        if (count_ == 0) return out;
        const double r = now - delay_;
        const WheelSample* a = &at(count_ - 1);
        const WheelSample* b = a;
        double u = 0.0;
        double extrap = 0.0;
        bool found = false;
        for (size_t i = count_ - 1; i > 0; --i)
        {
            const auto& s0 = at(i - 1);
            const auto& s1 = at(i);
            if (s0.motion_time <= r && r < s1.motion_time)
            {
                a = &s0;
                b = &s1;
                double h = s1.motion_time - s0.motion_time;
                u = h > 1e-9 ? (r - s0.motion_time) / h : 0.0;
                found = true;
                break;
            }
        }
        if (!found)
        {
            if (r < at(0).motion_time)
            {
                a = b = &at(0);
            }
            else
            {
                a = b = &at(count_ - 1);
                extrap = std::clamp(r - b->motion_time, 0.0, MAX_EXTRAP);
            }
        }

        double spin_sum = 0.0;
        double delta_sum = 0.0;
        for (int i = 0; i < 4; ++i)
        {
            const auto& wa = a->w[i];
            const auto& wb = b->w[i];
            out.px[i] = wa.px + (wb.px - wa.px) * u;
            out.py[i] = wa.py + (wb.py - wa.py) * u;
            out.pz[i] = wa.pz + (wb.pz - wa.pz) * u;
            out.pitch[i] = wa.pitch + wrap_deg(wb.pitch - wa.pitch) * u;
            out.yaw[i] = wa.yaw + wrap_deg(wb.yaw - wa.yaw) * u;
            out.roll[i] = wa.roll + wrap_deg(wb.roll - wa.roll) * u;
            if (found)
            {
                double dt = b->motion_time - a->motion_time;
                double expected = wa.phase + 0.5 * (wa.omega + wb.omega) * dt;
                double delta = wrap_rad(wb.phase - expected);
                out.phase[i] = wa.phase + (expected - wa.phase + delta) * u;
            }
            else
            {
                out.phase[i] = wb.phase + wb.omega * extrap;
            }
            spin_sum += std::fabs(wa.omega) + std::fabs(wb.omega);
            delta_sum += std::fabs(wb.px - wa.px) + std::fabs(wb.py - wa.py) + std::fabs(wb.pz - wa.pz) +
                         std::fabs(wrap_deg(wb.yaw - wa.yaw));
        }
        out.still = (spin_sum < 1e-3 && delta_sum < 1e-3 && r > at(count_ - 1).motion_time + 0.25);
        out.valid = true;
        return out;
    }

    auto stats() const -> std::pair<uint64_t, uint64_t> { return {sent_, recv_}; }

  private:
    auto at(size_t i) const -> const WheelSample& { return buf_[(head_ + i) % CAP]; }
    uint32_t world_hash_{}, tx_world_hash_{}, tx_seq_{}, last_rx_seq_{};
    bool has_rx_seq_{}, has_clock_{};
    WheelSample buf_[CAP]{};
    size_t count_{}, head_{};
    double clock_offset_{}, last_host_time_{}, delay_{0.10};
    uint64_t sent_{}, recv_{};
};

// ---------------------------------------------------------------------------
// Frame Type 6: Binary Cosmetics + Antenna Batch (up to 4 slots in 1 packet)
//   Slot 0: BobbleTop, 1: HangingMesh, 2: SM_Wagon_01_KeyPhysics, 3: AntenaeDummyActor
// ---------------------------------------------------------------------------
#pragma pack(push, 1)
struct CosmeticSlotWire
{
    float px, py, pz;
    float pitch, yaw, roll;
};
struct CosmeticBatchWire
{
    uint32_t world_hash;
    uint32_t seq;
    double host_time;
    uint8_t mask;
    CosmeticSlotWire slot[4];
};
#pragma pack(pop)
static_assert(sizeof(CosmeticBatchWire) == 113, "CosmeticBatchWire must stay packed (113 bytes)");

struct CosmeticSample
{
    double t;
    CosmeticSlotWire s;
};

class CosmeticBatchEngine
{
  public:
    static constexpr size_t CAP = 16;
    static constexpr double DELAY = 0.08;

    auto reset(uint32_t world_hash) -> void
    {
        world_hash_ = world_hash;
        has_rx_seq_ = false;
        last_rx_seq_ = 0;
        tx_seq_ = 0;
        stage_mask_ = 0;
        for (int i = 0; i < 4; ++i)
        {
            counts_[i] = 0;
            heads_[i] = 0;
        }
    }

    auto stage(int idx, float px, float py, float pz, float pitch, float yaw, float roll) -> bool
    {
        if (idx < 0 || idx >= 4) return false;
        stage_mask_ |= static_cast<uint8_t>(1u << idx);
        stage_slots_[idx] = {px, py, pz, pitch, yaw, roll};
        return true;
    }

    auto flush(uint32_t world_hash, double host_time, CosmeticBatchWire& out) -> bool
    {
        if (stage_mask_ == 0) return false;
        if (world_hash != 0 && world_hash != tx_world_hash_)
        {
            tx_world_hash_ = world_hash;
            tx_seq_ = 0;
        }
        out = {};
        out.world_hash = world_hash;
        out.seq = ++tx_seq_;
        out.host_time = host_time;
        out.mask = stage_mask_;
        memcpy(out.slot, stage_slots_, sizeof(out.slot));
        stage_mask_ = 0;
        ++sent_;
        return true;
    }

    auto ingest(const CosmeticBatchWire& pkt, double recv_time) -> bool
    {
        if (world_hash_ != 0 && pkt.world_hash != world_hash_) return false;
        if (has_rx_seq_ && pkt.seq <= last_rx_seq_) return false;
        for (int i = 0; i < 4; ++i)
        {
            if (!(pkt.mask & (1u << i))) continue;
            const auto& c = pkt.slot[i];
            if (!finite_bounded(c.px, 500.0) || !finite_bounded(c.py, 500.0) || !finite_bounded(c.pz, 500.0) ||
                !finite_bounded(c.pitch, 3600.0) || !finite_bounded(c.yaw, 3600.0) || !finite_bounded(c.roll, 3600.0))
                continue;
            CosmeticSample s{recv_time, c};
            if (counts_[i] < CAP)
            {
                buf_[i][(heads_[i] + counts_[i]) % CAP] = s;
                ++counts_[i];
            }
            else
            {
                buf_[i][heads_[i]] = s;
                heads_[i] = (heads_[i] + 1) % CAP;
            }
        }
        last_rx_seq_ = pkt.seq;
        has_rx_seq_ = true;
        ++recv_;
        return true;
    }

    auto sample(int idx, double now, CosmeticSlotWire& out) const -> bool
    {
        if (idx < 0 || idx >= 4 || counts_[idx] == 0) return false;
        const size_t n = counts_[idx];
        const double r = now - DELAY;
        auto at = [&](size_t k) -> const CosmeticSample& { return buf_[idx][(heads_[idx] + k) % CAP]; };
        for (size_t i = n - 1; i > 0; --i)
        {
            const auto& a = at(i - 1);
            const auto& b = at(i);
            if (a.t <= r && r < b.t)
            {
                double h = b.t - a.t;
                double u = h > 1e-9 ? (r - a.t) / h : 0.0;
                out.px = static_cast<float>(a.s.px + (b.s.px - a.s.px) * u);
                out.py = static_cast<float>(a.s.py + (b.s.py - a.s.py) * u);
                out.pz = static_cast<float>(a.s.pz + (b.s.pz - a.s.pz) * u);
                out.pitch = static_cast<float>(a.s.pitch + wrap_deg(b.s.pitch - a.s.pitch) * u);
                out.yaw = static_cast<float>(a.s.yaw + wrap_deg(b.s.yaw - a.s.yaw) * u);
                out.roll = static_cast<float>(a.s.roll + wrap_deg(b.s.roll - a.s.roll) * u);
                return true;
            }
        }
        out = (r < at(0).t) ? at(0).s : at(n - 1).s;
        return true;
    }

    auto stats() const -> std::pair<uint64_t, uint64_t> { return {sent_, recv_}; }

  private:
    uint32_t world_hash_{}, tx_world_hash_{}, tx_seq_{}, last_rx_seq_{};
    bool has_rx_seq_{};
    uint8_t stage_mask_{};
    CosmeticSlotWire stage_slots_[4]{};
    CosmeticSample buf_[4][CAP]{};
    size_t counts_[4]{}, heads_[4]{};
    uint64_t sent_{}, recv_{};
};

// ---------------------------------------------------------------------------
// Frame Type 7: Universal Entity Motion Interpolator (anomalies & loose items)
// ---------------------------------------------------------------------------
#pragma pack(push, 1)
struct EntityEntryWire
{
    uint32_t entity_id;
    float x, y, z;
    float pitch, yaw, roll;
    float vx, vy, vz;
};
struct EntityBatchHeader
{
    uint32_t world_hash;
    uint32_t seq;
    double host_time;
    uint8_t count;
};
#pragma pack(pop)
static_assert(sizeof(EntityEntryWire) == 40, "EntityEntryWire must stay packed");
static_assert(sizeof(EntityBatchHeader) == 17, "EntityBatchHeader must stay packed");

struct EntitySample
{
    double t;
    double x, y, z;
    double pitch, yaw, roll;
    double vx, vy, vz;
};

struct EntityBuf
{
    static constexpr size_t CAP = 16;
    EntitySample buf[CAP]{};
    size_t count{};
    size_t head{};
    double last_seen{};
};

class EntityMotionEngine
{
  public:
    static constexpr size_t MAX_BATCH = 16;
    static constexpr size_t MAX_ENTITIES = 256;
    static constexpr double DELAY = 0.08;
    static constexpr double MAX_EXTRAP = 0.20;
    static constexpr double STALE_S = 5.0;

    auto reset(uint32_t world_hash) -> void
    {
        world_hash_ = world_hash;
        has_rx_seq_ = false;
        last_rx_seq_ = 0;
        tx_seq_ = 0;
        staged_.clear();
        entities_.clear();
    }

    auto stage(uint32_t entity_id, float x, float y, float z,
               float pitch, float yaw, float roll, float vx, float vy, float vz) -> bool
    {
        if (entity_id == 0) return false;
        for (auto& e : staged_)
        {
            if (e.entity_id == entity_id)
            {
                e = {entity_id, x, y, z, pitch, yaw, roll, vx, vy, vz};
                return true;
            }
        }
        if (staged_.size() >= MAX_BATCH) return false;
        staged_.push_back({entity_id, x, y, z, pitch, yaw, roll, vx, vy, vz});
        return true;
    }

    auto flush(uint32_t world_hash, double host_time, std::vector<uint8_t>& out) -> bool
    {
        if (staged_.empty()) return false;
        if (world_hash != 0 && world_hash != tx_world_hash_)
        {
            tx_world_hash_ = world_hash;
            tx_seq_ = 0;
        }
        EntityBatchHeader hdr{};
        hdr.world_hash = world_hash;
        hdr.seq = ++tx_seq_;
        hdr.host_time = host_time;
        hdr.count = static_cast<uint8_t>(staged_.size());
        out.resize(sizeof(hdr) + staged_.size() * sizeof(EntityEntryWire));
        memcpy(out.data(), &hdr, sizeof(hdr));
        memcpy(out.data() + sizeof(hdr), staged_.data(), staged_.size() * sizeof(EntityEntryWire));
        staged_.clear();
        ++sent_;
        return true;
    }

    auto ingest(const uint8_t* data, uint32_t size, double recv_time) -> bool
    {
        if (!data || size < sizeof(EntityBatchHeader)) return false;
        EntityBatchHeader hdr{};
        memcpy(&hdr, data, sizeof(hdr));
        if (hdr.count == 0 || hdr.count > MAX_BATCH) return false;
        if (size != sizeof(hdr) + hdr.count * sizeof(EntityEntryWire)) return false;
        if (world_hash_ != 0 && hdr.world_hash != world_hash_) return false;
        if (has_rx_seq_ && hdr.seq <= last_rx_seq_) return false;

        if (entities_.size() >= MAX_ENTITIES)
        {
            for (auto it = entities_.begin(); it != entities_.end();)
            {
                if (recv_time - it->second.last_seen > STALE_S) it = entities_.erase(it);
                else ++it;
            }
        }

        const uint8_t* p = data + sizeof(hdr);
        for (uint8_t i = 0; i < hdr.count; ++i)
        {
            EntityEntryWire e{};
            memcpy(&e, p + i * sizeof(EntityEntryWire), sizeof(e));
            if (e.entity_id == 0 ||
                !finite_bounded(e.x, MAX_COORD) || !finite_bounded(e.y, MAX_COORD) || !finite_bounded(e.z, MAX_COORD) ||
                !finite_bounded(e.pitch, 3600.0) || !finite_bounded(e.yaw, 3600.0) || !finite_bounded(e.roll, 3600.0) ||
                !finite_bounded(e.vx, MAX_COORD) || !finite_bounded(e.vy, MAX_COORD) || !finite_bounded(e.vz, MAX_COORD))
                continue;
            if (!entities_.contains(e.entity_id) && entities_.size() >= MAX_ENTITIES) continue;
            auto& b = entities_[e.entity_id];
            b.last_seen = recv_time;
            EntitySample s{recv_time, e.x, e.y, e.z, e.pitch, e.yaw, e.roll, e.vx, e.vy, e.vz};
            if (b.count < EntityBuf::CAP)
            {
                b.buf[(b.head + b.count) % EntityBuf::CAP] = s;
                ++b.count;
            }
            else
            {
                b.buf[b.head] = s;
                b.head = (b.head + 1) % EntityBuf::CAP;
            }
        }
        last_rx_seq_ = hdr.seq;
        has_rx_seq_ = true;
        ++recv_;
        return true;
    }

    auto sample(uint32_t entity_id, double now,
                double& x, double& y, double& z,
                double& pitch, double& yaw, double& roll) const -> bool
    {
        auto it = entities_.find(entity_id);
        if (it == entities_.end() || it->second.count == 0) return false;
        const auto& b = it->second;
        if (now - b.last_seen > STALE_S) return false;
        const double r = now - DELAY;
        auto at = [&](size_t k) -> const EntitySample& { return b.buf[(b.head + k) % EntityBuf::CAP]; };
        for (size_t i = b.count - 1; i > 0; --i)
        {
            const auto& s0 = at(i - 1);
            const auto& s1 = at(i);
            if (s0.t <= r && r < s1.t)
            {
                const double h = s1.t - s0.t;
                const double s = h > 1e-9 ? (r - s0.t) / h : 0.0;
                const double s2 = s * s, s3 = s2 * s;
                const double h00 = 2 * s3 - 3 * s2 + 1, h10 = s3 - 2 * s2 + s;
                const double h01 = -2 * s3 + 3 * s2, h11 = s3 - s2;
                x = h00 * s0.x + h10 * h * s0.vx + h01 * s1.x + h11 * h * s1.vx;
                y = h00 * s0.y + h10 * h * s0.vy + h01 * s1.y + h11 * h * s1.vy;
                z = h00 * s0.z + h10 * h * s0.vz + h01 * s1.z + h11 * h * s1.vz;
                pitch = s0.pitch + wrap_deg(s1.pitch - s0.pitch) * s;
                yaw = s0.yaw + wrap_deg(s1.yaw - s0.yaw) * s;
                roll = s0.roll + wrap_deg(s1.roll - s0.roll) * s;
                return true;
            }
        }
        const auto& z_s = (r < at(0).t) ? at(0) : at(b.count - 1);
        const double dt = std::clamp(r - z_s.t, 0.0, MAX_EXTRAP);
        x = z_s.x + z_s.vx * dt;
        y = z_s.y + z_s.vy * dt;
        z = z_s.z + z_s.vz * dt;
        pitch = z_s.pitch;
        yaw = z_s.yaw;
        roll = z_s.roll;
        return true;
    }

    auto stats() const -> std::pair<uint64_t, uint64_t> { return {sent_, recv_}; }

  private:
    uint32_t world_hash_{}, tx_world_hash_{}, tx_seq_{}, last_rx_seq_{};
    bool has_rx_seq_{};
    std::vector<EntityEntryWire> staged_;
    std::unordered_map<uint32_t, EntityBuf> entities_;
    uint64_t sent_{}, recv_{};
};

// ---------------------------------------------------------------------------
// Frame Type 8: Car Doors / Hood / Trunk Batch (6 slots in 161 bytes)
//   0: FrontLeft, 1: FrontRight, 2: RearLeft, 3: RearRight, 4: Hood, 5: Trunk
// ---------------------------------------------------------------------------
#pragma pack(push, 1)
struct DoorBatchWire
{
    uint32_t world_hash;
    uint32_t seq;
    double host_time;
    uint8_t mask;
    CosmeticSlotWire slot[6];
};
#pragma pack(pop)
static_assert(sizeof(DoorBatchWire) == 161, "DoorBatchWire must stay packed (161 bytes)");

struct DoorGlide
{
    bool active{};
    double at{};
    CosmeticSlotWire from{};
    CosmeticSlotWire to{};
};

class DoorBatchEngine
{
  public:
    static constexpr double GLIDE_S = 0.075;

    auto reset(uint32_t world_hash) -> void
    {
        world_hash_ = world_hash;
        has_rx_seq_ = false;
        last_rx_seq_ = 0;
        tx_seq_ = 0;
        stage_mask_ = 0;
        for (int i = 0; i < 6; ++i) doors_[i] = {};
    }

    auto stage(int idx, float px, float py, float pz, float pitch, float yaw, float roll) -> bool
    {
        if (idx < 0 || idx >= 6) return false;
        stage_mask_ |= static_cast<uint8_t>(1u << idx);
        stage_slots_[idx] = {px, py, pz, pitch, yaw, roll};
        return true;
    }

    auto flush(uint32_t world_hash, double host_time, DoorBatchWire& out) -> bool
    {
        if (world_hash != 0 && world_hash != tx_world_hash_)
        {
            tx_world_hash_ = world_hash;
            tx_seq_ = 0;
        }
        out = {};
        out.world_hash = world_hash;
        out.seq = ++tx_seq_;
        out.host_time = host_time;
        out.mask = stage_mask_;
        memcpy(out.slot, stage_slots_, sizeof(out.slot));
        stage_mask_ = 0;
        ++sent_;
        return true;
    }

    auto ingest(const DoorBatchWire& pkt, double recv_time) -> bool
    {
        if (world_hash_ != 0 && pkt.world_hash != world_hash_) return false;
        if (has_rx_seq_ && pkt.seq <= last_rx_seq_) return false;
        for (int i = 0; i < 6; ++i)
        {
            if (!(pkt.mask & (1u << i)))
            {
                doors_[i].active = false;
                continue;
            }
            const auto& c = pkt.slot[i];
            if (!finite_bounded(c.px, 1e5) || !finite_bounded(c.py, 1e5) || !finite_bounded(c.pz, 1e5) ||
                !finite_bounded(c.pitch, 3600.0) || !finite_bounded(c.yaw, 3600.0) || !finite_bounded(c.roll, 3600.0))
                continue;
            CosmeticSlotWire cur{};
            bool settled = false;
            if (doors_[i].active && sample_one(i, recv_time, cur, settled))
                doors_[i].from = cur;
            else
                doors_[i].from = c;
            doors_[i].to = c;
            doors_[i].at = recv_time;
            doors_[i].active = true;
        }
        last_rx_seq_ = pkt.seq;
        has_rx_seq_ = true;
        ++recv_;
        return true;
    }

    auto sample_one(int idx, double now, CosmeticSlotWire& out, bool& settled) const -> bool
    {
        if (idx < 0 || idx >= 6 || !doors_[idx].active) return false;
        const auto& d = doors_[idx];
        double dt = std::max(0.0, now - d.at);
        double u = std::min(1.0, dt / GLIDE_S);
        out.px = static_cast<float>(d.from.px + (d.to.px - d.from.px) * u);
        out.py = static_cast<float>(d.from.py + (d.to.py - d.from.py) * u);
        out.pz = static_cast<float>(d.from.pz + (d.to.pz - d.from.pz) * u);
        out.pitch = static_cast<float>(d.from.pitch + wrap_deg(d.to.pitch - d.from.pitch) * u);
        out.yaw = static_cast<float>(d.from.yaw + wrap_deg(d.to.yaw - d.from.yaw) * u);
        out.roll = static_cast<float>(d.from.roll + wrap_deg(d.to.roll - d.from.roll) * u);
        settled = (dt >= GLIDE_S);
        return true;
    }

    auto stats() const -> std::pair<uint64_t, uint64_t> { return {sent_, recv_}; }

  private:
    uint32_t world_hash_{}, tx_world_hash_{}, tx_seq_{}, last_rx_seq_{};
    bool has_rx_seq_{};
    uint8_t stage_mask_{};
    CosmeticSlotWire stage_slots_[6]{};
    DoorGlide doors_[6]{};
    uint64_t sent_{}, recv_{};
};

static std::mutex g_mb_mx;
static WheelMotionEngine g_wheels;
static CosmeticBatchEngine g_cosmetics;
static EntityMotionEngine g_entities;
static DoorBatchEngine g_doors;

} // namespace

#ifndef PT_MOTIONBIN_SELF_TEST

static auto mb_num(const Lua& l, bool& ok) -> double
{
    if (l.get_stack_size() < 1 || !l.is_number()) { ok = false; return 0.0; }
    return l.get_number();
}

auto motion_bin_on_packet(uint8_t frame_type, uint64_t /*from_key*/, const uint8_t* payload, uint32_t size) -> void
{
    if (!payload) return;
    const double now = qpc_now();
    std::lock_guard lock(g_mb_mx);
    if (frame_type == 5 && size == sizeof(WheelMotionWire))
    {
        WheelMotionWire pkt{};
        memcpy(&pkt, payload, sizeof(pkt));
        g_wheels.ingest(pkt, now);
    }
    else if (frame_type == 6 && size == sizeof(CosmeticBatchWire))
    {
        CosmeticBatchWire pkt{};
        memcpy(&pkt, payload, sizeof(pkt));
        g_cosmetics.ingest(pkt, now);
    }
    else if (frame_type == 7)
    {
        g_entities.ingest(payload, size, now);
    }
    else if (frame_type == 8 && size == sizeof(DoorBatchWire))
    {
        DoorBatchWire pkt{};
        memcpy(&pkt, payload, sizeof(pkt));
        g_doors.ingest(pkt, now);
    }
}

auto motion_bin_register(const Lua& lua) -> void
{
    // --- Frame 5: Wheels ---
    lua.register_function("PTNative_WheelMotionReset", [](const Lua& l) -> int {
        auto tok = lua_str_arg(l);
        uint32_t h = tok.empty() ? 0u : fnv1a_32(tok.data(), tok.size());
        std::lock_guard lock(g_mb_mx);
        g_wheels.reset(h);
        return 0;
    });
    lua.register_function("PTNative_WheelMotionSend", [](const Lua& l) -> int {
        auto tok = lua_str_arg(l);
        bool ok = !tok.empty();
        WheelEntryWire w[4]{};
        for (int i = 0; i < 4; ++i)
        {
            w[i].px = static_cast<float>(mb_num(l, ok));
            w[i].py = static_cast<float>(mb_num(l, ok));
            w[i].pz = static_cast<float>(mb_num(l, ok));
            w[i].pitch = static_cast<float>(mb_num(l, ok));
            w[i].yaw = static_cast<float>(mb_num(l, ok));
            w[i].roll = static_cast<float>(mb_num(l, ok));
            w[i].phase = static_cast<float>(mb_num(l, ok));
            w[i].omega = static_cast<float>(mb_num(l, ok));
        }
        if (!ok) { l.set_bool(false); return 1; }
        uint32_t h = fnv1a_32(tok.data(), tok.size());
        WheelMotionWire pkt{};
        {
            std::lock_guard lock(g_mb_mx);
            pkt = g_wheels.make_tx(h, qpc_now(), w);
        }
        l.set_bool(transport_send_raw_unreliable_all(5, reinterpret_cast<const uint8_t*>(&pkt), sizeof(pkt)));
        return 1;
    });
    lua.register_function("PTNative_WheelMotionSample", [](const Lua& l) -> int {
        WheelPoseOut out{};
        {
            std::lock_guard lock(g_mb_mx);
            out = g_wheels.sample(qpc_now());
        }
        if (!out.valid) return 0;
        for (int i = 0; i < 4; ++i)
        {
            l.set_number(out.px[i]);
            l.set_number(out.py[i]);
            l.set_number(out.pz[i]);
            l.set_number(out.pitch[i]);
            l.set_number(out.yaw[i]);
            l.set_number(out.roll[i]);
            l.set_number(out.phase[i]);
        }
        l.set_bool(out.still);
        return 29;
    });

#ifndef PT_MOTIONBIN_SELF_TEST
    // Native C++ 60 Hz wheel pose read/broadcast & apply: eliminates ~21 Lua->UFunction calls and 13 table
    // allocations per frame while using the exact same UE4 KismetMathLibrary math and UFunction layouts.
    struct Vec3f { float x, y, z; };
    struct Rot3f { float pitch, yaw, roll; };
    struct WheelUApi
    {
        bool resolved = false, ok = false;
        UObject* kml = nullptr;
        UFunction *fnGetTransform = nullptr, *fnGetCompLoc = nullptr, *fnGetCompRot = nullptr;
        UFunction *fnSetWorldLocRot = nullptr;
        UFunction *fnXformLoc = nullptr, *fnXformRot = nullptr;
        UFunction *fnInvXformLoc = nullptr, *fnInvXformRot = nullptr, *fnComposeRot = nullptr;
        UFunction *fnAngPos = nullptr, *fnAngVel = nullptr;
        int offGetTransformRet = -1, sizeTransform = 0;
        int offGetLocRet = -1, offGetRotRet = -1;
        int offSetLoc = -1, offSetRot = -1, offSetSweep = -1, offSetTeleport = -1;
        int offXL_T = -1, offXL_L = -1, offXL_Ret = -1;
        int offXR_T = -1, offXR_R = -1, offXR_Ret = -1;
        int offIXL_T = -1, offIXL_L = -1, offIXL_Ret = -1;
        int offIXR_T = -1, offIXR_R = -1, offIXR_Ret = -1;
        int offCR_A = -1, offCR_B = -1, offCR_Ret = -1;
        int offAngPosRet = -1, offAngVelRet = -1;

        static int propOff(UFunction* fn, const wchar_t* name, int* outSize = nullptr)
        {
            if (!fn) return -1;
            auto* p = fn->GetPropertyByNameInChain(name);
            if (!p) return -1;
            if (outSize) *outSize = p->GetSize();
            return p->GetOffset_Internal();
        }
        bool ready()
        {
            if (resolved) return ok;
            resolved = true;
            kml = UObjectGlobals::StaticFindObject(nullptr, nullptr, STR("/Script/Engine.Default__KismetMathLibrary"));
            fnGetTransform = UObjectGlobals::StaticFindObject<UFunction*>(nullptr, nullptr, STR("/Script/Engine.Actor:GetTransform"));
            fnGetCompLoc = UObjectGlobals::StaticFindObject<UFunction*>(nullptr, nullptr, STR("/Script/Engine.SceneComponent:K2_GetComponentLocation"));
            fnGetCompRot = UObjectGlobals::StaticFindObject<UFunction*>(nullptr, nullptr, STR("/Script/Engine.SceneComponent:K2_GetComponentRotation"));
            fnSetWorldLocRot = UObjectGlobals::StaticFindObject<UFunction*>(nullptr, nullptr, STR("/Script/Engine.SceneComponent:K2_SetWorldLocationAndRotation"));
            fnXformLoc = UObjectGlobals::StaticFindObject<UFunction*>(nullptr, nullptr, STR("/Script/Engine.KismetMathLibrary:TransformLocation"));
            fnXformRot = UObjectGlobals::StaticFindObject<UFunction*>(nullptr, nullptr, STR("/Script/Engine.KismetMathLibrary:TransformRotation"));
            fnInvXformLoc = UObjectGlobals::StaticFindObject<UFunction*>(nullptr, nullptr, STR("/Script/Engine.KismetMathLibrary:InverseTransformLocation"));
            fnInvXformRot = UObjectGlobals::StaticFindObject<UFunction*>(nullptr, nullptr, STR("/Script/Engine.KismetMathLibrary:InverseTransformRotation"));
            fnComposeRot = UObjectGlobals::StaticFindObject<UFunction*>(nullptr, nullptr, STR("/Script/Engine.KismetMathLibrary:ComposeRotators"));
            offGetTransformRet = propOff(fnGetTransform, STR("ReturnValue"), &sizeTransform);
            offGetLocRet = propOff(fnGetCompLoc, STR("ReturnValue"));
            offGetRotRet = propOff(fnGetCompRot, STR("ReturnValue"));
            offSetLoc = propOff(fnSetWorldLocRot, STR("NewLocation"));
            offSetRot = propOff(fnSetWorldLocRot, STR("NewRotation"));
            offSetSweep = propOff(fnSetWorldLocRot, STR("bSweep"));
            offSetTeleport = propOff(fnSetWorldLocRot, STR("bTeleport"));
            offXL_T = propOff(fnXformLoc, STR("T")); offXL_L = propOff(fnXformLoc, STR("Location")); offXL_Ret = propOff(fnXformLoc, STR("ReturnValue"));
            offXR_T = propOff(fnXformRot, STR("T")); offXR_R = propOff(fnXformRot, STR("Rotation")); offXR_Ret = propOff(fnXformRot, STR("ReturnValue"));
            offIXL_T = propOff(fnInvXformLoc, STR("T")); offIXL_L = propOff(fnInvXformLoc, STR("Location")); offIXL_Ret = propOff(fnInvXformLoc, STR("ReturnValue"));
            offIXR_T = propOff(fnInvXformRot, STR("T")); offIXR_R = propOff(fnInvXformRot, STR("Rotation")); offIXR_Ret = propOff(fnInvXformRot, STR("ReturnValue"));
            offCR_A = propOff(fnComposeRot, STR("A")); offCR_B = propOff(fnComposeRot, STR("B")); offCR_Ret = propOff(fnComposeRot, STR("ReturnValue"));
            ok = kml && fnGetTransform && fnGetCompLoc && fnGetCompRot && fnSetWorldLocRot &&
                 fnXformLoc && fnXformRot && fnInvXformLoc && fnInvXformRot && fnComposeRot &&
                 sizeTransform > 0 && sizeTransform <= 64 &&
                 offGetTransformRet >= 0 && offGetLocRet >= 0 && offGetRotRet >= 0 &&
                 offSetLoc >= 0 && offSetRot >= 0 && offSetSweep >= 0 && offSetTeleport >= 0 &&
                 offXL_T >= 0 && offXL_L >= 0 && offXL_Ret >= 0 &&
                 offXR_T >= 0 && offXR_R >= 0 && offXR_Ret >= 0 &&
                 offIXL_T >= 0 && offIXL_L >= 0 && offIXL_Ret >= 0 &&
                 offIXR_T >= 0 && offIXR_R >= 0 && offIXR_Ret >= 0 &&
                 offCR_A >= 0 && offCR_B >= 0 && offCR_Ret >= 0;
            return ok;
        }
        bool ensureWheelBodyFns(UObject* body)
        {
            if (fnAngPos && fnAngVel) return true;
            if (!body) return false;
            fnAngPos = body->GetFunctionByNameInChain(STR("GetAngularPosition"));
            fnAngVel = body->GetFunctionByNameInChain(STR("GetAngularVelocity"));
            offAngPosRet = propOff(fnAngPos, STR("ReturnValue"));
            offAngVelRet = propOff(fnAngVel, STR("ReturnValue"));
            return fnAngPos && fnAngVel && offAngPosRet >= 0 && offAngVelRet >= 0;
        }
        static bool validObj(UObject* o)
        {
            if (!o) return false;
            FWeakObjectPtr w(o);
            return w.Get() == o;
        }
        void call(UObject* obj, UFunction* fn, void* parms) const { obj->ProcessEvent(fn, parms); }
        bool getTransform(UObject* actor, uint8_t out64[64]) const
        {
            uint8_t buf[128]{};
            if (fnGetTransform->GetParmsSize() > sizeof(buf)) return false;
            call(actor, fnGetTransform, buf);
            memcpy(out64, buf + offGetTransformRet, sizeTransform);
            return true;
        }
        Vec3f getCompLoc(UObject* comp) const
        {
            uint8_t buf[64]{};
            call(comp, fnGetCompLoc, buf);
            Vec3f r{}; memcpy(&r, buf + offGetLocRet, sizeof(r)); return r;
        }
        Rot3f getCompRot(UObject* comp) const
        {
            uint8_t buf[64]{};
            call(comp, fnGetCompRot, buf);
            Rot3f r{}; memcpy(&r, buf + offGetRotRet, sizeof(r)); return r;
        }
        float getFloatFn(UObject* obj, UFunction* fn, int off) const
        {
            uint8_t buf[64]{};
            call(obj, fn, buf);
            float r = 0.0f; memcpy(&r, buf + off, sizeof(r)); return r;
        }
        Vec3f xformLoc(UFunction* fn, int offT, int offL, int offRet, const uint8_t t[64], Vec3f v) const
        {
            uint8_t buf[160]{};
            memcpy(buf + offT, t, sizeTransform);
            memcpy(buf + offL, &v, sizeof(v));
            call(kml, fn, buf);
            Vec3f r{}; memcpy(&r, buf + offRet, sizeof(r)); return r;
        }
        Rot3f xformRot(UFunction* fn, int offT, int offR, int offRet, const uint8_t t[64], Rot3f v) const
        {
            uint8_t buf[160]{};
            memcpy(buf + offT, t, sizeTransform);
            memcpy(buf + offR, &v, sizeof(v));
            call(kml, fn, buf);
            Rot3f r{}; memcpy(&r, buf + offRet, sizeof(r)); return r;
        }
        Rot3f composeRot(Rot3f a, Rot3f b) const
        {
            uint8_t buf[96]{};
            memcpy(buf + offCR_A, &a, sizeof(a));
            memcpy(buf + offCR_B, &b, sizeof(b));
            call(kml, fnComposeRot, buf);
            Rot3f r{}; memcpy(&r, buf + offCR_Ret, sizeof(r)); return r;
        }
        void setWorldLocRot(UObject* comp, Vec3f loc, Rot3f rot) const
        {
            std::vector<uint8_t> buf(fnSetWorldLocRot->GetParmsSize(), 0);
            memcpy(buf.data() + offSetLoc, &loc, sizeof(loc));
            memcpy(buf.data() + offSetRot, &rot, sizeof(rot));
            buf[offSetSweep] = 0;
            buf[offSetTeleport] = 1;
            call(comp, fnSetWorldLocRot, buf.data());
        }
    };
    static WheelUApi g_wheel_api;
    static struct {
        bool valid = false;
        double at = 0.0;
        uint8_t ct[64]{};
        WheelPoseOut pose{};
    } g_wheel_parked;

    // PTNative_WheelMotionApply(car_addr, m1, m2, m3, m4) -> bool (true if sampled & applied/skipped while parked)
    lua.register_function("PTNative_WheelMotionApply", [](const Lua& l) -> int {
        if (!g_wheel_api.ready() || l.get_stack_size() < 5) { l.set_bool(false); return 1; }
        auto* car = reinterpret_cast<UObject*>(static_cast<uintptr_t>(l.get_integer()));
        UObject* meshes[4]{};
        for (int i = 0; i < 4; ++i)
            meshes[i] = reinterpret_cast<UObject*>(static_cast<uintptr_t>(l.get_integer()));
        if (!WheelUApi::validObj(car)) { l.set_bool(false); return 1; }
        WheelPoseOut out{};
        const double now = qpc_now();
        {
            std::lock_guard lock(g_mb_mx);
            out = g_wheels.sample(now);
        }
        if (!out.valid) { l.set_bool(false); return 1; }
        uint8_t ct[64]{};
        if (!g_wheel_api.getTransform(car, ct)) { l.set_bool(false); return 1; }
        if (out.still && g_wheel_parked.valid && (now - g_wheel_parked.at) < 0.25 &&
            memcmp(ct, g_wheel_parked.ct, g_wheel_api.sizeTransform) == 0 &&
            memcmp(&out, &g_wheel_parked.pose, sizeof(out)) == 0)
        {
            l.set_bool(true);
            return 1;
        }
        g_wheel_parked.valid = true;
        g_wheel_parked.at = now;
        memcpy(g_wheel_parked.ct, ct, g_wheel_api.sizeTransform);
        g_wheel_parked.pose = out;
        constexpr double RAD2DEG = 180.0 / PI;
        for (int i = 0; i < 4; ++i)
        {
            if (!WheelUApi::validObj(meshes[i])) continue;
            Vec3f lp{static_cast<float>(out.px[i]), static_cast<float>(out.py[i]), static_cast<float>(out.pz[i])};
            Rot3f steering{static_cast<float>(out.pitch[i]), static_cast<float>(out.yaw[i]), static_cast<float>(out.roll[i])};
            Rot3f rolling{static_cast<float>(-out.phase[i] * RAD2DEG), 0.0f, 0.0f};
            Vec3f wp = g_wheel_api.xformLoc(g_wheel_api.fnXformLoc, g_wheel_api.offXL_T, g_wheel_api.offXL_L, g_wheel_api.offXL_Ret, ct, lp);
            Rot3f lr = g_wheel_api.composeRot(rolling, steering);
            Rot3f wr = g_wheel_api.xformRot(g_wheel_api.fnXformRot, g_wheel_api.offXR_T, g_wheel_api.offXR_R, g_wheel_api.offXR_Ret, ct, lr);
            g_wheel_api.setWorldLocRot(meshes[i], wp, wr);
        }
        l.set_bool(true);
        return 1;
    });

    // PTNative_WheelMotionBroadcast(world_token, car_addr, m1..m4, b1..b4) -> bool
    lua.register_function("PTNative_WheelMotionBroadcast", [](const Lua& l) -> int {
        if (!g_wheel_api.ready() || l.get_stack_size() < 10) { l.set_bool(false); return 1; }
        auto tok = lua_str_arg(l);
        if (tok.empty()) { l.set_bool(false); return 1; }
        auto* car = reinterpret_cast<UObject*>(static_cast<uintptr_t>(l.get_integer()));
        UObject* meshes[4]{};
        UObject* bodies[4]{};
        for (int i = 0; i < 4; ++i) meshes[i] = reinterpret_cast<UObject*>(static_cast<uintptr_t>(l.get_integer()));
        for (int i = 0; i < 4; ++i) bodies[i] = reinterpret_cast<UObject*>(static_cast<uintptr_t>(l.get_integer()));
        if (!WheelUApi::validObj(car)) { l.set_bool(false); return 1; }
        for (int i = 0; i < 4; ++i)
            if (!WheelUApi::validObj(meshes[i]) || !WheelUApi::validObj(bodies[i])) { l.set_bool(false); return 1; }
        if (!g_wheel_api.ensureWheelBodyFns(bodies[0])) { l.set_bool(false); return 1; }
        uint8_t ct[64]{};
        if (!g_wheel_api.getTransform(car, ct)) { l.set_bool(false); return 1; }
        constexpr double RAD2DEG = 180.0 / PI;
        WheelEntryWire w[4]{};
        for (int i = 0; i < 4; ++i)
        {
            Vec3f wp = g_wheel_api.getCompLoc(meshes[i]);
            Rot3f wr = g_wheel_api.getCompRot(meshes[i]);
            Vec3f lp = g_wheel_api.xformLoc(g_wheel_api.fnInvXformLoc, g_wheel_api.offIXL_T, g_wheel_api.offIXL_L, g_wheel_api.offIXL_Ret, ct, wp);
            Rot3f lr = g_wheel_api.xformRot(g_wheel_api.fnInvXformRot, g_wheel_api.offIXR_T, g_wheel_api.offIXR_R, g_wheel_api.offIXR_Ret, ct, wr);
            float phase = g_wheel_api.getFloatFn(bodies[i], g_wheel_api.fnAngPos, g_wheel_api.offAngPosRet);
            float omega = g_wheel_api.getFloatFn(bodies[i], g_wheel_api.fnAngVel, g_wheel_api.offAngVelRet);
            Rot3f steering = g_wheel_api.composeRot({static_cast<float>(phase * RAD2DEG), 0.0f, 0.0f}, lr);
            w[i].px = lp.x; w[i].py = lp.y; w[i].pz = lp.z;
            w[i].pitch = steering.pitch; w[i].yaw = steering.yaw; w[i].roll = steering.roll;
            w[i].phase = phase; w[i].omega = omega;
        }
        uint32_t h = fnv1a_32(tok.data(), tok.size());
        WheelMotionWire pkt{};
        {
            std::lock_guard lock(g_mb_mx);
            pkt = g_wheels.make_tx(h, qpc_now(), w);
        }
        l.set_bool(transport_send_raw_unreliable_all(5, reinterpret_cast<const uint8_t*>(&pkt), sizeof(pkt)));
        return 1;
    });
#endif

    // --- Frame 6: Cosmetics + Antenna Batch ---
    lua.register_function("PTNative_CosmeticMotionReset", [](const Lua& l) -> int {
        auto tok = lua_str_arg(l);
        uint32_t h = tok.empty() ? 0u : fnv1a_32(tok.data(), tok.size());
        std::lock_guard lock(g_mb_mx);
        g_cosmetics.reset(h);
        return 0;
    });
    lua.register_function("PTNative_CosmeticMotionStage", [](const Lua& l) -> int {
        bool ok = true;
        int idx = static_cast<int>(mb_num(l, ok));
        float px = static_cast<float>(mb_num(l, ok));
        float py = static_cast<float>(mb_num(l, ok));
        float pz = static_cast<float>(mb_num(l, ok));
        float pitch = static_cast<float>(mb_num(l, ok));
        float yaw = static_cast<float>(mb_num(l, ok));
        float roll = static_cast<float>(mb_num(l, ok));
        if (!ok) { l.set_bool(false); return 1; }
        std::lock_guard lock(g_mb_mx);
        l.set_bool(g_cosmetics.stage(idx, px, py, pz, pitch, yaw, roll));
        return 1;
    });
    lua.register_function("PTNative_CosmeticMotionFlush", [](const Lua& l) -> int {
        auto tok = lua_str_arg(l);
        if (tok.empty()) { l.set_bool(false); return 1; }
        uint32_t h = fnv1a_32(tok.data(), tok.size());
        CosmeticBatchWire pkt{};
        bool ready = false;
        {
            std::lock_guard lock(g_mb_mx);
            ready = g_cosmetics.flush(h, qpc_now(), pkt);
        }
        l.set_bool(ready && transport_send_raw_unreliable_all(6, reinterpret_cast<const uint8_t*>(&pkt), sizeof(pkt)));
        return 1;
    });
    lua.register_function("PTNative_CosmeticMotionSample", [](const Lua& l) -> int {
        bool ok = true;
        int idx = static_cast<int>(mb_num(l, ok));
        if (!ok) return 0;
        transport_pump_now();
        CosmeticSlotWire s{};
        bool found = false;
        {
            std::lock_guard lock(g_mb_mx);
            found = g_cosmetics.sample(idx, qpc_now(), s);
        }
        if (!found) return 0;
        l.set_number(s.px);
        l.set_number(s.py);
        l.set_number(s.pz);
        l.set_number(s.pitch);
        l.set_number(s.yaw);
        l.set_number(s.roll);
        return 6;
    });

    // --- Frame 7: Universal Entity Motion ---
    lua.register_function("PTNative_EntityMotionReset", [](const Lua& l) -> int {
        auto tok = lua_str_arg(l);
        uint32_t h = tok.empty() ? 0u : fnv1a_32(tok.data(), tok.size());
        std::lock_guard lock(g_mb_mx);
        g_entities.reset(h);
        return 0;
    });
    lua.register_function("PTNative_EntityMotionStage", [](const Lua& l) -> int {
        auto key = lua_str_arg(l);
        bool ok = !key.empty();
        float x = static_cast<float>(mb_num(l, ok));
        float y = static_cast<float>(mb_num(l, ok));
        float z = static_cast<float>(mb_num(l, ok));
        float pitch = static_cast<float>(mb_num(l, ok));
        float yaw = static_cast<float>(mb_num(l, ok));
        float roll = static_cast<float>(mb_num(l, ok));
        float vx = static_cast<float>(mb_num(l, ok));
        float vy = static_cast<float>(mb_num(l, ok));
        float vz = static_cast<float>(mb_num(l, ok));
        if (!ok) { l.set_bool(false); return 1; }
        uint32_t id = fnv1a_32(key.data(), key.size());
        std::lock_guard lock(g_mb_mx);
        l.set_bool(g_entities.stage(id, x, y, z, pitch, yaw, roll, vx, vy, vz));
        return 1;
    });
    lua.register_function("PTNative_EntityMotionFlush", [](const Lua& l) -> int {
        auto tok = lua_str_arg(l);
        if (tok.empty()) { l.set_bool(false); return 1; }
        uint32_t h = fnv1a_32(tok.data(), tok.size());
        std::vector<uint8_t> buf;
        bool ready = false;
        {
            std::lock_guard lock(g_mb_mx);
            ready = g_entities.flush(h, qpc_now(), buf);
        }
        l.set_bool(ready && transport_send_raw_unreliable_all(7, buf.data(), buf.size()));
        return 1;
    });
    lua.register_function("PTNative_EntityMotionSample", [](const Lua& l) -> int {
        auto key = lua_str_arg(l);
        if (key.empty()) return 0;
        transport_pump_now();
        uint32_t id = fnv1a_32(key.data(), key.size());
        double x = 0, y = 0, z = 0, pitch = 0, yaw = 0, roll = 0;
        bool found = false;
        {
            std::lock_guard lock(g_mb_mx);
            found = g_entities.sample(id, qpc_now(), x, y, z, pitch, yaw, roll);
        }
        if (!found) return 0;
        l.set_number(x);
        l.set_number(y);
        l.set_number(z);
        l.set_number(pitch);
        l.set_number(yaw);
        l.set_number(roll);
        return 6;
    });
    // --- Frame 8: Car Doors / Hood / Trunk Batch ---
    lua.register_function("PTNative_DoorMotionReset", [](const Lua& l) -> int {
        auto tok = lua_str_arg(l);
        uint32_t h = tok.empty() ? 0u : fnv1a_32(tok.data(), tok.size());
        std::lock_guard lock(g_mb_mx);
        g_doors.reset(h);
        return 0;
    });
    lua.register_function("PTNative_DoorMotionStage", [](const Lua& l) -> int {
        bool ok = true;
        int idx = static_cast<int>(mb_num(l, ok));
        float px = static_cast<float>(mb_num(l, ok));
        float py = static_cast<float>(mb_num(l, ok));
        float pz = static_cast<float>(mb_num(l, ok));
        float pitch = static_cast<float>(mb_num(l, ok));
        float yaw = static_cast<float>(mb_num(l, ok));
        float roll = static_cast<float>(mb_num(l, ok));
        if (!ok) { l.set_bool(false); return 1; }
        std::lock_guard lock(g_mb_mx);
        l.set_bool(g_doors.stage(idx, px, py, pz, pitch, yaw, roll));
        return 1;
    });
    lua.register_function("PTNative_DoorMotionFlush", [](const Lua& l) -> int {
        auto tok = lua_str_arg(l);
        if (tok.empty()) { l.set_bool(false); return 1; }
        uint32_t h = fnv1a_32(tok.data(), tok.size());
        DoorBatchWire pkt{};
        {
            std::lock_guard lock(g_mb_mx);
            g_doors.flush(h, qpc_now(), pkt);
        }
        l.set_bool(transport_send_raw_unreliable_all(8, reinterpret_cast<const uint8_t*>(&pkt), sizeof(pkt)));
        return 1;
    });
    lua.register_function("PTNative_DoorMotionSample", [](const Lua& l) -> int {
        bool ok = true;
        int idx = static_cast<int>(mb_num(l, ok));
        if (!ok) return 0;
        transport_pump_now();
        CosmeticSlotWire s{};
        bool settled = false;
        bool found = false;
        {
            std::lock_guard lock(g_mb_mx);
            found = g_doors.sample_one(idx, qpc_now(), s, settled);
        }
        if (!found) return 0;
        l.set_number(s.px);
        l.set_number(s.py);
        l.set_number(s.pz);
        l.set_number(s.pitch);
        l.set_number(s.yaw);
        l.set_number(s.roll);
        l.set_bool(settled);
        return 7;
    });
    lua.register_function("PTNative_MotionBinStats", [](const Lua& l) -> int {
        std::lock_guard lock(g_mb_mx);
        auto w = g_wheels.stats(), c = g_cosmetics.stats(), e = g_entities.stats(), d = g_doors.stats();
        char b[256];
        snprintf(b, sizeof(b), "wheels=%llu/%llu cosmetics=%llu/%llu entities=%llu/%llu doors=%llu/%llu",
                 w.first, w.second, c.first, c.second, e.first, e.second, d.first, d.second);
        l.set_string(b);
        return 1;
    });
}

#else

#include <cassert>
#include <iostream>

int main()
{
    const uint32_t world = fnv1a_32("ep-42", 5);

    // 1. Wheels test
    WheelMotionEngine we;
    we.reset(world);
    WheelEntryWire w0[4]{}, w1[4]{};
    for (int i = 0; i < 4; ++i)
    {
        w0[i] = {10.f, 20.f, 30.f, 0.f, 178.f, 0.f, 1.0f, 10.0f};
        w1[i] = {12.f, 20.f, 32.f, 0.f, -178.f, 0.f, 1.5f, 10.0f};
    }
    assert(we.ingest(we.make_tx(world, 1.00, w0), 10.00));
    assert(we.ingest(we.make_tx(world, 1.05, w1), 10.05));
    auto wp = we.sample(10.125); // delay=0.10 -> r=10.025 -> midpoint
    assert(wp.valid && !wp.still);
    assert(std::fabs(wp.px[0] - 11.0) < 0.2);
    assert(std::fabs(std::fabs(wp.yaw[0]) - 180.0) < 2.0);
    assert(std::fabs(wp.phase[0] - 1.25) < 0.05);

    // 2. Cosmetics batch test
    CosmeticBatchEngine ce;
    ce.reset(world);
    assert(ce.stage(0, 1.f, 2.f, 3.f, 0.f, 10.f, 0.f));
    assert(ce.stage(3, 5.f, 6.f, 7.f, 0.f, -179.f, 0.f));
    CosmeticBatchWire cb1{}, cb2{};
    assert(ce.flush(world, 1.00, cb1));
    assert(ce.stage(3, 9.f, 6.f, 7.f, 0.f, 179.f, 0.f));
    assert(ce.flush(world, 1.05, cb2));
    assert(ce.ingest(cb1, 10.00));
    assert(ce.ingest(cb2, 10.05));
    CosmeticSlotWire ant{};
    assert(ce.sample(3, 10.105, ant)); // delay=0.08 -> r=10.025 -> midpoint
    assert(std::fabs(ant.px - 7.0f) < 0.1f);
    assert(std::fabs(std::fabs(ant.yaw) - 180.0f) < 1.0f);

    // 3. Universal entity motion test
    EntityMotionEngine ee;
    ee.reset(world);
    const uint32_t saw = fnv1a_32("S:100,200", 9);
    assert(ee.stage(saw, 0.f, 0.f, 0.f, 0.f, 0.f, 0.f, 200.f, 0.f, 0.f));
    std::vector<uint8_t> b1, b2;
    assert(ee.flush(world, 1.00, b1));
    assert(ee.stage(saw, 20.f, 0.f, 0.f, 0.f, 90.f, 0.f, 200.f, 0.f, 0.f));
    assert(ee.flush(world, 1.10, b2));
    assert(ee.ingest(b1.data(), static_cast<uint32_t>(b1.size()), 10.00));
    assert(ee.ingest(b2.data(), static_cast<uint32_t>(b2.size()), 10.10));
    double ex, ey, ez, ep, eyaw, er;
    assert(ee.sample(saw, 10.13, ex, ey, ez, ep, eyaw, er)); // delay=0.08 -> r=10.05 -> midpoint
    assert(std::fabs(ex - 10.0) < 0.2);
    assert(std::fabs(eyaw - 45.0) < 0.5);

    // 4. Doors batch test
    DoorBatchEngine de;
    de.reset(world);
    assert(de.stage(0, 0.f, 0.f, 0.f, 0.f, 0.f, 0.f));
    DoorBatchWire db1{}, db2{};
    assert(de.flush(world, 1.00, db1));
    assert(de.stage(0, 10.f, 0.f, 0.f, 0.f, 90.f, 0.f));
    assert(de.flush(world, 1.05, db2));
    assert(de.ingest(db1, 10.00));
    assert(de.ingest(db2, 10.05));
    CosmeticSlotWire ds{};
    bool dsettled = false;
    assert(de.sample_one(0, 10.0875, ds, dsettled)); // 0.0375 / 0.075 = 0.5
    assert(!dsettled && std::fabs(ds.px - 5.0f) < 0.2f && std::fabs(ds.yaw - 45.0f) < 1.0f);

    std::cout << "PASS motion_bin self-test (wheels + cosmetics + entities + doors)\n";
    return 0;
}

#endif
