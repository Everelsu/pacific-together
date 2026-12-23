"""Blender background export of approved hardware into the stock interior's material slots."""
import bpy
import json
import sys
from pathlib import Path

scene = bpy.context.scene
parts = [obj for group in scene.collection.children_recursive if group.name.startswith("NAV |")
         for obj in group.objects if obj.type in ("MESH","CURVE") and not obj.name.startswith(("ARC |", "Navigator |"))
         and not obj.hide_render]
parts.append(scene.objects["Passenger side | cable guard"])
for obj in parts:
    if obj.type == "CURVE":
        obj.data.resolution_u = 7
        obj.data.bevel_resolution = 5
    for mod in obj.modifiers:
        if mod.type == 'BEVEL':
            if obj.name.startswith("Pin"):
                mod.show_viewport = False
            else:
                mod.segments = 2
graph = bpy.context.evaluated_depsgraph_get()
verts, tris, lookup = [], [], {}
for obj in dict.fromkeys(parts):
    mesh = bpy.data.meshes.new_from_object(obj.evaluated_get(graph))
    mesh.transform(obj.matrix_world)
    mesh.calc_loop_triangles()
    slot = 0 if obj.name.startswith('Pin') else 3
    for tri in mesh.loop_triangles:
        ids = []
        for loop in tri.loops:
            y,x,z = mesh.vertices[mesh.loops[loop].vertex_index].co
            # Keep the fixed supports behind the moving glass throughout
            # the 16-degree sweep. The rear plate stays on the glove box.
            if obj.name in ("Tube.019", "Tube.021"):
                x = 112 - (112-x)*.375
            elif obj.name in ("Tube.020", "Tube.022", "Pin.014", "Pin.017", "Tube.023"):
                x += 10
            elif obj.name in ("Pin.026", "Pin.027", "Pin.028", "Pin.029"):
                x += 8
            elif obj.type == "CURVE" and x > 90 and y > 25:
                x += 8*min(1,max(0,(x-90)/5))*min(1,max(0,(115-x)/12))
            b,a,c = mesh.corner_normals[loop].vector
            key = tuple(round(v,5) for v in (x,y,z,a,b,c))
            if key not in lookup:
                lookup[key] = len(verts)
                verts.append(key)
            ids.append(lookup[key])
        tris.append([slot,*ids])
    print(obj.name,len(verts),obj.active_material.name if obj.active_material else '-')
assert len(verts) < 65535 - 37161
path = Path(sys.argv[-1])
path.parent.mkdir(parents=True, exist_ok=True)
path.write_text(json.dumps([verts,tris], separators=(',',':')))

