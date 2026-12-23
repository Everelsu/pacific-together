"""Cooked UE 4.27 cabin additions, specific to the pinned interior and Gobbler meshes."""
import hashlib
import json
import math
from pathlib import Path
import struct
import sys

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / 'tools/pak'))
import pak


def fit_hardware(data):
    # The stock interior has one inline LOD with 16-bit indices. Append to its
    # existing chrome and black plastic sections, keeping all material bindings,
    # lightmap channels, sockets and the original BodySetup.
    vertices, triangles = json.loads((ROOT / "local/navbuild/cabin.json").read_text())
    base, count, first, size = 1125673, 37161, 2166253, 251730
    assert 0 < len(vertices) < 65536 - count
    pos = bytearray()
    tangent = bytearray()
    uv = bytearray()
    for x, y, z, nx, ny, nz in vertices:
        pos.extend(struct.pack("<fff", x, y, z))
        tx, ty, tz = (-ny, nx, 0) if abs(nz) < .99 else (nz, 0, -nx)
        length = math.hypot(tx, ty, tz)
        frame = (tx/length, ty/length, tz/length, 1, nx, ny, nz, 1)
        tangent.extend(struct.pack("<8b", *(round(127*a) for a in frame)))
        uv.extend(struct.pack("<4e", (x+y)/40, z/40, 0, 0))
    extras = {0: [], 3: []}
    for mat, a, b, c in triangles:
        assert 0 <= min(a,b,c) and max(a,b,c) < len(vertices)
        extras[mat].append((count+a, count+b, count+c))
    # Main, reversed by section, depth, reversed depth, PN-AEN adjacency.
    buffers = [bytearray() for _ in range(5)]
    n = count + len(vertices)
    for section in range(13):
        at = base - 14 - 36*(13-section)
        mat, start, num, low, high = struct.unpack_from("<5I", data, at)
        extra = extras.get(mat, [])
        struct.pack_into("<III", data, at+4, len(buffers[0])//2, num+len(extra), low)
        if extra:
            struct.pack_into("<I", data, at+16, n-1)
        for i in (0,1,4):
            step = 8 if i == 4 else 2
            begin = first + i*(size+16) + start*step
            buffers[i].extend(data[begin:begin+num*3*step])
        for a,b,c in extra:
            buffers[0].extend(struct.pack("<3H",a,b,c))
            buffers[1].extend(struct.pack("<3H",c,b,a))
            buffers[4].extend(struct.pack("<12H",a,b,c,a,b,b,c,c,a,a,b,c))
    for i in (2,3):
        at = first + i*(size+16)
        buffers[i].extend(data[at:at+size])
        for _,a,b,c in triangles:
            ids = (count+a, count+b, count+c)
            buffers[i].extend(struct.pack("<3H", *(ids if i==2 else ids[::-1])))
    delta = len(vertices)*28 + len(triangles)*48
    assert struct.unpack_from("<3I",data,4180329) == (3054348,size,size*2)
    struct.pack_into("<3I",data,4180329,3054348+delta,size+len(triangles)*6,size*2+len(triangles)*12)
    for i in reversed(range(5)):
        at = first + i*(size+16)
        old = size*(4 if i==4 else 1)
        assert struct.unpack_from("<I",data,at-4)[0] == old
        data[at-4:at+old] = struct.pack("<I",len(buffers[i])) + buffers[i]
    end = base+16+count*12
    uv_start = end+26+count*8+8
    for at in (base+4,base+12,end+6,end+22):
        assert struct.unpack_from("<I",data,at)[0] == count
        struct.pack_into("<I",data,at,n)
    struct.pack_into("<I",data,uv_start-4,2*n)
    data[uv_start+count*8:uv_start+count*8] = uv
    data[uv_start-8:uv_start-8] = tangent
    data[end:end] = pos
    print(f"Cabin hardware: {len(vertices)} vertices, {len(triangles)} triangles")
    return delta


def install_hardware(header, data, splice, eoff):
    offset = eoff + 2*104 + 28
    size, addr = struct.unpack_from("<qq",header,offset)
    start = addr - len(header)
    assert (start,size) == (1120298,3060687)
    updated = bytearray(data)
    delta = fit_hardware(updated)
    assert len(updated) == len(data)+delta
    splice(header,data,2,updated[start:start+size+delta])
    assert data == updated


def pose(data, name):
    # Single-frame UE per-track compressed poses. Keep translation, scale,
    # independent lens/arm movement and the game's own blend timings.
    size, nr, ns = struct.unpack_from("<3I",data,len(data)-24)
    assert nr == 2*ns and ns in (11,21)
    pos = data.index(struct.pack("<II", size+12*ns, 0)) + 8
    offsets = struct.unpack_from(f"<{nr+ns}i",data,pos)
    assert struct.unpack_from(f"<{ns}i",data,pos-12-4*ns) == tuple(range(ns))
    def rotation(joint, components):
        off = offsets[2*joint+1]
        assert off >= 0
        at = pos + 12*ns + off
        assert data[at:at+4] == bytes([1,0,0,0x27 if len(components)==3 else 0x21 if joint!=6 else 0x24])
        # ACF_Fixed48NoW stores quaternion xyz, positive W.
        for i, value in enumerate(components):
            struct.pack_into("<H",data,at+4+2*i,round(32767*(1+value)))
    if ns == 11:
        # Vanilla slides the pivot vertically by a different amount per pose.
        at = pos + 12*ns + offsets[4]
        assert data[at:at+4] == bytes.fromhex("01000017")
        struct.pack_into("<f",data,at+8,-1.759)
        angle = {"AN_Screen_OutOfCar":0, "AN_Screen_Inbetween":8, "AN_Screen_InCar":16}[name]
        rotation(3, (-.5,-.5,-.5))
        rotation(4, (math.sqrt(.5),))
        rotation(5, (math.sin(math.radians(angle/2)),))
        rotation(6, (0,))
    else:
        # Match the transplanted mount's bind pose even in Sleep.
        rotation(14, (.610,-.003,-.002))


def auxiliary_box(out, models):
    # This separate static mesh is drawn on MainMesh in the early game.
    # Pack its equipment and hoses below the bowl within the rear frame.
    src, = models.rglob("SM_CarPart_Internal_DoctorGobbler_01.uexp")
    data = bytearray(src.read_bytes())
    assert hashlib.sha256(data).hexdigest() == "90232f98f7b968a3955d8edfc252fc9f675cfc7b6f5f9b1673e46b8c93183ec6"
    center = struct.unpack_from("<3f",data,652810)
    target = (55,40.25,-20)
    for i in range(6586):
        at = 174064+16+12*i
        xyz = struct.unpack_from("<3f",data,at)
        struct.pack_into("<3f",data,at,*(t+.55*(v-c) for v,c,t in zip(xyz,center,target)))
    extent = struct.unpack_from("<4f",data,652822)
    struct.pack_into("<7f",data,652810,*target,*(.55*a for a in extent))
    dst = out / src.relative_to(models)
    dst.parent.mkdir(parents=True,exist_ok=True)
    dst.write_bytes(data)
    dst.with_suffix(".uasset").write_bytes(src.with_suffix(".uasset").read_bytes())


def capsule(data):
    # Only the installed anchor, never the world pickup. Ambient particles and
    # the audio emitter are children of the capsule. Keep audio at bowl height.
    assert hashlib.sha256(data).hexdigest() == "197593f574ec0fa2f295fb14dea27af1bd3a10ab456c2417ccbf98894c4e1689"
    struct.pack_into("<3f",data,30601+1380+49,56,40.25,18.01)
    struct.pack_into("<3f",data,30601+1502+49,.5,.5,.5)
    struct.pack_into("<3f",data,25924+152+49,56,40.25,18)
    struct.pack_into("<3f",data,21434+49,0,0,-10)
    struct.pack_into("<3f",data,21434+61+49,2,2,2)


def animation_paths():
    sub = "Gameplay/Inventory/Items/Car/Internal/Gobbler/Animation/"
    names = {"AN_Gobbler_Sleep","AN_Gobbler_Inbetween1","AN_Gobbler_Scanning",
             "AN_Screen_InCar","AN_Screen_Inbetween","AN_Screen_OutOfCar"}
    needed = {sub+n+ext for n in names for ext in (".uasset",".uexp")}
    needed.update("Gameplay/Inventory/Items/Car/Internal/Gobbler/BP_Carpart_Internal_Gobbler"+ext
                  for ext in (".uasset",".uexp"))
    return {Path(name) for name in needed}


def animations(out, game_paks):
    needed = {p.as_posix() for p in animation_paths()}
    for file in game_paks.glob("pakchunk*.pak"):
        archive = pak.Pak(file)
        for entry in archive.entries:
            rel = entry.path.removeprefix("PenDriverPro/Content/")
            if rel not in needed:
                continue
            dst = out / rel
            dst.parent.mkdir(parents=True,exist_ok=True)
            data = bytearray(archive.read(entry))
            if dst.name == "BP_Carpart_Internal_Gobbler.uexp":
                capsule(data)
            elif dst.suffix == ".uexp":
                pose(data,dst.stem)
            dst.write_bytes(data)
            needed.remove(rel)
        archive.f.close()
        if not needed:
            return
    raise FileNotFoundError(needed)

