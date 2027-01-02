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

You're 96 frames into an animation when someone needs a still for review. Bullpen finishes the current frame, renders the still, and then picks the animation up where it left off, with all 96 finished frames still in place.

It works with Blender, ffmpeg and any other renderer you can run from the command line. The Mac app, Terminal, your scripts and your AI agents share one queue, and its jobs keep running after you close the app.

## Install

You need a Mac with Apple silicon and macOS 26 or newer. For Blender scenes, you also need Blender 4.5 or newer.

1. Download the [newest release](https://github.com/kdeggs/bullpen/releases/latest) and open the zip file.
2. Move **Bullpen** to your Applications folder and open it.
3. Click **Install service**. This sets up the background service that runs your jobs, so they keep going even when the app is closed. It starts automatically when you log in.
4. To use Bullpen from Terminal, in scripts or with AI agents, turn on the **bullpen command**. The app offers it on the first screen, and it's also in Settings.

Bullpen can check GitHub for updates once a day, but nothing is installed until you say so. Renders pause after the current frame and resume after the update.

<details>
<summary><b>Build it from source</b></summary>

You also need Xcode 27.

```bash
git clone https://github.com/kdeggs/bullpen.git
cd bullpen
make install
```

This puts the `bullpen` command in `~/.local/bin` and the Mac app in `~/Applications`, just for your account. If it tells you that `~/.local/bin` isn't in your `PATH` yet, add it and open a new Terminal window.

Then install the background service, which starts right away and again every time you log in:

```bash
bullpen service install
```

To update later, run `git pull && make install` in the same folder, followed by `bullpen service install`.

</details>

## Start rendering

Open Bullpen and click **New render**.

You can also add a Blender animation from Terminal. Go to the folder with your scene and run this, with the name of your scene in place of `opening.blend`:

```bash
bullpen add -- blender -b opening.blend -a
bullpen status
```

The frames end up in the output folder that's set in the scene. Make sure the scene saves an image sequence rather than a video, and bake any simulations before you start.

If you already have a render script, put `bullpen turn --` in front of it. Bullpen waits until there's room on the Mac and then runs your script unchanged in the same Terminal window, so keep that window open until it's done:

```bash
bullpen turn -- ./render.sh
```

If the script makes an image, it can show it in the app with `bullpen image look.jpg`. Then you can [compare versions](#compare-versions) of it.

The first time a job needs a folder such as Documents, macOS asks you whether Bullpen may open it.

If Bullpen knows how to render a single frame, it can pause between frames, resume later and retry just the frames that failed. Blender works this way without any setup. For any other renderer, tell it the frame range and the command for one frame:

```bash
bullpen add --frames 1-240 --to frames -- ./render.sh --frame {frame} --out {into}
```

Bullpen fills in `{frame}` with the frame number and `{into}` with the folder your script should save that frame in. If your scene takes a long time to load, a [plug-in](docs/plugins.md) can keep it open between frames.

## Features

### Share one Mac

- **One GPU render at a time,** or two if you raise the limit. Jobs also wait when the Mac is short on memory, and each one tells you what it's waiting for.
- **Quick jobs.** A job estimated at five minutes or less can run between two frames of a longer render. You can change that limit, and how much of every hour quick jobs can take up. If Bullpen can't know how long a job takes, tell it with `--estimate`.
- **Renders outside Bullpen.** Bullpen doesn't interfere with renders that were started without it. When it notices one, it waits until there's room before starting anything else. It can't see a render in Blender's own window, though.
- **You decide how the Mac is shared.** Choose what happens while you're using the Mac, which hours long renders can run, and when to pause on battery power.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/images/new-dark.png">
  <img src="docs/images/new-light.png" alt="A new Blender animation, fifth in the queue preview. Frames 1, 120 and 240 render first, for approval. The same job stands there as a Terminal command to copy." width="900">
</picture>

### Keep every finished frame

- **Frames are checked before they count.** Bullpen reads each PNG, JPEG, TIFF and OpenEXR file from start to finish before it moves the frame into the output folder. After a crash or a restart, it only renders the frames that are still missing.
- **Nothing is overwritten without asking.** If the folder already has a file with the same name, that frame waits while the others render, and Bullpen asks you what to do at the end. If you replace the file, the previous version is kept.
- **Retries.** You choose how many times Bullpen tries a failed frame again. If it still fails, Bullpen skips it so the other frames can finish, and then marks the job as failed so you don't miss it. Three failed frames in a row end the job early.
- **Test frames.** A job can render a few frames first and wait for your approval before it does the rest.
- **History.** Look up any past render along with its log and its frames, until you remove it from the history.

### Compare versions

- **See every version.** The app shows the image of each job, with the earlier versions and their notes below it. This works with any renderer, because your script tells Bullpen which image to show.
- **Compare any two.** Drag a wipe across them, or zoom in on both at once. Versions belong together if their jobs have the same name in the same project, such as `bullpen turn --name "Poster" --note "Camera closer" -- ./look.sh`.
- **Try again.** *Submit again…* opens an earlier job with all its settings, so that you only change what should be different. For a script that runs with `bullpen turn`, start it once more yourself.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/images/compare-dark.png">
  <img src="docs/images/compare-light.png" alt="Two versions of a still life on top of each other, with a line between them. On the left the ball is red, on the right it is teal. The earlier versions stand below, each with its note." width="900">
</picture>

### Look at the frames

- **Automatic checks.** Bullpen flags damaged files, wrong sizes, transparent or solid-color frames, sudden jumps and frames that took unusually long. `bullpen check <folder>` does the same for any numbered image sequence, even one you rendered without Bullpen, and it also tells you which frames are missing.
- **Re-render only what needs it.** Mark the frames you want to redo, and Bullpen renders just those. The previous versions are kept.
- **Review and export.** Step through single frames or a contact sheet, compare two versions with a wipe, and play the sequence with audio. When it looks right, export it as H.264, HEVC or ProRes 422 HQ.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/images/sheet-dark.png">
  <img src="docs/images/sheet-light.png" alt="A contact sheet of 96 finished frames with their render times. Two frames are marked for re-render, and frame 84 is flagged as slow." width="900">
</picture>

### Know when it needs you

The menu bar shows you what's rendering, when it should be done and what's up next. You also get a notification when a job finishes, fails or needs your approval, and you can answer requests from either place.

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
| `bullpen again <job> --frames 10` | Add an earlier job again, with changes |
| `bullpen image look.jpg` | Show an image with its job, from your script |
| `bullpen status` | Show the queue |
| `bullpen show <job>` | Show one job: its command, output, log and progress |
| `bullpen wait <job> --timeout 9m` | Wait until a job ends or needs attention, for use in scripts. It also takes several jobs |
| `bullpen watch <folder>` | Follow a render that is already running |
| `bullpen export <folder> --fps 24 --format h264:1080p` | Export a video from an image sequence |
| `bullpen mac` | Show GPU, CPU, memory, temperature and power |
| `bullpen settings` | Show your settings, or change one: `bullpen settings memory-free 4GB` |
| `bullpen update` | Check for a new version |

Run `bullpen --help` to see all commands, or `bullpen <command> --help` for the options of a single one. Most commands can also print JSON if you add `--json`.

## Scripts and AI agents

Your agents use the same queue as you do, with the same limits. If an agent wants to stop someone else's job or move ahead of it, it has to ask you first, and you can answer in the app, in the menu bar or right in the notification.

Any agent can run `bullpen guide` to learn how Bullpen works. For Claude Code and Codex, you can also install that guide as a [skill](skills/bullpen/SKILL.md), so they know about it from the start:

```bash
bullpen agents on claude-code
bullpen agents on codex
```

If you only want this for one project, add this line to its `AGENTS.md` or `CLAUDE.md` instead: *Before you render anything, run `bullpen guide` and follow it.* See [how agents fit in](docs/agents.md).

## How it fits together

The app and the command both talk to the same background service through a [documented interface](docs/protocol.md). For how it works, start with the [architecture](docs/architecture.md). The [design decisions](docs/decisions/README.md) and the [specification](docs/spec.md) go into more detail.

## Uninstall

Run `bullpen uninstall`, or `/Applications/Bullpen.app/Contents/Helpers/bullpen uninstall` if you never turned on the command. This removes the app, the command, the background service, your plug-ins and settings, and the queue with its history. It doesn't touch the frames you've rendered. If there are still unfinished jobs, it stops and tells you how to cancel them first.

## Contributing

Bug reports, ideas and pull requests are welcome. Start with [CONTRIBUTING.md](CONTRIBUTING.md). If you've found a security problem, please report it privately as described in [SECURITY.md](SECURITY.md).

## License

[MIT](LICENSE)
