# Architecture

One background service owns the queue. Everything else is a client of it.

```mermaid
flowchart LR
    app[Mac app] --> socket
    cli[bullpen command] --> socket
    script[Scripts and agents] --> cli
    socket[Private Unix socket] --> service[bullpend]
    service --> scheduler[Scheduler]
    service --> db[(SQLite)]
    service --> programs[Render programs]
    service --> stats[Mac readings]
```

- **One decision point.** Only the scheduler grants a start, one at a time, so two clients can't both take the last place.
- **No private shortcuts.** The app uses the same messages as the command.
- **Pure core.** `BullpenCore` has no access to files, processes or the clock. The service passes in what it knows and carries out what the core decides, so whole nights of rendering can be tested in milliseconds.

## Modules

| Module | Holds | Status |
| --- | --- | --- |
| `BullpenCore` | Jobs, scheduling, forecasts | In progress |
| `BullpenProtocol` | Messages between service and clients | In progress |
| `BullpenService` | Database, processes, storage, recovery | In progress |
| `BullpenPrograms` | Blender, plug-ins and any command. One worker talks to the drivers of Blender and of [plug-ins](plugins.md) in the same way | In progress |
| `BullpenMac` | Mac readings, work on drives that may not answer, and noticing that a file of a job was saved again. The service, the app and the command all use it | In progress |
| `BullpenFrames` | Reading and checking frames | In progress |
| `BullpenPictures` | Opening frames, with the colors of their scene, and finding sequences in a folder | In progress |
| `BullpenVideo` | Making videos from frames, with the encoders of macOS. It runs in the app or the command, not in the service | In progress |
| `BullpenScreens` | The screens of the Mac app. They ask the service like any other client. `App/` holds only the Xcode project around them | In progress |
| `BullpenSetup` | Installing the service with launchd, going back to the version before, and [updating](decisions/0010-bullpen-updates-itself.md) from a release | In progress |
| `bullpend` | The service itself: a socket in front of `BullpenService` | In progress |
| `BullpenCommand` | The `bullpen` command. It uses only the socket | In progress |
