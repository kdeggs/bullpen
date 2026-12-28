# Bullpen

**A render queue for Apple silicon Macs.**

You're 80 frames into an animation when someone needs a still for review. Bullpen will render the still between two frames, then pick the animation back up with every finished frame intact.

One queue for everything that renders on your Mac, whether it comes from the app, Terminal, a script or an AI agent.

> [!NOTE]
> **Early development.** There is nothing to install yet. Everything below describes the planned first release.

## What it will do

**Run the queue**
- Take Blender scenes, ffmpeg commands and any other renderer that runs from a command.
- Run jobs together when the GPU and memory allow it, and hold them back when they don't.
- Fit quick jobs in between the frames of a long render.
- Say why a job is waiting, and when it should finish.

**Survive the night**
- Pick up at the next frame after a crash, a restart or a full disk.
- Retry failed frames, and keep finished ones.
- Render a few test frames first, and wait for your approval before the rest.

**Check the result**
- Flag unreadable, empty and unusually slow frames, and sudden jumps between frames.
- Compare versions, browse a contact sheet, and re-render only the frames you mark.
- Export H.264, HEVC or ProRes with audio.

## Use as much of it as you want

Each command will work on its own. If you already have a render script, put `bullpen turn --` in front of it and change nothing else.

| To | Run |
| --- | --- |
| Wait until the Mac has room, then run your script | `bullpen turn -- ./render.sh` |
| Run a command with a log, retries and resume | `bullpen run -- <command>` |
| Add a job to the queue | `bullpen add -- <command>` |
| Follow a render that's already running | `bullpen watch <folder>` |
| Check a folder of frames | `bullpen check <folder>` |

## Scripts and AI agents

Agents that render on the same Mac share the queue with you, so two of them can't start on the GPU at once and take each other down. Bullpen will ship a skill for Claude Code and Codex, and `bullpen guide` for everything else. See [how agents fit in](docs/agents.md).

## Build from source

You need an Apple silicon Mac with macOS 26 or newer, and Xcode 27. This builds what exists so far and runs the tests. It doesn't install anything.

```bash
git clone https://github.com/kdeggs/bullpen.git
cd bullpen
make check
```

The [architecture](docs/architecture.md) and the [design decisions](docs/decisions/README.md) explain how it fits together.

## Contributing

Bug reports, ideas and pull requests are welcome. Start with [CONTRIBUTING.md](CONTRIBUTING.md).

## License

[MIT](LICENSE)
