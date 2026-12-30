# Bullpen

**A render queue for Apple silicon Macs.**

You're 80 frames into an animation when someone needs a still for review. Bullpen can render the still between two frames, then resume the animation. All 80 finished frames stay in place.

The Mac app, Terminal, your scripts and AI agents share one render queue. A background service runs the jobs.

> [!NOTE]
> **Available from source.** The Mac app, the command and the background service work. There is no release to download yet, and features and commands may still change.

## Build and install Bullpen

You need an Apple silicon Mac with macOS 26 or newer, and Xcode 27.

```bash
git clone https://github.com/kdeggs/bullpen.git
cd bullpen
make install
```

That installs the command in `~/.local/bin` and the Mac app in `~/Applications`, for your account only. If `~/.local/bin` isn't in your `PATH`, it says how to add it. Then start the service, which waits in the background and starts again when you log in:

```bash
bullpen service install
```

Already have a render script? Put `bullpen turn --` in front of it. It waits until the Mac has room, then runs the script in your terminal, unchanged:

```bash
bullpen turn -- ./render.sh
```

Or add the render to the queue. The service runs it, so you can close the window:

```bash
bullpen add -- blender -b opening.blend -a
bullpen status
```

The Mac app shows the queue, the frames, and what uses this Mac. Jobs in the queue keep running when you quit it:

```bash
open ~/Applications/Bullpen.app
```

The first time a job needs a folder such as Documents, macOS asks whether Bullpen may open it.

To take it off again, run `bullpen uninstall`. It removes the service, the command, the app, the queue with its history, the plug-ins, and the settings. Rendered frames stay.

## What works today

- **One render at a time on the GPU,** or more if you raise the limit. Jobs wait while memory is short, and every waiting job says why.
- **Quick jobs.** A job that is estimated at five minutes or less can run between two frames of a longer render. You can change that limit, and how much of each hour quick jobs may use.
- **Finished frames.** Bullpen checks each frame before it moves it into the output folder. PNG, JPEG, TIFF and OpenEXR files are read in full. Existing files are kept unless you allow replacing them. After a crash or a restart, a job that renders frame by frame resumes where it stopped.
- **Retries.** A frame that fails is tried again, as often as you set. Then it is set aside, so the rest can finish. If three frames in a row fail on every retry, the job ends.
- **Renders outside Bullpen.** It never touches renders that were started without it. It takes them into account, and holds its own jobs until there is room.
- **Frame checks.** Bullpen flags damaged files, wrong sizes, transparent or solid frames, sudden jumps and unusually slow frames. `bullpen check <folder>` does the same for any image sequence.
- **Re-render only what needs it.** Mark frames and re-render just those. The previous versions are kept.
- **A history of every job,** by day, with filters. Look up an old render, its log and its frames.
- **Test frames first.** A job can render a few frames and wait for your approval.
- **Review and export.** Look through frames or a contact sheet, compare two versions with a wipe, play a sequence with sound, and export H.264, HEVC or ProRes 422 HQ.
- **A Mac app** for all of this. It shows a new job's place in the queue before you add it, and the same job as a command. The menu bar and notifications tell you when something needs you.
- **You decide how the Mac is shared:** what happens while you use it, hours for long renders, and when to stop on battery.

To pause between frames, resume, or retry a single frame, Bullpen needs an image sequence and a way to render one frame at a time. Blender jobs have both, as long as the output is images and not a movie file. For other renderers, give the command for one frame:

```bash
bullpen add --frames 1-240 --to frames -- ./render.sh --frame {frame} --out {into}
```

If loading the scene takes long, a [plug-in](docs/plugins.md) can keep it open between frames.

## Use one command or all of them

| To | Run |
| --- | --- |
| Only wait until the Mac has room, then run your own script | `bullpen turn -- ./render.sh` |
| Queue a command and follow its progress and log | `bullpen run -- <command>` |
| Put a job in the queue | `bullpen add -- <command>` |
| Follow a render that's already running | `bullpen watch <folder>` |
| See the queue, or one job | `bullpen status`, `bullpen show <job>` |
| Wait for a job in a script | `bullpen wait <job> --timeout 9m` |
| Export a video from an image sequence | `bullpen export <folder> --fps 24 --format h264:1080p` |
| See how the Mac is doing | `bullpen mac` |
| Change how the Mac is shared | `bullpen settings` |
| Check for updates | `bullpen update` |

`bullpen --help` lists all commands, and `bullpen <command> --help` the options of one. Most take `--json`.

## Scripts and AI agents

Jobs from agents share your queue and its limits. You can ask an agent to use Bullpen, or leave it the choice. `bullpen guide` tells any agent how, and the same text is a [skill](skills/bullpen/SKILL.md) for Claude Code and Codex:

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
