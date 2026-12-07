# Temperature in the sky orb: design

## Why

First player comment: the four-line readout beside the minimap is distracting and redundant when the
tooltip has everything; they asked for a way to turn it off. (`/imw readout` already hides it, but
it's only listed in `/imw help`.)

## What

A second readout style, `orb`: the text lines are hidden and the temperature is drawn inside the
sky orb, small and outlined along its bottom edge (like a bag-slot stack count), over the sun /
moon / weather art. Hover the orb for the full tooltip, as now.

- Styles: `text` (today's four lines, the default, so nothing changes for current players) and `orb`.
- **Shift-click** the orb or a text line switches style. The tooltip gets a grey hint line saying
  what Shift-click will do. `/imw style text | orb` does the same in writing.
- Shift-drag still moves the orb when it has its own spot; a click isn't a drag, so they don't clash.
- The number has no unit (`10°`); the tooltip carries °C / °F. Same temperature colours and the same
  smooth count-up as the text. Shown indoors too. No thermometer badge in this style (no room).
- `/imw readout` still hides the readout in either style (in `orb` style: hides the number).
- Release notes mention both `/imw style orb` and `/imw readout`.

## Approaches considered

- **Number in the sky orb** (picked): adds nothing new to the minimap, stays off Geography's side.
- A separate temperature bubble on the rim: more clutter, crowds Geography's orb on the left.
- Only a hide toggle: already exists (`/imw readout`).

## Left to the builder

Font size relative to the orb, exact offset from the bottom edge, which frame owns the font string
(it must sit above the weather art and the falling particles).
