import BullpenCore
import Testing

@testable import BullpenPrograms

@Suite("Blender commands")
struct BlenderCommandTests {
    private func driven(_ command: String) throws -> String {
        try BlenderCommand(command.split(separator: " ").map(String.init)).driven(by: "driver.py")
            .joined(separator: " ")
    }

    @Test(
        "The driver takes the place of -a and -f, and everything else stays in order",
        arguments: [
            ("blender -b shot.blend -a", "blender -b shot.blend -P driver.py"),
            ("blender -b shot.blend -s 10 -e 20 -a", "blender -b shot.blend -s 10 -e 20 -P driver.py"),
            (
                "blender -b shot.blend -o /out/f_ -F PNG -f 1",
                "blender -b shot.blend -o /out/f_ -F PNG -P driver.py"
            ),
            (
                "blender -b shot.blend -P setup.py -a -- --night",
                "blender -b shot.blend -P setup.py -P driver.py -- --night"
            ),
            ("blender -b shot.blend -f 1 -f 5", "blender -b shot.blend -P driver.py"),
            // Without -b, Blender would open a window.
            ("blender shot.blend -a", "blender -b shot.blend -P driver.py"),
        ])
    func placesTheDriver(command: String, expected: String) throws {
        #expect(try driven(command) == expected)
    }

    @Test("Only an option renders, not a value or a script's own argument that looks like one")
    func looksLikeAnOption() throws {
        #expect(throws: BlenderCommand.Problem.noFramesAsked) {
            try driven("blender -b shot.blend -P own.py -- -a")
        }
        #expect(throws: BlenderCommand.Problem.noFramesAsked) { try driven("blender -b shot.blend -o -a") }
    }

    @Test("Frames after -f are read, and -a leaves them to the scene")
    func frames() throws {
        #expect(
            try BlenderCommand(["blender", "-b", "a.blend", "-f", "1,5..8"]).frames
                == FrameSet(parsing: "1,5-8"))
        #expect(try BlenderCommand(["blender", "-b", "a.blend", "-a"]).frames == nil)
        #expect(
            try BlenderCommand(["blender", "a.blend", "-f", "1", "-f", "5"]).frames
                == FrameSet(parsing: "1,5"))
    }

    @Test("Knows whether the command says where its frames go")
    func output() throws {
        #expect(try BlenderCommand(["blender", "-b", "a.blend", "-o", "/out/####", "-a"]).namesOutput)
        #expect(
            try BlenderCommand(["blender", "-b", "a.blend", "--render-output", "//x", "-f", "1"]).namesOutput)
        #expect(try !BlenderCommand(["blender", "-b", "a.blend", "-a", "-o", "/out/####"]).namesOutput)
        #expect(try !BlenderCommand(["blender", "-b", "a.blend", "-P", "-o", "-a"]).namesOutput)
    }

    @Test("Says what is wrong with a command it can't split")
    func problems() {
        #expect(throws: BlenderCommand.Problem.relativeFrame("+2")) { try driven("blender -b a.blend -f +2") }
        #expect(throws: BlenderCommand.Problem.badFrames("one")) { try driven("blender -b a.blend -f one") }
        #expect(throws: BlenderCommand.Problem.missingValue("-f")) { try driven("blender -b a.blend -f") }
    }

    @Test("Knows Blender by its name")
    func isBlender() {
        #expect(BlenderCommand.isBlender(["/Applications/Blender.app/Contents/MacOS/Blender", "-b"]))
        #expect(BlenderCommand.isBlender(["blender-5.2"]))
        #expect(!BlenderCommand.isBlender(["./blenderize.sh"]))
        #expect(!BlenderCommand.isBlender([]))
    }
}
