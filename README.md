# Reading Ruler Plugin for KOReader (flow-based fork)

This is a **fork** of
[Syakhisk/readingruler.koplugin](https://github.com/Syakhisk/readingruler.koplugin),
maintained as a separate project. It keeps the original idea - a movable
underline that guides reading - but its navigation core has been rewritten,
so it behaves differently from upstream.

The upstream project is the source of the plugin concept, the gestures and
the settings UI. Everything about how the ruler moves through a document is
this fork's own work.

## What is different from upstream

- **Navigation follows a geometric reading flow, not guesses.**
  Columns are detected from the page geometry (left margins, median right
  edges) and every text line is assigned to exactly one column - no line
  can be silently dropped. Navigation is an index into that sequence:
  next is `index + 1`, so a line cannot be skipped, and a page turn is only
  possible at the sequence boundary.
- **Panorama order.** Moving down a column and off its bottom edge resets to
  the top of the page inside the current horizontal window *before* the view
  shifts right. The page is turned only after the last line of the last
  column.
- **Line and word modes.** In word mode the ruler moves word by word and a
  word hyphenated across a line break (`inter-` / `national`) is a single
  unit underlined on both line parts. It follows the same hyphenation rule
  as KOReader's own text extraction.
- **Reflow support.** In CRE scroll mode the position is tracked by
  document coordinates and the view scrolls by the exact delta instead of a
  whole page.
- **Highlight-style rendering.** The ruler can be drawn as underline,
  strikethrough, invert or lighten - the same drawers KOReader uses for
  highlights - across one or more segments.
- **Position is saved** in the book's `.sdr` directory as a small
  per-device plain-text file (`reading_ruler.<device>.txt`), which is safe
  to sync with file-level tools like Syncthing: devices never write the
  same file, and a manual merge is trivial if needed.
- **Keys.** While the ruler is enabled the arrow / page keys move it; with
  the modifier they keep KOReader's default paging behaviour.

See [NAVIGATION.md](NAVIGATION.md) for the navigation model and the
axes matrix (page layout, zoom mode, direction mode, viewport).

## Installation

Copy this directory into KOReader's plugin directory as
`readingruler.koplugin`:

```
koreader/plugins/readingruler.koplugin/
```

The original plugin's instructions still apply for gestures and menu
entries.

## Development

- `luacheck .` - strict lint (`.luacheckrc`)
- `stylua .` - formatting (`stylua.toml`)
- Headless test harnesses live outside the repository for now; the
  navigation invariants they check are described in `NAVIGATION.md`.

## License

Same license as upstream - see [LICENSE](LICENSE).
