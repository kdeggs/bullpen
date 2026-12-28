# Bullpen

**A render queue for Apple silicon Macs.**

You're 80 frames into an animation when someone needs a still for review. Bullpen is being built to render that still between two frames, then pick the animation back up with every finished frame intact.

It will be one queue for the renders you start in the app, in Terminal, from a script or through an AI agent.

> [!NOTE]
> **Early development.** There is nothing to install yet. The features and commands below are planned for the first release.

## What it will do

**Run the queue**
- Take Blender scenes, ffmpeg commands and other renderers that run from a command.
- Run one GPU job at a time, or more if you raise the limit, and hold jobs back when memory is short.
- Fit quick jobs, five minutes or less by default, between the frames of a long render. Put anything longer first yourself.
- Say why a job is waiting, and estimate when it will finish.

**Recover**
- Retry a frame that fails, and keep the ones that are finished.
- Resume where a render left off after a crash or a restart, once you've logged in again.
- Pause when the disk is nearly full, instead of failing.

**Check and export**
- Flag unreadable, empty and unusually slow frames, and sudden jumps between frames.
- Compare versions, browse a contact sheet, and re-render only the frames you mark.
- Render a few test frames first and wait for your approval, if you ask for it.
- Export H.264, HEVC or ProRes with audio.

Rendering between frames, resuming and re-rendering need an image sequence and a way to render a single frame. Blender jobs have both, as long as they save images and not a movie file. For other renderers, you give Bullpen the command for one frame.

## Use one command or all of them

| To | Run |
| --- | --- |
| Queue a render, with everything above | `bullpen add -- <command>` |
| Run a command now, or as soon as the Mac has room, with a log and retries | `bullpen run -- <command>` |
| Keep your own script, and only wait until the Mac has room | `bullpen turn -- ./render.sh` |
| Follow a render that's already running | `bullpen watch <folder>` |
| Check a folder of frames | `bullpen check <folder>` |

Renders started without Bullpen are left alone. It sees that they're using the Mac, and holds its own jobs until there is room.

## Scripts and AI agents

Agents that use Bullpen wait in the same queue as you, so their renders don't all start at once. Using it is their choice, or yours. Bullpen will come with a skill for Claude Code and Codex, and `bullpen guide` for everything else. See [how agents fit in](docs/agents.md).

## Build from source

You need an Apple silicon Mac with macOS 26 or newer, and Xcode 27. This builds what exists so far and runs the tests. It doesn't install anything.

```bash
git clone https://github.com/kdeggs/bullpen.git
cd bullpen
make check
```

The app and the command talk to one background service through a [documented interface](docs/protocol.md). The [specification](docs/spec.md) says what the first release has to do. The [architecture](docs/architecture.md) and the [design decisions](docs/decisions/README.md) explain how it fits together.

## Contributing

Bug reports, ideas and pull requests are welcome. Start with [CONTRIBUTING.md](CONTRIBUTING.md).

## License

[MIT](LICENSE)
