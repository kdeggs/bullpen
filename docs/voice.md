# How Bullpen talks

For every word a person sees: the app, the command, notifications, errors and docs. The reader renders for a living, or wants to. They know what a GPU, a sample and a frame range are, and they may have a delivery in the morning. Tell them what is happening, what needs them, and what happens if they act.

## The short version

- **Use the field's words.** Explain what is particular to Bullpen, and nothing else. A technical term is right when it is the shortest accurate one: image sequence, view transform, frame rate, absolute path.
- **Explain it the way you would to a colleague, then cut what you'd only say out loud.** Use whole sentences that lead into each other, with words like *because*, *even when* and *so*, and vary them. Three short facts in a row, each with its own full stop, read like a form. *If you'd like*, *whether that's* and *handy* are talk, and can go.
- **Clear first, then as short as it stays clear.** Labels, statuses, captions, tooltips, option help, table cells and log lines can be fragments. Explanations, warnings, questions and errors are sentences.
- **Say it once.** Don't follow a sentence with a second one that explains it and a third that reassures.
- **Say who does what,** when it matters: *Bullpen pauses the render* is easier to follow than *the render is paused*. Leave it out when it's obvious, as in *All finished frames are kept*, so that not every sentence begins with Bullpen. Say *you* when you mean the reader, and *your* only when it matters whose it is.
- **Keep the facts.** A rewrite says everything the old text said: every condition, limit and number, and what leaves the Mac.
- **Read it aloud, as a whole.** Sentences that are fine alone can sound choppy in a row. If you stumble, or wouldn't say it like that, rewrite it.
- **Jobs don't have feelings.** They are queued, paused or waiting for memory. They don't want, rest or take turns.
- **Buttons say what they do.** A verb, and what it acts on: *Stop after this frame*, *Move ahead*. Never *Not now* or *OK* for a real decision.
- **Reassure only when something is at stake:** files, interrupted renders, anything that becomes public. "All 97 finished frames are kept" earns its place.
- **No absolute promises.** Not "plays anywhere" or "never collide".
- **Label estimates,** and say what they are based on.
- **Say what was really checked.** *Passed*, *Not checked* and *Can't be checked* are three different things.
- **Plain isn't stiff.** Contractions are fine. Prefer *Needs approval* to *Approval required*.
- **No slogans.** Say what it does, not how good that is.

The difference in practice:

| Choppy | Natural |
| --- | --- |
| A background service runs your jobs, also while this window is closed. It starts when you log in, for your account only. | Bullpen uses a background service to run your jobs, so they keep going even when this window is closed. It starts automatically when you log in. |
| Files that are there already stay, and hold up only the frames with the same names. | If the folder already has a file with the same name, that frame waits while the others render. |
| What you type beside a preset counts first. | Options you type override the preset. |
| The job belongs to Bullpen and goes on when you close this window. | Bullpen runs the job in the background, so it continues after you close this window. |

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
| the previous version | the version before, the old one |
| unmark | take the mark away |
| even when the app is closed | also when the app is closed |
| automatically, on its own | by itself |
| someone | somebody |
| finished frames are kept | finished frames stay |
| continues, resumes | goes on |
| the frame is skipped | set aside |
| already exists | exists already |
| overrides | counts first |
| interrupted | cut short, broke off |
| already in progress | on its way already |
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
| Command help, first line | What it does, as a command | Pause a job after the current frame |
| Command help, option | A fragment, with an example value | Estimated job duration, such as 40s or 2h |
| Command help, longer text | Sentences, as in the docs | Renders pause after the current frame and resume after the update |
| Refusal | What isn't possible, why, and what to type instead | Frame 5 isn't in the output folder any more. To render it again:  bullpen rerender 1 5 |
| Setting, line below | A fragment that adds what the name doesn't say | Jobs wait when starting them would leave less than this |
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
