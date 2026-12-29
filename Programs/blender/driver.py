"""Keeps one Blender open and renders the frames Bullpen asks for, one at a time.

Bullpen starts Blender with this script in place of `-a`. The two talk in lines of JSON, over file descriptors of
their own, because Blender and its add-ons print to standard output whenever they like.

    Bullpen asks:   {"do": "render", "frame": 12, "into": "/out/.bullpen/staging/12"}
                    {"do": "quit"}
    Blender tells:  {"event": "ready", ...}
                    {"event": "progress", "frame": 12, "sample": 40, "samples": 128}
                    {"event": "wrote", "frame": 12, "files": ["0012.png"], "seconds": 71.8}
                    {"event": "failed", "frame": 12, "message": "..."}

If Bullpen goes away, the frame that is rendering still finishes, and then Blender quits. An empty file named
`.finished` next to the frame says that all of it was saved, so the next Bullpen can use it.
"""

import json
import os
import re
import signal
import sys
import time

READ_FD = 3
WRITE_FD = 4
FINISHED_MARK = ".finished"
LINEAR_FORMATS = ("OPEN_EXR", "OPEN_EXR_MULTILAYER", "HDR")
SAMPLES = re.compile(r"(?:Sample|Rendering)\s+(\d+)\s*/\s*(\d+)")


class Channel:
    """Lines of JSON in both directions."""

    def __init__(self, reader, writer):
        self.reader = reader
        self.writer = writer

    def tell(self, event, **values):
        line = json.dumps({"event": event, **values}, separators=(",", ":"))
        try:
            self.writer.write(line + "\n")
            self.writer.flush()
        except (BrokenPipeError, ValueError):
            # Bullpen is gone. The current frame still finishes.
            pass

    def asks(self):
        for line in self.reader:
            if line.strip():
                yield json.loads(line)


class Driver:
    def __init__(self, bpy, channel, clock=time.monotonic, arguments=()):
        self.bpy = bpy
        self.channel = channel
        self.clock = clock
        self.arguments = list(arguments)
        self.frame = None
        self.last_progress = 0.0

    @property
    def scene(self):
        return self.bpy.context.scene

    def run(self):
        problem = self.why_not()
        if problem:
            self.channel.tell("failed", message=problem)
            return 1
        self.bpy.app.handlers.render_stats.append(self.on_stats)
        self.channel.tell("ready", **self.describe())
        for ask in self.channel.asks():
            if ask["do"] == "quit":
                break
            if ask["do"] == "render":
                self.render(ask["frame"], ask["into"])
        return 0

    def why_not(self):
        if self.scene.render.is_movie_format:
            return "This scene saves a movie file. Bullpen needs an image format, such as PNG or OpenEXR"
        return None

    def describe(self):
        """Only what the scene itself says."""
        render = self.scene.render
        about = {
            "blender": self.bpy.app.version_string,
            "engine": render.engine,
            "first": self.scene.frame_start,
            "last": self.scene.frame_end,
            "step": self.scene.frame_step,
            "width": self.scaled(render.resolution_x),
            "height": self.scaled(render.resolution_y),
            "format": render.image_settings.file_format,
            "fps": render.fps / render.fps_base,
            "folder": os.path.dirname(self.bpy.path.abspath(render.filepath)),
            "files": self.files(),
            # Cropping, stereo images and File Output nodes can save other sizes.
            "sizeOfEveryFile": not (
                (render.use_border and render.use_crop_to_border) or render.use_multiview or self.output_nodes()
            ),
        }
        cycles = getattr(self.scene, "cycles", None)
        if render.engine == "CYCLES" and cycles is not None:
            about["samples"] = cycles.samples
        about.update(self.look())
        return about

    def look(self):
        """What people check before a long render. Anything this Blender doesn't have is left out."""
        render, about = self.scene.render, {}
        depth = getattr(render.image_settings, "color_depth", None)
        if depth:
            about["bitDepth"] = int(depth)
        if getattr(render, "use_motion_blur", False):
            about["shutter"] = round(render.motion_blur_shutter, 3)
        image = render.image_settings
        view = getattr(self.scene, "view_settings", None)
        if getattr(image, "color_management", "FOLLOW_SCENE") == "OVERRIDE":
            view = image.view_settings
        # These files keep the light as it is, without a view.
        if getattr(image, "has_linear_colorspace", False) or image.file_format in LINEAR_FORMATS:
            view = None
        if view is not None:
            # A look is named after its view, such as "AgX - High Contrast".
            look = view.look.removeprefix(f"{view.view_transform} - ")
            about["color"] = view.view_transform if look in ("", "None") else f"{view.view_transform}, {look}"
        cycles = getattr(self.scene, "cycles", None)
        if render.engine != "CYCLES" or cycles is None:
            return about
        about["device"] = self.device(cycles)
        if getattr(cycles, "use_adaptive_sampling", False):
            about["noiseThreshold"] = round(cycles.adaptive_threshold, 4)
        if getattr(cycles, "use_denoising", False):
            names = {"OPENIMAGEDENOISE": "OpenImageDenoise", "OPTIX": "OptiX"}
            about["denoiser"] = names.get(cycles.denoiser, cycles.denoiser)
        return {name: value for name, value in about.items() if value is not None}

    def device(self, cycles):
        """The command line goes before the scene. `None` if the scene asks for a GPU that Blender isn't set up for."""
        asked = [after for word, after in zip(self.arguments, self.arguments[1:]) if word == "--cycles-device"]
        if asked:
            kinds = asked[-1].upper().split("+")
            return "CPU" if kinds == ["CPU"] else "GPU and CPU" if "CPU" in kinds else "GPU"
        if cycles.device == "CPU":
            return "CPU"
        addon = self.bpy.context.preferences.addons.get("cycles")
        kind = addon.preferences.compute_device_type if addon else "NONE"
        return None if kind == "NONE" else "GPU"

    def scaled(self, pixels):
        """Whole numbers only, like Blender. A fraction can come out one pixel short."""
        return pixels * self.scene.render.resolution_percentage // 100

    def files(self):
        """The scene and everything it links to, so Bullpen can notice when one of them changes."""
        linked = self.bpy.utils.blend_paths(absolute=True, packed=False, local=False)
        paths = {os.path.normpath(path) for path in [self.bpy.data.filepath, *linked] if path}
        # Blender comes with files of its own, such as brushes. Those change with Blender, not with the scene.
        own = os.path.normpath(self.bpy.utils.resource_path("LOCAL")) + os.sep
        # It also names a folder for simulation caches next to each scene, even if nothing was ever saved in it.
        caches = {
            os.path.join(os.path.dirname(path), "blendcache_" + os.path.basename(path).removesuffix(".blend"))
            for path in paths if path.endswith(".blend")
        }
        return sorted(
            path for path in paths
            if not path.startswith(own) and (path not in caches or os.path.exists(path))
        )

    def output_nodes(self):
        """The File Output nodes of the scene, also inside groups. They save files of their own with every frame."""
        found, seen = [], set()
        trees = [getattr(self.scene, "compositing_node_group", None) or getattr(self.scene, "node_tree", None)]
        while trees:
            tree = trees.pop()
            if tree is None or tree.name in seen:
                continue
            seen.add(tree.name)
            for node in tree.nodes:
                if node.type == "OUTPUT_FILE" and not node.mute:
                    found.append(node)
                elif node.type == "GROUP":
                    trees.append(node.node_tree)
        return found

    def redirect(self, nodes, into):
        """Sends what File Output nodes save inside the output folder along with the frame, into the same subfolder.

        A node that saves somewhere else keeps its place. Returns what to put back afterwards.
        """
        home = os.path.normpath(os.path.dirname(self.bpy.path.abspath(self.scene.render.filepath)))
        usual = []
        for node in nodes:
            # Blender 5 renamed the property.
            name = "directory" if hasattr(node, "directory") else "base_path"
            path = os.path.normpath(self.bpy.path.abspath(getattr(node, name)))
            if path == home or path.startswith(home.rstrip(os.sep) + os.sep):
                usual.append((node, name, getattr(node, name)))
                setattr(node, name, os.path.normpath(os.path.join(into, os.path.relpath(path, home))))
        return usual

    def render(self, frame, into):
        render = self.scene.render
        nodes = self.redirect(self.output_nodes(), into)
        usual = render.filepath, render.use_overwrite, render.use_placeholder
        # The file keeps the name it would have had. Only its folder is different.
        render.filepath = os.path.join(into, os.path.basename(usual[0]))
        render.use_overwrite = True
        render.use_placeholder = False
        self.frame = frame
        began = self.clock()
        try:
            os.makedirs(into, exist_ok=True)
            result = self.bpy.ops.render.render(animation=True, frame_start=frame, frame_end=frame)
            files = sorted(
                os.path.relpath(os.path.join(folder, name), into)
                for folder, _, names in os.walk(into) for name in names if not name.startswith(".")
            )
            if "FINISHED" not in result:
                self.channel.tell("failed", frame=frame, message="Blender cancelled the frame")
            elif not files:
                self.channel.tell("failed", frame=frame, message="Blender finished the frame but saved no file")
            else:
                with open(os.path.join(into, FINISHED_MARK), "w"):
                    pass
                self.channel.tell("wrote", frame=frame, files=files, seconds=round(self.clock() - began, 3))
        except Exception as error:  # Add-ons can raise anything. The next frame may still work.
            self.channel.tell("failed", frame=frame, message=str(error).strip() or type(error).__name__)
        finally:
            self.frame = None
            render.filepath, render.use_overwrite, render.use_placeholder = usual
            for node, name, path in nodes:
                setattr(node, name, path)

    def on_stats(self, *arguments):
        """Blender calls this many times a second. Two reports a second are plenty."""
        found = next((SAMPLES.search(text) for text in arguments if isinstance(text, str)), None)
        now = self.clock()
        if found is None or self.frame is None or now - self.last_progress < 0.5:
            return
        self.last_progress = now
        self.channel.tell("progress", frame=self.frame, sample=int(found[1]), samples=int(found[2]))


def main():
    import bpy

    # When Bullpen goes away, telling it something must be an error that `Channel` handles, not the end of Blender.
    signal.signal(signal.SIGPIPE, signal.SIG_IGN)
    channel = Channel(os.fdopen(READ_FD, "r", encoding="utf-8"), os.fdopen(WRITE_FD, "w", encoding="utf-8"))
    code = Driver(bpy, channel, arguments=sys.argv).run()
    sys.stdout.flush()
    # Quits without saving, and without waiting for add-ons that keep Blender open.
    os._exit(code)


if __name__ == "__main__":
    main()
