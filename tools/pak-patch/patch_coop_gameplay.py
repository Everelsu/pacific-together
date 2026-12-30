"""Native UE 4.27 Blueprint bytecode patches for Co-op Gameplay Integrity.

Patches 2 Blueprints into PacificTogether.pak using exact Kismet code-caves
gated on UKismetSystemLibrary::IsServer(self) (true in Singleplayer & ListenServer,
false on Co-op Guest / NM_Client):

  1. BP_HealthComponent.uasset/.uexp:
     - HandleBroken / HandleHealthZero (TryDropHarvestablesOnDeath):
       On Client, skips local harvestable drop spawning (zero ghost loot!) and jumps
       directly to CreateItemDeathObject -> Delay(0.0) -> RemoveInstance -> K2_DestroyActor
       so scrapping / smashing feels 100% native at 60 FPS with full shatter VFX & SFX.
     - HandleCut (DoCut — Liberator):
       On Client, skips local DoCut spawn so only Host detaches the real part.
     - HandleStartBreaking (TryApplyAdditionalBreakingSE):
       On Client, keeps SE_Breaking_C (so the red/striped HUD BreakBar runs natively)
       while skipping random status-effect rolls so Host stays authoritative.

  2. BP_Garage_InventingBench.uasset/.uexp:
     - BlueprintAppear__FinishedFunc:
       On Client, skips SpawnItemInstanceActor (which spawned a blank IA_Blueprint_Dummy
       or duplicate blueprint out of the chute) and jumps straight to hiding the animated
       chute mesh and re-enabling Highlight.
     - Spawn Upgrade:
       On Client, skips CreateUpgradeItem + SpawnItemInstanceActor and jumps directly to
       large smoke + tube door open animation & SFX so only Host spawns the real upgrade kit.

Every patched asset is verified end-to-end via tools/kdis/kdis.py (zero parse errors +
exact in-memory bytecode sizes).
"""
from pathlib import Path
import struct
import sys

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "tools/kdis"))
sys.path.insert(0, str(ROOT / "tools/pak-patch"))
sys.path.insert(0, str(ROOT / "tools/pak"))

import kdis
import uinfo
import patch_door_solo as door_patch
import patch_doors as bldg_patch

REL_HEALTH = Path("Gameplay/Inventory/GenericItemProperties/Components/BP_HealthComponent.uasset")
REL_BENCH = Path("Gameplay/CarGarage/Stations/ResearchStation/BP_Garage_InventingBench.uasset")
EXTRACTED_GAMEPLAY_DIR = ROOT / "local/extracted_gameplay/PenDriverPro/Content"


def ensure_stock_gameplay_assets() -> None:
    """Extract clean stock BP_HealthComponent and BP_Garage_InventingBench from pakchunk0 if missing."""
    needed = [
        EXTRACTED_GAMEPLAY_DIR / rel.with_suffix(ext)
        for rel in (REL_HEALTH, REL_BENCH)
        for ext in (".uasset", ".uexp")
    ]
    if all(p.is_file() for p in needed):
        return
    import pak
    if not bldg_patch.GAME_PAK0.is_file():
        raise FileNotFoundError(f"Stock game pak not found: {bldg_patch.GAME_PAK0}")
    archive = pak.Pak(str(bldg_patch.GAME_PAK0))
    try:
        targets = {
            f"PenDriverPro/Content/{rel.with_suffix(ext).as_posix()}": EXTRACTED_GAMEPLAY_DIR / rel.with_suffix(ext)
            for rel in (REL_HEALTH, REL_BENCH)
            for ext in (".uasset", ".uexp")
        }
        for entry in archive.entries:
            dst = targets.get(entry.path)
            if dst is not None:
                dst.parent.mkdir(parents=True, exist_ok=True)
                dst.write_bytes(archive.read(entry))
    finally:
        archive.f.close()
    missing = [str(dst) for dst in targets.values() if not dst.is_file()]
    if missing:
        raise FileNotFoundError(f"Failed to extract stock gameplay assets: {missing}")


def _append_ksl_function_import(
    uasset: bytearray,
    func_name: str,
    target_export_k: int,
) -> tuple[bytearray, int]:
    """Append FName(func_name), FObjectImport(KismetSystemLibrary::func_name), and PreloadDep on target_export_k."""
    pos = door_patch.parse_summary_offsets(uasset)
    tot_hdr = struct.unpack_from("<i", uasset, pos["tot_hdr"])[0]
    ncnt = struct.unpack_from("<i", uasset, pos["ncnt"])[0]
    noff = struct.unpack_from("<i", uasset, pos["noff"])[0]
    ecnt = struct.unpack_from("<i", uasset, pos["ecnt"])[0]
    eoff = struct.unpack_from("<i", uasset, pos["eoff"])[0]
    icnt = struct.unpack_from("<i", uasset, pos["icnt"])[0]
    ioff = struct.unpack_from("<i", uasset, pos["ioff"])[0]
    dep_off = struct.unpack_from("<i", uasset, pos["dep_off"])[0]
    ar_off = struct.unpack_from("<i", uasset, pos["ar_off"])[0]
    bd_off = struct.unpack_from("<q", uasset, pos["bd_off"])[0]
    pd_cnt = struct.unpack_from("<i", uasset, pos["pd_cnt"])[0]
    pd_off = struct.unpack_from("<i", uasset, pos["pd_off"])[0]

    assert tot_hdr == len(uasset), f"tot_hdr {tot_hdr} != {len(uasset)}"
    assert pd_off + pd_cnt * 4 == len(uasset), "PreloadDependencies must sit at end of .uasset"

    # Read existing NameMap
    names = []
    p = noff
    for _ in range(ncnt):
        n = struct.unpack_from("<i", uasset, p)[0]; p += 4
        s = uasset[p : p + n - 1].decode("utf-8", "replace"); p += n
        p += 4
        names.append(s)
    assert p == ioff, f"NameMap end {p} != ioff {ioff}"
    assert func_name not in names, f"{func_name} already present in NameMap"

    # Clone ClassPackage/ClassName/OuterIndex from KismetSystemLibrary::IsValid import
    ksl_idx = None
    tpl_raw = None
    for k in range(icnt):
        ip = ioff + k * 28
        cp_i, cp_n, cn_i, cn_n, outer_i, on_i, on_n = struct.unpack_from("<iiiiiii", uasset, ip)
        if names[on_i] == "KismetSystemLibrary" and on_n == 0 and names[cn_i] == "Class":
            ksl_idx = -(k + 1)
    assert ksl_idx is not None, "KismetSystemLibrary class import not found"
    for k in range(icnt):
        ip = ioff + k * 28
        cp_i, cp_n, cn_i, cn_n, outer_i, on_i, on_n = struct.unpack_from("<iiiiiii", uasset, ip)
        if outer_i == ksl_idx and names[on_i] == "IsValid" and on_n == 0:
            tpl_raw = (cp_i, cp_n, cn_i, cn_n, outer_i)
            break
    assert tpl_raw is not None, "KismetSystemLibrary::IsValid import not found"

    # 1. New FName
    new_name_idx = ncnt
    nh1, nh2 = door_patch.ue4_fname_hashes(func_name)
    name_bytes = struct.pack("<i", len(func_name) + 1) + func_name.encode("ascii") + b"\0" + struct.pack("<HH", nh1, nh2)

    # 2. New FObjectImport
    new_imp_idx = -(icnt + 1)
    imp_bytes = struct.pack("<iiiiiii", *tpl_raw, new_name_idx, 0)

    # 3. Insert new_imp_idx into cbs bucket of target_export_k
    pds = [v for (v,) in struct.iter_unpack("<i", uasset[pd_off : pd_off + pd_cnt * 4])]
    exports_bytes = bytearray(uasset[eoff : eoff + ecnt * 104])
    ep = target_export_k * 104
    first, sbs, cbs, sbc, cbc = struct.unpack_from("<iiiii", exports_bytes, ep + 84)
    insert_pos = first + sbs + cbs
    pds.insert(insert_pos, new_imp_idx)
    struct.pack_into("<i", exports_bytes, ep + 92, cbs + 1)
    for j in range(ecnt):
        jp = j * 104
        jfirst = struct.unpack_from("<i", exports_bytes, jp + 84)[0]
        if j != target_export_k and jfirst >= insert_pos:
            struct.pack_into("<i", exports_bytes, jp + 84, jfirst + 1)
    new_pd_bytes = b"".join(struct.pack("<i", v) for v in pds)

    d_name = len(name_bytes)
    d_imp = len(imp_bytes)
    d_pd = 4
    d_total = d_name + d_imp + d_pd

    for j in range(ecnt):
        jp = j * 104
        so = struct.unpack_from("<q", exports_bytes, jp + 36)[0]
        struct.pack_into("<q", exports_bytes, jp + 36, so + d_total)

    summary = bytearray(uasset[:noff])
    struct.pack_into("<i", summary, pos["tot_hdr"], tot_hdr + d_total)
    struct.pack_into("<i", summary, pos["ncnt"], ncnt + 1)
    struct.pack_into("<i", summary, pos["icnt"], icnt + 1)
    struct.pack_into("<i", summary, pos["ioff"], ioff + d_name)
    struct.pack_into("<i", summary, pos["eoff"], eoff + d_name + d_imp)
    struct.pack_into("<i", summary, pos["dep_off"], dep_off + d_name + d_imp)
    struct.pack_into("<i", summary, pos["ar_off"], ar_off + d_name + d_imp)
    struct.pack_into("<q", summary, pos["bd_off"], bd_off + d_total)
    struct.pack_into("<i", summary, pos["pd_cnt"], pd_cnt + 1)
    struct.pack_into("<i", summary, pos["pd_off"], pd_off + d_name + d_imp)

    out = bytearray(
        bytes(summary)
        + bytes(uasset[noff:ioff])
        + name_bytes
        + bytes(uasset[ioff:eoff])
        + imp_bytes
        + bytes(exports_bytes)
        + bytes(uasset[dep_off:pd_off])
        + new_pd_bytes
    )
    assert len(out) == len(uasset) + d_total
    return out, new_imp_idx


def _extract_let_bool_var(stmt_bytes: bytes) -> bytes:
    """From `EX_LetBool(0x14) + EX_LocalVariable(17B) + ...`, return the 17-byte EX_LocalVariable."""
    assert stmt_bytes[0] == 0x14 and stmt_bytes[1] == 0x00, f"Expected EX_LetBool + EX_LocalVariable, got {stmt_bytes[:4].hex()}"
    return stmt_bytes[1:18]


def _make_is_server_guard(imp_is_server: int, bool_local: bytes, jump_if_client_mem: int) -> bytes:
    """Emit: `bool_local = IsServer(self); if not (bool_local) jump jump_if_client_mem`."""
    return (
        b"\x14" + bool_local + b"\x68" + struct.pack("<i", imp_is_server) + b"\x17\x16"
        + b"\x07" + struct.pack("<I", jump_if_client_mem) + bool_local
    )


def _jump_with_nop_pad(target_mem: int, orig_mem_len: int) -> bytes:
    """Replace an instruction of `orig_mem_len` in-memory bytes with EX_Jump(target_mem) + EX_Nothing pad."""
    assert orig_mem_len >= 5, f"Site too small for EX_Jump: {orig_mem_len} bytes"
    # EX_Jump is 5 bytes both on disk and in memory; EX_Nothing (0x0b) is 1 byte both on disk and in memory.
    return b"\x06" + struct.pack("<I", target_mem) + b"\x0b" * (orig_mem_len - 5)


def patch_health_component(src_uasset: Path, dst_uasset: Path, splice_fn) -> None:
    names, imps, exps = uinfo.parse(str(src_uasset))
    exp_by_name = {on: k for k, (_, _, _, on, _) in enumerate(exps)}
    k_uber = exp_by_name["ExecuteUbergraph_BP_HealthComponent"]

    uasset = bytearray(src_uasset.read_bytes())
    uexp = bytearray(src_uasset.with_suffix(".uexp").read_bytes())
    uasset, imp_is_server = _append_ksl_function_import(uasset, "IsServer", k_uber)

    # Reparse metadata with the new Name + Import so kdis validates exact memory sizes
    dst_uasset.parent.mkdir(parents=True, exist_ok=True)
    dst_uasset.write_bytes(bytes(uasset))
    names, imps, exps = uinfo.parse(str(dst_uasset))

    blob, q, bc, st, code = bldg_patch._export_blob(uasset, uexp, k_uber)
    assert bldg_patch._mem_size(code, names, imps, exps) == bc
    items = bldg_patch._disasm_items(code, names, imps, exps)

    def find_item(substr: str):
        hits = [it for it in items if substr in it[4]]
        assert len(hits) == 1, f"Expected 1 match for {substr!r}, got {len(hits)}"
        return hits[0]

    it_isvalid = find_item("CallFunc_IsValid_ReturnValue = IsValid(self.DeathEvent)")
    it_drop = find_item("TryDropHarvestablesOnDeath(")
    it_death_owner = find_item("CallFunc_GetOwner_ReturnValue_2 = GetOwner()")
    it_se = find_item("TryApplyAdditionalBreakingSE()")
    it_cut = find_item(".DoCut(")
    it_ret = items[-2]  # `return nothing` right before trailing EX_EndOfScript (0x53)
    assert "return nothing" in it_ret[4], f"Unexpected return stmt: {it_ret}"

    bool_local = _extract_let_bool_var(code[it_isvalid[0] : it_isvalid[1]])
    cave_base = bc - 1  # replaces trailing EX_EndOfScript (0x53)

    # Cave 1: TryDropHarvestablesOnDeath -> on Client jump directly to CreateItemDeathObject (1771)
    # (Server runs TryDropHarvestablesOnDeath and returns to the original `pop` right after it.)
    orig_drop = code[it_drop[0] : it_drop[1]]
    cave1_mem = cave_base
    cave1 = (
        _make_is_server_guard(imp_is_server, bool_local, it_death_owner[2])
        + orig_drop
        + b"\x06" + struct.pack("<I", it_drop[3])
    )
    cave1_sz = bldg_patch._mem_size(cave1, names, imps, exps)

    # Cave 2: TryApplyAdditionalBreakingSE -> on Client jump to `pop` right after (keeps SE_Breaking_C!)
    orig_se = code[it_se[0] : it_se[1]]
    cave2_mem = cave1_mem + cave1_sz
    cave2 = (
        _make_is_server_guard(imp_is_server, bool_local, it_se[3])
        + orig_se
        + b"\x06" + struct.pack("<I", it_se[3])
    )
    cave2_sz = bldg_patch._mem_size(cave2, names, imps, exps)

    # Cave 3: DoCut -> on Client jump to `return nothing` (no ghost detached part!)
    orig_cut = code[it_cut[0] : it_cut[1]]
    cave3_mem = cave2_mem + cave2_sz
    cave3 = (
        _make_is_server_guard(imp_is_server, bool_local, it_ret[2])
        + orig_cut
        + b"\x06" + struct.pack("<I", it_cut[3])
    )

    # Splice the 3 redirects in descending disk offset order (each keeps EXACT same mem length!)
    patched = bytearray(code[:-1])
    replacements = [
        (it_drop[0], it_drop[1], _jump_with_nop_pad(cave1_mem, it_drop[3] - it_drop[2])),
        (it_se[0],   it_se[1],   _jump_with_nop_pad(cave2_mem, it_se[3] - it_se[2])),
        (it_cut[0],  it_cut[1],  _jump_with_nop_pad(cave3_mem, it_cut[3] - it_cut[2])),
    ]
    replacements.sort(key=lambda r: r[0], reverse=True)
    for ds, de, rep in replacements:
        patched[ds:de] = rep

    # Verify prefix mem size matches cave_base identically (zero jump target shift!)
    assert bldg_patch._mem_size(bytes(patched), names, imps, exps) == cave_base
    new_code = bytes(patched) + cave1 + cave2 + cave3 + b"\x53"
    new_bc = bldg_patch._replace_code(uasset, uexp, k_uber, blob, q, st, new_code, names, imps, exps, splice_fn)

    dst_uasset.write_bytes(bytes(uasset))
    dst_uasset.with_suffix(".uexp").write_bytes(bytes(uexp))
    print(f"Patched {dst_uasset.name}: +IsServer(imp {imp_is_server}), 3 caves (drop/se/cut), bc {bc} -> {new_bc}")


def patch_inventing_bench(src_uasset: Path, dst_uasset: Path, splice_fn) -> None:
    names, imps, exps = uinfo.parse(str(src_uasset))
    exp_by_name = {on: k for k, (_, _, _, on, _) in enumerate(exps)}
    k_uber = exp_by_name["ExecuteUbergraph_BP_Garage_InventingBench"]

    uasset = bytearray(src_uasset.read_bytes())
    uexp = bytearray(src_uasset.with_suffix(".uexp").read_bytes())
    uasset, imp_is_server = _append_ksl_function_import(uasset, "IsServer", k_uber)

    dst_uasset.parent.mkdir(parents=True, exist_ok=True)
    dst_uasset.write_bytes(bytes(uasset))
    names, imps, exps = uinfo.parse(str(dst_uasset))

    blob, q, bc, st, code = bldg_patch._export_blob(uasset, uexp, k_uber)
    assert bldg_patch._mem_size(code, names, imps, exps) == bc
    items = bldg_patch._disasm_items(code, names, imps, exps)

    # Locate exact statements:
    # 1) BlueprintAppear__FinishedFunc entry target: `CallFunc_IsValid_ReturnValue = IsValid(self.LastCreatedBlueprint)`
    #    at the higher mem offset (the one jumped to by BlueprintAppear__FinishedFunc, followed by if not jump 9765)
    bp_isvalid_hits = [it for it in items if "CallFunc_IsValid_ReturnValue = IsValid(self.LastCreatedBlueprint)" in it[4]]
    assert len(bp_isvalid_hits) == 2, f"Expected 2 IsValid(LastCreatedBlueprint) sites, got {len(bp_isvalid_hits)}"
    it_bp_finish = max(bp_isvalid_hits, key=lambda it: it[2])

    # Target on Client for BlueprintAppear__FinishedFunc: `self.SM_Blueprint_Item.SetVisibility(false, false)`
    # followed immediately by `self.Highlight.SetActive(true, false)` (not the BeginPlay one!)
    hide_hits = [
        items[i] for i in range(len(items) - 1)
        if "self.SM_Blueprint_Item.SetVisibility(false, false)" in items[i][4]
        and "self.Highlight.SetActive(true, false)" in items[i + 1][4]
    ]
    assert len(hide_hits) == 1, f"Expected 1 post-blueprint hide site, got {len(hide_hits)}"
    it_bp_hide = hide_hits[0]

    # 2) Spawn Upgrade: `CreateUpgradeItem(...)` -> on Client jump directly to `self.NS_ResearchStation_LargeSmoke.Activate(false)`
    up_hits = [it for it in items if "CreateUpgradeItem(" in it[4]]
    assert len(up_hits) == 1, f"Expected 1 CreateUpgradeItem site, got {len(up_hits)}"
    it_up_create = up_hits[0]

    smoke_hits = [it for it in items if "self.NS_ResearchStation_LargeSmoke.Activate(false)" in it[4]]
    assert len(smoke_hits) == 1, f"Expected 1 LargeSmoke.Activate site, got {len(smoke_hits)}"
    it_up_smoke = smoke_hits[0]

    bool_local = _extract_let_bool_var(code[it_bp_finish[0] : it_bp_finish[1]])
    cave_base = bc - 1

    # Cave 1: BlueprintAppear__FinishedFunc -> on Client jump to hide mesh + re-enable Highlight (zero dummy/dupe spawn!)
    orig_bp = code[it_bp_finish[0] : it_bp_finish[1]]
    cave1_mem = cave_base
    cave1 = (
        _make_is_server_guard(imp_is_server, bool_local, it_bp_hide[2])
        + orig_bp
        + b"\x06" + struct.pack("<I", it_bp_finish[3])
    )
    cave1_sz = bldg_patch._mem_size(cave1, names, imps, exps)

    # Cave 2: Spawn Upgrade -> on Client jump straight to smoke + tube door open animation & SFX (zero dupe kit spawn!)
    orig_up = code[it_up_create[0] : it_up_create[1]]
    cave2_mem = cave1_mem + cave1_sz
    cave2 = (
        _make_is_server_guard(imp_is_server, bool_local, it_up_smoke[2])
        + orig_up
        + b"\x06" + struct.pack("<I", it_up_create[3])
    )

    patched = bytearray(code[:-1])
    replacements = [
        (it_bp_finish[0], it_bp_finish[1], _jump_with_nop_pad(cave1_mem, it_bp_finish[3] - it_bp_finish[2])),
        (it_up_create[0], it_up_create[1], _jump_with_nop_pad(cave2_mem, it_up_create[3] - it_up_create[2])),
    ]
    replacements.sort(key=lambda r: r[0], reverse=True)
    for ds, de, rep in replacements:
        patched[ds:de] = rep

    assert bldg_patch._mem_size(bytes(patched), names, imps, exps) == cave_base
    new_code = bytes(patched) + cave1 + cave2 + b"\x53"
    new_bc = bldg_patch._replace_code(uasset, uexp, k_uber, blob, q, st, new_code, names, imps, exps, splice_fn)

    dst_uasset.write_bytes(bytes(uasset))
    dst_uasset.with_suffix(".uexp").write_bytes(bytes(uexp))
    print(f"Patched {dst_uasset.name}: +IsServer(imp {imp_is_server}), 2 caves (bp/upgrade), bc {bc} -> {new_bc}")


def verify_gameplay(dst_health: Path, dst_bench: Path) -> None:
    for p, want_calls in ((dst_health, 3), (dst_bench, 2)):
        lines = list(kdis.listing(str(p)))
        hits = [ln for ln in lines if "IsServer(self)" in ln]
        assert len(hits) == want_calls, f"{p.name}: expected {want_calls} IsServer(self) calls, got {len(hits)}"
        print(f"  kdis OK: {p.name} ({len(lines)} lines, {len(hits)} IsServer guards verified)")
