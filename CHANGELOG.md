# Changelog

Notable changes to Bullpen. The format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and versions follow [Semantic Versioning](https://semver.org).

## [Unreleased]

## [1.1.0] - 2027-01-02

### Added

- See the image of every version: a script shows it in the app with `bullpen image look.jpg`, whatever renderer it uses. Earlier versions with the same name stand below it, with their notes.
- Compare any two versions with a wipe, also in the full window.
- Zoom into images, frames and comparisons up to 400%. At 100%, one pixel of the file is one pixel of your screen.
- Submit an earlier job again with changes, from the app or with `bullpen again`.
- Write a note on a job in the app. Bullpen asks before you quit with one that isn't saved. `bullpen turn` takes a note too, such as `--note "Camera closer"`.
- Bullpen tells you if a scene, script or other file in the command is saved again or deleted while its job waits. Name other files with `--input`.
- `bullpen wait` takes several jobs. With `--next`, it returns as soon as one of them ends or needs attention.
- Adding a job warns if the program for its end can't be found or run, or if a job that hasn't ended saves the same frames into the same folder.
- New render has a field for the name of the job.
- The guide for AI agents and the docs explain how a script can use the GPU only for its render step.

### Changed

- The guide for AI agents is updated together with Bullpen, unless you've edited it. Before, it stayed the old one until you clicked Update in Settings.
- `bullpen status` shows the notes of jobs that have the same name, and `bullpen show` says how long a job took.

### Fixed

- The command for the end of a job doesn't wait forever for copies of its frames. If some are still missing 7 days after the job ended, such as on a drive that never came back, it doesn't run, and the log says why.
- Numbered output folders don't take a date in a folder name, such as `opening_v20300115`, for a version number.
- `bullpen watch` reads each finished frame only once, even when a script calls it again and again.
- The right column of the Live screen doesn't collapse for a job without numbers, such as a script that runs with `bullpen turn`. It shows when the job started, or how long it has been waiting.
- Timecode starts at zero with the first frame of the sequence, like the exported video.
- `bullpen turn` returns 6 if its job was cancelled before the script started, so that it isn't taken for a problem with Bullpen. Before, it returned 125.
- Programs that a script started don't keep running beside the next job after `bullpen turn` was told to end, such as by a time limit. They get 10 seconds, and are then stopped.
- The memory that a script asks for with `--memory` is kept free for as long as it runs. Before, another job could start beside it while it was still building its scene.
- While a script runs, the memory it still needs is kept free, even if Bullpen is updated or restarts in the meantime.

## [1.0.1] - 2026-12-31

### Changed

- The text in the app, the command, the guide for AI agents and the docs is easier to read.
- For programs that talk to the service: jobs report `frames_in_the_way` while finished frames wait for an answer. The protocol is 1.1.

### Fixed

- Uninstalling waits up to a minute for the app to quit, and says so.
- The hint about Terminal in Optional setup doesn't come back after you click Done.
- Thumbnails say when a frame can't be opened, so it doesn't look like a black one. VoiceOver also says when a frame is loading.
- If a file is in the way of a finished frame, the app shows the whole question and has a button for replacing the file. Before, only the command could do that.
- VoiceOver says the units of settings in full and names the filter in History.
- With keyboard navigation, a blue ring shows which control you are on, and the page scrolls to it.

## [1.0.0] - 2026-12-31

The first release.

### Queue

- One queue for the Mac app, Terminal, scripts and AI agents. A background service runs it, so jobs continue after you close the app.
- One GPU job at a time, or two if you raise the limit. Jobs also wait for memory, disk space and power, and each one says what it's waiting for.
- Quick jobs run between two frames of a longer render.
- Renders that were started without Bullpen count toward the limits and are left alone.
- After a GPU reset, Bullpen waits, and then runs one GPU job at a time.
- Set hours for long renders, and what happens while you use the Mac or run on battery.
- Time left as a range for each job, with an estimated finish.

### Rendering

- Blender 4.5 or newer renders frame by frame in one open Blender. Other programs work with a command for one frame, or with a plug-in.
- Finished frames are read back in full before they count. Jobs resume with the frames that are missing after a crash or a restart.
- Existing files are never replaced without asking, and replaced versions are kept.
- Failed frames are retried, and then skipped so that the others can finish.
- Test frames render first and wait for approval. Bullpen notices if the scene has changed since.
- Copies of every finished frame in a second folder or drive.
- Presets, job files, and a command of your own when a job ends.

### Frames and videos

- Automatic checks for damaged files, wrong sizes, transparent or solid frames, sudden jumps and slow frames, in the app and with `bullpen check`.
- Contact sheet, histogram, a view at 100%, and a wipe between two versions of a frame.
- Re-rendering of only the frames you choose.
- OpenEXR frames in the colors of their scene.
- Playback with audio, and export as H.264, HEVC or ProRes 422 HQ.
- Disk space by job, with a way to move old frames to the Trash.

### Mac app

- Live, Frames, History, Mac and Settings screens, a menu bar panel, notifications and search.
- Setup with one button, and a switch that adds the `bullpen` command.
- Updates from GitHub that you install when you want. They wait for the current frame, and Bullpen goes back to the previous version if the new one doesn't start.

### Scripts and AI agents

- The `bullpen` command adds, controls, checks and exports, with fixed exit codes and JSON. Only the app can approve requests.
- A guide for AI agents, installed as a skill for Claude Code or Codex if you turn it on.
- An agent that wants to change someone else's job has to ask the owner of the Mac.
