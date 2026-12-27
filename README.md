# Bullpen

**A render queue for Apple silicon Macs, shared by you, your scripts and your AI agents.**

When several things render on one Mac, they fight over the graphics chip, crash each other and lose frames. Bullpen lets them take turns. It works with any render program that runs from a command, and every piece of it can be used on its own.

> [!NOTE]
> **Status: early development.** There is nothing to install yet. This page lists only what works, and grows as each piece lands.

## What version 1 will do

| Piece | What it does | What changes for you |
| --- | --- | --- |
| Watch | Shows frames, timing and progress of a running render | Nothing |
| Take a turn | Waits until the Mac has room, then starts your own script | One word in front of the script |
| Run | Adds a log, progress, retries and resume | One word in front of the command |
| Queue | Lines up jobs and decides what can run together | You send jobs instead of starting them |
| Check | Looks through finished frames for problems | Nothing |
| Finish | Turns frames and sound into a video | Nothing |
| Mac stats | Live readings for this Mac | Nothing |

A Mac app and the `bullpen` command are equal ways in. Both talk to one background service through a [documented interface](docs/architecture.md).

## Build from source

You need an Apple silicon Mac with macOS 26 or newer, and Xcode 27.

```bash
git clone https://github.com/kdeggs/bullpen.git
cd bullpen
make check
```

`make help` lists the rest.

## Working with AI agents

Bullpen will ship one skill that works in Claude Code and Codex, and a `bullpen guide` command for everything else. Agents are never forced to use it: they can take one piece, or none. See [how agents fit in](docs/agents.md).

## Contributing

Start with [CONTRIBUTING.md](CONTRIBUTING.md). Decisions and their reasons are in [docs/decisions](docs/decisions/README.md).

## License

[MIT](LICENSE)
