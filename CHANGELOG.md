# Changelog

Notable changes to Bullpen. The format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and versions follow [Semantic Versioning](https://semver.org).

## [Unreleased]

### Added

- Scheduler: decides which jobs may start, when a long render pauses for a short one, and why every other job waits.
- Message formats between the service and its clients, with fixed exit codes for scripts.
