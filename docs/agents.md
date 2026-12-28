# How agents fit in

Bullpen treats an AI agent like anyone else who submits jobs.

## Using Bullpen is a choice

An agent with a working render script should keep it. The smallest useful step is to put `bullpen turn --` in front of it, which waits until the Mac has room. A person or a project can ask for more, in their own `AGENTS.md` or `CLAUDE.md`.

## One set of instructions

The [skill](../skills/bullpen/SKILL.md) follows the shared [Agent Skills](https://agentskills.io/specification) format, so the same file works in Claude Code and Codex. `bullpen guide` prints the same text for any other agent. A test checks that every command in it exists.

This repository is also a Claude Code plugin with that skill in it.

## Who submitted a job

Claude Code and Codex are recognized by the variables they set for the commands they run. Any other agent can say its name with `--as`, or in the variable `BULLPEN_AS`.

The same agent in the same project counts as the same sender, also in a new session, so it can go on with its own work. A project is the Git repository, or the folder if there is none. An agent can't change, stop or overtake somebody else's job. The owner of the Mac can do all of that. This prevents mistakes. It isn't a security barrier, because agents run under the owner's account.

## Sandboxes

An agent's sandbox may keep the command from reaching the service. The command then says so, with exit code 3, or 125 from `bullpen turn`. In Claude Code, add this path to `sandbox.network.allowUnixSockets` in its settings:

```
~/Library/Application Support/Bullpen/bullpend.sock
```

## When something is missing

1. The agent finishes the job its own way.
2. It runs `bullpen feedback`, which saves a draft: what it tried, what was missing and what it did instead. Leave out paths, names of projects and people, and commands. Bullpen takes out what it recognizes, and it can miss some.
3. The person reads the draft with `bullpen feedback`, and can open it as a filled-in GitHub issue to read closely and submit there.

Nothing is ever posted by the command itself.
