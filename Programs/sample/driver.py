#!/usr/bin/env python3
"""A small render program and its driver in one, to try plug-ins and to start your own from.

Bullpen runs this in place of a program called `sampler`, followed by the whole command of the job:

    ./driver.py sampler scene.json

The scene is a JSON file such as `scene.json` beside this script. Every frame is a small PNG file with a ball that
moves from left to right. `docs/plugins.md` in Bullpen's repository describes the messages.
"""

import json
import math
import os
import signal
import struct
import sys
import time
import zlib

READ_FD = 3
WRITE_FD = 4
FINISHED_MARK = ".finished"
VERSION = "1.0"


class Channel:
    """Lines of JSON in both directions, apart from what the program prints."""

    def __init__(self, reader, writer):
        self.reader = reader
        self.writer = writer

    def tell(self, event, **values):
        try:
            self.writer.write(json.dumps({"event": event, **values}) + "\n")
            self.writer.flush()
        except (BrokenPipeError, ValueError):
            pass  # Bullpen is gone. The current frame still finishes.

    def asks(self):
        """Ends when Bullpen goes away."""
        for line in self.reader:
            if line.strip():
                yield json.loads(line)


class Scene:
    def __init__(self, path):
        self.path = os.path.abspath(path)
        with open(self.path, encoding="utf-8") as file:
            values = json.load(file)
        self.width = int(values.get("width", 160))
        self.height = int(values.get("height", 90))
        self.first = int(values.get("first", 1))
        self.last = int(values.get("last", 24))
        self.fps = float(values.get("fps", 24))
        self.samples = max(1, int(values.get("samples", 8)))
        self.seconds = float(values.get("seconds", 0))  # How long a frame takes at least.
        self.folder = os.path.join(os.path.dirname(self.path), values.get("folder", "frames"))
        if self.width < 1 or self.height < 1:
            raise ValueError("The picture needs a width and a height of at least 1")

    def describe(self):
        return {
            "program": f"Sampler {VERSION}",
            "first": self.first, "last": self.last, "step": 1,
            "width": self.width, "height": self.height, "sizeOfEveryFile": True,
            "format": "PNG", "bitDepth": 8, "fps": self.fps, "samples": self.samples, "device": "CPU",
            "folder": self.folder,
            "files": [self.path],
        }

    def picture(self, frame):
        """The pixels of a frame, row by row, with a ball on a dark ground."""
        part = (frame - self.first) / max(1, self.last - self.first)
        radius = self.height / 5
        left, top = part * self.width, self.height * (0.75 - 0.5 * abs(math.sin(part * math.pi * 3)))
        rows = []
        for y in range(self.height):
            row = bytearray()
            for x in range(self.width):
                if math.hypot(x - left, y - top) < radius:
                    row += bytes((240, 238, 230))
                else:
                    row += bytes((18, 40 + 60 * y // self.height, 32))
            rows.append(bytes(row))
        return rows


def save_png(path, width, rows):
    def chunk(kind, data):
        return struct.pack(">I", len(data)) + kind + data + struct.pack(">I", zlib.crc32(kind + data))

    header = struct.pack(">IIBBBBB", width, len(rows), 8, 2, 0, 0, 0)
    pixels = zlib.compress(b"".join(b"\0" + row for row in rows))
    with open(path, "wb") as file:
        file.write(b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", header) + chunk(b"IDAT", pixels) + chunk(b"IEND", b""))


def render(scene, channel, frame, into):
    began = time.monotonic()
    try:
        os.makedirs(into, exist_ok=True)
        rows = scene.picture(frame)
        for sample in range(1, scene.samples + 1):
            time.sleep(scene.seconds / scene.samples)
            channel.tell("progress", frame=frame, sample=sample, samples=scene.samples)
        name = f"{frame:04d}.png"
        save_png(os.path.join(into, name), scene.width, rows)
        # Last, because it says that every file of the frame is whole.
        with open(os.path.join(into, FINISHED_MARK), "w"):
            pass
        channel.tell("wrote", frame=frame, files=[name], seconds=round(time.monotonic() - began, 3))
    except Exception as error:  # The next frame may still work.
        channel.tell("failed", frame=frame, message=str(error) or type(error).__name__)


def run(command, channel):
    """`command` is what the person typed, such as `["sampler", "scene.json"]`."""
    if len(command) != 2:
        channel.tell("failed", message="Name one scene file, such as: sampler scene.json")
        return 1
    try:
        scene = Scene(command[1])
    except (OSError, ValueError, TypeError, AttributeError) as error:
        channel.tell("failed", message=f"{command[1]} can't be opened as a scene: {error}")
        return 1
    print(f"Loaded {scene.path}", flush=True)  # Goes to the log of the job.
    channel.tell("ready", **scene.describe())
    for ask in channel.asks():
        if ask["do"] == "quit":
            break
        if ask["do"] == "render":
            render(scene, channel, ask["frame"], ask["into"])
    return 0


def main():
    # When Bullpen goes away, telling it something must be an error that `Channel` handles, not the end of the program.
    signal.signal(signal.SIGPIPE, signal.SIG_IGN)
    try:
        channel = Channel(os.fdopen(READ_FD, "r", encoding="utf-8"), os.fdopen(WRITE_FD, "w", encoding="utf-8"))
    except OSError:
        sys.exit("Bullpen starts this driver. To add it:  bullpen plugins add <this folder>")
    code = run(sys.argv[1:], channel)
    sys.stdout.flush()
    # Without closing the channel first, which would be an error if Bullpen is gone.
    os._exit(code)


if __name__ == "__main__":
    main()
