# Working on Bullpen

Instructions for AI agents and people changing this repository. To *use* Bullpen for renders, see `docs/agents.md`.

## Commands

- `make check` runs everything a pull request must pass. Run it on your Mac: GitHub runs it on a Mac only when someone starts it with `gh workflow run check.yml --ref <branch>`.
- `make test` runs the fast tests. They never start a real renderer. While you work, run only the ones you need, such as `make test ONLY=JobRunTests`.
- `make format` formats Swift code.
- `BULLPEN_NIGHTS=4000 make test` tries far more simulated nights. Run it after changing the scheduler.
- `make app` builds the Mac app into `.build`, and says where. Don't copy it to a folder that Spotlight reads.
- `BULLPEN_SCREENSHOTS=<folder> make test` draws every screen of the app into files. Look at them after changing one. It also fails if a control has no name for VoiceOver. The images in `docs/images` come from there, scaled to 1600 pixels.
- `BULLPEN_KEYBOARD=1 make test ONLY=KeyboardTests` goes through every screen with the Tab key. It needs "Keyboard navigation" turned on in System Settings > Keyboard. Ask before you change that on someone's Mac.
- `BULLPEN_TRY_INSTALL=$PWD/.build/debug/bullpend make test` also installs a second, separate service with launchd for a minute. Run it after changing how the service is installed.

The Makefile finds Xcode by itself. Don't run `xcode-select`.

## Safety on the machine you are on

- Someone may be rendering on this Mac. Never stop, pause or signal a process you didn't start.
- Never start Blender or another renderer from a test that runs by default.
- Set `BULLPEN_HOME` to a temporary folder when running the service, so you don't touch the person's real queue.

## Layout

- `BullpenCore`: jobs, scheduling and forecasts. Pure code: no files, processes, clocks or randomness. Pass them in.
- `BullpenProtocol`: messages between the service and its clients. Changes must stay readable by older clients.
- `BullpenService`: the queue at work. `BullpenPrograms`, `BullpenFrames` and `BullpenMac` do its work with programs, files and readings. `BullpenMac` also does work on drives that may not answer, and notices when a file of a job was saved again. The service, the app and the command all use it.
- `BullpenSetup`: installs, updates and removes the service, the app and the command. `bullpend` is the program of the service.
- `BullpenPictures` opens frames in the colors of their scene, and `BullpenVideo` makes videos of them. The app and the command use both.
- `BullpenScreens`: the screens of the Mac app, with `App/` as the Xcode project around them. They too talk to the service only through the socket.
- `BullpenCommand`: the `bullpen` command. It talks to the service only through the socket.
- `Programs/`: the driver that runs inside Blender, and a sample plug-in.
- `skills/bullpen/SKILL.md`: the guide for agents. `bullpen guide` prints the same file.

## Rules

- Words a person sees follow [docs/voice.md](docs/voice.md). Before new text is merged, reread the whole page or screen it is on, not only the lines that changed.
- Every number shown to a person has a real source. If it can't be read, leave it out. Label estimates.
- Only the scheduler decides that a job may start.
- Never lose a finished frame, or overwrite one without asking.
- No project, film, person or machine names in code, tests, docs or images.
- Write for someone who sees the project for the first time. Comments, tests, docs and commit messages say what is true and why, not what an earlier version did or how a problem was found. Name a test after the behavior it protects.
- Keep examples generic. Be specific only where a reader needs it, such as a version that has a known issue.
- A feature is complete or it isn't there. No stubs behind visible controls.
- New behavior comes with a test that fails without it, and with a line in the changelog if a user would notice.
- Record a choice that is hard to reverse in `docs/decisions/`.

## Commits and pull requests

- Commit messages and the titles of pull requests use [Conventional Commits](https://www.conventionalcommits.org), such as `feat(core): place jobs by hand`. Pull requests are squashed, so the title becomes the commit on `main`.
- The types are `feat`, `fix`, `perf`, `docs`, `test`, `ci` and `chore`. The scope is the part that changes: `core`, `protocol`, `service`, `app`, `command`, `setup`, `blender` or `release`. Leave it out if several change.
- Keep one topic per pull request, follow the template and say how you tested it. A topic can settle several issues: write `Closes #12` for each. A version is made of many pull requests, and its milestone groups them.
- Work on a branch, never on `main`. An agent pushes, opens or merges a pull request only if the person it works for has said so.

## Issues

- Never open an issue for a security problem. [SECURITY.md](SECURITY.md) says how to report one in private.
- One problem or one outcome per issue, never a collection. Something new that comes up along the way gets an issue of its own.
- The title says it without a prefix, in sentence case. For a bug it says what goes wrong: *Uninstalling gives up if the app is slow to quit*. For anything else it says what to do: *Add several scenes at once*.
- The text says what happens or what is needed, and when the issue is done. Use boxes to tick only for steps toward that one outcome.
- Every issue has exactly one type label. Others, such as `accessibility` or `needs-decision`, can go beside it.

  | Label | For |
  | --- | --- |
  | `bug` | Something doesn't work the way it should |
  | `feature` | Something new or better that is decided |
  | `documentation` | Text, in the app or outside of it |
  | `maintenance` | Tests, checks, builds and releases |
  | `idea` | Worth thinking about, and not decided |

- Keep the status of an issue up to date while you work on it, not only at the end. `scripts/issue-status.sh "in progress" 12` sets it, and several numbers can follow.

  | Status | When |
  | --- | --- |
  | Backlog | It has no version yet |
  | Todo | It has a milestone, and nobody has started |
  | In progress | Work begins. Set it before the first change, and again if a review sends the work back |
  | In review | The change is ready, and someone else looks at it. It stays here until it is merged |
  | Done | The pull request is merged. `Closes #12` in its text does this, so don't set it by hand |

  If you stop before it is done, move it back to Todo and leave a comment that says how far it is.
- Maintainers set labels, milestones and statuses, and so do agents that work for them. The forms suggest a label.
- An agent that uses Bullpen for someone doesn't open issues here on its own. It saves a draft with `bullpen feedback`, and that person decides.

## Milestones

- A milestone is a version, such as `1.0.1`. An issue without one isn't scheduled yet.
- An issue is closed when it is done and merged. Before that, tick every box, or move what is left into an issue of its own.
- After a release, close its milestone and move the issues that are left to the next one. [docs/releasing.md](docs/releasing.md) has the other steps.
