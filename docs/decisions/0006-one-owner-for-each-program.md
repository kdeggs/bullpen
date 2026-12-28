# 0006: One owner for each program, on record before it runs

**Status:** accepted, 2026-12-27

## Context

A person can pause, resume or cancel a job at any moment, while the scheduler wants the same job to stop, close or go on. Its program may be starting, rendering or closing just then, and the service itself can end between any two steps.

Two mistakes would break the promises Bullpen makes: acting on a program from two places at once, and losing track of a program that still uses the GPU.

## Decision

- Each job with a program has one task, and only that task starts, asks and closes the program. The one thing others may do is interrupt it, which can happen at any moment and any number of times.
- Everyone else leaves a wish. What a person wants is saved with the job right away. What the scheduler wants is kept in memory. The task acts on both between two steps.
- A job takes up its place until its program is gone, whatever its state says.
- A program is started suspended, saved with the job, and only then allowed to run. If it can't be saved, it never runs. If the service ends in between, macOS ends the suspended program.
- What a program started counts as part of it. When the program fails or is stopped, that is ended with it. When a command that runs as one piece ends well, its job waits for what is still running.
- File work and starting a program happen apart from the job and have a time limit. When a drive doesn't answer, the job closes its program, gives its place back and is tried again later.
- After a restart, a program that is still running counts until it is gone. The one exception is a script that stands still at its checkpoint. It is on record as standing still before its place goes to anybody else, and until right before it hears that it may go on. Bullpen looks up the process number together with its start time and the current session of the Mac right before any signal, so a signal can't reach another program with the same number.

## Consequences

- A cancel shows at once, and the next job starts a moment later, when the GPU is really free.
- A command that runs as one piece can't be asked how it ended after the service restarts. The job is paused then, and a person decides whether to run it again.
- Every start costs one write to the queue file. For a command that starts once per frame, that is a few milliseconds each time.
