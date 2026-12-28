# Talking to the service

Most scripts should run the `bullpen` command with `--json`. This page is for programs that connect to the service directly.

> The service isn't built yet. The message formats below are fixed by tests, and the list of questions is still growing.

## Connection

The service listens on a Unix socket that only your user account can open: `~/Library/Application Support/Bullpen/bullpend.sock`. Set `BULLPEN_HOME` to use another folder. Each message is one line of JSON, up to 4 MB.

## A question and its answer

```json
{"v":"1.0","id":7,"ask":"show","with":{"job":12}}
{"v":"1.0","id":7,"answer":{"job":12,"name":"Opening shot","state":"rendering"}}
```

The answer above is shortened. `id` is a whole number of your choice, and comes back with the answer. A question that needs no details, such as `status`, can leave out `with`.

If the service can't do it, there is a `problem` in place of the `answer`:

```json
{"v":"1.0","id":7,"problem":{"code":"no_such_job","message":"There is no job 12"}}
```

Check `code` in programs and show `message` to people. If the service couldn't read the `id` of your question, `id` is `null`.

## Questions so far

| Question | What it does |
| --- | --- |
| `status` | The whole queue: rendering, in line and lately ended |
| `show` | One job |
| `add` | Put a job in the queue |
| `control` | Pause, resume, cancel, approve, or stop a job after its current frame |

## Rules

- **Versions.** The number before the dot changes only when old clients stop working. The number after it changes when something is added. Check `v` before reading the rest.
- **Newer services.** Ignore fields you don't know, and expect new words in `state`, `based_on` and `code`. A job has ended when it has `ended_at`. Treat an unknown state that has ended, and an unknown `code`, as a failure.
- **Unknown values are left out.** They are never zero or a guess.
- **Times** are ISO 8601 in UTC, to the second. Lengths of time are in seconds, and sizes in bytes.
- **Forecasts** are always a range, and say what they are based on.
- **Frames** are text, such as `1-240`, `1,60,120` or `1-100x10`.
