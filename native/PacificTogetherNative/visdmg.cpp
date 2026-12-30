// Native C++ visual damage & corrosion sync for BP_HealthComponent (ST_VisualDamage + MLB_Damage).
// UE4SS Lua cannot reliably read/write Blueprint UserDefinedStruct (ST_VisualDamage) fields by GUID-suffixed
// names across GetVisualDamageValues / SetVisualDamageValues out-params, causing Host to send 0,0,0 and
// Guest to wipe corrosion/burn/impact patches. Here we reflect the exact FStructProperty & field offsets once
// and invoke ProcessEvent directly on stack buffers.
//
// Lua API:
//   PTNative_GetVisDmg(hcAddr) -> burn, impact, rad | nil
//   PTNative_SetVisDmg(hcAddr, burn, impact, rad) -> matsCount (int >= 0, or -1 on error)
#define NOMINMAX
#define WIN32_LEAN_AND_MEAN
#include <Windows.h>

#include "transport.hpp"
#include <Unreal/CoreUObject/UObject/Class.hpp>
#include <Unreal/CoreUObject/UObject/UnrealType.hpp>
#include <Unreal/UObject.hpp>
#include <Unreal/UObjectGlobals.hpp>

#include <algorithm>
#include <cmath>
#include <cstdint>
#include <cstring>
#include <string>
#include <vector>

using namespace RC;
using namespace RC::Unreal;

namespace
{
struct VisDmgApi
{
    UFunction* fnGet{};
    UFunction* fnSet{};
    UFunction* fnBuildCache{};
    UFunction* fnUpdateVis{};
    UObject* bgu{};
    UFunction* fnFastUpdate{};
    UObject* mlbDamage{};

    int32_t szGet{};
    int32_t offGetStruct{-1};
    int32_t szSet{};
    int32_t offSetStruct{-1};
    int32_t offBurn{0};
    int32_t offImpact{4};
    int32_t offRad{8};

    int32_t szFast{};
    int32_t offFastMats{-1};
    int32_t offFastMlb{-1};
    int32_t offFastBurn{-1};
    int32_t offFastImpact{-1};
    int32_t offFastRad{-1};

    bool bound{false};

    static auto valid_obj(UObject* o) -> bool
    {
        return o && !o->IsUnreachable() && !o->HasAnyInternalFlags(EInternalObjectFlags::PendingKill);
    }

    static auto find_first_struct_param(UFunction* fn, int32_t& outOffset, UScriptStruct*& outStruct) -> bool
    {
        outOffset = -1;
        outStruct = nullptr;
        if (!fn) return false;
        for (FProperty* prop : TFieldRange<FProperty>(fn, EFieldIterationFlags::IncludeDeprecated))
        {
            if (auto* sp = CastField<FStructProperty>(prop))
            {
                outOffset = sp->GetOffset_Internal();
                outStruct = sp->GetStruct();
                return outOffset >= 0 && outStruct != nullptr;
            }
        }
        return false;
    }

    auto bind_api(UObject* hc) -> bool
    {
        if (bound && valid_obj(fnGet) && valid_obj(fnSet) && valid_obj(fnBuildCache) && valid_obj(fnUpdateVis))
            return true;
        if (!valid_obj(hc)) return false;

        fnGet = hc->GetFunctionByNameInChain(STR("GetVisualDamageValues"));
        fnSet = hc->GetFunctionByNameInChain(STR("SetVisualDamageValues"));
        fnBuildCache = hc->GetFunctionByNameInChain(STR("BuildMaterialCache"));
        fnUpdateVis = hc->GetFunctionByNameInChain(STR("UpdateDamageVisuals"));
        if (!fnGet || !fnSet || !fnBuildCache || !fnUpdateVis) return false;

        szGet = fnGet->GetStructureSize();
        szSet = fnSet->GetStructureSize();
        UScriptStruct* stGet = nullptr;
        UScriptStruct* stSet = nullptr;
        if (!find_first_struct_param(fnGet, offGetStruct, stGet)) return false;
        if (!find_first_struct_param(fnSet, offSetStruct, stSet)) return false;

        // Reflect exact Burn / Impact / Radiation float field offsets inside ST_VisualDamage
        UScriptStruct* st = stGet ? stGet : stSet;
        if (st)
        {
            int32_t b = -1, i = -1, r = -1;
            for (FProperty* p : TFieldRange<FProperty>(st, EFieldIterationFlags::IncludeDeprecated))
            {
                auto nm = p->GetName();
                if (nm.rfind(STR("Burn"), 0) == 0) b = p->GetOffset_Internal();
                else if (nm.rfind(STR("Impact"), 0) == 0) i = p->GetOffset_Internal();
                else if (nm.rfind(STR("Radiation"), 0) == 0) r = p->GetOffset_Internal();
            }
            if (b >= 0) offBurn = b;
            if (i >= 0) offImpact = i;
            if (r >= 0) offRad = r;
        }

        // Optional direct FastUpdateMaterialsWithDamage binding as belt-and-suspenders
        bgu = UObjectGlobals::StaticFindObject(nullptr, nullptr, STR("/Script/PenDriverPro.Default__BlueprintGameUtilities"));
        if (valid_obj(bgu))
        {
            fnFastUpdate = bgu->GetFunctionByNameInChain(STR("FastUpdateMaterialsWithDamage"));
            if (fnFastUpdate)
            {
                szFast = fnFastUpdate->GetStructureSize();
                int floatIdx = 0;
                for (FProperty* p : TFieldRange<FProperty>(fnFastUpdate, EFieldIterationFlags::IncludeDeprecated))
                {
                    if (CastField<FArrayProperty>(p) && offFastMats < 0) offFastMats = p->GetOffset_Internal();
                    else if (CastField<FObjectProperty>(p) && offFastMlb < 0) offFastMlb = p->GetOffset_Internal();
                    else if (CastField<FFloatProperty>(p))
                    {
                        if (floatIdx == 0) offFastBurn = p->GetOffset_Internal();
                        else if (floatIdx == 1) offFastImpact = p->GetOffset_Internal();
                        else if (floatIdx == 2) offFastRad = p->GetOffset_Internal();
                        ++floatIdx;
                    }
                }
            }
        }

        bound = true;
        pt_log("PT|native visdmg bound get(sz=%d off=%d) set(sz=%d off=%d) fields=(B=%d I=%d R=%d) fast=%d",
               szGet, offGetStruct, szSet, offSetStruct, offBurn, offImpact, offRad, fnFastUpdate ? 1 : 0);
        return true;
    }

    auto read_floats(UObject* hc, float& outB, float& outI, float& outR) -> bool
    {
        if (!bind_api(hc) || szGet <= 0 || szGet > 512) return false;
        alignas(16) uint8_t buf[512]{};
        hc->ProcessEvent(fnGet, buf);
        std::memcpy(&outB, buf + offGetStruct + offBurn, sizeof(float));
        std::memcpy(&outI, buf + offGetStruct + offImpact, sizeof(float));
        std::memcpy(&outR, buf + offGetStruct + offRad, sizeof(float));
        if (!std::isfinite(outB)) outB = 0.0f;
        if (!std::isfinite(outI)) outI = 0.0f;
        if (!std::isfinite(outR)) outR = 0.0f;
        return true;
    }

    auto ensure_mats(UObject* hc) -> int
    {
        auto* arr = hc->GetValuePtrByPropertyNameInChain<TArray<UObject*>>(STR("CachedMaterialList"));
        hc->ProcessEvent(fnBuildCache, nullptr);
        int n = arr ? arr->Num() : 0;
        if (n > 0) return n;

        // If the part hasn't converted its StaticMesh materials into MIDs yet, invoke owner:SetupPartMaterial(MainMesh)
        if (auto* fnOwner = hc->GetFunctionByNameInChain(STR("GetOwner")))
        {
            int32_t szO = fnOwner->GetStructureSize();
            if (szO > 0 && szO <= 64)
            {
                alignas(16) uint8_t obuf[64]{};
                hc->ProcessEvent(fnOwner, obuf);
                UObject* owner = *reinterpret_cast<UObject**>(obuf);
                if (valid_obj(owner))
                {
                    auto* fnSetup = owner->GetFunctionByNameInChain(STR("SetupPartMaterial"));
                    auto* mainMeshPtr = owner->GetValuePtrByPropertyNameInChain<UObject*>(STR("MainMesh"));
                    UObject* mainMesh = mainMeshPtr ? *mainMeshPtr : nullptr;
                    if (fnSetup && valid_obj(mainMesh))
                    {
                        int32_t szS = fnSetup->GetStructureSize();
                        if (szS > 0 && szS <= 64)
                        {
                            alignas(16) uint8_t sbuf[64]{};
                            *reinterpret_cast<UObject**>(sbuf) = mainMesh;
                            owner->ProcessEvent(fnSetup, sbuf);
                            hc->ProcessEvent(fnBuildCache, nullptr);
                            n = arr ? arr->Num() : 0;
                        }
                    }
                }
            }
        }
        return n;
    }

    auto write_and_apply(UObject* hc, float b, float i, float r) -> int
    {
        if (!bind_api(hc) || szSet <= 0 || szSet > 512) return -1;
        b = std::clamp(std::isfinite(b) ? b : 0.0f, 0.0f, 1.0f);
        i = std::clamp(std::isfinite(i) ? i : 0.0f, 0.0f, 1.0f);
        r = std::clamp(std::isfinite(r) ? r : 0.0f, 0.0f, 1.0f);

        alignas(16) uint8_t buf[512]{};
        std::memcpy(buf + offSetStruct + offBurn, &b, sizeof(float));
        std::memcpy(buf + offSetStruct + offImpact, &i, sizeof(float));
        std::memcpy(buf + offSetStruct + offRad, &r, sizeof(float));
        hc->ProcessEvent(fnSet, buf);

        int n = ensure_mats(hc);
        hc->ProcessEvent(fnUpdateVis, nullptr);

        // Also drive FastUpdateMaterialsWithDamage directly if bound and MLB_Damage is resident
        if (n > 0 && valid_obj(bgu) && valid_obj(fnFastUpdate) && szFast > 0 && szFast <= 512 &&
            offFastMats >= 0 && offFastMlb >= 0 && offFastBurn >= 0 && offFastImpact >= 0 && offFastRad >= 0)
        {
            if (!valid_obj(mlbDamage))
                mlbDamage = UObjectGlobals::StaticFindObject(nullptr, nullptr, STR("/Game/BaseArt/LayerBlends/Gameplay/MLB_Damage.MLB_Damage"));
            auto* arr = hc->GetValuePtrByPropertyNameInChain<TArray<UObject*>>(STR("CachedMaterialList"));
            if (valid_obj(mlbDamage) && arr && arr->Num() > 0)
            {
                alignas(16) uint8_t fbuf[512]{};
                // Shallow TArray header copy — FastUpdateMaterialsWithDamage only reads CachedMaterialList without mutating it.
                std::memcpy(fbuf + offFastMats, arr, sizeof(TArray<UObject*>));
                std::memcpy(fbuf + offFastMlb, &mlbDamage, sizeof(UObject*));
                float br = std::max(b, r);
                std::memcpy(fbuf + offFastBurn, &br, sizeof(float));
                std::memcpy(fbuf + offFastImpact, &i, sizeof(float));
                std::memcpy(fbuf + offFastRad, &br, sizeof(float));
                bgu->ProcessEvent(fnFastUpdate, fbuf);
                // Zero the shallow TArray header so nothing ever tries to free it.
                std::memset(fbuf + offFastMats, 0, sizeof(TArray<UObject*>));
            }
        }
        return n;
    }
};

VisDmgApi g_api;
} // namespace

auto pt_visdmg_reset() -> void
{
    g_api = VisDmgApi{};
}

auto pt_register_visdmg(const LuaMadeSimple::Lua& lua) -> void
{
    lua.register_function("PTNative_GetVisDmg", [](const LuaMadeSimple::Lua& l) -> int {
        if (pt_is_shutting_down() || l.get_stack_size() < 1) { l.set_nil(); return 1; }
        auto* hc = reinterpret_cast<UObject*>(static_cast<uintptr_t>(l.get_integer()));
        float b = 0.0f, i = 0.0f, r = 0.0f;
        if (!VisDmgApi::valid_obj(hc) || !g_api.read_floats(hc, b, i, r))
        {
            l.set_nil();
            return 1;
        }
        l.set_number(b);
        l.set_number(i);
        l.set_number(r);
        return 3;
    });

    lua.register_function("PTNative_SetVisDmg", [](const LuaMadeSimple::Lua& l) -> int {
        if (pt_is_shutting_down() || l.get_stack_size() < 4) { l.set_integer(-1); return 1; }
        auto* hc = reinterpret_cast<UObject*>(static_cast<uintptr_t>(l.get_integer()));
        float b = static_cast<float>(l.get_number());
        float i = static_cast<float>(l.get_number());
        float r = static_cast<float>(l.get_number());
        int mats = VisDmgApi::valid_obj(hc) ? g_api.write_and_apply(hc, b, i, r) : -1;
        l.set_integer(mats);
        return 1;
    });
}
