# Working on Bullpen

Instructions for AI agents and people changing this repository. To *use* Bullpen for renders, see `docs/agents.md`.

## Commands

- `make check` runs everything a pull request must pass. Run it on your Mac: GitHub runs it on a Mac only when somebody starts it with `gh workflow run check.yml --ref <branch>`.
- `make test` runs the fast tests. They never start a real renderer.
- `make format` formats Swift code.
- `BULLPEN_NIGHTS=4000 make test` tries far more simulated nights. Run it after changing the scheduler.
- `make app` builds the Mac app into `.build`, and says where. Don't copy it to a folder that Spotlight reads.
- `BULLPEN_SCREENSHOTS=<folder> make test` draws every screen of the app into files. Look at them after changing one. The pictures in `docs/images` come from there, scaled to 1600 pixels.
- `BULLPEN_TRY_INSTALL=$PWD/.build/debug/bullpend make test` also installs a second, separate service with launchd for a minute. Run it after changing how the service is installed.

The Makefile finds Xcode by itself. Don't run `xcode-select`.

## Safety on the machine you are on

- Someone may be rendering on this Mac. Never stop, pause or signal a process you didn't start.
- Never start Blender or another renderer from a test that runs by default.
- Set `BULLPEN_HOME` to a temporary folder when running the service, so you don't touch the person's real queue.

## Layout

- `BullpenCore`: jobs, scheduling and forecasts. Pure code: no files, processes, clocks or randomness. Pass them in.
- `BullpenProtocol`: messages between the service and its clients. Changes must stay readable by older clients.
- `BullpenService`: the queue at work. `BullpenPrograms`, `BullpenFrames` and `BullpenMac` do its work with programs, files and readings.
- `BullpenPictures` opens frames in the colors of their scene, and `BullpenVideo` makes videos of them. The app and the command use both.
- `BullpenScreens`: the screens of the Mac app, with `App/` as the Xcode project around them. They too talk to the service only through the socket.
- `BullpenCommand`: the `bullpen` command. It talks to the service only through the socket.
- `skills/bullpen/SKILL.md`: the guide for agents. `bullpen guide` prints the same file.

## Rules

- Words a person sees follow [docs/voice.md](docs/voice.md).
- Every number shown to a person has a real source. If it can't be read, leave it out. Label estimates.
- Only the scheduler decides that a job may start.
- A finished frame is never lost or overwritten without being asked.
- No project, film, person or machine names in code, tests, docs or images.
- Write for someone who sees the project for the first time. Comments, tests, docs and commit messages say what is true and why, not what an earlier version did or how a problem was found. Name a test after the behavior it protects.
- Keep examples generic. Be specific only where a reader needs it, such as a version that has a known issue.
- A feature is complete or it isn't there. No stubs behind visible controls.
- New behavior comes with a test that fails without it.
- Record a choice that is hard to reverse in `docs/decisions/`.

## Commits and pull requests

Use [Conventional Commits](https://www.conventionalcommits.org), such as `feat(core): place jobs by hand`. Keep one topic per pull request and say how you tested it.
