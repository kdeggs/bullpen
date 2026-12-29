# 0008: Blender writes down how it shows light

**Status:** accepted, 2026-12-29

## Context

OpenEXR files hold the light of a scene and no view of it. To show such a frame the way its scene does, a viewer needs the same color transform: the view, the look, the exposure and curves of the scene, and the color setup of the Blender that rendered it. OpenColorIO can do that, but it is a large library to build, sign and keep up to date, and it would need the settings of every scene and a copy of every color setup.

## Decision

When a scene saves light, the driver lets Blender put a fixed set of colors through its own transform and save the result as a small picture. The picture is named after its contents and kept beside the queue. Bullpen looks up the colors of a frame in it and fills in between.

The picture is a PNG with 16 bits and 4096 × 64 pixels: 64 tiles beside each other, with red to the right, green upwards and blue from tile to tile. Step 0 to 63 of each color stands for light of 2^(step / 3 - 44 / 3 - exposure), and the pixel is what the scene shows for it. The file is called `<name>_<exposure>.png`, such as `0a1b_-2.5.png`, with the exposure in stops.

The picture has 64 steps for each of red, green and blue, evenly spaced in stops. One of them is exactly 1, where plain views stop at white. The steps move along with the exposure of the scene, so that a dark exposure still reaches the brightest light, and the name of the file ends with that exposure. A test lets the real Blender render a frame and compares both results: the worst pixel is less than 3 of 255 levels off, and the average is far below 1.

## Consequences

- No color library, and every view, look and color setup works, also ones that somebody made.
- It takes about 50 milliseconds when a scene is loaded, and 700 KB for each look.
- Each frame keeps the look of the scene that rendered it, also after the scene has changed. A video uses the look of the scene now for all frames, so that they match.
- There is one look for a whole scene, taken when it is loaded. If the exposure or the view is animated, frames show with that one.
- Frames that Bullpen didn't render have no such picture. They are shown as plain light, and the screen says so.
- Other render programs can give Bullpen a picture of the same kind.
