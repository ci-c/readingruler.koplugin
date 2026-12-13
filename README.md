# Reading Ruler for KOReader

**Reading Ruler** draws a movable underline (or another highlight style) on the
line or word you are reading, so you can keep your place without moving your
eyes across the whole page.

> **This is a fork, not the upstream project.** It is a separate project
> derived from
> [Syakhisk/readingruler.koplugin](https://github.com/Syakhisk/readingruler.koplugin).
> The original plugin and concept are by **Syakhisk Al-Azmi**, released under
> the MIT license (see `LICENSE`). Upstream is not responsible for the changes
> in this fork, and this fork is not affiliated with upstream beyond the
> original authorship.

## This fork

The fork keeps the upstream idea (a movable ruler) and rebuilds the parts
around it:

- Navigation is a flat sequence built from the document's own text boxes:
  columns are detected geometrically, ordered explicitly, and lines (or words)
  are walked one by one. Zoom and pan never reorder the sequence.
- Word-by-word mode with hyphenation: a word broken across two lines is one
  navigation unit, underlined on both parts.
- Direction follows all eight of KOReader's Direction variants (or `auto`),
  plus `inverse_reading_order` in `auto` mode.
- Keyboard control: arrow and page keys move the ruler while it is enabled;
  Alt/Ctrl keeps KOReader's view movement.
- Dispatcher actions so the ruler can be bound to any gesture or profile.
- Autoturn: advances the ruler one unit per interval (it does not turn pages
  itself; the navigation layer turns a page when the flow ends).
- Per-device reading position in the book's sidecar, in a plain-text format
  that is friendly to file sync tools.
- Highlight styles shared with KOReader: underline, strikethrough, invert,
  lighten.
- A viewport adapter that handles panning, clamping, page turns and reflow
  scrolling, including two-page spreads and continuous (CRE) mode.

## Contents

- [Installation](#installation)
- [Reading ruler basics](#reading-ruler-basics)
  - [Enable and disable](#enable-and-disable)
  - [Gestures](#gestures)
  - [Tap-to-move](#tap-to-move)
  - [Dispatcher actions](#dispatcher-actions)
- [Line and word units](#line-and-word-units)
- [Direction](#direction)
- [Ruler appearance](#ruler-appearance)
- [Navigation model](#navigation-model)
  - [The reading flow](#the-reading-flow)
  - [Moving through the flow](#moving-through-the-flow)
  - [Panorama order and pending pans](#panorama-order-and-pending-pans)
  - [Page turns](#page-turns)
  - [Reflow and scroll modes](#reflow-and-scroll-modes)
  - [Position restore and viewport changes](#position-restore-and-viewport-changes)
- [Keyboard control](#keyboard-control)
- [Autoturn](#autoturn)
- [Position persistence](#position-persistence)
- [Settings reference](#settings-reference)
- [Compatibility and limitations](#compatibility-and-limitations)
- [Development](#development)
- [Credits](#credits)

## Installation

1. Copy the `readingruler.koplugin` directory into KOReader's `plugins`
   directory.
2. Restart KOReader.

There are no extra dependencies. The plugin only works inside the reader
(document view), not in the file browser.

## Reading ruler basics

### Enable and disable

- **Main menu → Reading Ruler → Toggle reading ruler** switches the ruler on
  and off.
- The Dispatcher actions `reading_ruler_set_state` (argument: enable or
  disable) and `reading_ruler_toggle` do the same from a bound gesture,
  profile or hotkey.
- The `enabled` setting is persisted. When the ruler is enabled at startup,
  its UI is built, the saved position is restored, and autoturn starts if it
  is configured.
- Enabling builds the ruler widget and restores the last saved position.
  Disabling stops autoturn, repaints the old ruler area, and gives the arrow
  and page keys back to KOReader.
- A short notification confirms enable/disable unless **Notifications** is
  turned off.

### Gestures

The plugin registers **Tap** and **Swipe** gestures only on touch devices, and
only inside the central area of the screen: a 12.5% margin on every side is
ignored (the active region is 75% × 75% of the screen). Gestures bound through
the Dispatcher are not restricted to that area.

| Navigation mode | Tap | Swipe up (north) | Swipe down (south) |
| --- | --- | --- | --- |
| **Tap to move** (default) | next line | previous line | nothing |
| **Swipe to move** | nothing¹ | previous line | next line |
| **None (bring-your-own gesture)** | nothing¹ | nothing | nothing |

¹ Tapping the ruler itself still enters tap-to-move mode in every navigation
mode.

Swipe left/right is ignored. Tap-to-move is independent of the navigation
mode.

### Tap-to-move

Tapping the ruler switches it to **dashed** style and enters tap-to-move mode;
a hint is shown. The next tap moves the ruler to the nearest line (vertical
distance dominates, horizontal distance counts half), and leaves the mode.
Tapping the ruler again exits without moving. This is the fast way to jump
several lines without stepping through them.

The hint for this mode is always shown; the **Notifications** setting only
controls the other status notifications.

### Dispatcher actions

All four actions are registered as general actions, so they can be bound in
KOReader's gesture manager, in profiles, or in any other place that uses the
Dispatcher:

| Action ID | Argument | Effect |
| --- | --- | --- |
| `reading_ruler_move_to_next_line` | none | Move the ruler one unit forward. |
| `reading_ruler_move_to_previous_line` | none | Move the ruler one unit backward. |
| `reading_ruler_set_state` | `true` / `false` (menu: enable / disable) | Enable or disable the ruler. |
| `reading_ruler_toggle` | none | Toggle the ruler. |

The move actions do nothing while the ruler is disabled.

## Line and word units

**Navigation unit** is a setting (`unit`):

- **Line by line** (`line`, default): each navigation step is one text line.
  The ruler underlines the whole column width of that line, from the column's
  median left edge to its median right edge.
- **Word by word (respects hyphenation)** (`word`): each step is one word.

A *word unit* comes from the per-word boxes inside KOReader's native line
boxes. Words keep their order inside the line; when columns or pages are
reversed (right-to-left reading), the word order is reversed too.

Hyphenation: when a line's last word ends with `-` (or a soft hyphen,
U+00AD) and the next line starts a new word, the two are merged into a single
unit. The unit keeps one underline segment per line part, so a word split
across two lines is underlined completely on both parts and is stepped over
once.

When word boxes are unavailable (the corner-query fallback used for some OCR
scans, and reflow/CRE text), every line becomes a single word unit: the whole
line is underlined and moved over as one step.

## Direction

**Direction** controls the order in which columns, pages and lines are read.
The menu offers `Auto (follow document)` plus the same eight variants, labels
and order as KOReader's own Direction setting:

| Value | Menu label | Columns reversed (RTL) | Lines bottom-to-top | Vertical axis |
| --- | --- | --- | --- | --- |
| 0 | Right to Left, Top to Bottom | yes | no | no |
| 1 | Top to Bottom, Right to Left | yes | no | yes |
| 2 | Right to Left, Bottom to Top | yes | yes | no |
| 3 | Bottom to Top, Right to Left | yes | yes | yes |
| 4 | Bottom to Top, Left to Right | no | yes | yes |
| 5 | Left to Right, Bottom to Top | no | yes | no |
| 6 | Top to Bottom, Left to Right | no | no | yes |
| 7 | Left to Right, Top to Bottom | no | no | no |

What each axis does to the ruler:

- **Columns reversed (right-to-left)**: reverses column order inside a page
  and page order across a spread.
- **Lines bottom-to-top**: reverses line order inside each column, so `next`
  walks upward on screen.
- **Vertical axis**: KOReader uses it to decide the viewport's paging axis.
  The ruler ignores it: it always treats text as columns, read column by
  column.

**Auto** resolves as follows:

- In paged native documents: the document's `zoom_direction`, else the global
  `kopt_zoom_direction`, else 7. Spread page order additionally follows
  `inverse_reading_order`.
- In continuous (CRE) or reflowed documents there is no zoom Direction:
  `inverse_reading_order` flips both column and page order, bottom-to-top
  stays off.
- A manually chosen value (0–7) is used as is; `inverse_reading_order` is
  then ignored. Legacy `ltr` / `rtl` values are still read and map to 7 / 0.

Changing Direction while reading drops any pending pan target, re-anchors the
current line in the new sequence by identity (never by screen y), and
repaints.

## Ruler appearance

**Ruler style** (`drawer`):

- **Underline** (`underscore`, default): a line at the bottom of each segment.
- **Strikethrough** (`strikeout`): a line through the middle of each segment.
- **Invert** (`invert`): invert the colors under the segment.
- **Lighten** (`lighten`): darken the area under the segment by the intensity.

**Line thickness** (`line_thickness`): 0–100, default 2. It is the height of
the underline, strikethrough and dashed strokes; invert and lighten cover the
whole segment.

**Line intensity** (`line_intensity`): 0–1 in steps of 0.1, default 0.7. It is
the grayscale color of the line and the strength of the lighten style.

In tap-to-move mode the ruler is drawn dashed: 14 px dash, 10 px gap, with the
same thickness and color.

## Navigation model

### The reading flow

On every page the plugin collects text boxes and builds a **flow**: a flat,
ordered list of lines (or words).

- Columns are clustered by left edge, with a tolerance of
  `max(18, 30 × zoom)` pixels. Full-width lines (headers, captions) are kept
  out of the clustering because they would bridge columns, but every line is
  still assigned to exactly one column afterwards.
- A cluster counts as a column if it is large enough, or if it resembles body
  text in width and height. The resemblance test keeps a short final column
  (chapter end) while rejecting figure labels and margin notes.
- Column order is page-major, then left to right; Direction can mirror it.
  Lines inside a column are sorted by `y` (text index only breaks ties), then
  reversed for bottom-to-top.
- Every non-wide line belongs to exactly one column, by construction. There
  is no "unassigned" branch, so navigation cannot skip a line.

`NAVIGATION.md` documents the navigation matrix and its invariants in more
detail (in Russian).

### Moving through the flow

`next` is simply `index + 1`, `prev` is `index - 1`, with no holes. A step can:

- land on the next line if it is already on screen;
- record a **pending** target and pan the viewport if it is off screen;
- reach the flow boundary (or exhaust everything reachable), after which a
  page turn is legal.

The current line is identified by its native anchor (page, `native_x`,
`native_y`), which survives zoom and pan; in scroll modes the document-space
`y` is the identity. Screen coordinates are never used to identify a line, so
panning cannot teleport the ruler to another column at the same screen height.

### Panorama order and pending pans

When the target line is outside the viewport, the plugin pans in **panorama
order**: it finishes the vertical cycle inside the current horizontal window
first, then shifts right toward a column outside it.

- The pan delta is the minimal translation that brings the target into the
  viewport. Forward movement aligns the target to the leading edge (top/left),
  backward movement to the trailing edge (bottom/right).
- `dx` is zero when the target column is already in the horizontal window, so
  a normal "down the column, reset to page top" step never jerks the view
  sideways.
- If the vertical pan is clamped by the page edge, the plugin retries with the
  full horizontal and vertical delta. If that is clamped too, it skips ahead
  to the next line that can actually be shown; only when nothing is reachable
  does it turn the page.
- A pending target is kept until it lands on screen or becomes stale. It is
  re-identified after a pan by native anchor, then column key, then index. A
  pending that no longer points exactly one step ahead in its direction is
  dropped, never followed sideways.

There is a hard limit of four pan passes per navigation; each pass either
resolves the target, moves the viewport closer, or clamps.

### Page turns

A plain line step turns the page only when the cursor is at the flow boundary
(first or last line). If a move fails in the middle of the flow, the plugin
does not turn the page, because that would skip lines that are still ahead.

Two page-turn paths exist:

- **Boundary**: `GotoPageRel(+1/-1)` for paged documents, `GotoViewRel` for
  CRE and page-scroll modes.
- **Clamped pan**: after a pan that cannot move any further and no following
  line is reachable, the page is turned because those lines could never be
  shown otherwise.

A no-op page turn in the middle of the book raises an error (it is a bug, not
a silent stop). At the end of the book it is treated as a boundary; KOReader
emits `EndOfBook` itself, which stops autoturn. Navigation also has a cycle
detector: within one direction of travel, a repeated state (page, flow index,
line anchor, viewport, pending target) raises a traceback instead of looping.

### Reflow and scroll modes

- **CRE scroll (continuous mode)**: the flow covers the visible screen, so
  its edge is not the document edge. At the edge the plugin scrolls by
  `max(line height, 10) × 1.5` pixels and continues in the rebuilt sequence.
  Panning to a target scrolls by the exact needed delta through the reader's
  scroll primitive instead of jumping a whole page.
- **CRE page mode**: a mid-flow `GotoViewRel` would turn the page and skip
  lines, so a page turn is only allowed at a flow boundary; otherwise the
  ruler lands on the nearest visible line of the target column.
- **Page-scroll mode**: the viewport works on the stacked page states; pans
  use the page geometry, and end-of-flow uses `GotoViewRel`.
- **Paged/reflowed documents**: pans use `PanningUpdate` (clamped to the page
  area); spreads and two-page layouts are handled through each page's screen
  area.

### Position restore and viewport changes

- On a page change the ruler lands on the first line actually on screen when
  moving forward, and on the last visible line when moving backward.
- When the same page is re-laid out (fragment pan, zoom, rotation, CRE scroll),
  the ruler keeps its line identity and follows it to the new screen position.
  If the anchor left the screen, it moves to the nearest visible line of the
  same column, or of the whole flow.
- These events are deduplicated by a viewport signature (pages, zoom,
  rotation, visible area, offset, scroll position, screen size).

## Keyboard control

While the ruler is enabled, unmodified keys move it:

| Keys | Action |
| --- | --- |
| Right, Down, RPgFwd, LPgFwd | Next unit |
| Left, Up, RPgBack, LPgBack | Previous unit |

Alt or Ctrl plus the same keys keeps KOReader's own behaviour instead of
moving the ruler: the plugin re-emits `GotoViewRel(+1/-1)` (move the view one
page forward/back). On SDL builds a physical Ctrl arrives as `Alt`.

To do this, the plugin temporarily marks KOReader's own paging and panning key
bindings inactive while the ruler is enabled, and restores them when it is
disabled or closed. When the ruler is disabled, the plugin's handlers return
`false` and the keys work exactly as in stock KOReader.

## Autoturn

Autoturn advances the **ruler** by one unit every interval. It never turns
pages itself: when the ruler reaches the end of the flow, the normal
navigation layer turns the page.

- **Reading Ruler → Autoturn → Start autoturn** toggles the persistent
  `autoturn_enabled` setting; **Interval** sets the delay in seconds
  (1–3600, default 30).
- The timer runs only while the ruler is enabled. Enabling the ruler starts it
  if the setting is on; disabling it stops it.
- It pauses while a menu or dialog covers the reader: a tick only acts when
  the topmost visible widget is the reader itself. It keeps rescheduling, so
  it resumes after the dialog closes.
- Any user input restarts the countdown, so it never advances immediately
  after a tap or key press.
- It stops when the ruler is disabled, the document or widget closes, the
  device suspends, or the end of the book is reached. Resuming the device
  restarts it if it is still enabled.

A notification shows the interval when autoturn starts (unless notifications
are off).

## Position persistence

The reading position is stored next to the book's sidecar:

```
<book>.sdr/reading_ruler.<device>.txt
```

`<device>` is `$HOSTNAME` (or `$HOST`), with anything outside `[A-Za-z0-9_-]`
replaced by `_`.

The file is plain text, one `key=value` per line:

```
version=1
page=249
native_x=64.555
native_y=54.642
document_y=12034.5
updated=1734000000
```

- `page`, `native_x`, `native_y`: the native anchor of the line.
- `document_y`: written when the mode has a scroll position (continuous
  mode), where screen `y` is not a stable identity.
- `updated`: Unix time of the save.
- `version`: format version (currently 1); files with another version are
  ignored.

Why this shape is sync-friendly:

- **Per device**: two devices never write the same file, so a file-level sync
  tool (Syncthing, rsync) has nothing to conflict on.
- **Separate from `metadata.<ext>.lua`**: KOReader rewrites that file
  constantly, which produces conflict copies when synced.
- **Plain text**: a manual merge is trivial if a conflict copy appears anyway.
- **Atomic write**: content goes to a `.tmp` file and is renamed, so a sync
  never picks up a half-written file.

On load the plugin scans all `reading_ruler.*.txt` files in the sidecar,
validates them, and uses the one with the newest `updated` timestamp: the
newest position wins across devices. The anchor is matched against the current
flow by page and native coordinates (or `document_y`); if it cannot be found,
normal landing is used instead.

## Settings reference

Settings are stored with KOReader's `LuaSettings` in
`<KOReader settings dir>/readingruler_settings.lua`. The **About** entry shows
the exact path, the plugin version, and whether a newer upstream release
exists.

| Key | Type | Default | Meaning |
| --- | --- | --- | --- |
| `enabled` | boolean | `false` | Ruler visible and active. |
| `line_thickness` | integer | `2` | Stroke height, 0–100. |
| `line_intensity` | number | `0.7` | Grayscale/opacity, 0–1 (UI step 0.1). |
| `unit` | string | `"line"` | `line` or `word` (word respects hyphenation). |
| `drawer` | string | `"underscore"` | `underscore`, `strikeout`, `invert` or `lighten`. |
| `navigation_mode` | string | `"tap"` | `tap`, `swipe` or `none`. |
| `direction` | string or integer | `"auto"` | `auto`, a Direction value `0`–`7`, or legacy `ltr`/`rtl`. |
| `notification` | boolean | `true` | Show status notifications. |
| `autoturn_enabled` | boolean | `false` | Autoturn on/off (runs while the ruler is enabled). |
| `autoturn_interval` | integer | `30` | Seconds between ruler advances, 1–3600. |

## Compatibility and limitations

- **KOReader version**: the plugin targets the current KOReader frontend
  (LuaJIT) and uses `InputContainer` key events, Dispatcher actions, view
  module registration and `MovableContainer`. No specific release is pinned;
  a KOReader that lacks or renames those APIs needs an updated plugin.
- **Document view only**: the plugin is registered as document-only, so it
  does nothing in the file browser.
- **MuPDFTwoPage**: two-page spreads are supported through KOReader's current
  page list. Each page is transformed into screen space (including the seam),
  page order follows Direction, and real turns use `GotoPageRel`, the event
  the two-page plugin marks as a genuine turn. Lines outside the visible
  fragment get geometry from the same per-page layout.
- **OCR scans and fallback text**: when the document offers no direct text
  boxes, the plugin falls back to a corner-to-corner text query. KOReader can
  truncate that range between the words nearest the corners, so whole blocks
  may be missing and the ruler may skip lines. Direct text boxes are always
  preferred.
- **Continuous mode page turns**: in CRE page mode the plugin refuses to turn
  the page in the middle of the flow; it lands on the nearest visible line of
  the target column instead.
- **Plugin updates overwrite local patches**: installing a new version by
  replacing the `readingruler.koplugin` directory discards local
  modifications. Keep patches in git (or elsewhere) and re-apply them after
  updating. Settings and the sidecar position live outside the plugin
  directory and survive updates.
- **Line-skipping**: line detection is only as good as the text boxes
  KOReader reports. A short last line of a paragraph can still make the ruler
  skip one line, because KOReader decides which lines are visible on the page.

## Development

The repository is checked with three tools:

```sh
luacheck .             # lint
stylua --check .       # formatting check (stylua . to format)
lua-language-server    # language server, uses .luarc.json
```

- `.luacheckrc`: LuaJIT standard library, max line length 100, no accidental
  globals/unused values/shadowing (only the unused implicit `self` is
  ignored), and the KOReader globals `G_reader_settings` / `G_defaults` are
  declared.
- `stylua.toml`: 100 columns, 4-space indentation, double quotes preferred,
  parentheses always.
- `.luarc.json`: LuaJIT runtime, KOReader frontend libraries from
  `/usr/lib/koreader/frontend` and `/usr/lib/koreader`, strict diagnostics for
  undefined globals/fields and nil checks.
- `docker-compose.yml` runs a KOReader development container
  (`ghcr.io/zephyros-dev/koreader:latest`, port 3000, persistent
  `./koreader` volume, `CAP_NET_RAW`).
- `NAVIGATION.md` describes the navigation model, axes, movement matrix and
  invariants.

The repository ships no test files; correctness is enforced at runtime by the
cursor invariants (index inside the flow, pending exactly one step ahead),
cycle detection, and the error on a no-op page turn.

## Credits

- Original Reading Ruler plugin and concept:
  [Syakhisk/readingruler.koplugin](https://github.com/Syakhisk/readingruler.koplugin)
  by Syakhisk Al-Azmi (MIT license, see `LICENSE`).
- Upstream shout-outs: [koreader/contrib](https://github.com/koreader/contrib)
  and [Billiam/hardcoverapp.koplugin](https://github.com/Billiam/hardcoverapp.koplugin).
- This fork reworks navigation, units, direction handling, autoturn and
  position persistence on top of that original work.
