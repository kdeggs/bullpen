# How Bullpen talks

For every word a person sees: the app, the command, notifications, errors and docs. The reader renders for a living, or wants to. They know what a GPU, a sample and a frame range are, and they may have a delivery in the morning. Tell them what is happening, what needs them, and what happens if they act.

## The short version

- **Use the field's words.** Explain what is particular to Bullpen, and nothing else. A technical term is right when it is the shortest accurate one: image sequence, view transform, frame rate, absolute path.
- **Say the state, then stop.** One sentence is usually enough. Don't follow it with a second that explains it and a third that reassures.
- **Jobs don't have feelings.** They are queued, paused or waiting for memory. They don't want, rest or take turns.
- **Buttons say what they do.** A verb, and what it acts on: *Stop after this frame*, *Move ahead*. Never *Not now* or *OK* for a real decision.
- **Reassure only when something is at stake:** files, interrupted renders, anything that becomes public. "All 97 finished frames are kept" earns its place.
- **No absolute promises.** Not "plays anywhere" or "never collide".
- **Label estimates,** and say what they are based on.
- **Say what was really checked.** *Passed*, *Not checked* and *Can't be checked* are three different things.
- **Plain isn't stiff.** Prefer *Needs approval* to *Approval required*, and *Skipped. You can set it up in Settings* to *Skipped · Available in Settings*. If you wouldn't say it to someone at the next desk, rewrite it.

## Words

| Use | Not |
| --- | --- |
| render, re-render | draw, redraw |
| GPU, CPU | graphics chip, processor |
| 1:12 per frame | 1:12 a frame |
| frame rate, 24 fps | film speed, frames a second |
| audio, video | sound, or film when you mean a video file |
| export | make, finish |
| output, output folder | saves to, where it goes |
| submitted by | sent by |
| pause, resume | break, carry on |
| waiting for the GPU | waits for the graphics chip |
| queued behind job 12 | waits its turn after job 12 |
| the renderer's own label, such as *Noise Threshold* in Cycles | noise limit |
| estimated, based on | likely, going by |
| adjacent frames | neighbors |
| image, frame | picture |
| previous version | the version before, the old one |
| unmark | take the mark away |
| absolute path | whole path |
| guide installed | the agent knows Bullpen |

Command names are typed exactly as they are, even where the sentence around them uses another word: `bullpen turn` waits for room.

These are Bullpen's own terms. Keep them, and explain each one once, where it is set:

- **Break:** a pause between two frames of a render, so another job can run. On screen the render is *paused for* that job.
- **Quick job:** short enough to run between two frames of a long render.
- **Test frames:** rendered first, then the job waits for approval.

## By place

| Where | How | Example |
| --- | --- | --- |
| Status | The state first | Waiting for 18 GB of memory, 15 GB is available |
| Error | What failed, where, and what is safe | Blender crashed on frame 95. Frames 1 to 94 are saved |
| Request | Name both sides | Start Title card first, ahead of Opening shot? |
| After a choice | What is true now | Title card renders after frame 97 |
| Empty screen | The state, and one way to start | No renders yet |
| Setting | The property, with its unit | Free memory to keep, 8 GB |
| Terminal | The result first, then fields in a fixed order | Timed out after 9 min. Job 12 is still running |
| Log | Events only, no commentary | Retry 1 of 3 |
| Screen reader label | Makes sense without the text around it | Increase free memory to keep |

## Baseball

The name and the look carry the theme. In words it stays in three queue headings of the app, where a glance at the jobs explains it:

| Heading | Plain, and what a screen reader says |
| --- | --- |
| On the mound | Running |
| On deck | Next |
| Waiting | Waiting |
| In the books | Recent jobs |

A setting switches the headings to the plain words. Everything else is literal, and so are the terminal, logs and errors. A theme word never stands for something a person has to act on or could misread. That is why *Waiting* has no theme word: people look there to see what a job needs.
