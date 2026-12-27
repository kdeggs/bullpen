# 0002: Install the service as a plain launch agent

**Status:** accepted, 2026-12-27

## Context

`SMAppService` is Apple's newer way to register a background service. Developers report that it can fail to start a service that has no Apple-issued signature, and Bullpen isn't signed with a Developer ID yet.

## Decision

The app and the command both install the same property list in `~/Library/LaunchAgents`.

## Consequences

- Source builds and unsigned builds behave alike, and the command works without the app.
- We have to handle updates and removal ourselves.
- launchd slows background jobs by default and ends their child processes with them. The service must set its process type and give renders their own process group.
- Look at this again when releases are signed.
