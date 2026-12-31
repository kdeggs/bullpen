# Changelog

Notable changes to Bullpen. The format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and versions follow [Semantic Versioning](https://semver.org).

## [Unreleased]

## [1.0.0] - 2026-12-30

The first release.

### Added

- Scheduler: decides which jobs may start, when a long render pauses for a short one, and why every other job waits.
- Message formats between the service and its clients, with fixed exit codes for scripts.
- Service core: keeps the queue on disk, runs jobs side by side, and picks up where it was after a crash.
- Blender driver: one open Blender renders frame by frame, so another job can run in between.
- Frame files: every PNG, JPEG, TIFF and OpenEXR frame is read in full before it counts as finished, and never overwrites another file.
- Mac readings: memory, power, GPU use by program, GPU resets and renders started outside Bullpen.
- Background service: answers clients over a private socket, installs as a launch agent, and comes back after a crash while renders go on.
- Settings: GPU jobs at once, memory and disk space to keep free, what happens while somebody uses the Mac, hours for long renders, battery, retries, queue order and quick jobs.
- Test frames: a job can render a few first and wait for approval. If the scene has changed by then, Bullpen offers new ones.
- Storage: replaces existing frames only when asked and keeps the old ones, renders the others meanwhile, notices another drive with the same name, warns about temporary and synced folders, and lists frames from an older version of the scene.
- Live readings of this Mac, with temperatures, fans and power from macmon.
- The `bullpen` command: `add`, `run`, `turn`, `checkpoint`, `watch`, `status`, `show`, `log`, `wait`, `priority`, `note`, `pause`, `resume`, `stop`, `cancel`, `approve`, `requests`, `presets`, `plugins`, `find`, `check`, `rerender`, `mark`, `space`, `trash`, `export`, `mac`, `settings`, `guide`, `agents`, `feedback`, `update`, `service` and `uninstall`.
- Order of frames: every nth frame first for an early look at the whole shot, and the rest in the background if you like.
- Presets and job files: options for jobs under a name, or in a small JSON file that stays with the project. `bullpen add --preset` and `--file` use them, and so does New render.
- Updates: `bullpen update`, Settings and the menu bar show a new version with what changed, and install it when the owner says so. Renders pause after their frame and resume by themselves, and a version that doesn't start is undone. Bullpen looks once a day only if it is turned on.
- Plug-ins: a small folder teaches Bullpen to render with another program frame by frame, with breaks, resume, re-render and progress. Add one with `bullpen plugins` or in Settings.
- Copies: every finished frame goes to a second folder or drive too, if you like, and each copy is read back. A size forecast from finished frames or a past render, and a warning if the rest won't fit.
- Time left: a range from how much the frames of a render differ, tested on recorded renders, with finish times for each job and the whole queue, and the reason when frames take longer.
- GPU resets: waits 2 minutes, then runs one GPU job at a time, and lists the frames that were rendering.
- Setup from the app: a downloaded copy installs and starts the service with a button, connects it again after the app was moved, and adds the `bullpen` command with a switch in Settings.
- Updates of the service: `bullpen service install` waits until nothing would be cut off, and goes back to the version before, with the same queue, if the new one doesn't start.
- Mac app: the Live screen with the queue, the newest frame, frame times and the time left, the Mac screen with readings, programs, recent issues and history, New render with a preview of the queue, and Settings. A search in the top bar, and `bullpen find`, find jobs by name, sender or folder and frames by number, also from long ago. Test frames and requests wait for an answer there, in the menu bar item and in notifications.
- Automatic checks of finished frames: damaged files, wrong sizes, empty or solid pictures, sudden jumps, slow frames, GPU resets and older scenes. `bullpen check` does the same for any folder, without the service.
- Frames screen: every finished frame with its render time and checks, filters for marked, flagged, slow and re-rendered ones, and a view at 100%, pixel for pixel.
- Re-rendering of chosen or marked frames. No other frame changes, and each stays until its new version is whole. A setting sends flagged frames back once.
- Disk space by job, room for how many more frames, and a review of old ones, which go to the Trash and never disappear at once.
- The energy that the GPU used for a render, as an estimate, if the render had it for itself.
- A command of your own when a job ends, with what became of the job: `bullpen add --then`, presets, job files and New render.
- A usual place for frames: as the scene says, next to the project or in one folder, with the name, the day or the next version as the name of the folder.
- Contact sheet, histogram, and a wipe between two versions of a frame.
- Several frames at once: choose them with Command or Shift, and mark them together.
- Placeholders while something loads, in the size of what comes, and screens that somebody has seen are there at once.
- The menu bar panel shows every render that runs, and any of them large.
- Check for Updates in the menu of the app, and Settings in its usual place there.
- History: every job that has ended, by day, with filters, in the app and with `bullpen history`. Jobs can be taken off the lists, and their frames stay.
- The search field says what it finds.
- Bullpen's own data stops growing with old jobs: two weeks after one has ended, it forgets the small pictures that its checks compare.
- Cancel for every job in the app. If something would be lost, it says what and asks first.
- Flagged and slow frames in a color of their own, apart from marked ones.
- At most 2 GPU jobs at once, with what it can cost before somebody raises it from 1.
- Free memory to keep starts at a quarter of the Mac's memory, 8 GB at most, and can't go below 2 GB.
- Changes for an agent: say what should be different, also while its job renders. The agent reads it when it looks at the job.
- OpenEXR frames in the colors of their scene, as Blender shows them.
- Videos in H.264, HEVC and ProRes from any folder of frames, with audio, in the app and with `bullpen export`. Each one is opened again and counted.
- Playback of the finished frames at the frame rate of the scene, with sound.
- Recent issues: crashes, failed frames, GPU resets, drives that are full or missing, a hot Mac and low memory, each with the job it hit and its log.
- Requests: changing somebody else's job, or going ahead of it, waits for the owner. `bullpen requests` lists them, with what each one would change.
- One guide for AI agents, as a skill for Claude Code and Codex and from `bullpen guide`. A switch in the app, or `bullpen agents`, adds it and removes it without a trace.
- `make install` puts the command and the Mac app in place for one account, and `make uninstall` removes everything again, also the settings of the app.
