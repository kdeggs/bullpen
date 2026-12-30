"""Runs the sample the way Bullpen does: `python3 -m unittest discover Programs/sample`."""

import json
import os
import struct
import subprocess
import sys
import tempfile
import unittest

DRIVER = os.path.join(os.path.dirname(os.path.abspath(__file__)), "driver.py")


class DriverTests(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.folder = os.path.realpath(folder.name)
        self.scene = self.save({"width": 8, "height": 6, "first": 3, "last": 5, "samples": 2, "folder": "out"})

    def save(self, scene):
        path = os.path.join(self.folder, "scene.json")
        with open(path, "w") as file:
            json.dump(scene, file)
        return path

    def start(self, *command):
        """Descriptors 3 and 4, as `docs/plugins.md` describes them."""
        its_reading, writing = os.pipe()
        reading, its_writing = os.pipe()
        # Out of the way of 3 and 4, which the shell sets up for the driver.
        shell = f'exec "$@" 3<&{its_reading} 4>&{its_writing}'
        program = subprocess.Popen(
            ["/bin/bash", "-c", shell, "bash", sys.executable, "-B", DRIVER, *command],
            pass_fds=(its_reading, its_writing), stdout=subprocess.DEVNULL)
        os.close(its_reading)
        os.close(its_writing)
        asks, events = os.fdopen(writing, "w"), os.fdopen(reading, "r")
        self.addCleanup(program.wait)
        self.addCleanup(events.close)
        return program, asks, events

    def ask(self, asks, **values):
        asks.write(json.dumps(values) + "\n")
        asks.flush()

    def test_a_scene_says_what_it_renders_and_each_frame_reports_its_progress(self):
        program, asks, events = self.start("sampler", self.scene)
        ready = json.loads(events.readline())
        self.assertEqual((ready["event"], ready["first"], ready["last"]), ("ready", 3, 5))
        self.assertEqual((ready["files"], ready["folder"]), ([self.scene], os.path.join(self.folder, "out")))
        into = os.path.join(self.folder, "staging")
        self.ask(asks, do="render", frame=4, into=into)
        told = [json.loads(events.readline()) for _ in range(3)]
        self.assertEqual([one["event"] for one in told], ["progress", "progress", "wrote"])
        self.assertEqual((told[1]["sample"], told[1]["samples"], told[2]["files"]), (2, 2, ["0004.png"]))
        self.assertEqual(sorted(os.listdir(into)), [".finished", "0004.png"])
        with open(os.path.join(into, "0004.png"), "rb") as file:
            self.assertEqual(struct.unpack(">II", file.read()[16:24]), (8, 6))
        self.ask(asks, do="quit")
        asks.close()
        self.assertEqual(program.wait(10), 0)

    def test_a_frame_that_cannot_be_saved_leaves_the_program_ready_for_the_next(self):
        _, asks, events = self.start("sampler", self.scene)
        events.readline()
        self.ask(asks, do="render", frame=3, into=os.path.join(self.scene, "no-folder"))
        failed = json.loads(events.readline())
        self.assertEqual((failed["event"], failed["frame"]), ("failed", 3))
        self.ask(asks, do="render", frame=4, into=os.path.join(self.folder, "staging"))
        self.assertEqual(json.loads(events.readline())["event"], "progress")
        asks.close()

    def test_a_scene_that_cannot_load_is_refused_with_a_reason(self):
        for command in (["sampler"], ["sampler", "/no/scene.json"], ["sampler", self.save([])]):
            program, asks, events = self.start(*command)
            told = json.loads(events.readline())
            self.assertEqual(told["event"], "failed")
            self.assertTrue(told["message"])
            self.assertEqual(program.wait(10), 1)
            asks.close()

    def test_without_bullpen_the_frame_still_finishes_and_then_the_program_quits(self):
        scene = self.save({"width": 8, "height": 6, "samples": 4, "seconds": 0.4})
        program, asks, events = self.start("sampler", scene)
        events.readline()
        into = os.path.join(self.folder, "staging")
        self.ask(asks, do="render", frame=1, into=into)
        events.readline()
        asks.close()
        events.close()
        self.assertEqual(program.wait(10), 0)
        self.assertEqual(sorted(os.listdir(into)), [".finished", "0001.png"])


if __name__ == "__main__":
    unittest.main()
