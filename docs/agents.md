# How agents fit in

Bullpen treats an AI agent like anyone else who submits jobs.

## Using Bullpen is a choice

An agent can keep a render script that works. The smallest useful step is to put `bullpen turn --` in front of it, which waits until the Mac has room. A person or a project can ask for more, in their own `AGENTS.md` or `CLAUDE.md`.

## One set of instructions

The [skill](../skills/bullpen/SKILL.md) follows the shared [Agent Skills](https://agentskills.io/specification) format, so the same file works in Claude Code and Codex. `bullpen guide` prints the same text for any other agent.

This repository is also a Claude Code plugin with that skill in it.

## Who submitted a job

Claude Code and Codex are recognized by the variables they set for the commands they run. Any other agent can say its name with `--as`, or in the variable `BULLPEN_AS`.

The same agent in the same project counts as the same sender, so a new session can resume the jobs of an earlier one. A project is the Git repository, or the folder if there is none.

An agent needs the approval of the owner of the Mac to interrupt somebody else's job or to go ahead of it. The command returns the number of the request, the owner answers in the app, and `bullpen requests` shows the answer. A few things only the owner can do, such as adding a plug-in. Then there is no request, and the message says so.

These rules prevent mistakes. They aren't a security barrier, because agents run under the owner's account.

## Sandboxes

An agent's sandbox may keep the command from reaching the service. The exit code is then 3, or 125 from `bullpen turn`, and the message says whether a sandbox is in the way or the service isn't running. In Claude Code, add this path to `sandbox.network.allowUnixSockets` in its settings:

```
~/Library/Application Support/Bullpen/bullpend.sock
```

## When something is missing

1. The agent finishes the job its own way.
2. It saves a draft with `bullpen feedback --title … --tried … --missing … --instead …`. Leave out paths, names of projects and people, and commands. Bullpen takes out what it recognizes, and it can miss some.
3. The owner lists the drafts with `bullpen feedback` and reads one with `bullpen feedback <draft>`.
4. `bullpen feedback --open <draft>` opens it in the browser as a prefilled GitHub issue. That sends the text to GitHub, so check it for private details first. It becomes public only when the owner submits it.
