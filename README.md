# Bullpen

**A render queue for Apple silicon Macs.**

You're 80 frames into an animation when someone needs a still for review. Bullpen renders that still between two frames, then picks the animation back up with every finished frame intact.

It is one queue for the renders you start in Terminal, from a script or through an AI agent. The `bullpen` command does everything, and a Mac app shows it.

> [!NOTE]
> **Early development.** The background service, the `bullpen` command and the first screens of the Mac app work from source. There is no download and no release yet, and anything may still change.

## Start in two minutes

You need an Apple silicon Mac with macOS 26 or newer, and Xcode 27.

```bash
git clone https://github.com/kdeggs/bullpen.git
cd bullpen
make install
```

That puts the command in `~/.local/bin` and the Mac app in `~/Applications`, for your account only. If that folder isn't in your `PATH`, it says how to add it. Then start the service, which waits in the background and starts again when you log in:

```bash
bullpen service install
```

Already have a render script? Put one command in front of it, and nothing else changes. It waits until the Mac has room, then runs right there in your window:

```bash
bullpen turn -- ./render.sh
```

Or hand the render over, and close the window if you like:

```bash
bullpen add -- blender -b opening.blend -a
bullpen status
```

To see the queue, the newest frame and this Mac in a window, open the app. It shows what the service does, and closing it stops nothing:

```bash
open ~/Applications/Bullpen.app
```

The first time a job needs a folder such as Documents, macOS asks whether Bullpen may open it.

To take it off again, run `bullpen uninstall`. It removes the service, the command, the app, the queue with its history, the plug-ins, and the settings. Rendered frames stay.

## What works today

- **One render at a time on the GPU,** or more if you raise the limit. Jobs wait while memory is short, and every waiting job says why.
- **Quick jobs go in between.** A job of five minutes or less runs between two frames of a long render.
- **Frames are safe.** Each one is read back in full before it counts, and nothing is overwritten unless you ask. After a crash or a restart, a render goes on where it left off.
- **Failed frames are tried again,** then set aside so the rest can finish.
- **Your other renders are left alone.** Bullpen sees renders that were started without it, and holds its own jobs until there is room.
- **Checked frames.** Every finished frame is read back and looked at: damaged, empty, wrong size, a sudden jump, unusually slow. `bullpen check <folder>` does the same for frames that anything else rendered.
- **Render only what needs it.** Mark frames and render just those again. No other frame changes.
- **Test frames first.** A job can render a few frames and wait for your approval.
- **A Mac app** with the queue, the newest frame, frame times and the time left, what uses this Mac and what could run now, settings, and a form for new renders that shows where they would stand and the same job as a command. A menu bar item and notifications tell you when something needs you.
- **You decide how the Mac is shared:** what happens while you use it, hours for long renders, and when to stop on battery.

Going between frames, resuming and retrying need an image sequence and a way to render a single frame. Blender jobs have both, as long as they save images and not a movie file. For any other renderer, write the command for one frame:

```bash
bullpen add --frames 1-240 --to frames -- ./render.sh --frame {frame} --out {into}
```

For a program that takes long to load a scene, a [plug-in](docs/plugins.md) keeps it open and renders the same way.

Planned for the first release: comparing frames, playing them, and exporting video.

## Use one command or all of them

| To | Run |
| --- | --- |
| Only wait until the Mac has room, then run your own script | `bullpen turn -- ./render.sh` |
| Run a command with a log, retries and resume, and follow it | `bullpen run -- <command>` |
| Put a job in the queue | `bullpen add -- <command>` |
| Follow a render that's already running | `bullpen watch <folder>` |
| See the queue, or one job | `bullpen status`, `bullpen show <job>` |
| Wait for a job in a script | `bullpen wait <job> --timeout 9m` |
| Make a video from finished frames | `bullpen export <folder> --fps 24 --format h264:1080p` |
| See how the Mac is doing | `bullpen mac` |
| Change how the Mac is shared | `bullpen settings` |
| Look for a new version | `bullpen update` |

`bullpen --help` lists them all. Add `--json` to anything that reports something.

## Scripts and AI agents

Agents wait in the same queue as you, so their renders don't all start at once. Using Bullpen is their choice, or yours. `bullpen guide` tells any agent how, and the same text is a [skill](skills/bullpen/SKILL.md) for Claude Code and Codex:

```bash
bullpen agents on claude-code
bullpen agents on codex
```

To have it used in one project only, write this in its `AGENTS.md` or `CLAUDE.md` instead: *Before you render anything, run `bullpen guide` and follow it.* See [how agents fit in](docs/agents.md).

## How it fits together

The command talks to one background service through a [documented interface](docs/protocol.md), and so does the app. The [specification](docs/spec.md) says what the first release has to do. The [architecture](docs/architecture.md) and the [design decisions](docs/decisions/README.md) explain the rest.

## Contributing

Bug reports, ideas and pull requests are welcome. Start with [CONTRIBUTING.md](CONTRIBUTING.md).

## License

[MIT](LICENSE)
