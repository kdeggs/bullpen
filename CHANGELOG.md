# Changelog

Notable changes to Bullpen. The format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and versions follow [Semantic Versioning](https://semver.org).

## [Unreleased]

### Added

- Scheduler: decides which jobs may start, when a long render pauses for a short one, and why every other job waits.
- Message formats between the service and its clients, with fixed exit codes for scripts.
- Service core: keeps the queue on disk, runs jobs side by side, and picks up where it was after a crash. Not reachable yet.
- Blender driver: one open Blender renders frame by frame, so another job can run in between.
- Frame files: every PNG, JPEG, TIFF and OpenEXR frame is read in full before it counts as finished, and never overwrites another file.
- Mac readings: memory, power, GPU use by program, GPU resets and renders started outside Bullpen.
