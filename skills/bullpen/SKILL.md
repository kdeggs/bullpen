---
name: bullpen
description: Shares this Mac between renders with the bullpen command. Use before starting a render, a video export or any other long GPU job on a Mac that has Bullpen, to wait for room, queue the job, follow it, or pick up a render that an earlier session started.
---

# Bullpen for scripts and AI agents

Several sessions may be rendering on this Mac. Bullpen puts their jobs into one queue and runs as many at once as the limits allow.

If the user or the project says how to use Bullpen, follow that. Otherwise it's up to you, and you can use any of these commands on its own. If you already have a working script, the first line of this table is all you need.

| You have | Use |
| --- | --- |
| Your own script | `bullpen turn -- ./render.sh` waits until there's room, then runs the script unchanged |
| A command whose progress and log you want to follow | `bullpen run -- <command>` |
| A long render, or several | `bullpen add -- <command>` adds it to the queue and returns right away |
| A render that is already running | `bullpen watch <folder> --once` counts its frames. With `--frames 1-240` it also estimates the time left |

`bullpen <command> --help` lists the options, and most commands can print JSON with `--json`.

## Long renders

Add the job, then run `bullpen wait <job> --timeout 9m` in the background. Exit codes:

- `0` completed
- `1` failed. `bullpen log <job>` shows what happened, and `bullpen log <job> --output` shows what the program printed
- `4` needs approval. Tell the user, because the test frames are for them to look at
- `5` the wait timed out, and nothing needs the user yet. The output says whether the job is rendering or still waiting. Run `wait` again
- `6` cancelled. If the reason asks for changes, make them and add the job again. Otherwise, ask before you start it again
- `7` needs attention, so running `wait` again won't help. The output says what has to happen first. Often there's already a file with the same name, and then you should ask the user before you run `bullpen resume <job> --replace`

For several jobs, `bullpen wait 12 13 14` waits for all of them, and `--next` returns as soon as one ends or needs attention. It then prints the command that waits for the rest.

The service runs the job, so it continues even after your session ends.

**Blender:** add the usual command, `bullpen add -- blender -b shot.blend -a`. It needs Blender 4.5 or newer.

- Bake simulations first, because Bullpen may render a frame without the ones before it. It warns about most simulations that aren't baked, but it can't tell for Geometry Nodes.
- Once the scene is loaded, `bullpen show <job>` lists any warnings about it. Read them.

**Any other renderer:** give the command for one frame and say which frames to render, as in `bullpen add --frames 1-240 --to frames -- ./render.sh --frame {frame} --out {into}`.

- The command has to save its files in the folder that Bullpen fills in for `{into}`. That way, Bullpen can retry, resume and pause between frames.
- Put the frame number into the name of each file, such as `frame_0042.png`. All frames end up in the same folder.
- `bullpen plugins` lists other programs that work the way Blender does, along with their usual command. Only the user can add one.

**For every job:**

- If you know how long it takes, add an estimate such as `--estimate 40s`. A quick job can then run between two frames of a longer render.
- If a file in your command, such as the scene or a script, is saved again while the job waits, the job renders the newer version and Bullpen tells you once it starts. Images, videos, audio and files that aren't in the command only count if you add them with `--input colors.json`. This works with `turn` too.
- To add a job that waits for your word, use `--priority hold`. `bullpen resume <job>` lets it go.
- `add` and `run` only pass on `PATH` from your environment. If the job needs another variable, name it with `--env NAME`. A script that runs with `turn` keeps all of them.

## Your own script

`bullpen turn` returns the exit code of your script. If it returns 6 and says that the job was cancelled before it started, your script didn't run. Stop there and don't render without Bullpen. Ask the user before you start it again. Bullpen can't start your script by itself, so you can't resume it or add it again. Run it once more instead.

**Using the GPU only for the render step:** this helps if building the scene and rendering it are separate programs, and building takes a good part of the time. Start the script with `bullpen turn --cpu --memory 18GB -- ./build-and-render.sh`, and inside it, render with `bullpen turn --gpu -- ./render.sh`. Only that step waits for the GPU and holds it. It uses the memory of the job around it, so give the outer command the amount that the render needs. Without one, a new script waits until it can run alone. If one program does both, such as a single Blender, use plain `bullpen turn`.

## A script with its own frame loop

If your script runs with `bullpen turn` and renders several frames, call `bullpen checkpoint` between them. It returns right away, unless a quick job is waiting to run in between. If it returns 6, the job was cancelled and your script should stop.

## A script that makes an image

Once your script has saved an image, such as a look test, it can call `bullpen image look.jpg` to show it with the job. If that isn't possible, the command says why and still returns 0, so it never makes the script fail. After `bullpen turn` has returned, add the number of the job, as in `bullpen image graded.jpg --job 12`. `bullpen turn` prints that number on standard error when it starts the script, as in `Starting job 12: ./render.sh`, and the script has it in the variable `BULLPEN_JOB`.

**To compare versions of an image,** give every version the same `--name` and say in `--note` what is different, as in `bullpen turn --name "Poster" --note "Camera closer" -- ./look.sh`. The app shows images with the same name from the same project next to each other, and the user can compare any two of them. Save each version to its own file. If you overwrite one, only a small copy of it is left.

## Picking up work

1. **Find the job.** `bullpen status` lists the queue, and `bullpen show <job>` has the note, command, folder and progress of one job. `bullpen history` finds older ones, as in `bullpen history opening --failed`.
2. **Resume it.** `bullpen resume <job>` works for jobs that are paused, failed or cancelled. A job that renders frame by frame keeps its finished frames, while any other command starts again from the beginning.
3. **Run it again with changes.** `bullpen again <job> --frames 10 --to <folder>` adds the same job once more, with the variables it had. Without `--to`, it uses the same output folder, which is refused while the earlier job hasn't ended. With another folder, the copies of the frames get a new one too, unless you name it with `--copy-to`.
4. **Check the frames.** `bullpen check <folder>` flags frames that are damaged, transparent, solid or unusually slow, sudden jumps, and gaps in the sequence. It can't know which frames should be there before the first one or after the last. To redo some, use `bullpen rerender <job> 95,143`. A flag is only a hint, so ask the user before you re-render a frame just because it looks unusual.
5. **Finish it.** `bullpen export <folder> --fps 24 --format h264:1080p` turns the frames into a video. To run something when a job ends, add it with `--then './done.sh {state} {folder}'`.
6. **Leave a note** for the next session: `bullpen note <job> "Night version. Check frame 88"`.

The same agent in the same project counts as one submitter, so a job from an earlier session is yours. The project is the Git repository you run the command in, or else the folder.

## Other people's jobs

Never stop a render you didn't start, whether it runs in Bullpen or not. You can only change your own jobs. For anything else, Bullpen asks the owner of the Mac:

```
bullpen priority 14 first --why "The noon review needs this card. It takes about 25 minutes"
```

1. Say why in one or two sentences, because the owner reads it before deciding.
2. The command returns right away with exit code `4` and the number of the request. Nothing changes until the owner answers in the app. If you use `bullpen add` to go ahead of others, the job is added first and the command returns `0`, and only its place has to be approved.
3. Tell the user that you asked, and continue with something else.
4. `bullpen requests` shows the answer. If a job it was about ends in the meantime, the request ends with it, so ask again if it still matters.

If the message says "Not allowed", nothing was requested. It tells you what to do instead, or that only the owner can do it, and then you should tell the user.

Two things are up to the user:

- **Settings:** don't change `bullpen settings` unless the user asks you to.
- **Updates:** `bullpen update` shows whether there's a newer version. Only the owner can install it, but you can ask with `bullpen update --install --why "…"`.

## When something doesn't work

- **The service can't be reached** (exit code 3, or 125 from `turn`): the message says what to change. If the user didn't ask for Bullpen, do the work without it. Check that the message is there first, because your script can return 125 too, and then it has already run.
- **Bullpen doesn't recognize you:** add `--as "Your name"` to commands that change something.
- **Blender exits with code 134 and mentions `MetalKernelPipeline`:** Blender 5.2 sometimes crashes while it prepares the GPU. Bullpen retries its own jobs automatically. In your own script, set `CYCLES_METAL_DISABLE_BINARY_ARCHIVES=1` for Blender, or start it again.
- **Something is missing:** finish the work your own way, then save a draft for the user with `bullpen feedback --title "…" --tried "…" --missing "…" --instead "…"`. This doesn't post anything.

Leave out paths, commands, and the names of projects and people. Bullpen removes what it recognizes, but it can't know every name.
