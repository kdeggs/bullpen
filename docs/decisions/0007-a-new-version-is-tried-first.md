# 0007: A new version of the service is tried before it stays

**Status:** accepted, 2026-12-28

## Context

A new version can crash at the start, hang, or change the queue file in a way the version before can't read. The installer can be interrupted at any point, the drive can be full and the power can go. launchd starts whatever is installed at the next login, also in the middle of an install. The queue has to survive all of that.

Nothing may render on a queue that could still be put back, because the frames finished meanwhile would be forgotten.

## Decision

- **launchd always starts Bullpen's own copy of the service,** in one fixed place beside the queue. The file a version was installed from is overwritten by the next build, so it is only ever read during an install.
- Before a new version runs, the queue is copied into a folder that gets its name in one step, once the copy is whole and on the drive. The folder also holds a mark of the new version. **While it is there, that version is on trial.** Nothing else says so, so two places can't disagree.
- The new version and the one before change places in one step.
- A version on trial answers questions and starts no job. If it answers, the copy of the queue and the version before are dropped. If it doesn't answer within a minute, first the version before takes its place again, and then the queue goes back. The other way around, a version that doesn't work could get a queue without a copy.
- A service compares itself with the mark before it opens the queue. If it isn't the version on trial, the install was cut short, and it puts the queue back first. Putting it back can be repeated.
- The next install, uninstall or removal first finishes what an interrupted one left: a version that answers stays, and any other is undone. A version that still runs after 90 seconds without word from an installer stays by itself.
- One program at a time installs or removes.

A test stops an install and its undoing before every change to a file, and goes on from there with a login, another install and an uninstall.

## Consequences

- The service takes a few megabytes beside the queue, twice while a version is tried.
- A drive without room for two copies of the queue refuses the update before anything stops.
- If the installer is ended by force while it tries a version that doesn't work, nobody is left to undo it. The service stays off until the next install or uninstall, which undoes it first. The queue is safe.
- If the installer is ended by force at the moment no service is running, none runs until the next login or the next install. The queue is safe.
- The folder with the queue has to be on a drive with APFS, the format of every Mac, because only that lets two folders change places in one step.
- A version can only be undone while it is on trial. A mistake that shows up later needs a newer version.
