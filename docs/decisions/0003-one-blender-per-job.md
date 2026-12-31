# 0003: Keep one Blender open per job and stage every frame

**Status:** accepted, 2026-12-27. To be confirmed on a real render before the app starts.

## Context

Short jobs should fit between the frames of a long one. Restarting Blender for every frame reloads the scene each time. Pausing Blender with signals is untested with its graphics work. Blender also writes frames straight to their final path, so a crash can leave a broken file that looks finished.

## Decision

A small Python driver inside Blender renders one frame, reports it and waits for the next instruction. Each frame goes to a staging folder on the same disk, is decoded in full, then moved into place.

## Consequences

- A break costs no reload while there is memory for both programs.
- A frame counts as done only when Bullpen has read it.
- Simulations that aren't baked may differ when frames are rendered one at a time. Bullpen warns before the first frame if it finds one. A mode that renders the whole range in one go could follow.
- One movie file can't be built this way, so jobs must save image sequences.
