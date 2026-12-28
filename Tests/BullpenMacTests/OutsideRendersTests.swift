import Testing

@testable import BullpenMac

@Suite("Renders started outside Bullpen")
struct OutsideRendersTests {
    private static let blender = "/Applications/Blender.app/Contents/MacOS/Blender"

    private func process(
        _ command: String, executable: String? = nil, pid: Int32 = 10, parent: Int32 = 1, group: Int32 = 10,
        folder: String? = "/work"
    ) -> RunningProcess {
        let arguments = command.split(separator: " ").map(String.init)
        return RunningProcess(
            identity: ProcessIdentity(pid: pid, startedAt: 1), parent: parent, group: group,
            executable: executable ?? arguments[0], arguments: arguments, workingDirectory: folder)
    }

    private func find(_ command: String, executable: String? = nil, heavy: Bool = false) -> OutsideRender? {
        OutsideRenders.find(
            in: ProcessTable([process(command, executable: executable)]), ours: [],
            heavyOnGPU: heavy ? [10] : []
        ).first
    }

    @Test(
        "Blender rendering in the background",
        arguments: [
            ("-b shot.blend -a", "shot.blend"),
            ("--background shot.blend --render-anim", "shot.blend"),
            ("-b /scenes/shot.blend -s 1 -e 9 -f 3", "shot.blend"),
            ("-b --factory-startup -P tools/build.py -- out 1:9", "build.py"),
            ("-b shot.blend --python-expr pass", "shot.blend"),
        ])
    func blenderRenders(options: String, file: String) throws {
        let render = try #require(find("\(Self.blender) \(options)"))
        #expect(render.name == "Blender")
        #expect(render.file == file)
        #expect(render.isGPUJob)
        #expect(render.identity == ProcessIdentity(pid: 10, startedAt: 1))
    }

    @Test(
        "Blender with a window, or with nothing to render, isn't a render",
        arguments: [
            "", "shot.blend", "shot.blend -P setup.py", "-b shot.blend", "-b --version",
            "-b shot.blend -S -a", "-b shot.blend -- -a", "-b -c extension list",
        ])
    func blenderOther(options: String) {
        #expect(find("\(Self.blender) \(options)") == nil)
    }

    @Test("A helper that comes with Blender isn't Blender")
    func blenderHelper() {
        #expect(find("/Applications/Blender.app/Contents/PlugIns/thumbnailer -b a.blend -a") == nil)
    }

    @Test("Cycles on the CPU isn't a GPU job, unless it is measured to be one")
    func blenderDevice() {
        let command = "\(Self.blender) -b shot.blend -a -- --cycles-device"
        #expect(find("\(command) CPU")?.isGPUJob == false)
        #expect(find("\(command) METAL")?.isGPUJob == true)
        #expect(find("\(command) CPU", heavy: true)?.isGPUJob == true)
    }

    @Test(
        "Blender's output folder",
        arguments: [
            ("-b shot.blend -o /out/f_#### -a", "/out"),
            ("-b shot.blend -o /out/ -a", "/out"),
            ("-b shot.blend -o frames/f_ -a", "/work/frames"),
            ("-b /scenes/shot.blend -o //frames/f_ -a", "/scenes/frames"),
            ("-b scenes/shot.blend -o //../f_ -f 1", "/work"),
            // The scene decides.
            ("-b shot.blend -a", nil),
            // Too late to apply.
            ("-b shot.blend -a -o /out/f_", nil),
            // The script decides.
            ("-b shot.blend -o /out/f_ -P own.py", nil),
            ("-b shot.blend -P setup.py -o /out/f_ -a", "/out"),
        ] as [(String, String?)])
    func blenderOutput(options: String, folder: String?) throws {
        #expect(try #require(find("\(Self.blender) \(options)")).outputFolder == folder)
    }

    @Test("A relative output is unknown when the working folder is")
    func unknownFolder() throws {
        let table = ProcessTable([process("blender -b a.blend -o frames/f_ -a", folder: nil)])
        let render = try #require(OutsideRenders.find(in: table, ours: []).first)
        #expect(render.outputFolder == nil)
    }

    @Test(
        "ffmpeg encoding a video",
        arguments: [
            ("-framerate 24 -i f_%04d.png -c:v libx264 out/shot.mp4", "/work/out"),
            ("-i in.mov -c:v prores_videotoolbox -c:a copy /out/shot.mov -y", "/out"),
            ("-f rawvideo -i - shot.mp4", "/work"),
        ])
    func ffmpegEncodes(options: String, folder: String) throws {
        let render = try #require(find("/usr/local/bin/ffmpeg \(options)"))
        #expect(render.name == "ffmpeg")
        #expect(render.file?.hasPrefix("shot.") == true)
        #expect(render.outputFolder == folder)
        #expect(!render.isGPUJob)
        #expect(find("/usr/local/bin/ffmpeg \(options)", heavy: true)?.isGPUJob == true)
    }

    @Test(
        "ffmpeg doing anything else isn't a render",
        arguments: [
            "-version", "-i in.mov", "-i in.mov -c copy out.mp4", "-i in.mov -vn out.wav",
            "-i in.mov -f null out", "-i in.mov -f rawvideo -", "-i in.mov pipe:1",
            "-f avfoundation -i 1 out.mov", "-i rtsp://camera/1 out.mp4", "-i in.mov rtmp://host/live",
            "-f lavfi out.mp4",
        ])
    func ffmpegOther(options: String) {
        #expect(find("/usr/local/bin/ffmpeg \(options)") == nil)
    }

    @Test("Any command-line program counts while it is heavy on the GPU")
    func heavyPrograms() throws {
        let python = "/Library/Frameworks/Python.framework/Resources/Python.app/Contents/MacOS/Python"
        #expect(find("/opt/tool --all") == nil)
        #expect(
            find("/opt/tool --all", heavy: true)
                == OutsideRender(
                    identity: ProcessIdentity(pid: 10, startedAt: 1), name: "tool", isGPUJob: true))
        #expect(find("python3 -u jobs/make.py", executable: python, heavy: true)?.file == "make.py")
    }

    @Test(
        "Apps and parts of macOS aren't renders, however busy the GPU is",
        arguments: [
            "/Applications/Game.app/Contents/MacOS/Game", "/System/Library/CoreServices/WindowServer",
            "/usr/libexec/helper", "/Applications/Blender.app/Contents/MacOS/Blender",
        ])
    func heavyApps(command: String) {
        #expect(find(command, heavy: true) == nil)
    }

    @Test("Bullpen's own renders are left out, with everything they started")
    func ours() {
        let render = "\(Self.blender) -b shot.blend -a"
        let table = ProcessTable([
            process("bullpend", pid: 5, group: 5),
            process(render, pid: 10, parent: 5, group: 10),
            process(render, pid: 11, parent: 10, group: 11),
            process(render, pid: 20, group: 20),
        ])
        #expect(OutsideRenders.find(in: table, ours: [10]).map(\.identity.pid) == [20])
        #expect(OutsideRenders.find(in: table, ours: []).map(\.identity.pid) == [10, 11, 20])
    }
}
