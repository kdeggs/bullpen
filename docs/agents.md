# How agents fit in

Bullpen treats an AI agent like anyone else who submits jobs. This page describes the intended behavior. The command isn't released yet.

## Using Bullpen is a choice

An agent with a working render script should keep it. The smallest useful step is to wait until the Mac has room before starting. A person or a project can ask for more, in their own `AGENTS.md` or `CLAUDE.md`.

## One set of instructions

The skill, which is still to be written, will follow the shared [Agent Skills](https://agentskills.io/specification) format, so the same file will work in Claude Code and Codex. `bullpen guide` will print the same text for any other agent.

## When something is missing

1. The agent finishes the job its own way.
2. It runs `bullpen feedback`, which saves a draft: what it tried, what was missing and what it did instead. Paths, project names and commands are left out.
3. The person reads the draft and decides whether to open an issue with it.

Agents don't post issues themselves unless the owner turns that on, because issues can be public.
