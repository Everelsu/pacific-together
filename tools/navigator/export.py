"""Export just the custom parts from the approved PD-Shifter study."""
import sys
import bpy
from mathutils import Matrix

scene = bpy.context.scene
parts = [obj for group in scene.collection.children_recursive if group.name.startswith("NAV |")
         for obj in group.objects if obj.type in ("MESH","CURVE") and not obj.name.startswith(("ARC |", "Navigator |")) and not obj.hide_render]
parts.append(scene.objects["Passenger side | cable guard"])
deps = bpy.context.evaluated_depsgraph_get()
meshes = []
for obj in dict.fromkeys(parts):
    mesh = bpy.data.meshes.new_from_object(obj.evaluated_get(deps))
    # FBX import into UE negates Y. Blender study units are centimetres.
    mesh.transform(Matrix.Rotation(-1.57079632679, 4, 'Z') @ obj.matrix_world)
    mesh.materials.clear()
    meshes.append(mesh)
bpy.ops.object.select_all(action="DESELECT")
for mesh in meshes:
    obj = bpy.data.objects.new("Bracket", mesh)
    scene.collection.objects.link(obj)
    obj.select_set(True)
    bpy.context.view_layer.objects.active = obj
bpy.ops.object.join()
obj.name = "PT_Navigator"
print("export", len(meshes), len(obj.data.vertices), obj.dimensions[:])
scene.unit_settings.system = 'NONE'
bpy.ops.export_scene.fbx(filepath=sys.argv[-1], use_selection=True, axis_forward='Y', axis_up='Z',
                         apply_unit_scale=False, bake_anim=False, mesh_smooth_type='FACE')

