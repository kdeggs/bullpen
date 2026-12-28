# 0004: Try a break before asking for it

**Status:** accepted, 2026-12-27

## Context

The first scheduler had one set of rules to ask a render for a break and another to start jobs. The two disagreed in small ways, so renders stopped for jobs that then couldn't start. A review and an independent set of tests found 18 such faults.

## Decision

- Before asking for a break, the scheduler runs its own next round as if the render had stopped. It only asks if the job really starts in that round.
- It plans one break at a time, and none while a program is closing.
- Go first comes before next in line, because it may interrupt any render.
- A render is measured before a quick job may interrupt it.

## Consequences

- One set of rules decides everything, so a new rule can't be forgotten in one place.
- A decision runs a handful of rounds instead of one. In a release build on an M5 Pro it took 0.03 ms with 10 jobs and 0.23 ms with 60.
- Known limit: with several programs open on breaks at once, one is now and then closed without need, and loads again. In 600 simulated busy days with 34,444 jobs that happened 4 times and cost 185 seconds in all. No frame is lost, and the limits on graphics jobs and memory were never exceeded. Avoiding it would take planning several closes ahead, which isn't worth the extra rules.
- `BULLPEN_NIGHTS=4000 make test` has to pass after any change to the scheduler.
