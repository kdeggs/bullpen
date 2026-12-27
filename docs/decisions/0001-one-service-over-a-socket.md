# 0001: One background service, reached through a Unix socket

**Status:** accepted, 2026-12-27

## Context

The app, the command, scripts and agents must share one queue, and renders must go on when the app is closed. A web app and an MCP server may follow.

## Decision

A per-user service, `bullpend`, owns all state. Clients send versioned JSON over a Unix socket that only the same user can open.

## Consequences

- Any language can be a client. XPC would tie clients to Apple's frameworks.
- Sandboxed agents may be refused the socket. The command must recognize this and say what to change.
- Messages are a public interface, so changes have to stay compatible.
