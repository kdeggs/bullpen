# 0010: Bullpen updates itself, from one app with everything in it

**Status:** accepted, 2026-12-29

## Context

The app, the command and the service have to change together, at a moment when no frame is lost, and also while the app is closed. An established library such as Sparkle updates an app. It needs that app, or a helper of it, to run the update, and knows nothing of a queue that has to pause first or of a service that is tried before it stays. Most of the work would still be Bullpen's own, around a library that has to be signed, shipped and kept up to date.

## Decision

- **A release is one app.** The command, the service and macmon are in `Contents/Helpers`, so one step replaces all of them, and one signature covers all of them.
- **Bullpen updates itself,** with macOS's own checks of signatures. The service looks for releases and starts the command from inside the app. That one downloads, checks, waits, installs and undoes, because an update ends the service, and the app may be closed.
- **The installed copy says whom to trust.** A download has to fulfill the requirement that the signature of the installed app names, which is the same developer and the same app. No key has to be kept anywhere. Apple has to have checked it, it has to be newer, and nothing in it may have changed after it was signed. The copy that is checked is the one that is installed, in its place beside the app.
- **The app changes places first, and then the service is tried** as in [0007](0007-a-new-version-is-tried-first.md). If the service doesn't start, the app changes back. Both are one step.
- How far an update is stands in a file, and a lock says whether somebody is at it. If an update was ended by force, the service that is left keeps the app that fits it and deletes the other one.
- A copy without a developer's signature was built from source and is never replaced.
- Only debug builds can take releases from somewhere else than GitHub. Tests need that, and a release has no such code in it.

## Consequences

- Moving to another developer account needs a release that people install by hand.
- The first release can't be installed by an update, because there is nothing to compare it with.
- Every update downloads the whole app, about as much as a few 4K frames.
- An app that is open during the update goes on in its old version for a few seconds, and then opens again. While somebody fills in a new render or exports a video in it, it waits and says so.
