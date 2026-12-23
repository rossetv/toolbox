# Design

How Toolbox looks, moves and speaks. Code comments cite these sections by number, so numbers never change. Every token is defined in [`Theme.swift`](Sources/Toolbox/DesignSystem/Theme.swift).

![The finished screen with its parts named](docs/images/window.svg)

## 1. Principles

1. **One window, no sidebar.** 900×640 at least.
2. **One list, two switches.** Compress and OCR both apply in a single pass.
3. **History is not a page.** It sits under the empty screen and in the `⋯` menu.
4. **Nothing is final.** Every version stays until quit and can be swapped back.
5. **Problems are rows, not alerts.** The fix sits beside the file, and the others finish.

## 2. Colour

One accent, for things you can press. The other colours say what state something is in.

| Token | Light | Dark | For |
|---|---|---|---|
| `background` | `#F5F5F7` | `#1C1C1E` | Canvas, row hover |
| `surface` | `#FFFFFF` | `#242426` | Window, cards, popovers, sheets |
| `text` | `#1D1D1F` | white | Main text |
| `textSecondary` | black 80% | white 80% | Subtitles |
| `textTertiary` | black 56% | white 56% | Meta lines, captions, disabled |
| `accent` | `#0071E3` | `#0A84FF` | Rings, glyphs, tints |
| `accentFill` | `#0071E3` | same | Fills under white words |
| `link` | `#0061C2` | `#4BA8FF` | Text links, accent-coloured words |
| `success` | `#207836` | `#32D74B` | Done, savings |
| `warn` | `#FF9F0A` | same | Needs attention |
| `danger` | `#D40015` | `#FF584E` | Errors, locked files |
| `stroke` | black 16.8% | white 16.8% | Control borders |
| `sep` | black 12% | white 12% | Separators |
| `hairline` | black 9.6% | white 9.6% | Fainter inset lines |
| `fill` | `#1D1D1F` 6% | white 10% | Quiet controls |
| `track` | `#1D1D1F` 12% | white 12% | Progress track |
| `documentBadge` | `#FF3B30` | same | The PDF label on thumbnails only |

Under Increase Contrast `textTertiary` goes to 72%, `textSecondary` to 90%, and `stroke`, `sep` and `hairline` to 45%.

Text colours keep 4.5:1 on every row tint (`ThemeTests` checks it), so no `danger` words on `fill` in dark, and no `success` or `danger` words on the update banner.

`SecondaryButton` is `#3A3A3C` in dark, lighter than `surface` on purpose.

## 3. Typography

The system font, always through `.themeFont(_:)`. Every number uses `.monospacedDigit()`.

| Role | Size, weight | Tracking | For |
|---|---|---|---|
| `windowHeadline` | 22 semibold | −0.3 | "3 files" |
| `sheetTitle` | 17 semibold | −0.2 | Sheet titles |
| `rowName` | 15 semibold | −0.2 | File names |
| `bodyStrong` | 13 semibold | −0.2 | Footer totals |
| `body13` | 13 | −0.2 | Plain figures |
| `meta` | 12 | −0.2 | The line under a file name |
| `caption` | 11.5 | −0.2 | Popover subtitles, times |
| `sectionLabel` | 11 semibold, capitals | +0.4 | "QUALITY", "TODAY" |
| `link` | 14 | −0.224 | Text links |
| `captionBold` | 14 semibold | −0.224 | Emphasis |
| `micro`, `microBold` | 12, 12 semibold | −0.12 | Fine print |
| `nano` | 10 | −0.08 | Legal text |

## 4. Components

Look here before you make a new one.

### 4.1 In `Components.swift`

| Component | What it is |
|---|---|
| `PrimaryButton` | The one filled button: the next step. `compact` is for the update banner. |
| `LinkButton` | A text action, such as "+ Add" |
| `StatPill` | A small figure in a pill: success, neutral or accent |
| `PDFThumbnail` | The first page, with a red PDF label |

### 4.2 In `QueueComponents.swift`

| Component | What it is |
|---|---|
| `VerbChip` | Compress or OCR. The label switches it, the arrow opens its options: two separate actions for VoiceOver. |
| `QueueRow` | A file, in every state. Only its thumbnail and name open it. Return opens, Space shows the menu, Delete removes, ⇧⌘R shows it in Finder. Whatever hover reveals, focus and right-click reach too. |
| `QueueRowSizeColumn` | Size now → size after, at least 80pt, right-aligned |
| `StatusIndicator` | Green tick: done. Amber "!": done, with a note. Grey "−": nothing needed. Red triangle: failed. Blue arc: working. Dashed ring: waiting. |
| `CapsuleProgressBar` | Progress of the whole batch |
| `CapsuleBadge` | The version in use, and "Now" on a quality card |
| `PasswordEntry` | Password field and "Unlock". Return tries the password, never starts a run. It empties as soon as it is sent. |
| `BatchCard` | A past batch |
| `SecondaryButton` | A neutral button |
| `SegmentedRow`, `DropdownRow`, `ToggleRow`, `RadioRow` | Options inside popovers |
| `PopoverChrome`, `SheetChrome` | The frames. `PopoverChrome` turns vibrancy off, or a system switch nearly vanishes when off. |

### 4.3 Not components

The `⋯` and "Saving beside the originals" menus are native. The finished header, the About sheet and the cards of Change quality and Compare belong to their screens.

## 5. Spacing and corners

Spacing: `small` 8, `medium` 16 (row inset), `large` 24 (window sides).

| Radius | Value | For |
|---|---|---|
| `control` | 8 | Buttons, chips |
| `row` | 10 | Rows, quality cards, scan banner |
| `card` | 12 | Popovers |
| `sheet` | 14 | Sheets |
| `pill` | 980 | Badges, toggle tracks |

## 6. Depth and focus

Surfaces are flat. Only these have a shadow:

| | Shadow | Ring |
|---|---|---|
| Popover | black 24%, radius 23, y 16 | the system's |
| Sheet | black 34%, radius 30, y 26 | 0.5px `stroke` |
| Secondary button | black 18%, radius 1.5, y 0.5 | 0.5px `stroke`, inset |
| Thumbnail | one tight, one wide and soft | none |

**Keyboard focus is the system's ring** on what you can press. A row only shapes it to its corners; draw no second one. Some controls draw their own 2px `accent` ring instead: the password field, "Find a file", Change quality's cards and file rows, and Compare's line.

- Focus from the keyboard always shows it.
- Focus from a click never does: give the control `.clearsClickFocus()`, not its own `@FocusState`.
- Focus the system assigns by itself is cleared by `WindowSetup.installStrayFocusClear(on:)`.
- Use `.focusEffectDisabled()` only where the control draws its own ring. Alone, it hides focus from people who need it.

## 7. Do and don't

| Do | Don't |
|---|---|
| Keep `accent` for things you can press | Add a second accent |
| Keep fills flat | Add gradients or a glow to a button |
| Use capitals and wide tracking for `sectionLabel` only | Add a border without recording why in §11 |
| Give every hover action a keyboard path | Use `NSCursor.push()`; use `.pointingHandCursor()` |

## 8. Motion

| Token | Value | For |
|---|---|---|
| `standard` | spring 0.35, damping 0.85 | Most changes |
| `hover` | 0.15s | Hover |
| `press` | 0.12s | Press |
| `popover` | 0.3s | Popover: fade, scale, rise |
| `sheet` | 0.38s | Sheet: fade, scale, rise |
| `banner` | 0.45s | Update banner slides down |
| `checkPop` | 0.45s | A tick pops, 0.4 → 1.16 → 1; rows 0.25s after the header |
| `rowPoof` | 0.24s | A removed row: squeeze to 0.88 (0.98 across), drift −5pt, blur 9, fade |
| `capGlow` | 1.6s | Glow at the end of the progress bar |
| `hoverOpacity`, `hoverLift` | 0.9, −1pt | Filled buttons |
| `pressScale` | 0.97 | Every button, through `MotionButtonStyle` |
| `linkHoverOpacity` | 0.6 | Text links |

| Without a token | |
|---|---|
| Progress bar sweep | 1.9s |
| Shimmer on a working row | about 2.4s |
| Status arc | 0.2s linear, never spins |
| Waiting ring | breathes, 2.2s |
| Dragged pages | arrive 70ms apart, float for 3.4s |
| Icon on the empty screen | follows the pointer in 90ms: ±11° and ±13°, ±7px, scale 1.05; settles in 0.5s |
| Header | words swap in one frame, height moves on `standard` |
| New row | rises 26pt |
| End of a run | rows travel to their groups; a list that must jump to its top fades over 0.25s |
| Empty screen ↔ list | cross-fade, ±10pt |
| Row gear, radio dot, quality tick | from scale 0.7, 0.1, 0.4 |
| Quality cards, scan banner | settle from −6pt |

**Hover fills:** `background` for secondary buttons, rows, cards and chips that are off; `fill` for `⋯`; `track` for the version badge.

**Reduce Motion** removes movement, never the change itself. The progress bar and a row's arc still fill, because they show real progress.

## 9. Screens

Each screen in detail: [docs/design/screens.md](docs/design/screens.md).

## 10. Wording

The exact words: [docs/design/copy.md](docs/design/copy.md).

Plain and short. Say what happened and what to do next, and never promise a size that isn't certain.

## 11. Departures from the original design

The app follows a design handoff. These differences are deliberate; record any new one here.

| Difference | Why |
|---|---|
| Text links are 14pt, not 13 | Kept across the whole app |
| Thumbnails have two shadows | One looks like a smudge at that size |
| The finished screen keeps the list, in groups | Nobody has to hunt for the files that need them |
| Change quality and Compare are our own screens | Sizes and percentages are always the true ones |
| A file that grew because text was added shows both sizes and a warning | Honest |
| The working footer says several files run at once | They do |
| Words for a failed compression, such as "Now searchable, but couldn't be made smaller" | The handoff had none |
| A version that can't be brought back says so, and names the one still in use only while that file exists | Never claim a file that has gone |
| "Locate…", "Try Again", "Skip" and "Undo" disappear during a run | A button that does nothing is worse than none |
| Every button has a press effect, and more changes animate | The owner asked for more polish |
| The status arc doesn't spin | Its length already shows progress |
| `VerbChip` presses one half at a time | It is two buttons |

Still open: `SectionLabel` draws 12pt `microBold` instead of `sectionLabel`.
