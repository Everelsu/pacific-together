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
#include <Unreal/UObject.hpp>
#include <Unreal/UObjectGlobals.hpp>
#include <Unreal/UFunction.hpp>
#include <Unreal/CoreUObject/UObject/Class.hpp>
#include <Unreal/CoreUObject/UObject/UnrealType.hpp>
#include <Unreal/FWeakObjectPtr.hpp>
#include <vector>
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
    double wpitch, wyaw, wroll;
};

struct Quat
{
    double x, y, z, w;
};

static constexpr double PI_D = 3.14159265358979323846;
static constexpr double DEG_TO_RAD = PI_D / 180.0;
static constexpr double RAD_TO_DEG = 180.0 / PI_D;
static constexpr double MAX_ANG_VEL = 360.0; // deg/s clamp for angular extrapolation

// Exact UE4 FRotator::Quaternion() (intrinsic Z-Y-X, left-handed Z-up)
static auto rotator_to_quat(double pitch_deg, double yaw_deg, double roll_deg) -> Quat
{
    const double hp = pitch_deg * (0.5 * DEG_TO_RAD);
    const double hy = yaw_deg * (0.5 * DEG_TO_RAD);
    const double hr = roll_deg * (0.5 * DEG_TO_RAD);
    const double sp = std::sin(hp), cp = std::cos(hp);
    const double sy = std::sin(hy), cy = std::cos(hy);
    const double sr = std::sin(hr), cr = std::cos(hr);
    return {
        cr * sp * sy - sr * cp * cy,
        -cr * sp * cy - sr * cp * sy,
        cr * cp * sy - sr * sp * cy,
        cr * cp * cy + sr * sp * sy
    };
}

// Exact UE4 FQuat::Rotator()
static auto quat_to_rotator(const Quat& q, double& pitch_deg, double& yaw_deg, double& roll_deg) -> void
{
    const double singularity_test = q.z * q.x - q.w * q.y;
    const double yaw_y = 2.0 * (q.w * q.z + q.x * q.y);
    const double yaw_x = 1.0 - 2.0 * (q.y * q.y + q.z * q.z);
    constexpr double SINGULARITY_THRESHOLD = 0.4999995;
    if (singularity_test < -SINGULARITY_THRESHOLD)
    {
        pitch_deg = -90.0;
        yaw_deg = std::atan2(yaw_y, yaw_x) * RAD_TO_DEG;
        roll_deg = -yaw_deg - 2.0 * std::atan2(q.x, q.w) * RAD_TO_DEG;
    }
    else if (singularity_test > SINGULARITY_THRESHOLD)
    {
        pitch_deg = 90.0;
        yaw_deg = std::atan2(yaw_y, yaw_x) * RAD_TO_DEG;
        roll_deg = yaw_deg - 2.0 * std::atan2(q.x, q.w) * RAD_TO_DEG;
    }
    else
    {
        pitch_deg = std::asin(std::clamp(2.0 * singularity_test, -1.0, 1.0)) * RAD_TO_DEG;
        yaw_deg = std::atan2(yaw_y, yaw_x) * RAD_TO_DEG;
        roll_deg = std::atan2(-2.0 * (q.w * q.x + q.y * q.z), 1.0 - 2.0 * (q.x * q.x + q.y * q.y)) * RAD_TO_DEG;
    }
}

static auto quat_slerp(const Quat& a, const Quat& b_in, double t) -> Quat
{
    Quat b = b_in;
    double dot = a.x * b.x + a.y * b.y + a.z * b.z + a.w * b.w;
    if (dot < 0.0)
    {
        dot = -dot;
        b.x = -b.x; b.y = -b.y; b.z = -b.z; b.w = -b.w;
    }
    double k0, k1;
    if (dot > 0.9995)
    {
        k0 = 1.0 - t;
        k1 = t;
    }
    else
    {
        const double theta = std::acos(std::clamp(dot, -1.0, 1.0));
        const double sin_theta = std::sin(theta);
        k0 = std::sin((1.0 - t) * theta) / sin_theta;
        k1 = std::sin(t * theta) / sin_theta;
    }
    Quat r{k0 * a.x + k1 * b.x, k0 * a.y + k1 * b.y, k0 * a.z + k1 * b.z, k0 * a.w + k1 * b.w};
    const double len = std::sqrt(r.x * r.x + r.y * r.y + r.z * r.z + r.w * r.w);
    if (len > 1e-12) { r.x /= len; r.y /= len; r.z /= len; r.w /= len; }
    return r;
}

static auto slerp_rotator(double p0, double y0, double r0, double p1, double y1, double r1, double t,
                          double& pout, double& yout, double& rout) -> void
{
    const Quat qa = rotator_to_quat(p0, y0, r0);
    const Quat qb = rotator_to_quat(p1, y1, r1);
    const Quat q = quat_slerp(qa, qb, t);
    quat_to_rotator(q, pout, yout, rout);
}

struct CarPose
{
    double x, y, z;
    double pitch, yaw, roll;
    bool settled;
    bool valid;
};

static constexpr size_t BUF_CAP = 64;
static constexpr size_t GAP_CAP = 60;
static constexpr double MIN_DELAY = 0.040;
static constexpr double MAX_DELAY = 0.30;
static constexpr double MAX_EXTRAP = 0.25;
static constexpr double EXTRAP_TAU = 0.14;
static constexpr double SETTLE_AFTER = 0.30;
static constexpr double CLOCK_REANCHOR = 0.50;
static constexpr double TELEPORT_DIST = 1500.0;
static constexpr double ERR_SNAP_MIN = 20.0;
static constexpr double ERR_SNAP_MAX = 800.0;
static constexpr double ERR_TAU = 0.085;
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
        has_sample_now_ = false;
        last_sample_now_ = 0.0;
        has_last_out_ = false;
        was_extrapolating_ = false;
        reanchored_ = false;
        err_x_ = err_y_ = err_z_ = 0.0;
        err_pitch_ = err_yaw_ = err_roll_ = 0.0;
        last_out_x_ = last_out_y_ = last_out_z_ = 0.0;
        last_out_pitch_ = last_out_yaw_ = last_out_roll_ = 0.0;
        last_vx_ = last_vy_ = last_vz_ = 0.0;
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
        else if (std::fabs(offset - clock_offset_) > CLOCK_REANCHOR)
        {
            // Large discontinuity (e.g. host paused with Esc, loading hitch, or route shift): re-anchor immediately.
            clock_offset_ = offset;
            buf_count_ = 0;
            buf_head_ = 0;
            gap_count_ = 0;
            gap_head_ = 0;
            reanchored_ = true;
        }
        else
        {
            // Asymmetric min-filter PLL: an earlier-than-expected packet proves our offset is biased high,
            // so converge downward faster; late packets are jitter spikes, so pull upward very slowly.
            const double diff = offset - clock_offset_;
            const double step = diff < 0.0
                ? std::clamp(diff * 0.08, -0.005, 0.0)
                : std::clamp(diff * 0.005, 0.0, 0.0005);
            clock_offset_ += step;
        }
        last_host_time_ = host_time;

        double motion_time = host_time + clock_offset_;
        double wpitch = 0.0, wyaw = 0.0, wroll = 0.0;
        if (buf_count_ > 0)
        {
            const CarSample& prev = at(buf_count_ - 1);
            const double gap = std::clamp(recv_time - prev.recv_time, 0.0, 0.50);
            gaps_[gap_head_] = gap;
            gap_head_ = (gap_head_ + 1) % GAP_CAP;
            if (gap_count_ < GAP_CAP) ++gap_count_;

            double tmp[GAP_CAP];
            for (size_t i = 0; i < gap_count_; ++i) tmp[i] = gaps_[i];
            size_t p95_idx = std::min(gap_count_ - 1, static_cast<size_t>(std::ceil(gap_count_ * 0.95)) - 1);
            std::nth_element(tmp, tmp + p95_idx, tmp + gap_count_);
            const double p95 = tmp[p95_idx];
            const double jitter_floor = std::max(0.0, jitter_s) * 2.0;
            target_delay_ = std::clamp(std::max(1.5 * p95 + 0.015, jitter_floor + MIN_DELAY), MIN_DELAY, MAX_DELAY);

            if (motion_time <= prev.motion_time) motion_time = prev.motion_time + 1e-4;
            const double dt_ang = motion_time - prev.motion_time;
            if (dt_ang >= 0.005 && dt_ang <= 0.30)
            {
                wpitch = std::clamp(wrap_deg(pitch - prev.pitch) / dt_ang, -MAX_ANG_VEL, MAX_ANG_VEL);
                wyaw = std::clamp(wrap_deg(yaw - prev.yaw) / dt_ang, -MAX_ANG_VEL, MAX_ANG_VEL);
                wroll = std::clamp(wrap_deg(roll - prev.roll) / dt_ang, -MAX_ANG_VEL, MAX_ANG_VEL);
            }
        }

        CarSample s{recv_time, motion_time, host_time, x, y, z, pitch, yaw, roll, vx, vy, vz, wpitch, wyaw, wroll};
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

        // FPS-independent asymmetric delay smoothing: fast attack on jitter spikes, slow release to avoid speedup feel.
        const double frame_dt = has_sample_now_ ? std::clamp(now - last_sample_now_, 0.0, 0.1) : 0.016;
        last_sample_now_ = now;
        has_sample_now_ = true;
        const double delay_tau = (target_delay_ > delay_) ? 0.30 : 3.5;
        const double delay_alpha = 1.0 - std::exp(-frame_dt / delay_tau);
        delay_ += (target_delay_ - delay_) * delay_alpha;
        const double r = now - delay_;

        double raw_x = 0.0, raw_y = 0.0, raw_z = 0.0;
        double raw_pitch = 0.0, raw_yaw = 0.0, raw_roll = 0.0;
        double raw_vx = 0.0, raw_vy = 0.0, raw_vz = 0.0;
        bool extrapolating = false;
        bool teleported = false;
        bool raw_settled = false;
        bool found = false;

        auto clamp_tangent = [](double m, double chord) -> double {
            const double ad = std::fabs(chord);
            if (ad > 5.0 && (m * chord) < 0.0) return 0.0;
            const double lim = 1.5 * ad + 15.0;
            return std::clamp(m, -lim, lim);
        };

        for (size_t i = buf_count_ - 1; i > 0; --i)
        {
            const CarSample& a = at(i - 1);
            const CarSample& b = at(i);
            if (a.motion_time <= r && r < b.motion_time)
            {
                const double h = b.motion_time - a.motion_time;
                const double s = h > 1e-9 ? (r - a.motion_time) / h : 0.0;
                const double dx = b.x - a.x, dy = b.y - a.y, dz = b.z - a.z;
                const double dist2 = dx * dx + dy * dy + dz * dz;
                if (dist2 > TELEPORT_DIST * TELEPORT_DIST)
                {
                    raw_x = b.x;
                    raw_y = b.y;
                    raw_z = b.z;
                    raw_pitch = b.pitch;
                    raw_yaw = b.yaw;
                    raw_roll = b.roll;
                    raw_vx = b.vx;
                    raw_vy = b.vy;
                    raw_vz = b.vz;
                    teleported = true;
                }
                else if (h > 0.30)
                {
                    raw_x = a.x + dx * s;
                    raw_y = a.y + dy * s;
                    raw_z = a.z + dz * s;
                    slerp_rotator(a.pitch, a.yaw, a.roll, b.pitch, b.yaw, b.roll, s, raw_pitch, raw_yaw, raw_roll);
                    raw_vx = dx / h;
                    raw_vy = dy / h;
                    raw_vz = dz / h;
                }
                else
                {
                    const double s2 = s * s;
                    const double s3 = s2 * s;
                    const double h00 = 2.0 * s3 - 3.0 * s2 + 1.0;
                    const double h10 = s3 - 2.0 * s2 + s;
                    const double h01 = -2.0 * s3 + 3.0 * s2;
                    const double h11 = s3 - s2;
                    const double mx0 = clamp_tangent(h * a.vx, dx), mx1 = clamp_tangent(h * b.vx, dx);
                    const double my0 = clamp_tangent(h * a.vy, dy), my1 = clamp_tangent(h * b.vy, dy);
                    const double mz0 = clamp_tangent(h * a.vz, dz), mz1 = clamp_tangent(h * b.vz, dz);
                    raw_x = h00 * a.x + h10 * mx0 + h01 * b.x + h11 * mx1;
                    raw_y = h00 * a.y + h10 * my0 + h01 * b.y + h11 * my1;
                    raw_z = h00 * a.z + h10 * mz0 + h01 * b.z + h11 * mz1;
                    slerp_rotator(a.pitch, a.yaw, a.roll, b.pitch, b.yaw, b.roll, s, raw_pitch, raw_yaw, raw_roll);
                    raw_vx = a.vx + (b.vx - a.vx) * s;
                    raw_vy = a.vy + (b.vy - a.vy) * s;
                    raw_vz = a.vz + (b.vz - a.vz) * s;
                }
                found = true;
                break;
            }
        }

        if (!found)
        {
            const CarSample& first = at(0);
            const CarSample& last = at(buf_count_ - 1);
            const CarSample& z = (r < first.motion_time) ? first : last;
            const double raw_dt = std::clamp(r - z.motion_time, 0.0, MAX_EXTRAP);
            // Exponentially damped extrapolation prevents flying through obstacles on packet loss.
            const double dt_eff = raw_dt > 0.0 ? EXTRAP_TAU * (1.0 - std::exp(-raw_dt / EXTRAP_TAU)) : 0.0;
            const double vel_scale = raw_dt > 0.0 ? std::exp(-raw_dt / EXTRAP_TAU) : 1.0;
            raw_x = z.x + z.vx * dt_eff;
            raw_y = z.y + z.vy * dt_eff;
            raw_z = z.z + z.vz * dt_eff;
            // Damped angular extrapolation keeps turns smooth during brief packet drops instead of freezing orientation.
            raw_pitch = std::clamp(wrap_deg(z.pitch + z.wpitch * dt_eff), -89.0, 89.0);
            raw_yaw = wrap_deg(z.yaw + z.wyaw * dt_eff);
            raw_roll = wrap_deg(z.roll + z.wroll * dt_eff);
            raw_vx = z.vx * vel_scale;
            raw_vy = z.vy * vel_scale;
            raw_vz = z.vz * vel_scale;
            extrapolating = (r > last.motion_time);
            raw_settled = (r > last.motion_time + SETTLE_AFTER);
        }

        // Smooth error-decay blending when recovering from extrapolation, pause re-anchor, or mid-size discontinuities.
        if (teleported)
        {
            err_x_ = err_y_ = err_z_ = 0.0;
            err_pitch_ = err_yaw_ = err_roll_ = 0.0;
            reanchored_ = false;
        }
        else if (has_last_out_ && frame_dt > 0.0)
        {
            const double pred_x = last_out_x_ + last_vx_ * frame_dt;
            const double pred_y = last_out_y_ + last_vy_ * frame_dt;
            const double pred_z = last_out_z_ + last_vz_ * frame_dt;
            const double jx = raw_x - pred_x, jy = raw_y - pred_y, jz = raw_z - pred_z;
            const double jump = std::sqrt(jx * jx + jy * jy + jz * jz);
            if (jump >= ERR_SNAP_MAX)
            {
                err_x_ = err_y_ = err_z_ = 0.0;
                err_pitch_ = err_yaw_ = err_roll_ = 0.0;
                reanchored_ = false;
            }
            else if ((was_extrapolating_ && !extrapolating) || reanchored_ || jump > ERR_SNAP_MIN)
            {
                err_x_ = std::clamp(last_out_x_ - raw_x, -ERR_SNAP_MAX, ERR_SNAP_MAX);
                err_y_ = std::clamp(last_out_y_ - raw_y, -ERR_SNAP_MAX, ERR_SNAP_MAX);
                err_z_ = std::clamp(last_out_z_ - raw_z, -ERR_SNAP_MAX, ERR_SNAP_MAX);
                err_pitch_ = wrap_deg(last_out_pitch_ - raw_pitch);
                err_yaw_ = wrap_deg(last_out_yaw_ - raw_yaw);
                err_roll_ = wrap_deg(last_out_roll_ - raw_roll);
                reanchored_ = false;
            }
            const double decay = std::exp(-frame_dt / ERR_TAU);
            err_x_ *= decay;
            err_y_ *= decay;
            err_z_ *= decay;
            err_pitch_ *= decay;
            err_yaw_ *= decay;
            err_roll_ *= decay;
            if (std::fabs(err_x_) < 0.05 && std::fabs(err_y_) < 0.05 && std::fabs(err_z_) < 0.05)
                err_x_ = err_y_ = err_z_ = 0.0;
            if (std::fabs(err_pitch_) < 0.02 && std::fabs(err_yaw_) < 0.02 && std::fabs(err_roll_) < 0.02)
                err_pitch_ = err_yaw_ = err_roll_ = 0.0;
        }

        out.x = raw_x + err_x_;
        out.y = raw_y + err_y_;
        out.z = raw_z + err_z_;
        out.pitch = raw_pitch + err_pitch_;
        out.yaw = raw_yaw + err_yaw_;
        out.roll = raw_roll + err_roll_;
        const bool err_active = (err_x_ != 0.0 || err_y_ != 0.0 || err_z_ != 0.0 || err_pitch_ != 0.0 || err_yaw_ != 0.0 || err_roll_ != 0.0);
        out.settled = raw_settled && !err_active;
        out.valid = true;

        last_out_x_ = out.x;
        last_out_y_ = out.y;
        last_out_z_ = out.z;
        last_out_pitch_ = out.pitch;
        last_out_yaw_ = out.yaw;
        last_out_roll_ = out.roll;
        last_vx_ = raw_vx;
        last_vy_ = raw_vy;
        last_vz_ = raw_vz;
        was_extrapolating_ = extrapolating;
        has_last_out_ = true;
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
    bool has_sample_now_{};
    double last_sample_now_{};
    bool has_last_out_{};
    bool was_extrapolating_{};
    bool reanchored_{};
    double last_out_x_{}, last_out_y_{}, last_out_z_{};
    double last_out_pitch_{}, last_out_yaw_{}, last_out_roll_{};
    double last_vx_{}, last_vy_{}, last_vz_{};
    double err_x_{}, err_y_{}, err_z_{};
    double err_pitch_{}, err_yaw_{}, err_roll_{};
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

auto car_motion_on_packet(uint64_t /*from_key*/, const uint8_t* payload, uint32_t size, double jitter_s) -> void
{
    if (!payload || size != sizeof(CarMotionWire)) return;
    CarMotionWire pkt{};
    memcpy(&pkt, payload, sizeof(pkt));
    const double now = qpc_seconds();
    std::lock_guard lock(g_car_mx);
    g_car.ingest_wire(pkt, now, jitter_s);
}

auto car_motion_register(const Lua& lua) -> void
{
    // PTNative_QpcNow() -> monotonic high-precision seconds (matches C++ CarMotionEngine / WheelMotionEngine clock)
    lua.register_function("PTNative_QpcNow", [](const Lua& l) -> int {
        l.set_number(qpc_seconds());
        return 1;
    });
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

    // PTNative_CarMotionApply(carAddress, teleport) -> x, y, z, pitch, yaw, roll, settled (or nil)
    // Evaluates the C++ Hermite+SLERP pose and applies K2_SetActorLocationAndRotation directly via ProcessEvent
    // so the hot guest frame avoids Lua table allocations and Lua->UE4SS struct marshaling.
    lua.register_function("PTNative_CarMotionApply", [](const Lua& l) -> int {
        if (l.get_stack_size() < 2 || !l.is_integer()) return 0;
        auto* car = reinterpret_cast<RC::Unreal::UObject*>(static_cast<uintptr_t>(l.get_integer()));
        const bool teleport = l.is_bool() ? l.get_bool() : true;
        if (!car) return 0;
        RC::Unreal::FWeakObjectPtr weak(car);
        if (weak.Get() != car) return 0;

        CarPose pose{};
        {
            std::lock_guard lock(g_car_mx);
            pose = g_car.sample(qpc_seconds());
        }
        if (!pose.valid) return 0;

        static RC::Unreal::UFunction* cached_fn = nullptr;
        static int32_t off_loc = -1, off_rot = -1, off_sweep = -1, off_tp = -1, parms_size = 0;
        auto* fn = cached_fn ? cached_fn : RC::Unreal::UObjectGlobals::StaticFindObject<RC::Unreal::UFunction*>(nullptr, nullptr, STR("/Script/Engine.Actor:K2_SetActorLocationAndRotation"));
        if (!fn) return 0;
        if (fn != cached_fn)
        {
            cached_fn = fn;
            parms_size = fn->GetStructureSize();
            auto* p_loc = fn->GetPropertyByNameInChain(STR("NewLocation"));
            auto* p_rot = fn->GetPropertyByNameInChain(STR("NewRotation"));
            auto* p_sweep = fn->GetPropertyByNameInChain(STR("bSweep"));
            auto* p_tp = fn->GetPropertyByNameInChain(STR("bTeleport"));
            off_loc = p_loc ? p_loc->GetOffset_Internal() : -1;
            off_rot = p_rot ? p_rot->GetOffset_Internal() : -1;
            off_sweep = p_sweep ? p_sweep->GetOffset_Internal() : -1;
            off_tp = p_tp ? p_tp->GetOffset_Internal() : -1;
        }
        if (parms_size > 0 && off_loc >= 0 && off_rot >= 0 && off_tp >= 0 &&
            off_loc + 12 <= parms_size && off_rot + 12 <= parms_size && off_tp + 1 <= parms_size)
        {
            std::vector<uint8_t> buf(static_cast<size_t>(parms_size), 0);
            struct Vec3f { float x, y, z; };
            Vec3f loc{static_cast<float>(pose.x), static_cast<float>(pose.y), static_cast<float>(pose.z)};
            Vec3f rot{static_cast<float>(pose.pitch), static_cast<float>(pose.yaw), static_cast<float>(pose.roll)};
            memcpy(buf.data() + off_loc, &loc, sizeof(loc));
            memcpy(buf.data() + off_rot, &rot, sizeof(rot));
            if (off_sweep >= 0 && off_sweep + 1 <= parms_size) buf[static_cast<size_t>(off_sweep)] = 0;
            buf[static_cast<size_t>(off_tp)] = teleport ? 1 : 0;
            car->ProcessEvent(fn, buf.data());
        }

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

    // 2. Damped extrapolation cap and settled flag after 0.30s
    CarPose ext = eng.sample(21.00);
    assert(ext.valid && ext.settled);
    // Last sample at x=10, vx=100; damped extrap dt_eff = 0.14*(1 - exp(-0.25/0.14)) ~= 0.1165s -> x ~= 21.65
    assert(ext.x > 21.0 && ext.x < 22.5);

    // 3. NaN rejection
    auto nan_pkt = eng.next_tx_packet(world, 10.20, NAN, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0);
    assert(!eng.ingest_wire(nan_pkt, 20.20));

    // 4. Anti-overshoot clamped Hermite on sudden hard stop (high incoming vx, short chord)
    CarMotionEngine brake_eng;
    brake_eng.reset(world);
    auto b1 = brake_eng.next_tx_packet(world, 1.00, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 1500.0, 0.0, 0.0);
    auto b2 = brake_eng.next_tx_packet(world, 1.05, 10.0, 0.0, 0.0, 0.0, 0.0, 0.0, -200.0, 0.0, 0.0);
    assert(brake_eng.ingest_wire(b1, 10.00));
    assert(brake_eng.ingest_wire(b2, 10.05));
    for (int i = 1; i < 10; ++i)
    {
        CarPose bp = brake_eng.sample(10.10 + 0.005 * i);
        assert(bp.valid && bp.x >= -1.0 && bp.x <= 15.0); // no massive cubic overshoot
    }

    // 5. Teleport snap (distance > 1500 uu) does not interpolate mid-air
    CarMotionEngine tp_eng;
    tp_eng.reset(world);
    auto t1 = tp_eng.next_tx_packet(world, 1.00, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0);
    auto t2 = tp_eng.next_tx_packet(world, 1.05, 5000.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0);
    assert(tp_eng.ingest_wire(t1, 10.00));
    assert(tp_eng.ingest_wire(t2, 10.05));
    CarPose tp = tp_eng.sample(10.125);
    assert(tp.valid && std::fabs(tp.x - 5000.0) < 1.0);

    // 6. Pause discontinuity (> 0.5 s jump) re-anchors immediately instead of stalling for 30 s
    CarMotionEngine pause_eng;
    pause_eng.reset(world);
    auto ps1 = pause_eng.next_tx_packet(world, 1.00, 10.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0);
    assert(pause_eng.ingest_wire(ps1, 10.00));
    // Host paused for 5 seconds: recv_time advances by 5.0s, host_time advances by 0.05s
    auto ps2 = pause_eng.next_tx_packet(world, 1.05, 20.0, 0.0, 0.0, 0.0, 0.0, 0.0, 100.0, 0.0, 0.0);
    auto ps3 = pause_eng.next_tx_packet(world, 1.10, 25.0, 0.0, 0.0, 0.0, 0.0, 0.0, 100.0, 0.0, 0.0);
    assert(pause_eng.ingest_wire(ps2, 15.05));
    assert(pause_eng.ingest_wire(ps3, 15.10));
    CarPose pp = pause_eng.sample(15.175);
    assert(pp.valid && pp.x > 19.0 && pp.x < 26.0);

    // 7. Quaternion round-trip & 3D SLERP across arbitrary octants
    const double test_angles[][3] = {
        {15.0, 45.0, 25.0},
        {-30.0, 179.0, -15.0},
        {40.0, -120.0, 60.0},
        {0.0, -179.5, 0.0},
    };
    for (const auto& a : test_angles)
    {
        double rp = 0, ry = 0, rr = 0;
        quat_to_rotator(rotator_to_quat(a[0], a[1], a[2]), rp, ry, rr);
        assert(std::fabs(wrap_deg(rp - a[0])) < 1e-4);
        assert(std::fabs(wrap_deg(ry - a[1])) < 1e-4);
        assert(std::fabs(wrap_deg(rr - a[2])) < 1e-4);
    }

    // 8. Damped angular extrapolation continues turning smoothly during brief packet loss
    CarMotionEngine turn_eng;
    turn_eng.reset(world);
    auto tr1 = turn_eng.next_tx_packet(world, 1.00, 0.0, 0.0, 0.0, 0.0, 10.0, 0.0, 100.0, 0.0, 0.0);
    auto tr2 = turn_eng.next_tx_packet(world, 1.05, 5.0, 0.0, 0.0, 0.0, 15.0, 0.0, 100.0, 0.0, 0.0); // +100 deg/s yaw
    assert(turn_eng.ingest_wire(tr1, 10.00));
    assert(turn_eng.ingest_wire(tr2, 10.05));
    CarPose tp_ext = turn_eng.sample(10.22); // extrapolating past 10.05
    assert(tp_ext.valid && tp_ext.yaw > 16.0 && tp_ext.yaw < 30.0);

    // 9. At 60 Hz clean stream, target delay converges down to ~40-45 ms
    CarMotionEngine hz60_eng;
    hz60_eng.reset(world);
    for (int i = 0; i < 20; ++i)
    {
        double t = 1.0 + i * (1.0 / 60.0);
        auto p = hz60_eng.next_tx_packet(world, t, i * 10.0, 0.0, 0.0, 0.0, 0.0, 0.0, 600.0, 0.0, 0.0);
        assert(hz60_eng.ingest_wire(p, 10.0 + t, 0.002));
    }
    assert(hz60_eng.target_delay_ms() >= 39.5 && hz60_eng.target_delay_ms() <= 46.0);

    std::cout << "PASS car_motion self-test: " << eng.stats_str() << "\n";
    return 0;
}

#endif
