# Temperature in the Sky Orb Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** A second readout style, `orb`, that hides the four text lines and draws the temperature inside the sky orb; Shift-click or `/imw style` switches styles.

**Architecture:** One pure formatter in `Core.lua` (tested). Everything else is in `UI.lua`: a font string on the orb fed by the existing count-up `Render()`, a `db.style` setting, Shift-click handlers on the orb and readout rows, a tooltip hint, a slash command.

**Tech Stack:** Lua 5.1, WoW classic-era API (`## Interface: 16001`), tests via `lua tests/run.lua`.

**Spec:** `docs/superpowers/specs/2026-12-07-temperature-in-orb-design.md`

## Global Constraints

- Default style is `text`: existing players see no change.
- Number has no unit, e.g. `10°`; colour from the existing `TempColor`.
- Shift-drag on the orb keeps moving it (when unlocked and not on the stock icon).
- `/imw readout` hides the readout in either style (in `orb` style: hides the number).
- Tooltip hint line in grey (0.5, 0.5, 0.5), like the existing "Shift-drag to move".

## Review Focus

- `-0.4°C` must show `0°`, not `-0°` (covered by the Task 1 test).
- Fahrenheit players see the number in °F (`/imw f` then the orb shows `50°` for 10°C) (Task 1 test).
- With `/imw orb` (orb hidden) in `orb` style there's no temperature anywhere on screen; accepted, and `/imw style` prints a hint if the orb is hidden.
- Shift-clicking the skinned stock frame must not also open the stock frame's own click action (the orb Button sits above it and swallows the click).
- Indoors the orb draws the indoor art and returns early from `UpdateOrb`; the number is set in `Render()`, so it still shows.

---

### Task 1: `ns.Degrees` formatter

**Files:**
- Modify: `Core.lua` (append)
- Test: `tests/core_spec.lua` (append)

**Interfaces:**
- Produces: `ns.Degrees(c: number, fahrenheit: boolean) -> string`, e.g. `"10°"`.

- [ ] **Step 1: Write the failing test**

```lua
test("Degrees: rounded, no unit, no minus zero, Fahrenheit", function()
	eq(ns.Degrees(10.4, false), "10°")
	eq(ns.Degrees(-3.6, false), "-4°")
	eq(ns.Degrees(-0.4, false), "0°")
	eq(ns.Degrees(10, true), "50°")
	eq(ns.Degrees(-17.9, true), "0°")
end)
```

- [ ] **Step 2:** `lua tests/run.lua` → FAIL (`attempt to call field 'Degrees'`).
- [ ] **Step 3:** Implement in `Core.lua`: convert if `fahrenheit` (`c * 9 / 5 + 32`), `floor(x + 0.5)`, turn `-0` into `0`, append `°`.
- [ ] **Step 4:** `lua tests/run.lua` → all pass.
- [ ] **Step 5:** Commit `feat: degrees formatter for the orb`.

### Task 2: the `orb` style in UI.lua

**Files:**
- Modify: `UI.lua` (DEFAULTS, orb creation, tooltip, `Render`, `ApplySettings`, slash commands, HELP)
- Modify: `README.md` (Commands table), `docs/curseforge.md` if it lists commands

**Interfaces:**
- Consumes: `ns.Degrees`.

- [ ] **Step 1:** `DEFAULTS.style = "text"` (`text` | `orb`).
- [ ] **Step 2:** `orb.temp`: a FontString on a child frame of `orb` with frame level above `orb.window` and `faller` so it draws over the weather and particles; anchored `BOTTOM` of `orb.window`, small offset up; `OUTLINE` font, size about 0.45 × window width (min 8), resized in `PlaceOrb()` since the window size changes when skinned.
- [ ] **Step 3:** In `Render()`: `orb.temp:SetText(ns.Degrees(shown.temp, db.fahrenheit))` and `SetTextColor(TempColor(shown.temp))`.
- [ ] **Step 4:** `ApplySettings()`: `readout:SetShown(db.showReadout and db.style == "text")`; `orb.temp:SetShown(db.showReadout and db.style == "orb")`.
- [ ] **Step 5:** Clicks. `orb:RegisterForClicks("LeftButtonUp")`; an `OnClick` on the orb and an `OnMouseUp` on each readout row (rows are Frames): if `IsShiftKeyDown()` and not just dragged, flip `db.style`, `ApplySettings()`, and refresh the tooltip if it's showing. The orb's `OnDragStop` sets a flag so the click that ends a drag doesn't flip.
- [ ] **Step 6:** Tooltip: after the flavor line, grey hint `"Shift-click: temperature in the orb"` (style `text`) or `"Shift-click: show the readout"` (style `orb`); only when `db.showReadout`.
- [ ] **Step 7:** `/imw style text | orb` (no arg = flip), prints the new style; prints `"The sky orb is hidden: /imw orb shows it."` when `orb` style and `not db.showOrb`. HELP line: `"/imw style text | orb - the readout as text beside the minimap, or just the temperature inside the sky orb (Shift-click either to switch)"`. `/imw reset` leaves the style alone.
- [ ] **Step 8:** README Commands table: add `/imw style orb` ("Just the temperature, inside the sky orb (Shift-click switches)") and `/imw readout` ("Hide or show the readout").
- [ ] **Step 9:** `lua tests/run.lua` passes; check `getDiagnostics` on `UI.lua` shows no new warnings.
- [ ] **Step 10:** Deploy (copy `Core.lua`, `UI.lua` to `_forever_\Interface\AddOns\ImmerseMe_Weather\`), then the user checks in game: Shift-click text → number in orb; Shift-click orb → text back; `/imw f` changes number; tooltip hint; `/reload` keeps the style.
- [ ] **Step 11:** Commit `feat: show the temperature inside the sky orb`.
