"""Build private, opt-in variants of the owner's pinned cooked meshes. No vanilla path overrides."""
import hashlib
import math
from pathlib import Path
import struct
import subprocess
import sys

local = Path(__file__).resolve().parents[2] / "local"
work = local / "navbuild"
content = local / "extracted_car_models/PenDriverPro/Content"
entries = []

# LOD0 position buffer header, vertex count, 16-bit index buffer, index bytes.
specs = {
    "SM_PlayerCar_Interior_01": (1125673, 37161, 2166253, 251730,
        "34041d1985805d1e79ca12cf728bced5058da26ef1d8049e86327cff4eba03cb"),
    "SK_CarPart_Internal_Gobbler_Basic_01": (806053, 43643, 579463, 226590,
        "e71daa485e1e5daa437a94731d7c4a9e58783e78f5dbcfdf1378b9921fd4438a"),
    "SK_CarPart_Internal_Gobbler_Screen_Basic_01": (323895, 17110, 221199, 102696,
        "45982ee034a2af540a01af7a4e1ccafdbc0353165b95d9b16ee3f6d3e252afb2"),
}


def islands(vertices, indices):
    parents = list(range(len(vertices)))
    def find(i):
        while i != parents[i]:
            parents[i] = parents[parents[i]]
            i = parents[i]
        return i

    welded = {}
    for i, p in enumerate(vertices):
        parents[i] = welded.setdefault(tuple(round(a, 3) for a in p), i)
    for a, b, c in struct.iter_unpack("<HHH", indices):
        parents[find(b)] = find(a)
        parents[find(c)] = find(a)
    groups = {}
    for i in range(len(vertices)):
        groups.setdefault(find(i), []).append(i)
    for ids in groups.values():
        yield ids, [(round(min(axis), 1), round(max(axis), 1))
                    for axis in zip(*(vertices[i] for i in ids))]


def seat(x, y, z, point):
    # Match the driver's backrest and headrest centroids across the centre line.
    c, s = math.cos(-0.477058), math.sin(-0.477058)
    x, z = x - point * 8.8045, z - point * 12.6899
    return c*x - s*z + point*19.7405, y, s*x + c*z + point*16.7677


def optic(x, y, z, point):
    # Blender upper assembly in car axes, relative to the relocated bowl.
    return (0.938562*x + 0.306009*y - 0.159560*z - point*4.776627,
            -0.301681*x + 0.952029*y + 0.051287*z + point*17.454679,
            0.167600*x + 0.985855*z - point*41.469627)


def variant(name, offset, count, start, size, digest):
    src, = content.rglob(name + ".uexp")
    data = bytearray(src.read_bytes())
    if hashlib.sha256(data).hexdigest() != digest:
        raise ValueError(f"Unknown mesh revision: {src}")
    pos = offset + 16
    end = pos + 12 * count
    vertices = list(struct.iter_unpack("<fff", data[pos:end]))
    removed = set()
    changed = 0
    for ids, (x, y, z) in islands(vertices, data[start:start+size]):
        if "Interior" in name:
            if len(ids) not in (859, 374) or y[0] < 0 or not -10 < x[1] < 36:
                continue
            transform = seat
        elif "Screen" in name:
            if x[1] >= 98:
                removed.update(ids)
            continue
        elif z[0] > 32:
            transform = optic
        else:
            if not (z[0] >= -6.8 and z[1] < 32):
                removed.update(ids)
            continue
        changed += len(ids)
        for i in ids:
            struct.pack_into("<fff", data, pos + i*12, *transform(*vertices[i], 1))
            for j in (0, 4):
                at = end + 26 + i*8 + j
                vec = transform(*struct.unpack_from("<bbb", data, at), 0)
                struct.pack_into("<bbb", data, at, *(max(-127, min(127, round(a))) for a in vec))
    # Degenerate discarded triangles within their own skin section, preserving offsets and bone maps.
    for at in range(start, start+size, 6):
        a, b, c = struct.unpack_from("<HHH", data, at)
        if a in removed:
            assert b in removed and c in removed
            struct.pack_into("<HH", data, at+2, a, a)
    print(name, "moved", changed, "removed", len(removed))
    assert changed == 1233 if "Interior" in name else removed
    new = name[:-2] + "PT"
    dest = work / "variants" / src.relative_to(content).with_name(new + ".uexp")
    dest.parent.mkdir(parents=True, exist_ok=True)
    dest.write_bytes(data)
    header = src.with_suffix(".uasset").read_bytes()
    # Equal length package and export names only. Keep the original skeleton and physics imports.
    for prefix in ("/Game/" + src.parent.relative_to(content).as_posix() + "/", ""):
        old = (prefix + name).encode() + b"\0"
        at = header.index(old)
        header = header[:at] + (prefix + new).encode() + bytes(5) + header[at+len(old)+4:]
    dest.with_suffix(".uasset").write_bytes(header)
    for ext in (".uasset", ".uexp"):
        add(dest.with_suffix(ext), work / "variants")


def add(path, base):
    assert path.is_file()
    entries.append(f'"{path}" "../../../PenDriverPro/Content/{path.relative_to(base).as_posix()}"')


for key, spec in specs.items():
    variant(key, *spec)
cooked = work / "Saved/Cooked/WindowsNoEditor/Nav/Content"
for ext in (".uasset", ".uexp", ".ubulk"):
    path = cooked / ("PacificTogether/PT_Navigator" + ext)
    if ext != ".ubulk" or path.exists():
        add(path, cooked)
response = work / "files.txt"
response.write_text("\n".join(entries) + "\n", encoding="utf-8")
subprocess.run([sys.argv[1], work / "PT_Navigator.pak", f"-Create={response}", "-compress"], check=True)

