# Plug-ins for render programs

A plug-in teaches Bullpen to render with one more program, frame by frame. Jobs with that program can then pause between frames, resume, retry, render single frames again and report progress, as Blender jobs do.

It is a folder with two things in it: `plugin.json`, which says what the plug-in is for, and a driver, which is a program in any language. The driver runs in place of the render program. Bullpen asks it for one frame after the other, and it answers.

You may not need one. If your program can render a single frame from the command line and starts quickly, [give Bullpen the command for one frame](../README.md#what-works-today). A plug-in pays off when loading the scene takes long, because the program stays open from the first frame to the last.

## Try the sample

[`Programs/sample`](../Programs/sample) is a small working plug-in in Python, without any other library. Its driver draws the pictures itself, so there is nothing else to install.

```bash
bullpen plugins add Programs/sample
bullpen run -- sampler Programs/sample/scene.json
```

The frames go to `Programs/sample/frames`, as the scene says. Copy the folder to start your own.

## The folder

```
sample/
  plugin.json
  driver.py
```

```json
{
  "format": 1,
  "name": "Sample",
  "version": "1.0",
  "programs": ["sampler"],
  "driver": ["./driver.py"],
  "gpu": false
}
```

| Key | Needed | Value |
| --- | --- | --- |
| `format` | Yes | `1`. The number changes when plug-ins have to be written differently. Bullpen refuses a newer one than it knows |
| `name` | Yes | What people call it: up to 50 letters, numbers, spaces and `- _ . +`, without a dot at the start. A new version has the same name |
| `version` | Yes | Text of up to 50 characters, such as `"1.0"`. People see it, and Bullpen doesn't compare it |
| `programs` | Yes | The command names it takes, without folders. `["sampler"]` takes `sampler`, `/opt/bin/sampler` and `Sampler` |
| `driver` | Yes | The command that runs in place of the program, word by word |
| `gpu` | No | Whether jobs with it usually need the GPU. `true` if it is missing. `--cpu` or `--gpu` on a job counts first |

Bullpen ignores keys it doesn't know. If a value is missing or wrong, it says which one.

**The driver command.** A word that begins with `./` is a file in the plug-in's folder. Every other word stays as it is, so `["python3", "./driver.py"]` looks for `python3` in the `PATH` of the job. If the first word is a file of the plug-in, it has to be executable.

**Names that are taken.** `blender`, `ffmpeg`, `bullpen` and `bullpend` can't be used, and neither can names that begin with `blender-` or `ffmpeg-`. Two plug-ins can't take the same program.

**What may be in the folder.** Files, folders, and links that stay inside the folder. Up to 500 MB and 10,000 files.

## Add and remove it

```bash
bullpen plugins                        # list them
bullpen plugins add <folder>
bullpen plugins add <folder> --replace # put another version in the place of the one before
bullpen plugins remove <name>
```

The app has the same under Settings.

A driver is a program that runs under your account, so only the owner of the Mac adds or removes a plug-in. An agent that tries gets exit code 4 and a sentence that says who can do it. This keeps agents from mistakes. Like the other rules about who may do what, it isn't a barrier for a program that says that it is you.

Bullpen copies the folder into its own, so changes to yours do nothing until you add it again with `--replace`. That has to wait while a job renders with the old version. A plug-in that unfinished jobs need can't be removed.

A job belongs to a plug-in from the moment it is added. If the plug-in is missing later, the job waits and says so, and goes on once it is back.

## How the driver starts

For `bullpen add -- sampler scene.json`, Bullpen runs:

```
<plug-in>/driver.py sampler scene.json
```

The whole command of the job comes after the driver, with the name of the program first. What the options mean is up to the driver.

- **Folder:** the one the job was added from, so relative paths in the command work. Your own files are beside the driver, not here.
- **Variables:** `PATH` and the ones that the sender named with `--env`, along with `HOME`, `USER`, `LOGNAME`, `SHELL`, `TMPDIR`, `LANG` and `LC_ALL`. `BULLPEN_JOB` is the number of the job, and `BULLPEN_LOOKS` a folder for `look` below.
- **Descriptor 3:** what Bullpen asks. Read from it.
- **Descriptor 4:** what the driver answers. Write to it.
- **Standard output and errors:** go to the log of the job, `bullpen log <job> --output`. Print there whatever helps people.
- **Standard input:** empty.

The driver leads a process group of its own. Programs that it starts should stay in that group. Bullpen ends all of them when the driver ends.

## Messages

Each message is one JSON object on one line, in UTF-8, with a line break at the end. Send it at once, and don't leave it in a buffer. A line can have up to 16 MB. Bullpen skips events it doesn't know and lines that don't begin with `{`. A line that does and isn't valid JSON, for example with `NaN` or text that isn't UTF-8, counts as a failure. Read its messages with a JSON parser: the order of the keys can change, and a path can come as `\/shots\/frames`. Your driver should ignore keys it doesn't know, too.

### From Bullpen

**`render`** asks for one frame:

```json
{"do": "render", "frame": 12, "into": "/shots/frames/.bullpen/staging/12/"}
```

`into` is an empty folder for the files of this frame. Bullpen never asks for the next frame before the answer to this one. Frames can come in any order, and one can come again.

**`quit`** says that there is nothing more to render:

```json
{"do": "quit"}
```

Quit within 20 seconds, with code 0. After that, Bullpen ends the driver.

### From the driver

**`ready`** comes once, when the scene is loaded and the first frame can render. That may take as long as it needs.

```json
{"event": "ready", "program": "Sampler 1.0", "first": 1, "last": 240, "folder": "/shots/frames", "files": ["/shots/scene.json"]}
```

Every key but `event` can be left out. Leave out what you don't know, and never guess, because people see these values as facts.

| Key | Value |
| --- | --- |
| `program` | Name and version of the render program, such as `"Sampler 1.0"` |
| `first`, `last`, `step` | Whole numbers of up to 1,048,574: the frames of the scene, 1,000,000 of them at most. `step` is 1 if it is missing. A job that names its own frames doesn't use them |
| `folder` | Where the scene would save its frames, as a whole path. A job with `--to` doesn't use it |
| `files` | Whole paths of the scene and everything it reads, the scene first. Bullpen notices when one of the first 20,000 changes, or fewer if their paths are longer than 2 MB together |
| `width`, `height` | Whole numbers, in pixels |
| `sizeOfEveryFile` | `true` if every file that is saved has exactly this width and height. A frame with another size then counts as failed |
| `format` | Such as `"PNG"` |
| `bitDepth` | A whole number of bits per channel, such as 16 |
| `fps` | Frame rate, up to 1,000 |
| `engine` | The renderer inside the program, if it has more than one |
| `samples` | A whole number: samples per pixel |
| `device` | `"GPU"`, `"CPU"` or `"GPU and CPU"` |
| `noiseThreshold`, `denoiser`, `shutter`, `color` | A number, a text, a number (the part of a frame that the shutter is open) and a text. Shown with the settings of the scene |
| `look`, `lookName` | For files that hold light, such as OpenEXR: the whole path of a picture that says how the scene shows it, and the name of that view, such as `"AgX, Punchy"`. [Decision 0008](decisions/0008-blender-writes-down-its-own-look.md) describes the picture. Save it in the folder that `BULLPEN_LOOKS` names, under a name that changes with its contents. A picture anywhere else isn't used |

Without frames from the scene or from the job, the job fails and asks for a range. The same goes for the output folder.

**`failed`** in place of `ready` says that this scene can't render at all. The job fails with this sentence, without retries:

```json
{"event": "failed", "message": "scene.json has no camera"}
```

**`progress`** says how far a frame is. It is optional. Bullpen uses it for the time left. Two a second are plenty.

```json
{"event": "progress", "frame": 12, "sample": 40, "samples": 128}
```

Both are whole numbers. If your program counts something else, such as tiles or percent, use that.

**`wrote`** says that every file of the frame is saved and closed:

```json
{"event": "wrote", "frame": 12, "files": ["0012.png"]}
```

`files` are paths inside `into`. They are there for people who read along. Bullpen takes everything it finds in the folder.

**`failed`** with a frame says that this one didn't work, and that the driver is ready for the next:

```json
{"event": "failed", "frame": 12, "message": "Out of memory"}
```

Bullpen asks for the frame again, as often as the owner's settings say. If every retry fails, it sets the frame aside and goes on.

Write each `message` as one plain sentence without a period at the end. People read it in the app and in the log.

## Saving a frame

1. Save the files into `into`. Each needs the frame number in its name, or the next frame finds the name taken. Files in subfolders end up in the same subfolders of the output folder. Links aren't accepted.
2. Keep temporary files somewhere else. Everything in the folder becomes a part of the frame.
3. When all files are closed, save an empty file named `.finished` beside them. It says that the frame is whole, even if nobody hears step 4.
4. Send `wrote`.

Bullpen then reads PNG, JPEG, TIFF and OpenEXR files in full. A damaged one counts as a failed frame. Of other formats it only knows that the file is there and isn't empty. The files move into the output folder after that. Never save there yourself.

## When something goes wrong

**The driver ends or crashes.** Bullpen starts it again and asks for the same frame. That counts as a retry. After the last retry of a start, the job fails.

**A message has a wrong value,** such as `"width": "wide"`. In `ready`, the job fails and names the key. In `wrote` or `failed`, the frame counts as failed. Such a `progress` is skipped.

**The job is cancelled in the middle of a frame.** The driver and what it started get `SIGINT`, some seconds later `SIGTERM`, and then `SIGKILL`. The frame is lost. There is nothing to clean up in `into`.

**The job pauses.** The driver hears nothing and waits for the next question. If its memory is needed, it gets `quit`, and a new one starts later.

**Bullpen goes away,** such as for an update or after a crash. Reading from descriptor 3 then ends, and writing to descriptor 4 fails. The driver has to:

1. finish the frame it is on,
2. save `.finished`,
3. quit.

The next Bullpen waits for that and uses the frame. Two details matter here. Writing to a closed channel sends `SIGPIPE`, which ends most programs unless they ignore it. A shell that ignores it keeps the text and may add it to the next thing it writes, so let it quit as soon as a message can't be sent. And a driver that doesn't notice the end of descriptor 3 runs forever and holds up the queue.

## Try a driver by hand

A shell can stand in for Bullpen:

```bash
mkdir -p /tmp/try
(echo '{"do": "render", "frame": 1, "into": "/tmp/try"}'; echo '{"do": "quit"}') \
    | ./driver.py sampler scene.json 3<&0 4>&1
```

You see every event, and the frame is in `/tmp/try`.

## Checklist

- [ ] `ready` comes only after the scene is loaded, with the right frames and whole paths.
- [ ] A scene that doesn't exist gives `failed` with a sentence that helps, and the driver quits.
- [ ] Frames come out right in any order, such as 5, 1, 5.
- [ ] Nothing but the files of the frame is in `into`, with `.finished` as the last one.
- [ ] A frame that fails leaves the driver ready for the next one.
- [ ] `quit` ends the driver, and everything it started, within 20 seconds.
- [ ] If descriptor 3 closes in the middle of a frame, the frame is still finished, `.finished` is there, and the driver quits.
- [ ] In Bullpen: `bullpen add`, then `bullpen pause` and `bullpen resume` in the middle. No finished frame renders twice.
- [ ] `bullpen rerender <job> 3` renders only that frame.
- [ ] `bullpen show <job>` shows the program, the size and the progress as they are.

[`Programs/sample/test_driver.py`](../Programs/sample/test_driver.py) tests most of this without Bullpen.
