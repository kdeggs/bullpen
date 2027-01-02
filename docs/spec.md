# Bullpen 1.0 specification

What the first release has to do, and how each part is tested. Words for people follow [the voice guide](voice.md).

Bullpen queues, runs, watches and checks renders. It comes as a standalone Mac app and a command line tool that share one queue. It works with any render program that can run from a command, and every piece of it can be used on its own.

## Who it is for and why

Renders that share one Mac get in each other's way. Two that start together can reset the GPU and damage frames in both. Each script or AI session handles crashes, resuming and progress alone, and none of them can see the others.

| Who | What they need from Bullpen |
| --- | --- |
| **The owner of the Mac** | See every render in one place, trust that long ones survive the night, and decide when jobs compete |
| **A script that already works** | Wait until the Mac has room, and change nothing else |
| **An AI agent** | Submit a job, learn when it ends, and pick up work that another session started |
| **A contributor** | Add a render program or fix a bug without needing the author's Mac or files |

**Goals**

1. Renders on one Mac stop colliding, whoever starts them.
2. A finished frame is never lost.
3. A short job doesn't wait hours behind a long one.
4. Anyone can see what is running, what is next, why something waits and when it should finish.
5. Using one piece is as good as using all of it.

What version 1 doesn't try to do is listed under "Left out of version 1".

## Ground rules

1. **Standalone.** Nothing in the app names or assumes a particular project, film or person. It ships empty, works from a fresh install and doesn't need an AI tool.
2. **Any Apple silicon Mac.** Laptop or desktop, on macOS 26 or newer. Bullpen detects the hardware and shows only what applies, so a Mac mini has no battery settings.
3. **Every piece is optional.** Using one feature never requires another. Renders started outside Bullpen are left alone.
4. **Real data only.** Every number comes from the Mac, the frame file, the render program or the user. Bullpen never makes one up. If a Mac or program can't supply it, it isn't shown.
5. **Forecasts are labeled.** Time left and disk space needed have to be predicted. Each says what it is based on, and stays hidden until three frames are done, or there is a past render, a trial frame or a time from the sender to go by.
6. **Complete or left out.** No dead buttons, no "coming soon". A feature ships when it works from start to finish.

## Use only the piece you need

Each row works alone, from the app or from one command. An existing workflow can adopt one row and keep everything else as it is.

| Piece | What it does | What changes in your workflow |
| --- | --- | --- |
| **Watch** | Shows frames, timing and progress for a render that is already running | Nothing. Point it at the output folder |
| **Take a turn** | Waits until the Mac has room, then starts your own script | Put `bullpen turn` in front of the script |
| **Run** | Waits for room, then runs one command with a log, progress, retries and resume | Put `bullpen run` in front of the command |
| **Queue** | Lines up many jobs and decides what can run together | Submit jobs to Bullpen instead of starting them |
| **Check** | Looks through a folder of frames for problems | Nothing. Works on any finished frames |
| **Export** | Exports frames and audio to video files | Nothing. Works on any finished frames |
| **Mac stats** | Shows or returns live readings for this Mac | Nothing |

## Features in version 1

### Queue and running

- Add, reorder, pause, resume and cancel jobs, or stop a job after its current frame.
- Make a job wait for another job.
- Resume without re-rendering finished frames, after a crash, a restart or a power cut.
- Retry a failed job a set number of times, then stop and say why.
- Render a few test frames first and wait for approval, if the job asks for it.
- Choose the frame order: in sequence, or every Nth frame first for an early look at the whole shot.
- Save settings as a preset and reuse them.
- Keep rendering when the app window is closed.

### Priority and quick jobs

A 30-second test shouldn't wait hours behind a long render. Automatic handles this with no setup, and there is a manual choice at every level.

| Level | Choices |
| --- | --- |
| This Mac | Automatic, in the order added, or manual |
| A job | Automatic, Run first, Background or Manual |
| Frames in a job | Which frames to render first, and whether the rest keeps the job's priority or moves to the background |
| Breaks in a job | Whether quick jobs may go in between its frames |

**How Automatic decides**

1. A job that fits beside what is running starts right away, within the limits for memory and GPU jobs.
2. If it doesn't fit but should be quick, it runs at the next break between frames. The long render then resumes at its next frame.
3. Anything else is queued. Waiting raises a job's place, so nothing waits forever.

**How it knows a job is quick**

- It uses past renders of the same scene. Without any, it uses a time given by the sender, shown as the sender's estimate.
- With neither, it renders one trial frame at a break and measures it. The job then finishes or goes back in line with a measured estimate. A trial frame that runs past the quick job limit is stopped.
- A job that can't be split into frames and has no history keeps its place in line.

**Taking one job out of Automatic**

- A person or an agent can change a job's priority when adding it or at any time after, while every other job stays on Automatic.
- **Run first** starts the job at the next break between frames, so a running render pauses for it.
- **Manual** gives the job a fixed place: next in line, after a chosen job, or on hold until someone starts it. Dragging a job in the queue does the same.
- Automatic never moves a job placed manually. It arranges the others around it, and the job can go back to Automatic at any time.
- An agent can do this freely among its own jobs. Going ahead of someone else's job needs the owner's approval.

**How the long render is protected**

- Its frames are never cut off partway.
- Quick jobs get a limited share of each hour, 10 minutes to start with.
- Bullpen counts the time to reload the scene before deciding whether a break is worth it. The paused program stays open if there is memory for both.
- Any job can refuse breaks. A script started with `bullpen turn` runs to the end, unless it asks for a turn for each frame.

Every waiting job says why it is waiting and what has to happen next. Settings can come from the New render screen, the command, a preset, a small job file kept with the project, or an earlier job. An earlier job can be submitted again with changes, and its frames stay where they are, because the form then proposes the next version of its folder. The command refuses to use the same folder while the earlier job hasn't ended.

### Sharing the Mac

- Decide what can run together from free memory, GPU load and what each job used last time.
- Start careful: one GPU job at a time, until the owner raises the limit. The app says first what that can cost. At most 2 share the GPU, whatever its size.
- Set limits by hand at any time: jobs at once, memory to keep free, lowest disk space.
- While someone is using the Mac, set no limits, run one job at a time, or pause. Limit long renders to set hours: any job estimated at more than an hour, or with no estimate.
- On laptops, pause at a chosen battery level and continue on power.
- Make every way of starting a job wait for room. Skipping the wait takes the owner's approval.
- Count renders started outside Bullpen as using the Mac, and hold the queue for them.
- Wait after a GPU reset, 2 minutes to start with, then run one GPU job at a time. A frame that keeps crashing is set aside so the rest can finish.
- Keep the Mac awake while a job is running.

### Time left

- Updates live from measured frame times, with recent frames counting most, so it follows the Mac as it gets busier or freer.
- Uses progress within the current frame, where the render program reports it, to catch a slowdown early.
- Says why the estimate moved when Mac readings show a likely cause, such as another render starting. A load reading is never converted straight into minutes.
- Shows a range and a finish time, and the range narrows as frames finish.
- Counts set hours, jobs ahead in the queue and frames marked for re-render. While a job is paused, it shows render time left with no finish time.
- Covers each job and the whole queue. A waiting job with no past render and no time from its sender is listed as unknown, not guessed.
- Reads the same in the app, the menu bar and the command line.

### Render programs

- **Blender:** scene files and Python scripts, with live samples, timing and settings.
- **ffmpeg:** encoding and conversion.
- **Any command:** give it a command and an output folder, and it gets the queue, logs, frame view and checks.
- New programs are added as small plug-ins, with a [documented format](plugins.md). Only the owner adds one, because it runs under their account.

**What a job needs for frame features.** Re-render, resume, breaks and "stop after this frame" need a frame range and a way to render one frame. Blender jobs have both. Any other command can give them. If it doesn't, Bullpen says which features are off for that job.

### Storage

- Choose where each job saves: any folder, an external drive or a network drive. Settings holds the usual place, either next to the project or in one folder.
- Choose how the folder of a job is named: by the job, with the day or with the next version. The scene or the command names the files. Existing frames are never written over without asking.
- Check that the folder can be written to before starting, and warn if the job won't fit. The size forecast comes from finished frames or a past render.
- Pause if a drive disconnects or fills up, and resume when it is back.
- Warn when a script, scene or output is in a temporary folder or one that syncs to the cloud.
- Copy finished frames to a second folder or drive, and check every copy.
- Keep a replaced frame until the new one has been checked, then for a chosen number of days.
- Leave the file format to the scene. With `bullpen watch` and `bullpen turn`, your own script decides where files go.

### Scene changes

- Record which version of the scene or script rendered each frame.
- Warn if it changes while a job is waiting or running, list the frames from the older version and offer to re-render them.
- Notice if a file that the command names, such as the scene or a script, is saved again or deleted before the job starts, except images, videos and audio, which count only if the sender names them with `--input`. The job renders the newer version, and its log, its report, the command and the app say so. A trial frame isn't the start yet, so Bullpen looks again after it.
- Cover the scene file and the linked files Bullpen can find, and say when some couldn't be checked.

### Frames

- Viewer with zoom up to 400%, for PNG, JPEG, TIFF and EXR. At 100%, one pixel of the file is one pixel of the screen.
- Stats on the frame: Off, Basic or Full.
- Timing chart for every frame, contact sheet and histogram. Counts of rendered, re-rendered and failed frames. Failed means every retry failed.
- Compare two versions of a frame with a wipe.
- Play the finished frames at the shot's frame rate, with an audio file if there is one.
- Mark frames and re-render only those, or copy the command that does it.

### Images of scripts

- Show the image that a script names with its job, in every list and on the Live screen. Once the file has changed or is gone, the small copy stands in, and the screen says so.
- Show the tests with the same name from the same project side by side, with their notes, whoever submitted them.
- Compare two of them with a wipe, also in the full window. Both zoom and move together. Images with different proportions stand side by side.

### Automatic checks

- Finds unreadable files, wrong sizes, empty or solid frames, sudden jumps between adjacent frames, and frames rendered during a GPU reset.
- Points out unusually slow frames.
- Flags problems and leaves the decision to the user. Automatic re-render is a setting, off at first.

### This Mac

- Live GPU, CPU, memory, temperature, fan, power and disk readings, where the Mac provides them.
- Which programs are using the Mac, including renders Bullpen didn't start.
- What could run right now, and what is stopping a job that can't.
- The last renders at a glance.
- History: every job that has ended, by day, with filters for the result, the sender, and words. Jobs can be taken off the lists, one by one or by age. Their frames stay, and Bullpen still knows whose they are.
- Recent issues in one list: render crashes, GPU resets, low memory, low disk, overheating and disconnected drives. Each says what happened, when and which job it affected, and opens the log. With no issues, it is a single line.
- Disk space by job, with a review step before anything is deleted.

### Finishing

- Video presets for H.264, HEVC and ProRes at chosen sizes, with audio.
- Run a command of your own when a job ends. It hears whether the job is completed, failed or cancelled, and where its frames are, and it runs once every copy of a frame is there. If copies are still missing 7 days after the job ended, such as on a drive that never came back, it doesn't run, and the log says so.
- Mac notifications for finished, failed and waiting for approval.

### AI agents

- Built-in support for Claude Code and Codex. One switch adds a short guide so every new session knows how to use Bullpen. It shows the text first, and turning it off removes it. After an update of Bullpen, the service updates the guide too, unless the owner has edited it.
- Each job shows the logo and name of whoever submitted it. Other agents and scripts can give their own name.
- A job can carry a note for the next session. `bullpen show` returns the note, command, folder, log, progress and problems, so a new session can pick up the work.
- An agent can arrange its own jobs freely. Moving ahead of, pausing or cancelling someone else's job needs the owner's approval. The command returns right away and says it is waiting for approval. An approval covers that one request.
- Approval prevents mistakes. It isn't a security barrier, because agents run under the owner's account.

**What the guide teaches**

- Using Bullpen is a choice, unless the person or project says otherwise. An agent with a working script takes a turn and changes nothing else.
- Submit long renders to the queue, then wait in the background or check back.
- Pick up unfinished work with `bullpen show` and `bullpen log`, and leave a note for the next session.
- Never stop a render someone else started.

The same guide is one skill file for Claude Code and Codex, and `bullpen guide` prints it for any other agent.

**Whose job it is:** the same agent working in the same project folder counts as the same sender, even in a new session. That lets a new session continue its own work without asking.

**When something is missing**

1. The agent finishes the job its own way. Bullpen never blocks it.
2. It saves a draft with `bullpen feedback`: what it tried, what was missing and what it did instead.
3. The owner reads the draft and opens it as a GitHub issue, or discards it.

Agents can't post issues themselves unless the owner turns that on, because issues can be public. If it is on, they look for an existing issue first.

### The app

- Mac app with Live, Frames, Mac, New render and Settings screens, a menu bar item, and dark and light looks.
- Baseball or plain queue headings. All other wording is plain.
- Each job records who submitted it. The owner approves changes to someone else's job.
- Render programs and AI agents appear with their own icons, small and in their original colors. macOS supplies the icon of any installed app. A program without an app icon shows its logo if the owner's rules allow it, and its name if not.

### Updates

- Bullpen can look for a new version on GitHub once a day, if the owner said yes to that at the first run or in Settings. Until then it looks only when somebody asks it to.
- A new version shows in Settings, in the menu bar item and with `bullpen update`, along with what changed. Check for Updates in the menu of the app looks right away.
- Nothing is installed until the owner says so, in the app or with `bullpen update`. When an agent asks, the owner approves in the app or its notification.
- The app, the command and the service are updated together.
- **An update waits for a safe moment.** No new job starts. A render pauses after the frame it is on, and a command that runs as one piece runs to its end. Scripts started with `bullpen turn` keep running, and their checkpoints work with the new version. Bullpen says what it waits for, and the update can be cancelled until it begins. Afterwards the queue resumes by itself.
- Only a release that is signed by Bullpen's developer and checked by Apple is installed.
- If the new version doesn't answer within a minute, Bullpen goes back to the previous one and keeps the queue.
- If this account can't change the folder Bullpen is in, Bullpen says so and installs nothing.
- A copy that was built from source isn't replaced. Bullpen shows that there is a new version and how to build it.

## How it works

### Job states

```mermaid
stateDiagram-v2
    state "On hold" as hold
    state "Needs approval" as approval
    state "Paused between frames" as paused
    [*] --> Waiting
    [*] --> hold
    hold --> Waiting: started
    Waiting --> hold: put on hold
    Waiting --> Rendering: there is room
    Rendering --> paused: by a person, for another job, or for the Mac or a drive
    paused --> Rendering
    Rendering --> approval: test frames ready
    approval --> Waiting: approved
    Rendering --> Finished: every frame read back
    Rendering --> Failed: out of retries
    Failed --> Waiting: resumed
```

A job keeps its finished frames in every state. A job can be cancelled from any state. Resuming a failed or cancelled job renders only the frames it doesn't have yet.

### Who may start

One part of the service decides every start, one job at a time. Two senders can't both get the last place.

**A job fits when all of these are true**

1. GPU jobs running, including ones started outside Bullpen, are below the limit. It starts at 1.
2. Its memory need leaves the free memory you asked to keep. It starts at a quarter of the Mac's memory, 8 GB at most. The owner can choose from 2 GB up to three quarters of it. The need is the most this job has used before, or what the sender says. For a script or a command in one piece it is whichever is more, because it may use little until its render begins.
3. A job with an unknown memory need runs alone the first time, and Bullpen measures it.
4. Its disk has room above the lowest limit, 50 GB to start with.
5. Battery, set hours, a wait after a GPU reset and other jobs it waits for don't hold it.

**The order in line**

1. Run first, oldest first. It may interrupt any other render, so it also starts before them.
2. A render paused for another job, so it resumes as soon as there is room.
3. Next in line. A job placed behind another starts right after that one.
4. Automatic, by how long they have waited.
5. Background, only when nothing else can use the Mac.

A job further back may start early if it fits and the one ahead doesn't. After the job at the front has waited 30 minutes for room, nothing behind it may take the room it needs, except quick jobs within their share. Run first and next in line get their room kept at once. A job placed right behind another never starts before it. An agent can use that among its own jobs, and gives the place up when it would pass somebody else's.

**Breaks for quick jobs**

- A job is quick if its whole estimate, loading included, is within the quick job limit. The limit starts at 5 minutes.
- Quick jobs get up to 10 minutes in any 60 minutes of a long render. Loading a scene again counts toward that time.
- There is no break if the running job should finish within the quick job limit anyway, or while its first frame is still being measured.
- If memory can't hold both programs, the paused one closes and loads again afterwards. Bullpen asks for one break at a time, and only when the job it is for will really start.

### Finished frames

1. Each frame is rendered into a hidden staging folder on the same disk as the output.
2. Bullpen reads the whole file and checks its size and format.
3. It moves the frame into place in one step, then records it as done.

A crash at any point leaves either a finished frame or none. After a restart, Bullpen compares its record with the files and renders only what is missing.

### When something goes wrong

| What happens | What Bullpen does |
| --- | --- |
| The render program quits | Tries the frame again, 3 times to start with. Then it sets the frame aside, renders the rest and marks the job failed with the reason |
| The GPU resets | Waits 2 minutes, runs one GPU job at a time from then on, and flags frames rendered during the reset |
| The Bullpen service quits | The render finishes its current frame and stops. The service restarts by itself and resumes |
| The Mac restarts | Jobs resume after the owner logs in |
| A drive is unplugged or full | The job pauses and resumes when the drive is back or has room |
| The scene is saved again before the job starts | The job renders the newer version, and Bullpen says which file it was and when it was saved |
| The scene changes | The job goes on, and Bullpen lists which frames came from which version |
| A new version doesn't start | Goes back to the previous version and keeps the queue |

### How time left is worked out

- The base is the time each finished frame took. Recent frames count most, so the estimate follows the Mac.
- When frames were rendered spread across the shot, each remaining frame is estimated from the finished frames around it.
- The current frame's own progress corrects the estimate when that frame is clearly slower than expected.
- The range comes from how much earlier frames varied. It is wide at first and narrows.
- **The test:** on recorded renders, the real finish falls inside the range at least 8 times out of 10, from the first tenth of the job onward.

### Where things are kept

| What | Where |
| --- | --- |
| Queue, history and settings | `~/Library/Application Support/Bullpen`, open only to the owner. It stops growing with old jobs: two weeks after one has ended, the small pictures go that the checks compare. Opening the job makes them again from its frames, as long as those are still there. Render times and logs stay |
| A job's log, and what its program printed | With the queue. A drive that is full or gone can't hold up a log, and no file of yours is touched |
| Frames being rendered, and replaced frames | A hidden `.bullpen` folder in the output folder |
| Small copies of the images that scripts named for their jobs | `~/Library/Application Support/Bullpen/images`, the last 20 of each job and up to 2 GB for all jobs together. Beyond that, the oldest go first, but never the newest one of a job that hasn't ended. They also go when their job is removed from the history |
| Job settings kept with a project | `bullpen.json`, only if someone makes one |
| Feedback drafts | `~/Library/Application Support/Bullpen/feedback` |
| The service, and the version before while a new one is tried | With the queue |
| What GitHub said about new versions, and how far an update is | With the queue |
| Which frames `bullpen watch` has read and found whole, so that it reads them only once | With the queue. A folder that wasn't watched for 30 days is dropped from it |
| Plug-ins, copied from the folder they were added from | With the queue |
| A copy of the queue | With the queue, while a new version is tried |

**Uninstalling** removes all of it: the service, the app, the command, the queue with its history and logs, the copies of images, the plug-ins, the settings and the drafts. It refuses while jobs haven't ended, unless the owner says that they may be cancelled. Rendered frames stay, and so do replaced frames and ones that never got into place, with a note where they are. Files that aren't from Bullpen are never touched.

A job saves its command, its folder, `PATH` and the variables its sender names. It never saves the sender's whole environment, which often holds passwords and keys.

## The command line

The `bullpen` command is an equal way in, for people, scripts and AI agents. It works with the app closed and shows up in the app's queue and history. It does everything the app does, except approve what an agent asks for, such as skipping the wait, changing someone else's job or installing an update.

| Command | What it does |
| --- | --- |
| `bullpen` | Start screen: logo, version, what is running and what you can do |
| `bullpen watch <folder>` | Follow a render that is already running |
| `bullpen turn -- <command>` | Wait for room on the Mac, then run it your way |
| `bullpen run -- <command>` | Wait for room, then run it with a log, retries and resume |
| `bullpen add -- <command>` | Put it in the queue, with a priority, a folder and frames to render first if you want them |
| `bullpen again <job>` | Add an earlier job again. Every option of `add` can change it |
| `bullpen status` | What is running, next, waiting and finished |
| `bullpen show <job>` | Everything about one job, for picking up where someone left off |
| `bullpen log <job>` | Read or follow its log |
| `bullpen wait <job>` | Return when it finishes, fails, or needs somebody. With several jobs, return when all of them have, or with `--next` the first |
| `bullpen priority <job> <level>` | Set a job to first, background or a fixed place in line, or give it back to Automatic |
| `bullpen pause`, `resume`, `stop`, `cancel` | Control a job |
| `bullpen note <job> <text>` | Leave a note for whoever picks it up next |
| `bullpen approve <job>` | Accept the test frames and render the rest |
| `bullpen check <folder>` | Check rendered frames for problems |
| `bullpen rerender <folder> <frames>` | Render chosen frames again |
| `bullpen mark <job> <frames>` | Mark frames to render again later |
| `bullpen space` | How much room the frames of each job take |
| `bullpen trash <job>` | Move the frames of a job that has ended to the Trash |
| `bullpen export <folder>` | Encode frames and audio to video |
| `bullpen mac` | Live readings for this Mac |
| `bullpen settings` | See or change limits |
| `bullpen service` | Install, restart or remove the background service, and show its messages |
| `bullpen update` | Check for updates, see what changed and install one |
| `bullpen uninstall` | Remove Bullpen from this Mac. Rendered frames stay |
| `bullpen guide` | How scripts and AI agents use Bullpen |
| `bullpen presets` | Save options for jobs under a name. `bullpen add --preset` uses them, and `--file` a job file |
| `bullpen plugins` | Render programs that plug-ins add. `add` and `remove` are for the owner |
| `bullpen find <words>` | Find jobs by name, sender, folder or command, and frames by number |
| `bullpen history` | Every job that has ended, by result, sender or words. `--remove` and `--remove-before` take jobs off the lists, and their frames stay |
| `bullpen agents` | Which AI agents know the guide. `on` and `off` add and remove it |
| `bullpen checkpoint` | Called by a script between its frames, to allow a break there |
| `bullpen image <file>` | Called by a script to show an image with its job. If that fails, it says why and returns 0, so that a good render doesn't count as failed. With `--job` it also works from outside the job or after it has ended, and returns the usual codes there |
| `bullpen feedback` | Save a draft about a missing feature, for the owner to review and post. Without options, it lists the drafts |

- **Readable by default, JSON on request.** Add `--json` to any command that reports something.
- **Clear endings.** Each command returns a documented exit code, so a script knows whether the render finished, failed or needs approval.
- **Text art stays out of the way.** The logo shows only on the start screen in a terminal window, never in scripts, logs or JSON. `bullpen --version` is one plain line.
- **Setup without Terminal.** A downloaded app has the service and the command in it. One button installs the service, and a switch in Settings adds the command as a link in `~/.local/bin`, or takes it away. If the shell doesn't look in that folder, Settings shows the line that adds it. Bullpen never edits files of the shell.

### Exit codes

| Code | Meaning |
| --- | --- |
| 0 | Finished, or the request was accepted |
| 1 | The job failed |
| 2 | The command was typed wrong |
| 3 | The Bullpen service can't be reached. The message says what to change |
| 4 | Waiting for the owner's approval |
| 5 | Still running when `--timeout` ran out |
| 6 | The job was cancelled |
| 7 | Can't go on until somebody does something, such as resuming it |

`bullpen turn` returns whatever your own command returned, and ends the same way if a signal ended it, so Ctrl-C also stops a loop around it. If the job was cancelled before it started, it returns 6. If Bullpen itself is the problem, it returns 125. In both cases your command didn't run, and the message on standard error says so, because your command can return the same codes. Inside a job that has its turn already, `turn` runs the command in the place of that job: CPU steps right away, GPU steps one at a time. In a CPU job, a GPU step takes turns with the jobs that wait for the GPU, by how long each has waited. It keeps the GPU until its program is gone, even if the job around it was cancelled or the service restarted. Cancelling a turn also ends what the script started, and its place is free once all of that is gone. SIGTERM and SIGHUP sent to `bullpen turn` are passed on to the script, which can take as long as it needs to end. If programs that it started are still running 10 seconds after that, `turn` stops them the same way as a cancellation does, and keeps the place until they are gone.

Leaving `bullpen run` while the job goes on returns 5, or 130 after Ctrl-C, so that nothing after it takes the render for finished.

### JSON

- Every answer names its format version. New fields may appear, but existing ones keep their name and meaning within version 1.
- Times are ISO 8601, lengths of time are in seconds and sizes in bytes.
- A value the Mac or program can't supply is left out. It is never zero or a guess.
- Estimates have their own fields, with what they are based on.

## Where every number comes from

[macmon](https://github.com/vladkens/macmon), an open source library with an MIT license, supplies most Mac readings without an administrator password.

| Number | Source |
| --- | --- |
| GPU, CPU and memory use | [macmon](https://github.com/vladkens/macmon) |
| The same, by program | macOS. GPU use is shown only where it matches Activity Monitor |
| Temperature, fans, power, battery, disk activity | [macmon](https://github.com/vladkens/macmon) |
| Free disk space, heat warnings | macOS |
| GPU resets | macOS crash reports. Reports from the same second count as one reset |
| Render time, samples, loading time | Written by Blender into each frame it saves |
| Engine, denoising, color and output settings | Read from the open Blender scene |
| Size, format, bit depth, histogram | Read from the frame file |
| EXR color | Written down by the render program itself, with the settings of the scene |
| Time left | Estimate from finished frames, progress on the current frame and past renders of the same job |

**Power can be an estimate.** macOS 27 closed the source macmon used for CPU power, and on M5 chips its replacement is an estimate based on Apple's own driver readings ([macmon notes](https://github.com/vladkens/macmon)). Bullpen shows it and labels it as an estimate.

**Other render programs** show what their files and output contain. Fields they don't report stay hidden.

## Privacy, access and speed

**Privacy**

- Bullpen sends nothing about the owner, this Mac or its jobs anywhere, except feedback the owner posts or lets agents post. It has no account, no usage tracking and no crash reporting service.
- Looking for a new version and downloading it are requests to GitHub. GitHub sees this Mac's internet address, as it does when someone opens the releases page. Bullpen adds nothing about the owner or the jobs.
- To notice that a file was saved again while its job waited, Bullpen reads its size, the time it was saved and its inode, and not its contents.
- The service can be reached only by the owner's own user account on this Mac, not over the network.
- Feedback drafts leave out file paths, project names and commands. The owner reads each draft before it goes to GitHub, unless they let agents post themselves.

**Permissions**

- Bullpen never needs an administrator password.
- macOS may ask before the service opens Documents, Desktop, Downloads or an external drive. Bullpen checks access before a job starts and says which folder needs it.
- Notifications are asked for the first time one would help, not at first launch.

**Accessibility**

- Everything works with the keyboard and with VoiceOver, including the queue order and the timing chart.
- Color never carries a meaning alone. Status lights have words beside them.
- Text has a contrast of at least 4.5 to 1 in both looks, and follows the Mac's settings for less motion and more contrast.

**Speed limits for Bullpen itself**

| What | Limit |
| --- | --- |
| Effect on a render | Within 1% of the same render without Bullpen |
| CPU use while rendering | Under 2% of one core, with the app closed |
| CPU use when idle | Under 0.5% of one core |
| Memory for the service | Under 100 MB |
| Answer to `bullpen status` | Under 0.2 seconds with 1,000 jobs in history |
| New frame on screen | Within 1 second of being finished |

## Planned after version 1

The app and the command line both talk to one Bullpen service that runs in the background. These two additions connect to that same service, so neither needs a rebuild.

### Web app

- See progress, the queue, Mac readings and preview images from a phone or any computer.
- Pause, resume and approve test frames, if turned on.
- Private, with sign-in. The Mac sends updates out, and nothing connects in to it.
- Sends small previews, never full-size frames.
- Can be hosted on any web host.

### MCP server

- For AI apps that have no terminal, such as a desktop chat.
- Check status, see the latest frame, add a job and approve test frames.
- Uses the same rules and confirmations as the command line.

## Left out of version 1

- **Several Macs sharing one queue.**
- **Re-rendering part of a frame.**
- **Advice on which settings meet a deadline.** It needs a real render history first.
- **Ready-made plug-ins beyond Blender and ffmpeg.** Other programs run through "any command" until then.
- **Editing scenes.** Bullpen runs renders and doesn't change creative settings.
- **Intel Macs.**
- Stopping a long render partway through a frame to let another job in. Breaks happen between frames.

## Requirements and how each is tested

Each line is done when its test passes. The step is the one in the build order that delivers it.

| ID | Requirement | Passes when | Step |
| --- | --- | --- | --- |
| Q1 | Only one part of the service starts jobs | 100 jobs submitted at the same moment never go over the GPU limit | 1 |
| Q2 | `turn` waits for room, then runs a script unchanged | The script gets its own input, output, variables and exit code | 1 |
| Q3 | `run` and `add` outlive their sender | Closing the terminal or agent session doesn't stop the job | 1 |
| Q4 | Resume renders only missing frames | Killing the render, the service and the Mac's session each lose no finished frame and re-render none | 1 |
| Q5 | Retry, then stop and say why | A frame that always crashes is set aside after 3 retries and the rest finish | 1 |
| Q6 | Every waiting job says why | Each reason for waiting has a test that shows its exact words | 1 |
| Q7 | Test frames wait for approval | The rest never starts before it is given | 1 |
| P1 | Quick jobs go in between frames | Both renders come out complete, and quick jobs stay within their share of any 60 minutes | 2 |
| P2 | Manual means manual | In thousands of simulated queues, Automatic never moves a job placed manually | 2 |
| P3 | Nothing on Automatic waits forever | In simulated nights with new jobs arriving all the time, every Automatic job starts | 2 |
| P4 | Going ahead of someone else needs approval | An agent's request changes nothing until the owner allows it | 3 |
| M1 | Renders outside Bullpen count, and are left alone | A render started by hand holds the queue and never receives a signal from Bullpen | 1 |
| M2 | GPU resets slow the queue down | A recorded reset report starts the wait and lowers the limit to one | 2 |
| M3 | Only what the Mac has is shown | With no battery or fans, nothing about them appears | 2 |
| T1 | Time left is a range that can be trusted | The real finish falls inside it at least 8 times out of 10 on recorded renders | 2 |
| S1 | A finished frame has been read back | A cut-short file is never recorded as done | 1 |
| S2 | Storage trouble pauses the job | Filling and unplugging a test disk both pause it, and it resumes afterwards | 1 |
| S3 | Nothing is overwritten without asking | Starting a job over existing frames asks, and the old frame stays until the new one is checked | 1 |
| S4 | Scene versions are recorded | Changing the scene halfway lists exactly the older frames | 1 |
| F1 | The viewer shows true pixels | At 100%, pixels match the file for PNG, JPEG, TIFF and EXR | 4 |
| F2 | Checks find real problems | Each planted problem is found, and a clean set of frames raises none | 4 |
| F3 | Re-render only marked frames | No other frame in the folder changes | 4 |
| V1 | Videos match their frames | Frame count, length, size, color and audio are right in all three formats | 5 |
| X1 | A new render program needs no change to Bullpen | A sample plug-in outside the app runs a full job | 5 |
| C1 | The app and command are equal | Every action except owner approval exists in both, checked from one list | 6 |
| C2 | JSON and exit codes stay stable | Saved examples of every answer still read correctly | 1 |
| A1 | A new agent session can pick up a job | Claude Code and Codex each finish a half-done job from the command alone | 1 |
| A2 | Agents aren't forced | With a task Bullpen can't do, the agent finishes it another way and saves a feedback draft | 1 |
| A3 | The switch leaves no trace | Turning it off restores the folder exactly, and a guide the owner edited isn't removed without asking | 3 |
| A4 | The guide fits the installed version | Once a new version is sure to stay, its service updates a guide that Bullpen wrote. One that the owner edited or added by hand stays as it is | 3 |
| R1 | An update costs no frame | Changing between two builds during a Blender render, a script with checkpoints and a command in one piece loses no finished frame. Bullpen says what it waits for, cancelling changes nothing, and the queue resumes by itself | 2 |
| R2 | A failed update undoes itself | A new version that crashes, never answers or has changed the queue file each leave the previous one running with the same queue | 2 |
| R3 | Only a genuine release is installed | A changed, an older and a differently signed download are each refused, and the installed version keeps running | 5 |
| R4 | Updating is the owner's choice | By itself, Bullpen asks GitHub at most once a day, and not at all before the owner said yes. An agent's request to install waits for approval, and a copy built from source is left as it is | 5 |
| R5 | A release can update itself | While a job renders, an installed release updates from GitHub to the next one, in the app and with the command. All parts report the same version, and a release that Apple hasn't checked is refused | 6 |
| R6 | Uninstalling leaves nothing behind | After an install, a render and an uninstall, this Mac has the same files as before, plus the rendered frames. With jobs that haven't ended, nothing goes without asking | 2 |
| U1 | Everyone can use the app | Every screen works with VoiceOver and the keyboard alone, in both looks | 6 |
| U2 | Bullpen stays out of the way | Every speed limit above is met during a real render | 6 |

## Build order

All six steps are part of version 1. The core comes first, so the extras can't hold it up.

1. The background service and command line: taking turns, the queue, resume, storage and picking up a job. Proven on a short real Blender render of a free demo scene before the app starts.
2. Priority and quick jobs, GPU reset handling, updating the service while jobs run, and the Live and Mac screens.
3. New render, Settings, approvals, the menu bar item, and the Claude Code and Codex support.
4. The Frames screen, automatic checks and re-render.
5. The extras: compare, histogram, contact sheet, playback with audio, EXR color, video presets and the plug-in format. Updates in the app and with the command come last, tested with releases made for the test.
6. Release: signed releases on GitHub, an update from one to the next, every requirement checked on the finished build, and the documentation completed.

## What finished means

- Every version 1 feature works in the app and from the command line, on a Mac with no earlier setup. The one exception is the owner's approval of what an agent asks for, to skip the wait, change someone else's job or install an update, which is given only in the app or its notification.
- The app and the command line use the same documented background service, with no private shortcuts.
- Quitting the app, a crashed render, a restart and a full disk have each been tested, with no finished frame lost.
- Every number on screen has been checked against its source.
- Each piece has been tested alone, with the rest unused.
- Bullpen's own load is small enough not to slow a render measurably.
- Nothing is deleted, and no outside render is stopped, without the user asking.
- Two agents starting renders at the same moment never go over the GPU limit.
- A quick job has gone in between the frames of a long render, and both came out complete.
- A new session with no memory has picked up a half-finished job using only the command line.
- An installed release has updated itself to the next one while a job was rendering, with no finished frame lost.

## Risks

| Risk | What we do about it |
| --- | --- |
| macOS asks again for folder access after each unsigned build | Test it first. A free Apple ID certificate may settle it on your own Mac, and signed releases settle it for everyone |
| macOS slows background services | Compare render speed directly during the proof |
| Cloth, smoke and other simulations change when frames are rendered one at a time | Warn if a simulation of the scene isn't baked. Blender doesn't say it for Geometry Nodes |
| The Mac readings library falls behind a macOS update | Pin its version, test each reading and hide what fails |
| GPU use can't be matched to a program | Show it for the whole Mac only |
| Agents skip Bullpen because it is one more thing to learn | Keep the first step to one word in front of their command |
| Updates need a paid Apple Developer membership and a public place for releases | Build and test them with releases made for the test, and have both before the release step begins |
