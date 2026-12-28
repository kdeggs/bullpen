# How Bullpen talks

For every word a person sees: the app, the command, notifications, errors and docs. The reader renders for a living, or wants to. They know what a GPU, a sample and a frame range are, and they may have a delivery in the morning. Tell them what is happening, what needs them, and what happens if they act.

## The short version

- **Use the field's words.** Explain what is particular to Bullpen, and nothing else.
- **Say the state, then stop.** One sentence is usually enough. Don't follow it with a second that explains it and a third that reassures.
- **Jobs don't have feelings.** They are queued, paused or waiting for memory. They don't want, rest or take turns.
- **Buttons say what they do.** A verb, and what it acts on: *Stop after this frame*, *Move ahead*. Never *Not now* or *OK* for a real decision.
- **Reassure only when something is at stake:** files, interrupted renders, anything that becomes public. "All 97 finished frames are kept" earns its place.
- **No absolute promises.** Not "plays anywhere" or "never collide".
- **Label estimates,** and say what they are based on.
- **Plain isn't stiff.** Prefer *Needs approval* to *Approval required*, and *Skipped. You can set it up in Settings* to *Skipped · Available in Settings*. If you wouldn't say it to someone at the next desk, rewrite it.

## Words

| Use | Not |
| --- | --- |
| render, re-render | draw, redraw |
| GPU, CPU | graphics chip, processor |
| 1:12 per frame | 1:12 a frame |
| frame rate, 24 fps | film speed, frames a second |
| audio, video | sound, film |
| export | make, finish |
| output, output folder | saves to, where it goes |
| submitted by | sent by |
| pause, resume | break, carry on |
| waiting for the GPU | waits for the graphics chip |
| queued behind job 12 | waits its turn after job 12 |
| noise threshold, denoiser, shutter | noise limit, denoise, motion blur |
| estimated, based on | likely, going by |
| adjacent frames | neighbors |

These are Bullpen's own terms. Keep them, and explain each one once, where it is set:

- **Quick job:** short enough to run between two frames of a long render.
- **Test frames:** rendered first, then the job waits for approval.

## By place

| Where | How | Example |
| --- | --- | --- |
| Status | The state first | Waiting for memory. Needs 18 GB, 15 GB is free |
| Error | What failed, where, and what is safe | Blender crashed on frame 95. Frames 1 to 94 are saved |
| Request | Name both sides | Move Title card ahead of Opening shot? |
| After a choice | What is true now | Title card renders after frame 97 |
| Empty screen | The state, and one way to start | No renders yet |
| Setting | The property, with its unit | Free memory to keep, 8 GB |
| Terminal | The result first, then fields in a fixed order | Timed out after 9 min. Job 12 is still running |
| Log | Events only, no commentary | Retry 1 of 3 |
| Screen reader label | Makes sense without the text around it | Increase free memory to keep |

## Baseball

The name and the look carry the theme. In words it stays in the queue headings, where a glance at the jobs explains it: *On the mound*, *On deck*, *In the books*. A setting switches them to *Running*, *Next* and *Completed*.

Everything else is literal, and so are the terminal, logs, errors and screen reader labels. A theme word never stands for something a person has to act on or could misread. *Warming up* sounds like a renderer loading its scene, so that heading is *Waiting*.
