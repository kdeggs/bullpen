"""Runs the driver against a pretend Blender: `python3 -m unittest discover Programs/blender`."""

import contextlib
import io
import json
import os
import tempfile
import types
import unittest

from driver import Channel, Driver


def pretend_collection(name, objects=(), hidden=False):
    return types.SimpleNamespace(
        name=name, name_full=name, objects=list(objects), children=[], hide_render=hidden)


def pretend_layer(collection, children=(), exclude=False):
    return types.SimpleNamespace(collection=collection, children=list(children), exclude=exclude)


def pretend_blender(render, movie=False, engine="CYCLES", nodes=(), more=()):
    settings = types.SimpleNamespace(
        filepath="//frames/shot_", use_overwrite=False, use_placeholder=True, is_movie_format=movie,
        resolution_x=3840, resolution_y=2160, resolution_percentage=50, engine=engine, fps=24, fps_base=1.0,
        image_settings=types.SimpleNamespace(file_format="PNG", color_depth="16"),
        use_motion_blur=True, motion_blur_shutter=0.5,
        use_border=False, use_crop_to_border=False, use_multiview=False,
    )
    scene = types.SimpleNamespace(
        render=settings, frame_start=1, frame_end=240, frame_step=1,
        view_settings=types.SimpleNamespace(exposure=-2.5, view_transform="AgX", look="AgX - High Contrast"),
        cycles=types.SimpleNamespace(
            samples=128, device="GPU", use_adaptive_sampling=True, adaptive_threshold=0.0199999,
            use_denoising=True, denoiser="OPENIMAGEDENOISE"),
        compositing_node_group=types.SimpleNamespace(name="Compositing", nodes=list(nodes)),
        rigidbody_world=None, view_layers=[
            types.SimpleNamespace(use=True, layer_collection=pretend_layer(pretend_collection("Scene")))],
    )
    linked = [
        "/projects/one/wood.png", "/projects/one/textures/../wood.png", "/blender/5.2/brushes.blend",
        "/projects/one/blendcache_shot", *more,
    ]
    bpy = types.SimpleNamespace(
        data=types.SimpleNamespace(filepath="/projects/one/shot.blend"),
        path=types.SimpleNamespace(abspath=lambda path: path.replace("//", "/projects/one/")),
        utils=types.SimpleNamespace(
            blend_paths=lambda **options: linked, resource_path=lambda kind: "/blender/5.2"),
        context=types.SimpleNamespace(scene=scene, preferences=types.SimpleNamespace(addons={
            "cycles": types.SimpleNamespace(preferences=types.SimpleNamespace(compute_device_type="METAL"))})),
        app=types.SimpleNamespace(version=(5, 2, 3), version_string="5.2.3", handlers=types.SimpleNamespace(render_stats=[])),
    )
    bpy.ops = types.SimpleNamespace(render=types.SimpleNamespace(render=lambda **frames: render(bpy, **frames)))
    return bpy


def save_a_frame(bpy, animation, frame_start, frame_end):
    assert animation and frame_start == frame_end
    with open(f"{bpy.context.scene.render.filepath}{frame_start:04d}.png", "w") as file:
        file.write("image")
    return {"FINISHED"}


class DriverTests(unittest.TestCase):
    def setUp(self):
        self.folder = tempfile.TemporaryDirectory()
        self.addCleanup(self.folder.cleanup)

    def run_driver(self, bpy, *asks, clock=lambda: 0.0):
        told = io.StringIO()
        code = Driver(bpy, Channel(io.StringIO("".join(json.dumps(ask) + "\n" for ask in asks)), told), clock).run()
        return code, [json.loads(line) for line in told.getvalue().splitlines()]

    def ask(self, frame):
        return {"do": "render", "frame": frame, "into": os.path.join(self.folder.name, str(frame))}

    def test_says_what_the_scene_says(self):
        _, told = self.run_driver(pretend_blender(save_a_frame))
        self.assertEqual(told, [{
            "event": "ready", "blender": "5.2.3", "engine": "CYCLES", "first": 1, "last": 240, "step": 1,
            "width": 1920, "height": 1080, "format": "PNG", "fps": 24.0, "folder": "/projects/one/frames",
            "files": ["/projects/one/shot.blend", "/projects/one/wood.png"], "samples": 128,
            "sizeOfEveryFile": True, "bitDepth": 16, "shutter": 0.5, "color": "AgX, High Contrast", "device": "GPU",
            "noiseThreshold": 0.02, "denoiser": "OpenImageDenoise",
        }])

    def test_leaves_out_what_is_switched_off(self):
        bpy = pretend_blender(save_a_frame)
        scene = bpy.context.scene
        scene.render.use_motion_blur = scene.cycles.use_adaptive_sampling = scene.cycles.use_denoising = False
        scene.view_settings.look = "None"
        _, told = self.run_driver(bpy)
        self.assertEqual(told[0]["color"], "AgX")
        for name in ("shutter", "noiseThreshold", "denoiser"):
            self.assertNotIn(name, told[0])

    def test_names_the_view_of_the_files_and_not_of_the_screen(self):
        bpy = pretend_blender(save_a_frame)
        image = bpy.context.scene.render.image_settings
        image.color_management = "OVERRIDE"
        image.view_settings = types.SimpleNamespace(view_transform="Standard", look="None")
        self.assertEqual(self.run_driver(bpy)[1][0]["color"], "Standard")
        image.file_format = "OPEN_EXR"
        self.assertNotIn("color", self.run_driver(bpy)[1][0])

    def test_names_the_device_that_renders(self):
        def device(scene, setup, *arguments):
            bpy = pretend_blender(save_a_frame)
            bpy.context.scene.cycles.device = scene
            bpy.context.preferences.addons["cycles"].preferences.compute_device_type = setup
            return Driver(bpy, None, arguments=arguments).device(bpy.context.scene.cycles)
        self.assertEqual(device("CPU", "METAL"), "CPU")
        self.assertIsNone(device("GPU", "NONE"))
        self.assertEqual(device("CPU", "NONE", "--", "--cycles-device", "METAL"), "GPU")
        self.assertEqual(device("GPU", "METAL", "--", "--cycles-device", "cpu"), "CPU")
        self.assertEqual(device("GPU", "METAL", "--", "--cycles-device", "METAL+CPU"), "GPU and CPU")

    def test_a_cache_folder_counts_unless_blender_only_made_up_its_name(self):
        used = os.path.join(self.folder.name, "blendcache_smoke")
        os.mkdir(used)
        scene = os.path.join(self.folder.name, "smoke.blend")
        lost = "/projects/one/caches/blendcache_smoke"
        _, told = self.run_driver(pretend_blender(save_a_frame, more=[scene, used, lost]))
        self.assertEqual(
            told[0]["files"],
            ["/projects/one/shot.blend", *sorted(["/projects/one/wood.png", scene, used, lost])], "the scene is first")

    def test_image_sizes_are_the_ones_blender_uses(self):
        for width, height, scale, size in [(2560, 1440, 70, (1792, 1008)), (100, 90, 29, (29, 26)), (33, 7, 50, (16, 3))]:
            bpy = pretend_blender(save_a_frame)
            render = bpy.context.scene.render
            render.resolution_x, render.resolution_y, render.resolution_percentage = width, height, scale
            _, told = self.run_driver(bpy)
            self.assertEqual((told[0]["width"], told[0]["height"]), size)

    def test_leaves_out_samples_other_engines_do_not_have(self):
        _, told = self.run_driver(pretend_blender(save_a_frame, engine="BLENDER_EEVEE"))
        self.assertNotIn("samples", told[0])

    def test_renders_each_frame_into_its_own_folder(self):
        bpy = pretend_blender(save_a_frame)
        code, told = self.run_driver(bpy, self.ask(7), self.ask(3), {"do": "quit"}, self.ask(9))
        self.assertEqual(code, 0)
        self.assertEqual([(event["frame"], event["files"]) for event in told[1:]],
                         [(7, ["shot_0007.png"]), (3, ["shot_0003.png"])])
        self.assertTrue(os.path.exists(os.path.join(self.folder.name, "7", "shot_0007.png")))

    def test_puts_the_scene_back_as_it_was(self):
        bpy = pretend_blender(save_a_frame)
        self.run_driver(bpy, self.ask(1))
        render = bpy.context.scene.render
        self.assertEqual((render.filepath, render.use_overwrite, render.use_placeholder), ("//frames/shot_", False, True))

    def output_node(self, directory):
        return types.SimpleNamespace(type="OUTPUT_FILE", mute=False, directory=directory)

    def test_files_from_output_nodes_go_with_the_frame(self):
        inside, group = self.output_node("//frames/depth/"), self.output_node("//frames")
        outside = self.output_node("//elsewhere/")
        nested = types.SimpleNamespace(type="GROUP", node_tree=types.SimpleNamespace(name="Group", nodes=[group]))
        used = []

        def render(bpy, **frames):
            used.append([node.directory for node in (inside, group, outside)])
            os.makedirs(inside.directory, exist_ok=True)
            open(os.path.join(inside.directory, "0001.exr"), "w").close()
            return save_a_frame(bpy, **frames)

        ask = self.ask(1)
        _, told = self.run_driver(pretend_blender(render, nodes=[inside, nested, outside]), ask)
        self.assertEqual(used, [[os.path.join(ask["into"], "depth"), ask["into"], "//elsewhere/"]])
        self.assertEqual(told[1]["files"], ["depth/0001.exr", "shot_0001.png"])
        self.assertFalse(told[0]["sizeOfEveryFile"])
        self.assertEqual([inside.directory, group.directory], ["//frames/depth/", "//frames"])

    def test_names_folders_that_it_can_not_protect(self):
        nodes = [self.output_node(folder) for folder in ("//frames/depth/", "//masks/", "/elsewhere", "//masks")]
        _, told = self.run_driver(pretend_blender(save_a_frame, nodes=nodes))
        self.assertEqual(told[0]["outside"], ["/elsewhere", "/projects/one/masks"])

        # Without compositing, none of them saves anything.
        bpy = pretend_blender(save_a_frame, nodes=nodes)
        bpy.context.scene.render.use_compositing = False
        self.assertNotIn("outside", self.run_driver(bpy)[1][0])

    def thing(self, name, *modifiers, hidden=False, copies=None):
        for modifier in modifiers:
            modifier.show_render = getattr(modifier, "show_render", True)
        return types.SimpleNamespace(
            name=name, name_full=name, modifiers=list(modifiers), hide_render=hidden,
            instance_type="COLLECTION" if copies else "NONE", instance_collection=copies)

    def test_names_simulations_that_are_not_baked(self):
        def cache(baked):
            return types.SimpleNamespace(is_baked=baked)

        def cloth(baked, **more):
            return types.SimpleNamespace(type="CLOTH", point_cache=cache(baked), **more)

        def smoke(baked, kind="DOMAIN"):
            return types.SimpleNamespace(
                type="FLUID", fluid_type=kind, domain_settings=types.SimpleNamespace(has_cache_baked_data=baked))

        def particles(kind, moves=False, physics="NEWTON", **more):
            return types.SimpleNamespace(type="PARTICLE_SYSTEM", **more, particle_system=types.SimpleNamespace(
                point_cache=cache(False), settings=types.SimpleNamespace(type=kind, physics_type=physics),
                use_hair_dynamics=moves))

        def paint(kind):
            surface = types.SimpleNamespace(is_active=True, surface_format=kind, point_cache=cache(False))
            return types.SimpleNamespace(
                type="DYNAMIC_PAINT", canvas_settings=types.SimpleNamespace(canvas_surfaces=[surface]))

        bpy = pretend_blender(save_a_frame)
        things = [
            self.thing("Table", types.SimpleNamespace(type="BEVEL")), self.thing("Cape", cloth(False)),
            self.thing("Flag", cloth(True)), self.thing("Tent", cloth(False, show_render=False)),
            self.thing("Helper", cloth(False), hidden=True), self.thing("Fire", smoke(False)),
            self.thing("Burner", smoke(False, "FLOW")), self.thing("Rain", particles("EMITTER")),
            self.thing("Fur", particles("HAIR")), self.thing("Mane", particles("HAIR", True)),
            self.thing("Stars", particles("EMITTER", physics="NO")),
            self.thing("Dust", particles("EMITTER", show_render=False)),
            self.thing("Wall", paint("IMAGE")), self.thing("Snow", paint("VERTEX")),
            self.thing("Copies", copies=pretend_collection("Crowd", [self.thing("Scarf", cloth(False))])),
        ]
        off = [self.thing("Unseen", cloth(False))]
        bpy.context.scene.view_layers[0].layer_collection = pretend_layer(
            pretend_collection("Scene", things), [
                pretend_layer(pretend_collection("Not rendered", off, hidden=True)),
                pretend_layer(pretend_collection("Switched off", off), [
                    pretend_layer(pretend_collection("On again", [self.thing("Banner", cloth(False))]))], exclude=True)])
        bpy.context.scene.rigidbody_world = types.SimpleNamespace(
            enabled=True, collection=types.SimpleNamespace(objects=["Brick"]), point_cache=cache(False))
        _, told = self.run_driver(bpy)
        self.assertEqual(told[0]["unbaked"], ["Rigid bodies", "Cape", "Fire", "Rain", "Mane", "Snow", "Scarf", "Banner"])
        # Whatever an add-on puts there, the frames render.
        bpy.context.scene.view_layers = [None]
        with contextlib.redirect_stdout(io.StringIO()):
            _, told = self.run_driver(bpy, self.ask(1))
        self.assertNotIn("unbaked", told[0])
        self.assertEqual(told[1]["event"], "wrote")

    def test_says_if_blender_has_no_gpu_for_a_scene_that_asks_for_one(self):
        bpy = pretend_blender(save_a_frame)
        bpy.context.preferences.addons["cycles"].preferences.compute_device_type = "NONE"
        self.assertTrue(self.run_driver(bpy)[1][0]["lacksGPU"])
        bpy.context.scene.cycles.device = "CPU"
        self.assertNotIn("lacksGPU", self.run_driver(bpy)[1][0])

    def older(self, version, render=None, **more):
        bpy = pretend_blender(render or save_a_frame, **more)
        bpy.app.version, bpy.app.version_string = version, ".".join(map(str, version))
        scene = bpy.context.scene
        scene.node_tree, scene.use_nodes = scene.compositing_node_group, True
        del scene.compositing_node_group
        return bpy

    def test_before_blender_5_the_scene_has_the_range(self):
        def render(bpy, animation):
            scene = bpy.context.scene
            self.assertEqual(scene.frame_step, 1)
            return save_a_frame(bpy, animation, scene.frame_start, scene.frame_end)

        bpy = self.older((4, 5, 18), render, nodes=[self.output_node("//masks/")])
        bpy.context.scene.frame_step = 2
        _, told = self.run_driver(bpy, self.ask(300))
        self.assertEqual(told[0]["outside"], ["/projects/one/masks"])
        self.assertEqual((told[1]["event"], told[1]["files"]), ("wrote", ["shot_0300.png"]))
        scene = bpy.context.scene
        self.assertEqual((scene.frame_start, scene.frame_end, scene.frame_step), (1, 240, 2))
        # Nodes that the scene keeps and doesn't use save nothing.
        scene.use_nodes = False
        self.assertNotIn("outside", self.run_driver(bpy)[1][0])

    def test_refuses_versions_that_nobody_has_tried(self):
        code, told = self.run_driver(self.older((4, 2, 9)))
        self.assertEqual((code, told[0]["event"]), (1, "failed"))
        self.assertIn("This is Blender 4.2.9, and Bullpen needs 4.5 or newer", told[0]["message"])

    def test_marks_a_frame_only_when_all_of_it_is_saved(self):
        def render(bpy, frame_start, **rest):
            self.assertFalse(os.path.exists(os.path.join(self.folder.name, str(frame_start), ".finished")))
            if frame_start == 2:
                raise RuntimeError("no memory")
            return save_a_frame(bpy, frame_start=frame_start, **rest)

        self.run_driver(pretend_blender(render), self.ask(1), self.ask(2))
        self.assertTrue(os.path.exists(os.path.join(self.folder.name, "1", ".finished")))
        self.assertFalse(os.path.exists(os.path.join(self.folder.name, "2", ".finished")))

    def test_a_frame_that_raises_does_not_stop_the_next_one(self):
        def render(bpy, frame_start, **rest):
            if frame_start == 1:
                raise RuntimeError("Error: out of memory\n")
            return save_a_frame(bpy, frame_start=frame_start, **rest)

        _, told = self.run_driver(pretend_blender(render), self.ask(1), self.ask(2))
        self.assertEqual(told[1], {"event": "failed", "frame": 1, "message": "Error: out of memory"})
        self.assertEqual(told[2]["event"], "wrote")

    def test_a_frame_without_a_file_is_not_finished(self):
        _, told = self.run_driver(pretend_blender(lambda bpy, **frames: {"FINISHED"}), self.ask(1))
        self.assertEqual(told[1]["event"], "failed")

    def test_a_cancelled_frame_is_not_finished_even_with_a_file(self):
        def render(bpy, **frames):
            save_a_frame(bpy, **frames)
            return {"CANCELLED"}

        _, told = self.run_driver(pretend_blender(render), self.ask(1))
        self.assertEqual(told[1]["event"], "failed")

    def test_refuses_a_movie_file(self):
        code, told = self.run_driver(pretend_blender(save_a_frame, movie=True), self.ask(1))
        self.assertEqual((code, len(told), told[0]["event"]), (1, 1, "failed"))

    def test_reports_progress_at_most_twice_a_second(self):
        times = iter([0.0, 1.0, 1.1, 1.6, 2.0])

        def render(bpy, **frames):
            for text in ("Sample 10/128", "Sample 11/128", "Rendering 20 / 128 samples"):
                bpy.app.handlers.render_stats[0](text)
            return save_a_frame(bpy, **frames)

        _, told = self.run_driver(pretend_blender(render), self.ask(5), clock=lambda: next(times))
        self.assertEqual([event["sample"] for event in told if event["event"] == "progress"], [10, 20])

    def test_finishes_quietly_when_bullpen_is_gone(self):
        class Gone(io.StringIO):
            def write(self, text):
                raise BrokenPipeError

        channel = Channel(io.StringIO(json.dumps(self.ask(1)) + "\n"), Gone())
        self.assertEqual(Driver(pretend_blender(save_a_frame), channel, lambda: 0.0).run(), 0)
        self.assertTrue(os.path.exists(os.path.join(self.folder.name, "1", "shot_0001.png")))



class ViewOfLightTests(unittest.TestCase):
    """How a scene shows its light, for files that hold no view."""

    def setUp(self):
        self.folder = tempfile.TemporaryDirectory()
        self.addCleanup(self.folder.cleanup)
        self.addCleanup(os.environ.pop, "BULLPEN_LOOKS", None)
        os.environ["BULLPEN_LOOKS"] = os.path.join(self.folder.name, "looks")

    def scene(self, save):
        bpy = pretend_blender(save_a_frame)
        bpy.context.scene.render.image_settings.file_format = "OPEN_EXR"
        removed = []
        view = types.SimpleNamespace(view_transform="AgX", look="AgX - Punchy")
        bpy.context.scene.view_settings = view
        copy = types.SimpleNamespace(
            view_settings=types.SimpleNamespace(exposure=-2.5, **vars(view)),
            display_settings=types.SimpleNamespace(display_device="Display P3"),
            render=types.SimpleNamespace(image_settings=types.SimpleNamespace(file_format="OPEN_EXR")))
        bpy.context.scene.copy = lambda: copy
        light = types.SimpleNamespace(
            pixels=types.SimpleNamespace(foreach_set=lambda values: self.assertEqual(len(values), 64 ** 3 * 4)),
            update=lambda: None, save_render=save)
        bpy.data.images = types.SimpleNamespace(new=lambda *_, **__: light, remove=removed.append)
        bpy.data.scenes = types.SimpleNamespace(remove=removed.append)
        return bpy, copy, light, removed

    def test_it_is_named_after_its_contents_and_leaves_the_scene_alone(self):
        def save(path, scene):
            self.assertEqual(scene.render.image_settings.file_format, "PNG")
            with open(path, "w") as file:
                file.write("a look")

        bpy, copy, light, removed = self.scene(save)
        about = [Driver(bpy, None).view_of_light() for _ in range(2)]
        self.assertEqual(about[0], about[1])
        self.assertEqual(about[0]["lookName"], "AgX, Punchy")
        self.assertEqual(os.listdir(os.environ["BULLPEN_LOOKS"]), [os.path.basename(about[0]["look"])])
        self.assertEqual(removed, [light, copy] * 2)
        self.assertEqual(bpy.context.scene.render.image_settings.file_format, "OPEN_EXR")
        self.assertEqual(copy.display_settings.display_device, "sRGB")

    def test_a_scene_that_it_does_not_work_with_still_renders(self):
        def save(path, scene):
            raise RuntimeError("no")

        bpy, copy, light, removed = self.scene(save)
        with contextlib.redirect_stdout(io.StringIO()):
            self.assertEqual(Driver(bpy, None).view_of_light(), {})
        self.assertEqual(os.listdir(os.environ["BULLPEN_LOOKS"]), [])
        self.assertEqual(removed, [light, copy])

    def test_pictures_with_a_view_need_none(self):
        bpy = pretend_blender(save_a_frame)
        self.assertEqual(Driver(bpy, None).view_of_light(), {})
        os.environ.pop("BULLPEN_LOOKS")
        bpy.context.scene.render.image_settings.file_format = "OPEN_EXR"
        self.assertEqual(Driver(bpy, None).view_of_light(), {})


if __name__ == "__main__":
    unittest.main()
