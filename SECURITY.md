# Security

## Reporting a problem

Don't open a public issue for a security problem. Use **Report a vulnerability** on this repository's Security tab. While the repository is private, contact its owner directly.

## What to expect from Bullpen

- The background service listens on a socket that only your user account can open. It doesn't listen on the network.
- Bullpen runs the commands you give it, with your permissions. Treat a job from someone else like any script from someone else.
- Asking the owner before one agent changes another's job prevents mistakes. It isn't a security barrier, because agents run under your account.

Only the newest release gets security fixes.
