"""Saves light, the look that the driver writes down for it, and what Blender itself makes of that light.

The test in `Tests/BullpenPicturesTests` starts Blender with this and compares the two.
"""

import os
import sys

import bpy

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from driver import Driver  # noqa: E402

folder = sys.argv[-1]
scene = bpy.context.scene
render, view = scene.render, scene.view_settings
render.engine, scene.cycles.samples, scene.cycles.device = "CYCLES", 8, "CPU"
render.resolution_x, render.resolution_y, render.resolution_percentage = 200, 120, 100
bpy.data.objects["Light"].data.energy = 60000
paint = bpy.data.materials.new("Paint")
paint.use_nodes = True
paint.node_tree.nodes["Principled BSDF"].inputs["Base Color"].default_value = (0.9, 0.12, 0.03, 1)
bpy.data.objects["Cube"].data.materials.clear()
bpy.data.objects["Cube"].data.materials.append(paint)
render.image_settings.file_format, render.image_settings.color_depth = "OPEN_EXR", "32"
render.filepath = os.path.join(folder, "light.exr")
bpy.ops.render.render(write_still=True)

os.environ["BULLPEN_LOOKS"] = folder
reference = scene.copy()
reference.render.image_settings.file_format, reference.render.image_settings.color_depth = "PNG", "16"
light = bpy.data.images.load(os.path.join(folder, "light.exr"))
for number, (transform, look, exposure) in enumerate([
    ("AgX", "None", 0.0), ("AgX", "AgX - Punchy", 0.7), ("Filmic", "High Contrast", -0.5), ("Standard", "None", 0.0),
    ("AgX", "None", -6.0),
]):
    for settings in (scene.view_settings, reference.view_settings):
        settings.view_transform = transform
        settings.look = look
        settings.exposure = exposure
    about = Driver(bpy, None).view_of_light()
    os.rename(about["look"], os.path.join(folder, f"look-{number}_{exposure:g}.png"))
    light.save_render(os.path.join(folder, f"blender-{number}.png"), scene=reference)
    print(f"LOOK {number} {about['lookName']}")
