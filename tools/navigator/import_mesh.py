import unreal
import os

task = unreal.AssetImportTask()
task.filename = os.path.join(unreal.Paths.project_dir(), "PT_Navigator.fbx")
task.destination_path = "/Game/PacificTogether"
task.automated = True
task.replace_existing = True
task.save = True
options = unreal.FbxImportUI()
options.import_materials = False
options.import_textures = False
options.static_mesh_import_data.combine_meshes = True
options.static_mesh_import_data.auto_generate_collision = False
options.static_mesh_import_data.convert_scene_unit = False
task.options = options
unreal.AssetToolsHelpers.get_asset_tools().import_asset_tasks([task])
assert task.imported_object_paths

