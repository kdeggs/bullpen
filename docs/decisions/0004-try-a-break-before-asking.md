# 0004: Try a break before asking for it

**Status:** accepted, 2026-12-27

## Context

A break is a pause between two frames of a long render, so that another job can run.

A break is only worth it if the job it is for can really start. With one set of rules to ask for breaks and another to start jobs, the two disagree in small ways, and renders stop for jobs that then can't start.

## Decision

- Before asking for a break, the scheduler runs its own next round as if the render had stopped. It only asks if the job really starts in that round.
- It plans one break at a time, and none while a program is closing.
- Go first comes before next in line, because it may interrupt any render.
- A render is measured before a quick job may interrupt it.

## Consequences

- One set of rules decides everything, so a new rule can't be forgotten in one place.
- A decision runs a handful of rounds instead of one. That still takes well under a millisecond on average with 60 jobs.
- Known limit: with several programs open on breaks at once, one is now and then closed without need, and loads again. Simulations put it at about once in 150 busy days, and each time costs one extra scene load. No frame is lost, and the limits on graphics jobs and memory always hold. Avoiding it would take planning several closes ahead, which isn't worth the extra rules.
- `BULLPEN_NIGHTS=4000 make test` has to pass after any change to the scheduler.
