<div align="center">

<img src="docs/images/logo.svg" alt="" width="112">

# Bullpen

**A render queue for Apple silicon Macs.**

[Install](#install) · [Start rendering](#start-rendering) · [Features](#features) · [Commands](#commands) · [AI agents](#scripts-and-ai-agents) · [Contributing](#contributing)

[![License: MIT](https://img.shields.io/badge/license-MIT-1d7a4c)](LICENSE) ![macOS 26 or newer](https://img.shields.io/badge/macOS-26%2B-0f2a20) ![Apple silicon](https://img.shields.io/badge/Apple%20silicon-0f2a20)

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/images/live-dark.png">
  <img src="docs/images/live-light.png" alt="Bullpen renders frame 97 of 240 of a Blender animation, with about 2 hours 53 minutes left. A still comes next, after this frame, and two more jobs wait for approval or for memory." width="900">
</picture>

</div>

You're 96 frames into an animation when someone needs a still for review. Bullpen can finish the current frame, render the still, then resume the animation. All 96 finished frames stay in place.

Bullpen runs Blender, ffmpeg and any other renderer that works from the command line. The Mac app, Terminal, your scripts and AI agents share one queue. Jobs in the queue keep running when you close the window.

## Install

You need an Apple silicon Mac with macOS 26 or newer. For Blender scenes, Blender 4.5 or newer.

1. Download the [newest release](https://github.com/kdeggs/bullpen/releases/latest) and open the zip file.
2. Move **Bullpen** to your Applications folder and open it.
3. Choose **Install service**. The service runs your jobs in the background, also when the app is closed. It starts whenever you log in.
4. For Terminal, scripts and AI agents, turn on the **bullpen command**, right there or later in Settings.

Bullpen can check for updates once a day if you turn that on. You choose when to install one. Renders pause after the current frame and resume after the update.

<details>
<summary><b>Build it from source</b></summary>

You also need Xcode 27.

```bash
git clone https://github.com/kdeggs/bullpen.git
cd bullpen
make install
```

This installs the `bullpen` command in `~/.local/bin` and the Mac app in `~/Applications`, for your account only. If it tells you to add `~/.local/bin` to your `PATH`, do that and open a new Terminal window.

Then install the background service. It starts now, and whenever you log in:

```bash
bullpen service install
```

To update, run `git pull && make install` in the same folder, then `bullpen service install` again.

</details>

## Start rendering

Open Bullpen and choose **New render**.

Or queue a Blender animation from Terminal. Go to the folder with your scene, and use its name in place of `opening.blend`. The scene has to save an image sequence, not a video, and simulations should be baked. The frames go to the output folder that is set in the scene:

```bash
bullpen add -- blender -b opening.blend -a
bullpen status
```

Already have a render script? Put `bullpen turn --` in front of it. Bullpen waits until the Mac has room, then runs your script unchanged, in this terminal. Keep the terminal open until it ends:

```bash
bullpen turn -- ./render.sh
```

The first time a job needs a folder such as Documents, macOS asks whether Bullpen may open it.

Bullpen can pause between frames, resume, and retry single frames when it knows how to render one frame at a time. For Blender it does. For another renderer, give the frame range and the command for one frame:

```bash
bullpen add --frames 1-240 --to frames -- ./render.sh --frame {frame} --out {into}
```

Bullpen replaces `{frame}` with the frame number, and `{into}` with the folder where your script saves that frame. If the scene takes long to load, a [plug-in](docs/plugins.md) can keep it open between frames.

## Features

### Share one Mac

- **One render at a time on the GPU,** or two if you raise the limit. Jobs wait while memory is short, and every waiting job says why.
- **Quick jobs.** A job estimated at five minutes or less can run between two frames of a longer render. You can change that limit, and how many minutes of each hour quick jobs get.
- **Renders outside Bullpen.** Bullpen leaves other renders alone. When it sees one, it waits for room before it starts more work. It can't see a render that you start in Blender's own window.
- **You decide how the Mac is shared:** what happens while you use it, hours for long renders, and when to stop on battery.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/images/new-dark.png">
  <img src="docs/images/new-light.png" alt="A new Blender animation, fifth in the queue preview. Frames 1, 120 and 240 render first, for approval. The same job stands there as a Terminal command to copy." width="900">
</picture>

### Keep every finished frame

- **Frame by frame.** Bullpen checks each frame before it moves it into the output folder, and reads PNG, JPEG, TIFF and OpenEXR files in full. Files that are there already stay, and hold up only the frames with the same names. Bullpen asks about those at the end, and keeps the previous versions if you replace them. After a crash or a restart, the job resumes with the frames that are missing.
- **Retries.** You choose how often a failed frame is tried again. If it still fails, it is set aside, so the rest can finish. If three frames in a row fail every time, the job ends.
- **Test frames first.** A job can render a few frames and wait for your approval.
- **A history of every job,** by day, with filters. Look up an old render, its log and its frames.

### Look at the frames

- **Frame checks.** Bullpen flags damaged files, wrong sizes, transparent or solid frames, sudden jumps and unusually slow frames. `bullpen check <folder>` checks any numbered image sequence, also one that was rendered without Bullpen, and names missing frames.
- **Re-render only what needs it.** Mark frames and re-render just those. The previous versions are kept.
- **Review and export.** Look through frames or a contact sheet, compare two versions with a wipe, play a sequence with audio, and export H.264, HEVC or ProRes 422 HQ.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/images/sheet-dark.png">
  <img src="docs/images/sheet-light.png" alt="A contact sheet of 96 finished frames with their render times. Two frames are marked for re-render, and frame 84 is flagged as slow." width="900">
</picture>

### Know when it needs you

The menu bar shows what is rendering, when it should finish and what comes next. Notifications tell you when a job is completed, fails or needs your approval. You can answer requests in both.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/images/menu-dark.png">
  <img src="docs/images/menu-light.png" alt="The menu bar panel shows the running render and the next job. A request from Codex to change the order can be answered here, and three test frames wait for review." width="300">
</picture>

## Commands

| Command | What it does |
| --- | --- |
| `bullpen add -- <command>` | Add a job to the queue |
| `bullpen run -- <command>` | Add a job, and follow its progress and log |
| `bullpen turn -- ./render.sh` | Run your own script in this terminal, once the Mac has room |
| `bullpen status` | Show the queue |
| `bullpen show <job>` | Show one job: its command, output, log and progress |
| `bullpen wait <job> --timeout 9m` | Wait until a job ends or needs attention, for use in scripts |
| `bullpen watch <folder>` | Follow a render that is already running |
| `bullpen export <folder> --fps 24 --format h264:1080p` | Export a video from an image sequence |
| `bullpen mac` | Show GPU, CPU, memory, temperature and power |
| `bullpen settings` | Show the limits. `bullpen settings memory-free 4GB` changes one |
| `bullpen update` | Check for a new version |

`bullpen --help` lists all commands, and `bullpen <command> --help` lists the options of one. Most commands take `--json`.

## Scripts and AI agents

Jobs from agents share your queue and its limits. When an agent wants to stop somebody else's job or move ahead of it, it has to ask. You decide in the app, its menu bar panel or the notification.

Any agent can read how to use Bullpen with `bullpen guide`. To install the same text as a [skill](skills/bullpen/SKILL.md) for Claude Code or Codex, run the line for your agent:

```bash
bullpen agents on claude-code
bullpen agents on codex
```

For one project only, put this in its `AGENTS.md` or `CLAUDE.md` instead: *Before you render anything, run `bullpen guide` and follow it.* See [how agents fit in](docs/agents.md).

## How it fits together

The app and the command talk to the same background service through a [documented interface](docs/protocol.md). See the [architecture](docs/architecture.md), the [design decisions](docs/decisions/README.md) and the [specification](docs/spec.md).

## Uninstall

Run `bullpen uninstall`. Without the command, run `/Applications/Bullpen.app/Contents/Helpers/bullpen uninstall`. It removes the service, the command, the app, the queue with its history, the plug-ins, and the settings. Rendered frames stay. While jobs haven't ended, it stops and says how to cancel them.

## Contributing

Bug reports, ideas and pull requests are welcome. Start with [CONTRIBUTING.md](CONTRIBUTING.md). Found a security problem? [SECURITY.md](SECURITY.md) says how to report it in private.

## License

[MIT](LICENSE)
