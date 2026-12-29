# 0009: A plug-in is a program that answers one question at a time

**Status:** accepted, 2026-12-29

## Context

Other render programs should get frames, breaks, resume and re-render without a change to Bullpen. People write plug-ins against the format, so it can't change freely later.

A plug-in could be a library that the service loads, a description of command options, or a program of its own. A library can take the queue down with it and ties authors to one language. A description can't keep a scene open between frames.

## Decision

- A plug-in is a folder with `plugin.json` and a driver, which runs in place of the render program and gets the whole command of the job.
- Bullpen and the driver talk in lines of JSON over descriptors 3 and 4, the same way as with Blender. One worker serves both.
- `format` is one whole number. Bullpen refuses a newer one, and ignores keys it doesn't know.
- Bullpen renders from its own copy of the folder. Only the owner of the Mac adds, replaces or removes one.
- The job keeps the name of its plug-in from the moment it is added. Without the plug-in it waits, and never runs as one piece instead.

## Consequences

- A driver that crashes costs one frame, and never the queue.
- Everything that is true for frames of Blender is true for plug-ins: staging, checks, retries and the frame that finishes while the service is away.
- A new message or key can be added within format 1. Anything that breaks a driver needs format 2.
- A driver runs with all the rights of the owner's account. Asking the owner prevents mistakes. It isn't a sandbox.
