# 0005: Check folder access before a job starts, and run as a Standard agent

**Status:** accepted, 2026-12-27

## Context

macOS asks the person before a background program may open Documents, Desktop, Downloads or an external drive. Measured with a small launch agent on macOS 27.3:

- The program stands still inside the call that opens the folder until someone answers the prompt. There is no error and no time limit.
- The answer is remembered for that exact program. An unsigned program that is built again is a new program, and macOS asks again.
- A launch agent marked `Background` or `Adaptive` does the same work about 2.5 times slower than one started in Terminal. `Standard`, `Interactive` and no mark at all are within 3%.

## Decision

- The service opens a job's folders in a separate helper, with a time limit, before the job may start. A job that is waiting for the prompt says so.
- The service is installed as `Standard`.

## Consequences

- A prompt can never freeze the queue, only the job that needs the folder.
- People see the prompt when they add a job, not hours later.
- Until releases are signed, each update can bring the prompt back. The message says that this is expected.
