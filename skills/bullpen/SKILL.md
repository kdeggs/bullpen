---
name: bullpen
description: Shares this Mac between renders with the bullpen command. Use before starting a render, a video export or any other long GPU job on a Mac that has Bullpen, to wait for room, queue the job, follow it, or pick up a render that an earlier session started.
---

# Bullpen for scripts and AI agents

Several sessions may render on this Mac. Bullpen makes sure they don't start on top of each other.

Follow what the user and the project say about using Bullpen. Otherwise it is your choice, and each command works on its own. A script that works needs nothing but the first line of this table.

| You have | Use |
| --- | --- |
| Your own script | `bullpen turn -- ./render.sh` waits until there is room, then runs it unchanged |
| A command that needs a log, retries and resume | `bullpen run -- <command>` |
| A long render, or several | `bullpen add -- <command>` puts it in the queue and returns |
| A render that is already running | `bullpen watch <folder> --once` says how far it is |

`bullpen <command> --help` lists the options. Add `--json` to any command that reports something.

## Long renders

Add the job, then run `bullpen wait <job> --timeout 9m` in the background. Exit codes:

- `0` completed
- `1` failed. Read `bullpen log <job>`, and `bullpen log <job> --output` for what the program printed
- `4` needs approval. Tell the user, because the test frames are for them to look at
- `5` still running, so run it again
- `6` cancelled. If the reason asks for changes, make them and add the job again. Otherwise ask before you start it again
- `7` can't go on until somebody does something, such as resuming it. The output says why, and running `wait` again won't help. Often a file is in the way: ask the user before you use `bullpen resume <job> --replace`

A job belongs to Bullpen and goes on when your session ends.

Give Blender jobs as usual: `bullpen add -- blender -b shot.blend -a`. For any other renderer, write the command for one frame and say which frames: `bullpen add --frames 1-240 --to frames -- ./render.sh --frame {frame} --out {into}`. Then Bullpen can retry, resume and pause between frames. The command has to save into the folder that replaces `{into}`. `bullpen plugins` lists other programs that work as Blender does, with their usual command. Only the user can add one.

If you know how long a job takes, say so with `--estimate 40s`. A quick job can then run between two frames of a long render.

Only `PATH` is passed on to a job. Name anything else it needs with `--env NAME`.

## A script with its own frame loop

Call `bullpen checkpoint` between two frames. It returns at once, or after a quick job has run. If it returns 6, the job was cancelled and the script should stop.

## Picking up work

1. `bullpen status` lists the jobs, and `bullpen show <job>` has the note, command, folder and progress.
2. `bullpen resume <job>` goes on with a job that is paused, failed or cancelled. Finished frames aren't rendered again.
3. `bullpen check <folder>` finds damaged, empty, jumping or slow frames, whoever rendered them. `bullpen rerender <job> 95,143` renders only those again. A flag is a hint, not a verdict: ask the user before you render a frame again only because it looks unusual.
4. `bullpen export <folder> --fps 24 --format h264:1080p` makes a video from finished frames, and `--then './done.sh {state} {folder}'` on a job runs something once it has ended.
5. Leave a note for the next session: `bullpen note <job> "Night version. Check frame 88"`.

The same agent in the same project counts as the same sender, so a job from an earlier session is yours.

## Other people's jobs

Never stop a render you didn't start, inside or outside Bullpen. Bullpen lets you change only your own jobs. If you ask for more, the owner of the Mac decides:

```
bullpen priority 14 first --why "The noon review needs this card. It takes about 25 minutes"
```

It returns at once with exit code `4` and the number of the request, and nothing changes until they answer in the Bullpen app. `bullpen add` with a place ahead of others adds the job, returns `0`, and asks for the place. `bullpen requests` shows the answer. A request is over when a job in its question ends. Ask again if it still matters. Say why in one or two sentences, tell the user that you asked, and go on with something else. Don't change `bullpen settings` unless the user asks for it. `bullpen update` shows whether there is a newer version. Only the owner installs it, and `bullpen update --install --why "…"` asks them.

## When something doesn't work

- **The service can't be reached** (exit code 3, or 125 from `turn`): the message says what to change. If the user hasn't asked for Bullpen, do the work without it.
- **You aren't recognized:** add `--as "Your name"` to commands that change something.
- **Blender ends with code 134 and names `MetalKernelPipeline`:** Blender 5.2 sometimes crashes while it gets the GPU ready. A Bullpen job tries again by itself. In your own script, set `CYCLES_METAL_DISABLE_BINARY_ARCHIVES=1` for Blender, or start it again.
- **Something is missing:** finish the work your own way, then save a draft for the user. Nothing is posted.

```
bullpen feedback --title "Read a frame list from a file" \
    --tried "Add a job for 37 single frames that a script had written to a text file" \
    --missing "The --frames option takes numbers and ranges, not a file" \
    --instead "Turned the list into ranges"
```

Leave out names of projects and people, paths and commands. Bullpen takes out what it recognizes, and it can't know every name.
