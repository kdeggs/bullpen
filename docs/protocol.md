# Talking to the service

Most scripts should run the `bullpen` command with `--json`. This page is for programs that connect to the service directly.

## Connection

The service listens on a Unix socket that only your user account can open: `~/Library/Application Support/Bullpen/bullpend.sock`. Set `BULLPEN_HOME` to use another folder. Each message is one line of JSON. A question can have up to 4 MB, and an answer up to 64 MB. A client can have 200 questions open at once, and answers come in any order.

## A question and its answer

```json
{"v":"1.2","id":7,"ask":"show","with":{"job":12}}
{"v":"1.2","id":7,"answer":{"job":12,"name":"Opening shot","state":"rendering"}}
```

The answer above is shortened. `id` is a whole number of your choice, and comes back with the answer. A question that needs no details, such as `status`, can leave out `with`.

If the service can't do it, there is a `problem` in place of the `answer`:

```json
{"v":"1.2","id":7,"problem":{"code":"no_such_job","message":"There is no job 12"}}
```

Check `code` in programs and show `message` to people. If the service couldn't read the `id` of your question, `id` is `null`.

## Questions so far

| Question | What it does |
| --- | --- |
| `about` | Which version of the service this is. `is_on_trial` while it was just installed and could still be undone |
| `status` | The whole queue: rendering, in line and lately ended. Long commands and notes are shortened. With `"awaits_scene": true` a job renders frames, and how many is known once its scene has been read |
| `show` | One job, with all its `details`. `frame_times` has the last 200 frames, or all of them with `every_frame`. With `again`, the answer also has under `again` what the job was added with, to add another one like it: `command`, `directory`, the `options` as they are typed, `inputs` with the files it reads apart from those in its command, and the names of its `variables`, never their values. `next_folder` has the next version number, if the frames of this job are in its own folder or will be, and `next_copies` is the same for its copies. With `is_saving_frames` the job hasn't ended and saves frames, so another one needs a folder of its own. `other_folder` is a free one beside the scene, for as long as nobody knows where this job saves. `again` is refused for a job that came from `turn` |
| `log` | What happened to a job, line by line. `after` leaves out the lines you have. With `"is_cut": true` there are more, so ask again |
| `add` | Put a job in the queue. `inputs` names the files it reads, so that Bullpen can say if one is saved again while it waits. See [Input files](#input-files). `warnings` in the `details` of the answer also say if a job that hasn't ended saves the same frames into the same folder, and if the program in `afterwards`, the command for the end of the job, can't be found or run yet. `like` is the number of an earlier job of the same sender. The new job also gets its `PATH` and its variables, unless `environment` has others with those names |
| `space` | How much room the frames of each job take |
| `trash` | Move the frames of a job that has ended to the Trash |
| `rerender` | Render chosen or marked frames of a job again. Every other frame stays |
| `mark` | Mark frames to render again later |
| `frames` | Every finished frame of a job, with what the automatic checks found |
| `presets` | Saved options for jobs. A `preset` with `options` saves one, and without them deletes it |
| `plugins` | [Plug-ins](plugins.md) for render programs. `add` copies one from a folder, with `replaces` in place of an older version, and `remove` names one to delete. Both need the owner as `sender`. `only_looks` says what `add` would do |
| `find` | Jobs by name, sender, folder, command or number, and finished frames by number |
| `history` | Jobs that have ended, newest first, by `state`, `submitted_by` and `text`. It shows 100 without a `limit`, and 1,000 at most. `count` is how many fit, and `submitters` lists everybody who has a job there. With the `version` of the last answer as `since`, `jobs` is missing if nothing has changed |
| `remove` | Take a `job` that has ended off the queue, the history and the search, or all that ended `before` a time. Only the owner can do that. Their frames stay. `only_counts` says how many it would be |
| `preview` | Where the same job would stand if it were added now. Nothing is saved. `afterwards_problem` says why the command for the end of the job couldn't run as things are now, and `folder_problem` if a job that hasn't ended saves the same frames into the same folder |
| `control` | An `action`: `pause`, `resume`, `cancel`, `approve`, or `stop_after_frame`. `approve` is refused with `scene_changed` if the scene isn't the one any more that the test frames show, unless `even_if_changed` is true. `resume_replacing` resumes and lets files that are in the way make room |
| `priority` | Give a job another place in line: `automatic`, `first`, `background`, `next`, `after:12` or `hold` |
| `requests` | What waits for the owner of the Mac to decide, and how the last requests were answered. `owned_by` names whoever submitted the job, if it isn't the one who asks |
| `answer_request` | The owner's answer: `"allows": true` does what was asked for, once |
| `note` | Change the note a job carries. With the note that you have read in `replaces`, empty for none, it is refused with `note_changed` if someone has changed it since. Services before 1.2 overwrite it all the same |
| `image` | Name an image for a job, also after it has ended. See [Images](#images) |
| `series` | The jobs that are tests of the same thing as `job`, newest first and 200 at most: the same name, whatever its case, in the same project, whoever submitted them. Without a `project`, the folder of the job counts, and a job that was added with `like` belongs to the project of the earlier one. Only those with an `image`, or with one rendered frame to show |
| `updates` | New versions of Bullpen: this one, the `newest` if it is newer, and how far an update is. `moved_from` and `app_version` say that the app isn't where the service was installed from, or is another version by now. `looks` asks GitHub first. `installs` names the version to install and `calls_off` stops an update that still waits. Both need the owner as `sender`, and `installs` from anybody else becomes a request, with `why` |
| `settings` | List the settings, or change one with `name` and `value`. Only the owner as `sender` turns on `look-for-updates` or raises `gpu-jobs`. `most` is the highest value that this Mac allows |
| `prepare_update` | Makes room for another version of the service: nothing starts, renders pause after their frame, and the answer lists in `waits_for` what still has to end. It holds for 15 seconds, so keep asking until the list is empty. `is_called_off` ends it at once |
| `issues` | What went wrong in the last days, over all jobs: crashes, GPU resets, full or missing drives |
| `mac` | How this Mac is doing. `programs` adds the programs that use the most, and `history` the readings of the last five minutes, which can have gaps. `cpu_watts` is an estimate on some chips, and macOS doesn't say on which |

### A turn for your own script

Your program runs the script itself, and Bullpen only says when:

1. `turn` puts it in line and answers with the job.
2. `turn_wait` answers once there is room. With `"may_run": false` the job was cancelled, and the script must not run.
3. Run the script, and name its process with `turn_started`. Its place then stays taken for as long as it runs, even if your program goes away.
4. `turn_cancelled` answers with `"may_run": false` if someone cancels it meanwhile, so that you can stop the script. It also answers when the turn ends.
5. `turn_checkpoint`, between two frames, gives the place away if another job needs it and answers when it is back. Any program may ask this, also over another connection.
6. `turn_end` says how it ended, with `exit_code`.

A script that runs inside a job already has that job's number in the variable `BULLPEN_JOB`. Send `turn_inside` with it first. With `"may_run": true` the script may run in the place that job holds. Send the question again with the script's number in `process` once it has started, and after the service restarted. The step then counts until that program is gone. GPU steps of one job run one at a time, and a GPU step in a CPU job takes turns with the jobs that wait for the GPU. At a `turn_checkpoint` inside a step, the whole job gives its place away. With `"needs_turn": true` the program isn't part of that job, so ask for a `turn` as usual.

The turn belongs to the connection that asked for it, and only that one can use the other questions about it, apart from `turn_checkpoint`. When it closes, the turn ends with the script, or at once if none was named.

A script keeps running while the service restarts, and it keeps its place. Connect again from the same program, name the script again with `turn_started` before you ask for anything else, and send `turn_end` when it has ended. `show` tells you if someone cancelled it meanwhile. If the connection breaks while `turn_checkpoint` waits, connect and ask it again before the script goes on, because another job may have the place by then. If you asked for a turn, or for a step inside a job, and the connection broke before the answer, ask for it again.

### Input files

A job can wait for hours, and its scene may be saved again meanwhile. To find out, send the files it reads in `inputs` with `add` or `turn`, up to 100 of them. Each one has its absolute path in `file`, its size in `bytes`, when it was last saved as `modified_at`, and its `inode`. The service never reads their contents for this.

Right before a job starts for the first time, the service looks at the files again. If one is different, the job starts anyway, and `files_changed` in its `details` names each such `file` with `saved_at`, the time it was last saved. Without `saved_at`, the file was gone. A file that was saved again may still have the same contents. If a drive doesn't answer, the job doesn't wait for it, and its log says which files couldn't be checked. If the job only rendered a trial frame and waits again, the service looks once more when it really starts.

For a `turn`, look at the files yourself once `turn_wait` has answered, because the service may not be allowed to open your folders. Send what you found as `files_changed` with `turn_started`, and again with `turn_end` in case the script ended before the first one arrived.

### Images

`image` carries the `job`, the absolute path of the `file`, its `width` and `height` in pixels, its size in `bytes`, when it was last saved as `modified_at`, and the time `at` which you name it. The service may not be allowed to open your folder, so send a small copy along in `copy_data`: a JPEG or PNG file in Base64, up to 1,600 pixels on its longer side and 2 MB before encoding.

The service keeps the last 20 images of each job, and 2 GB of small copies for all jobs together. Beyond that, the oldest ones go first, but never the newest one of a job that hasn't ended. If `file`, `bytes` and `modified_at` are those of the newest image of the job, the new one replaces it, so it is safe to ask again when an answer was lost. In every report of a job, `image` is the newest one, with the same fields, except that `copy_file` is the path of the small copy and takes the place of `copy_data`. `details` has all of them in `images`, newest first. To find out whether the file is still the one that was named, compare its size and time with `bytes` and `modified_at`.

### Who is asking

`add`, `control`, `priority`, `note`, `image` and `turn` carry a `sender`: a `name`, and the `project` folder if there is one. The same name in the same project counts as the same sender. Without a project, only the same `session` does. `"is_person": true` stands for the owner of the Mac, who may change every job. This prevents mistakes between agents of one person. It isn't a security barrier. A program that runs inside a job can always name an image for that job, whoever its `sender` is.

`control` and `priority` about someone else's job, or going ahead of one, are kept as a request. The service refuses with `needs_approval`, and `request` in the problem is its number. `why` tells the owner the reason. `add` puts the job in its usual place and names the request in the answer. A request ends when its job does, or the job it would go ahead of or stand behind. `status` lists the open ones in `requests`.

## Rules

- **Versions.** The number before the dot changes only when old clients stop working. The number after it changes when something is added. Check `v` before reading the rest.
- **Newer services.** Ignore fields you don't know, and expect new words in `state`, `based_on` and `code`. A job has ended when it has `ended_at`. Treat an unknown state that has ended, and an unknown `code`, as a failure. With `"needs_answer": true` a job continues only when someone approves or resumes it. If `frames_in_the_way` is there as well, those frames are rendered, and other files with their names are in the output folder. Resume with `resume_replacing` to replace those files and keep them as previous versions.
- **Unknown values are left out.** They are never zero or a guess.
- **Times** are ISO 8601 in UTC, to the second. Lengths of time are in seconds, and sizes in bytes.
- **Forecasts** are a range, and say what they are based on. Both ends are the same if the sender gave one time. `earliest_finish` and `latest_finish` count the jobs ahead and the set hours, and are missing while nobody can say, such as for a paused job. `slowdown` says why frames take longer, if a reading of the Mac shows a likely reason.
- **Frames** are text, such as `1-240`, `1,60,120` or `1-100x10`.
