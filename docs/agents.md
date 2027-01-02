# How agents fit in

Bullpen treats an AI agent like anyone else who submits jobs.

## Using Bullpen is a choice

An agent can keep using a render script that already works. The smallest useful step is to put `bullpen turn --` in front of it, so that it waits until there's room on the Mac. If you want more than that, say so in your own `AGENTS.md` or `CLAUDE.md`, or in the one of your project.

## Using the GPU only for the render step

A script that builds a scene and then renders it holds the GPU the whole time if it runs with plain `bullpen turn`. If building takes a good part of that time and rendering is a separate program, the script can leave the GPU to other jobs until it needs it. Start the script as a CPU job, with the memory that the render needs:

```bash
bullpen turn --cpu --memory 18GB -- ./build-and-render.sh
```

Then put `bullpen turn --gpu --` in front of the render command inside the script:

```bash
#!/bin/sh
set -e
./build-scene.sh
bullpen turn --gpu -- ./render.sh
```

The scene can then be built while other jobs render. The render step waits for the GPU, holds it until the step is done, and gives it back while the rest of the script runs. It's still one job in the queue.

The render step uses the memory of the job around it, so `--memory` belongs on the outer `turn`, and Bullpen ignores it on the inner one. Without an amount, a script that Bullpen doesn't know yet waits until it can run alone, even if it's only building.

Use plain `bullpen turn` if one program does both, such as a single Blender that builds the scene and renders it. Bullpen can't tell when the building ends.

## One set of instructions

The [skill](../skills/bullpen/SKILL.md) follows the shared [Agent Skills](https://agentskills.io/specification) format, so the same file works in Claude Code and Codex. `bullpen guide` prints the same text for any other agent.

If you turned the guide on in Settings or with `bullpen agents on`, Bullpen updates it automatically whenever Bullpen itself is updated. A guide that you edited or added yourself stays as it is, and Settings shows when an edited one is from another version.

This repository is also a Claude Code plugin with that skill in it.

## Who submitted a job

Bullpen recognizes Claude Code and Codex by the environment variables they set. Any other agent can give its name with `--as` or in the variable `BULLPEN_AS`.

The same agent in the same project counts as one submitter, so a new session can resume the jobs of an earlier one. A project is the Git repository, or the folder if there isn't one.

If an agent wants to interrupt someone else's job or go ahead of it, the owner of the Mac has to approve that. The command returns the number of the request, the owner answers in the app, and `bullpen requests` shows the answer. A few things, such as adding a plug-in, can only be done by the owner. Those can't be requested, and the message says so.

These rules prevent mistakes, but they aren't a security barrier, because agents run under the owner's account.

## Sandboxes

An agent's sandbox may keep the command from reaching the service. In that case the exit code is 3, or 125 from `bullpen turn`, and the message says whether the sandbox is the reason or the service isn't running. In Claude Code, add this path to `sandbox.network.allowUnixSockets` in its settings:

```
~/Library/Application Support/Bullpen/bullpend.sock
```

## When something is missing

1. The agent finishes the job its own way.
2. It saves a draft with `bullpen feedback --title … --tried … --missing … --instead …`. It should leave out paths, commands, and the names of projects and people. Bullpen removes what it recognizes, but it can miss some.
3. The owner lists the drafts with `bullpen feedback` and reads one with `bullpen feedback <draft>`.
4. `bullpen feedback --open <draft>` opens it in the browser as a prefilled GitHub issue. That sends the text to GitHub, so check it for private details first. It becomes public only when the owner submits it.
