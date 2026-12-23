# Toolbox — Design System

Toolbox's visual law: colours, type, spacing, radii, shadows, motion, the component
inventory, the screens, and the copy register. Rewritten 2026-07-30 from
the "Toolbox UI Redesign" handoff (human decision D4) as the single-window unified-queue
app — no sidebar, one queue of PDFs plus two independently toggleable verbs (Compress,
OCR) applied in one pass. The handoff's colours, type sizes, spacing, radii, copy and
motion timings are matched exactly except where §11 records a deliberate divergence.
Behavioural law lives in `.claude/specs/20260730-ui-redesign.md`; this document is
self-contained for the visual language and does not depend on anything outside the repo.

Code identifiers are canonical throughout — `Theme.Colors.background`, not the design
source's raw `bg`. Every token below is named exactly as it appears in
`Sources/Toolbox/DesignSystem/Theme.swift`.

## Section Index

| § | Section |
|---|---|
| 1 | Visual Language and Principles |
| 2 | Colour Tokens |
| 3 | Typography |
| 4 | Components |
| 5 | Layout, Spacing and Radii |
| 6 | Depth, Elevation and Focus (Accessibility) |
| 7 | Do's and Don'ts |
| 8 | Motion |
| 9 | Screens |
| 10 | Copy Register |
| 11 | Divergences from the Handoff |

## 1. Visual Language and Principles

Toolbox is one window: a queue of PDFs and the verbs you tick. Five structural rules
carry every screen:

1. **No sidebar.** The window is a single content pane, 900×640 minimum.
2. **One queue, two verbs.** Compress and OCR are toggle chips above the file list. Both
   can be on; a run applies both, per file, in one pass.
3. **History is not a page.** Recent batches surface at the foot of the empty state and
   as a sheet from the `⋯` menu.
4. **Versions, not regret.** Every produced variant stays on disk until quit and can be
   swapped instantly.
5. **Problems are rows, not alerts.** A locked, missing or unreadable file shows inline
   with its fix beside it (a locked one, its password field); the rest of the batch completes.

Visual character: a light neutral canvas (`background`/`surface`) carries **one**
chromatic accent (system blue) reserved exclusively for interactive elements — semantic
colours (`link`, `success`, `warn`, `danger`) communicate state, they are not a second
accent. Surfaces are flat: no gradients, shadow used only where §6 names it, borders rare
and only as recorded. The system font (SF Pro / San Francisco) is used at its own optical
size automatically — every role in §3 sits at or below 22pt, well inside the Text optical
range, so nothing in this app ever needs the Display cut. Every number on screen —
sizes, percentages, counts, timings — is `.monospacedDigit()`.

## 2. Colour Tokens

Every named token is a `Theme.Colors` case. Light/dark pairs resolve automatically via
`Color(light:dark:)`, which AppKit re-evaluates on every appearance change.

| Token | Light | Dark | Use |
|---|---|---|---|
| `background` | `#F5F5F7` | `#1C1C1E` | App canvas, row hover fill, recessed "grouped" fill |
| `surface` | `#FFFFFF` | `#242426` | Window content surface: detail pane, cards, popovers, sheets |
| `text` | `#1D1D1F` | white | Primary text |
| `textSecondary` | black 80% | white 80% | Subtitles, secondary text |
| `textTertiary` | black 48% | white 48% | Meta lines, captions, disabled/muted state |
| `accent` | `#0071E3` | `#0A84FF` | The single chromatic accent — interactive elements only |
| `link` | `#0066CC` | `#2997FF` | Inline text links — distinct from `accent` |
| `success` | `#34C759` | `#32D74B` | Completion, savings figures |
| `warn` | `#FF9F0A` (one constant, both appearances) | | Partial results, needs-attention |
| `danger` | `#D70015` | `#FF453A` | Password/error rows |
| `stroke` | black 16.8% | white 16.8% | Control border / inset ring |
| `sep` | black 12% | white 12% | 1px section separators |
| `hairline` | black 9.6% | white 9.6% | Inset hairlines, fainter than `sep` |
| `fill` | `#1D1D1F` 6% | white 10% (deliberately asymmetric — not a mirrored pair) | Quiet control fill: hover backgrounds, capsule chips at rest |
| `track` | `#1D1D1F` 12% | white 12% | Progress-bar track |
| `documentBadge` | `#FF3B30` (single constant; no handoff counterpart) | | PDF file-type iconography only — outside the single-accent rule, used solely by `PDFThumbnail`'s label band |

Component-local, not `Theme` tokens: `SecondaryButton`'s dark fill (`#3A3A3C`) is
deliberately **not** `surface`'s dark value (`#242426`) — the design wants a visibly
lighter grey for secondary buttons than the window surface behind them.

## 3. Typography

Every role is a `Theme.Typography` case, applied via `Text.themeFont(_:)` (font + tracking
together). All sizes in points; tracking in points (negative = tighter).

| Role | Size / Weight | Tracking | Use |
|---|---|---|---|
| `windowHeadline` | 22 / semibold | −0.3 | "3 files", "32.6 MB lighter" |
| `sheetTitle` | 17 / semibold | −0.2 | "Recent batches", "Different quality for these 3 files" |
| `rowName` | 15 / semibold | −0.2 | Queue row filename |
| `bodyStrong` | 13 / semibold | −0.2 | "3 files in Contracts", footer totals |
| `body13` | 13 / regular | −0.2 | Plain 13pt figures, arrow-separated sizes |
| `meta` | 12 / regular | −0.2 | Row descriptive meta line ("48 pages, mostly photographs") |
| `caption` | 11.5 / regular | −0.2 | Popover/radio-row subtitles, batch-card timestamps |
| `sectionLabel` | 11 / semibold, uppercase | +0.4 | "QUALITY", "TODAY" group labels |
| `link` | 14 / regular | −0.224 | Inline text links — **see §11**, the handoff pins 13pt |
| `captionBold` | 14 / semibold | −0.224 | Pre-redesign emphasised caption role, unchanged |
| `micro` | 12 / regular | −0.12 | Fine print (pre-redesign role, unchanged) |
| `microBold` | 12 / semibold | −0.12 | Bold fine print (pre-redesign role, unchanged) |
| `nano` | 10 / regular | −0.08 | Legal text, smallest size (pre-redesign role, unchanged) |

Unlabelled small text in the handoff inherits its document-wide −0.2 default; `bodyStrong`,
`body13`, `meta`, `rowName` and `sheetTitle` all carry that value for this reason, not by
coincidence. `sectionLabel`'s positive tracking is the one deliberate exception — uppercase
micro-labels need the air back.

## 4. Components

### 4.1 Retained (Phase 0)

Four components pre-date the redesign and are restyled, not replaced — their names and
call sites are unchanged.

- **`PrimaryButton`** — the filled accent CTA: white 14/semibold label, flat `accent`
  fill (no gradient, no glow — §7), `control` (8) radius. "Choose Files…", "Start",
  "Update", "Add Files…". A `compact` variant (13/semibold, 6×16 padding) exists for the
  update banner only — a full-size CTA overpowers a slim strip of 13pt text.
- **`LinkButton`** — a borderless `link`-blue text action: "+ Add", "Clear", "Change…",
  "Reset override", "See what changed". See §11 for its recorded size divergence.
- **`StatPill`** — a small `pill`-radius badge for a short stat. Tones: success / neutral
  / accent.
- **`PDFThumbnail`** — a first-page render with an optional red "PDF" label band
  (`plain: true` suppresses it). Carries a
  two-layer shadow (tight contact + wide soft) rather than a single shadow — a recorded
  divergence (§11): one shadow reads as a grey smudge at thumbnail size.

### 4.2 New (queue redesign)

All defined in `Sources/Toolbox/DesignSystem/QueueComponents.swift`.

- **`VerbChip`** — the Compress/OCR batch-wide toggle. A compound control: the label
  toggles the verb on/off, the suffix/chevron (present only once the verb is on and has
  options) opens that verb's options popover — two separate VoiceOver actions, never one
  ambiguous control.
- **`StatusIndicator`** — the queue row's one trailing mark: `finished` (green disc with a
  check, pops in), `warn` (amber disc with "!" — done, with something to say; never a
  tick), `unchanged` (grey disc with "−" — nothing needed doing), `problem` (red triangle —
  could not be done), `active(fraction)` (accent arc trimmed to `fraction`, starting at
  twelve o'clock — it does not spin, §11) and `queued` (breathing dashed ring).
- **`CapsuleProgressBar`** — the Working screen's batch-wide bar: gradient `accent`
  fill, a glowing leading cap, a periodic light sweep. Sweep and cap gate on Reduce
  Motion; the fill-width animation itself does not, since it communicates real progress.
- **`CapsuleBadge`** — the pill that names the version in use on a finished row (stack
  glyph, `fill`, hovering to `track`), and the "Now" tag on a quality card. Not used for the
  quality popover's RECOMMENDED tag.
- **`QueueRowSizeColumn`** — the 70pt right-aligned current→target size column of a
  `QueueRow`.
- **`QueueRow`** — the one row shape in every queue state. Keyboard focus is a 2px accent
  ring (§6); thumbnail, name and meta lead, and only the thumbnail and name open the file,
  never the meta line or the row's full width. A waiting file has a hover-revealed gear in a
  reserved slot (it stays, in `accent`, while the file has its own settings) and an
  always-drawn × (26pt, `textTertiary`, a `danger` disc on hover). A file that has run has
  "Open" and "…" on hover or focus instead. A file with a way out ("Locate…", "Try
  Again", "Compare…", "Skip", "Undo") shows it all the time. Return opens, Space shows the
  menu, Delete takes the row off the list, and a right-click gives the same menu. A note
  about what happened gets up to three lines of its own under the meta, the whole text on
  hover: neutral when it only says where the new file went, `danger` when something failed.
  In a very wide window the buttons stay beside the words.
- **`PasswordEntry`** — the secure field and "Unlock" on a locked row, 250pt, beside "Skip",
  styled as the Change quality search box. Return tries the password and never starts a run;
  Escape empties the field and returns to the row; Space and Delete stay in the field. The
  field empties as soon as its text is sent. Why a password was refused sits under it in
  `danger`, and the row grows with the standard curve (at once under Reduce Motion).
- **`BatchCard`** — a recent-batch summary tile: the empty-state history strip
  (`trailingLink`, e.g. "Open folder") and the Recent-batches sheet's rows
  (`trailingValue`, a plain savings figure) — the two trailing shapes are mutually
  exclusive.
- **`SecondaryButton`** — a neutral filled button: "Show in Finder", "Change Quality…",
  "Cancel". Dark fill is a component-local `#3A3A3C` (§2), not `surface`.
- **`SegmentedRow`** — a compact 2/3-way segmented control (Fast/Accurate,
  Smallest/Balanced/High). Custom-drawn to match this design system rather than
  AppKit's native `.segmented` chrome.
- **`DropdownRow`** — a labelled system dropdown (the language picker). Reuses
  `SectionLabel` for its group label — see §11 for a token gap on that shared label.
- **`ToggleRow`** — a titled system toggle with a state-line beneath it ("Rebuild the
  text", "Read the text (OCR)").
- **`RadioRow`** — a single-select row: the quality popover's, which draws no glyph on an
  unselected row (`showsUnselectedIndicator: false`).
- **`PopoverChrome` / `SheetChrome` / `UpdateBannerChrome`** — shared containers.
  Popover: fade + scale + rise entrance (anchor and tail are the system popover's own —
  `PopoverChrome` draws neither), and it pins its window to the plain, non-vibrant
  appearance: a popover window comes up vibrant, which AppKit resolves NATIVE control
  colours against, and the system switch's off-state track then composited to near-white
  over the chrome's own opaque surface. Sheet: dim overlay, centred,
  fade + rise + scale entrance. Update banner: full-width strip under the titlebar,
  slide-down entrance. All three gate their entrance transform on Reduce Motion
  (appear instantly, no transform, when it is on).

### 4.3 Non-components

Recorded so a reader sees "no component" rather than "component missing": the `⋯` menu
and the "Saving beside the originals ⌄" control are native SwiftUI `Menu`s; the
finished header's mark and title are composed in `QueueHeaderView` itself, not a shared
component; the About sheet's content (icon, version, links) is composed by the app layer,
not pinned here. The Change-quality and compare screens keep their own cards, tick boxes and
rows beside them, in `Queue/`.

## 5. Layout, Spacing and Radii

**Spacing** (`Theme.Spacing`): `small` = 8, `medium` = 16, `large` = 24. Window side
padding uses `large`; row inset uses `medium`. Row padding (12) and header/footer
paddings (20 / 24 / 14–16) are screen-level constants, not named tokens.

**Radii** (`Theme.Radius`):

| Token | Value | Use |
|---|---|---|
| `pill` | 980 | Pill CTAs, compact badges (`StatPill`, `CapsuleBadge`), toggle tracks |
| `card` | 12 | Popovers (`PopoverChrome`) |
| `sheet` | 14 | Sheets (`SheetChrome`) |
| `row` | 10 | `QueueRow`, the quality cards, the scan banner |
| `control` | 8 | Buttons, verb chips |
| `input` | 11 ("Comfortable"; no handoff counterpart) | Inherited from before the redesign |

The gear button (26pt circle) and the empty-state drop icon disc are literal `Circle()`
shapes, not a named radius token.

## 6. Depth, Elevation and Focus (Accessibility)

| Level | Treatment | Use |
|---|---|---|
| Flat (Level 0) | No shadow | Most surfaces — shadow is the exception, not the default (§7) |
| Popover | `black 24%`, radius 23, y 16, + 0.5px `stroke` ring | `PopoverChrome` |
| Sheet | `black 34%`, radius 30, y 26, + 0.5px `stroke` ring | `SheetChrome` |
| Secondary button | `black 18%`, radius 1.5, y 0.5, + inset 0.5px `stroke` ring | `SecondaryButton` |
| PDFThumbnail (recorded divergence, §11) | Two stacked shadows — tight contact + wide soft | `PDFThumbnail` |
| **Focus (Accessibility)** | **2px solid `Theme.Colors.accent` outline** | Keyboard focus on every interactive element |

### Focus (Accessibility)

Every interactive element shows a **2px solid `accent`** outline when it holds keyboard
focus — `QueueRow`'s `.strokeBorder(Theme.Colors.accent, lineWidth: isFocused ? 2 : 0)` is
the pattern every focusable control follows. This is the standing invariant behind the
"stray blue focus ring" fix (`.claude/memory/20260725-stray-focus-ring-invariant.md`):

- **Keyboard-assigned focus always shows the ring.** Tab/arrow navigation assigns focus
  on a `.keyDown` event and the ring stands — this is never hidden.
- **Click-assigned focus is cleared.** A mouse click on any focusable plain-rendering
  button (every control styled with `MotionButtonStyle`, which renders plain) makes it
  first responder and AppKit draws a ring the user never asked for.
  Every such control carries `.clearsClickFocus()` (`DesignSystem/Components.swift`)
  unless it deliberately keeps click focus. Never re-implement this with a local
  `@FocusState` clear — that per-control approach is how the defect kept recurring.
- **Auto-assigned focus** (window re-key, a popover closing — which never takes key
  status, so a key-transition observer alone misses it — app reactivation) is swept by
  `WindowSetup.installStrayFocusClear(on:)`: a KVO watch on the main window's
  `firstResponder` that clears any assignment whose current event is not `.keyDown`.
- **`.focusEffectDisabled()` is reserved**, never reached for first, and today has no
  carve-outs at all: every sheet is presented as an in-window overlay, so the main window's
  net covers all of them — About included. Hiding a ring anywhere blinds keyboard users to
  where focus actually is; a control that draws one it should not is a bug in the net, not
  a reason to reach for this.

## 7. Do's and Don'ts

### Do

- Reserve `accent` for interactive elements only — it is the entire chromatic budget;
  `link`, `success`, `warn`, `danger` are semantic state colours, not a second accent.
- Keep every button fill flat — no gradients, no glow behind a CTA.
- Use shadow only where §6 names it; most surfaces are flat, elevation comes from
  `background`/`surface` contrast, not synthetic depth.
- Reserve positive letter-spacing (+0.4) and uppercase for `sectionLabel` alone; every
  other role tracks flat or negative.
- Set every numeric value (sizes, percentages, counts, timings) with `.monospacedDigit()`.
- Give every hover-only affordance a non-hover path (keyboard focus reveal, context menu)
  — spec §9.

### Don't

- Don't introduce a second chromatic accent.
- Don't add a border to a card or container without recording why (§11 is the only
  currently-recorded exception, and it survives on one surviving component,
  `PDFThumbnail`'s shadow — not a border).
- Don't reach for `.focusEffectDisabled()` outside its one carved exception (§6).
- Don't re-implement stray-focus-ring clearing with a local `@FocusState` — use the
  shared `.clearsClickFocus()` modifier.
- Don't use `NSCursor.push()`/`.pop()` for a hover cursor — a pushed cursor is only
  balanced by a matching `onHover(false)` on the same view instance, which a removed or
  swapped-out row cannot guarantee. Use the shared `.pointingHandCursor()` modifier
  (`NSCursor.set()`-based, no stack to unbalance).

## 8. Motion

Standard curve: the handoff's `cubic-bezier(.2,.8,.25,1)`, reproduced as
`.spring(response: 0.35, dampingFraction: 0.85)` — `Theme.Motion.standard`.

| Token | Duration | Use |
|---|---|---|
| `standard` | spring(0.35, 0.85) | General transitions |
| `hover` | 0.15s | Background/opacity hover transitions |
| `press` | 0.12s | Primary-button press scale |
| `popover` | 0.3s | Popover fade + scale + rise entrance |
| `sheet` | 0.38s | Sheet fade + rise + scale entrance |
| `banner` | 0.45s (0.15s delay) | Update banner slide-down |
| `checkPop` | 0.45s | Success/warn check "pop" (scale 0.4→1.16→1); row checks delay 0.25s after the header check |
| `hoverOpacity` | 0.9 | Filled-button hover fade (handoff `opacity:.9`) |
| `hoverLift` | −1pt | Filled-CTA hover rise (handoff `transform:translateY(-1px)`) |
| `pressScale` | 0.97 | Pressed scale for every button (handoff `transform:translateY(0) scale(.97)` — the lift returns to rest as the scale lands) |
| `linkHoverOpacity` | 0.6 | Text-link hover/press fade (handoff `opacity:.6` on the "+ Add"/"⊗ Clear"/"Cancel" spans; the handoff's `opacity:.65` on "See what changed" is consolidated into this same token — a 0.05 delta nobody can see is scatter, not fidelity) |
| `rowPoof` | 0.24s | A removed queue row's puff-out: squeeze to 0.88 vertically (0.98 horizontally), drift −5pt, blur 9, fade — ease-out, deliberately shorter than the spring closing the gap below it |
| `capGlow` | 1.6s | Progress bar leading-cap glow pulse (handoff `@keyframes capGlow`, opacity .35→.95, ease-in-out, autoreversing) |

The handoff writes `scale(.97)` on three of its five actively-styled primary buttons and
`scale(.98)` on the other two ("Start", "Switch to High quality"); its sixth CTA ("Add
More") carries no active style at all, and the app gives it the shared press treatment
rather than inventing an exception. `pressScale` is a single token at 0.97 — a second
token for a 0.01 delta nobody can see is scatter, not fidelity.

Hover backgrounds the handoff pins per surface, all on the `hover` (0.15s) curve: secondary
buttons, rows/cards/radio rows and an off verb chip hover to `bg`; the `⋯` button hovers to
`fill`; the version capsule hovers to `track`; the row gear hovers to `bg` with its glyph to
`text`; the save-destination control hovers `text3`→`text2`.

Motion not backed by a named `Theme.Motion` constant, still part of the law and driven by
local component state: the progress bar's 1.9s light sweep; the
Working row's shimmer (~2.4s); the active status ring's arc, which animates its trim
0.2s linear as `fraction` ticks and never rotates (§11); the
queued dashed ring's breathing (2.2s); the drag-over fan's entrance + float loop
(70ms stagger in, 3.4s float); the empty-state icon's pointer parallax (~90ms follow,
±11°/±13° rotation, ±7px translate, 1.05 scale, glow moving in counter-phase, settling
back over 0.5s on exit).

One-shot transition transforms are likewise un-tokenised, and deliberately so: the curve
they ride *is* a token (`standard`, or `hover` where a hover drives the change), and a
`Theme.Motion` constant with a single caller is scatter, not vocabulary. The set the motion
polish of §11 added, each with its home:

- the header swaps what it says in one frame, so old and new words never overlap, while its
  height glides on `standard`; a result's mark pops from scale 0.4 on `checkPop`
  (`QueueHeaderView`);
- rows travel to their groups on `standard` when a run ends; where the list has to jump to
  its top, the old list fades out over 0.25s on top of the new. With Reduce Motion the list
  changes at once as a run starts or ends, and fades when rows change places otherwise. A
  list at its top stays there as group names come or go (`QueueRowsView`);
- the empty↔queue screen swap cross-fades ±10pt (+10 for the empty side, −10 for the
  queue) (`QueueView`);
- a queue row lands from +26pt and leaves on `rowPoof` (`QueueRowsView`);
- the row gear fades in from scale 0.7 (`QueueRow`);
- a radio row's selection dot springs from scale 0.1 (`RadioRow`) and a quality card's
  tick from 0.4 (`ChangeQualityCard`);
- the quality cards and the scan banner settle from −6pt as they appear.

Of these the handoff itself pins the +26pt row landing (`@keyframes landRow`); the rest of
these transforms are this app's own (the gear's *fade* is the handoff's, its 0.7 scale is
not) — §11. The popover, sheet and
banner entrances above are separate: their durations are tokens (`popover`, `sheet`,
`banner`) and their own offsets/scales sit with their chrome views.

Press states are carried by one shared `MotionButtonStyle` (`Components.swift`) rather than
per-component gesture handling, so every button in the app presses identically; a component's
chrome therefore lives *inside* its `Button` label, where the style's scale can reach it —
except where one background is shared by two `Button`s (`VerbChip`, §11), which presses per
half instead.

**Reduce Motion**: every interactive `QueueComponents` view gates its transform/loop
animations on `accessibilityReduceMotion`, substituting a plain or no transition — never
skipping the underlying state change. The exceptions are the two real-progress fills: a
progress bar's fill-width animation and `StatusIndicator`'s per-row ring, both of which stay
animated under Reduce Motion because they communicate real progress, not decoration.

## 9. Screens

Screens are cited by name, matching `Toolbox Final.dc.html`'s section labels and the
14 states enumerated in the spec, except 07–09, which are the app's own. Structure and copy below are the handoff's, restated
against this document's token names.

### 01 — Empty

Centred: the real app icon at 76pt (parallax on hover — §8), "Drop PDFs to begin"
(`windowHeadline`-scale display text), "Compress them, OCR them, or both." (`textSecondary`),
a `PrimaryButton` "Choose Files…", and "Nothing leaves this Mac" beside a lock glyph
(`textTertiary`). Below a 1px `sep`: a history strip — `sectionLabel` "EARLIER TODAY" with
a right-aligned lifetime total ("1.4 GB saved since you installed Toolbox"), two
`BatchCard`s side by side with a `trailingLink` "Open folder". Hidden entirely when there
is no history.

### 02 — Drag-over

The content area tints `accent` at 5%; an inset dashed 2px `accent` ring (`row` radius)
pulses opacity 0.55→1→0.55 over 1.8s. A fan of mock PDF pages floats mid-window — count
mirrors the drag (1, 2, 3, or 3 + "+N" badge) — entering with a stagger then looping a
float. Headline: "Drop {n} PDFs" in `accent`; subtitle "Nothing runs until you press
Start." (`textSecondary`).

### 03 — Ready

Header: "{n} files" (`windowHeadline`) + total size (`body13`, `textTertiary`),
baseline-aligned; trailing `LinkButton`s "+ Add" / "Clear", a 28pt `⋯` menu (native
`Menu`, indicator hidden — the glyph is the whole affordance). Verb-chip row: `VerbChip`
Compress (active, reads "✕→ Compress · {preset} ⌄"),
`VerbChip` OCR (inactive by default). Trailing: a folder icon + "Saving beside the
originals ⌄" (native `Menu`; alternate: chosen folder name). Rows: `QueueRow` with
`QueueRowSizeColumn` trailing — name (`rowName`), one meta line (`meta`) describing
content ("48 pages, mostly photographs" / "32 pages, no text layer yet" / "12 pages, text
and vectors"). Hover reveals the gear in its reserved slot; the × that removes the file
from the list is always drawn at the row's trailing end. Below the rows: a drop hint,
"Drop more PDFs anywhere in this window" (`textTertiary`). Footer above a 1px `sep`:
total → predicted total (`bodyStrong`) over "Your originals stay exactly where they are." (`textTertiary`);
a `PrimaryButton` "Start", disabled with zero verbs on or zero healthy rows.

### 04 — Quality popover

`PopoverChrome` (440pt) anchored under the Compress chip, wrapping three `RadioRow`s
(`showsUnselectedIndicator: false` — no glyph on an unselected row), each with a
right-aligned predicted total:

- **Smallest** — "For email limits. Photographs soften." — predicted total
- **Balanced** (selected — accent-9% row, RECOMMENDED badge) — "Indistinguishable on
  screen." — predicted total
- **High quality** — "Safe to print at full size." — predicted total

Totals recompute from the estimator against the actual queue. Beyond the first 60 waiting
files only the chosen quality is priced, the others once the choice changes, so a long list
shows a dash for the other two until then. The words are those of the cards in 07: "about",
"up to" or the plain size, with "plus {n} not known" under it. No figure is worked out while a run is on. The queue behind dims to 40% while open.

### 04b — OCR popover

Chip reads "OCR · {language} ⌄". `PopoverChrome` (350pt): `sectionLabel` "LANGUAGE ON THE
PAGE" + a `DropdownRow` (English default; curated list), `sectionLabel` "HOW CAREFULLY TO
READ" + a `SegmentedRow` (Fast/Accurate, Accurate default), a caption "Accurate takes
about three times as long and is worth it for handwriting, faint fax paper and small
print.", a hairline, and the footnote "Pages that already contain text are left alone."

### 04c — Per-file settings

`PopoverChrome` (300pt) anchored to the row's gear, right-aligned. Header: thumbnail +
filename (`bodyStrong`) + "Overrides just this file" (`textTertiary`) + close ×. A
`SegmentedRow` for quality with a context caption ("The batch is on {preset}.") — always
rendered, whether or not this row has left the batch, so the popover's height never moves
as the quality segments are clicked. Two `ToggleRow`s: "Sharp text" (default
ON — a scan is rebuilt unless the user opts out; off reads "Real paper only") and "Read the
text (OCR)" (state line names language +
accuracy). Footer: "Estimate **{size}**" left, a `LinkButton` "Reset override" right
(clears them). That link is drawn only while the row actually overrides something — hidden,
never removed, so the popover's height stays put. A field that says exactly what the batch
says is not an override: setting a row's quality back to the batch's preset (or its OCR
back to the batch's verb) leaves the row unmarked and following the batch again. An
overridden row's meta line turns accent "Its own settings" and its gear stops hiding — it stays on the row in `accent` rather than waiting for hover, so the
overridden rows are identifiable at a glance; the batch footer notes "One file has its own
settings, so its estimate differs from the batch."

### 05 — Working

Header: "Working on {n} files" (`windowHeadline`), the files in this run ("Changing {n}
files" while a change of quality runs), beside "{pct}% ·
about {time} left" (`body13`, `textTertiary`); trailing a `LinkButton` "Cancel", which
reads "Stopping…" from the press until the run has stopped. Below: a full-width
`CapsuleProgressBar`. The list keeps the order it had at Start. A row's trailing mark is
**finished**, **active** (accent-tinted row with a slow shimmer, meta accent "Reading page
{n} of {m}", "{time} left") or **queued** (meta "Waiting its turn", the file's size).
Footer: "{total} saved so far" (`bodyStrong`) / "Toolbox works several files at once on
your Mac's fastest cores." (`textTertiary` — see §11); a `SecondaryButton` "Cancel".
Finished files are banked at once, not held to the end of the run. Text still owed to
finished files is read from the start of the run, beside the new files. A change of quality
runs here too; its footer says "Each file keeps its current version until the new one is
ready."

### 06 — Finished

The same window, settled: the rows stay, the title becomes the result, and the next step
sits where Start was. One screen serves a run that went well, one that did not and one that
was stopped; 10 covers the files that need a look.

**Header.** A 22pt mark, the headline (`windowHeadline`), trailing "+ Add", "Clear" and
`⋯`, and under them one detail line (`body13`, `textSecondary`; what needs the person is
semibold `text`). "Clear" empties the whole list, on a ready list too; no file is deleted.

| What happened | Mark | Headline |
|---|---|---|
| Smaller files | green check | "{saved} lighter", or "{n} files done" when the saving is under 1 KB or 0.1% |
| Only text added | green check | "Your file is now searchable" / "{n} files are now searchable" |
| Nothing to do | grey "−" | "Nothing needed doing" |
| Some left out | green check if only skipped, amber "!" if any failed | "{n} of {m} files done" |
| No new file, one or more with a note | amber "!" (red triangle if any failed) | "Nothing new was made", or "{n} files need a look" |
| Every file failed | red triangle | "This file couldn't be done" / "None of the {n} files could be done" |
| Stopped | grey pause | "Stopped after {n} of {m} files" |

A scan's question, or a change the person asked for that failed, turns a green check into
amber "!". After a change of quality the detail line says only what the change did ("{n} files
changed to {quality}, {size} smaller than before.", with what stayed, was not reached or
failed), what needs a look and what was skipped. Otherwise it is made of what applies: "{before} → {after}", "{n} made
searchable", "{n} already small enough", "{n} has a note", "took {time}"; after a stop, "{saved}
lighter so far", "the other {n} haven't been touched" and, where files are still to be
read, "{n} still to be read" (the ready header with files not started says it too). A stop that
kept finished files from being redone at a new quality says "{n} not redone", on the ready header
too, and does not count them in "Stopped after {n}". A run stopped with only reading
left has the grey pause and "Stopped before the text of {n} files was read". Stopped with
nothing finished is the ready header again, with "Stopped. Nothing
was changed."

**Groups**, in this order, named only when there are two or more, the name pinned while its
rows scroll: "{n} need a look" ("Skip All" when there are two or more), "{n}
ready to start", "{n} finished" (questions, then notes, first), "{n} not redone", "{n} not started", "{n} skipped".
A row not redone adds "Not redone at {quality}." with a note mark, while it still waits for that;
choosing another quality forgets the stop. A scan with a question says "Two good results. Keep
one of them", with "Compare…" (→ 08) and an accent tint.

**Rows.** "Compressed · 78% smaller", "Sharp text and searchable", "Original version",
"Already as small as it can be", "Already searchable", "Made searchable". A file whose
version in use lacks the text that was wanted is never a tick: "Compressed, but not
searchable", "Too faint to read, so it can't be searched", "Not searchable yet: stopped
before reading" or "Text couldn't be read. {why}", the last with "Try Again" when another
read can help. A file asked to be read again that waits for the others says "Will be read
when you press {button}", naming the footer's button. A page whose letters the text layer
cannot hold gets no text; where other pages do, the row says "Some pages aren't searchable.
Toolbox can't add this alphabet yet." with a note mark, and no version of it is labelled
searchable or not. The reason stays with the row when its version is switched. A new
file that lost the original's form fields says so on a second line, as a note: "This copy’s
form fields can’t be filled in any more." Fields drawn on the pages count even where the file
lists no form. A
`CapsuleBadge` beside the sizes names the version in use ("Sharp text", "Real paper",
"Original" or its quality) while there is another to choose, and opens 08. After a change of
quality a row says "Now {quality}, was {quality}", "{quality} couldn't make it any smaller, so
it's still {quality}", "Stayed {quality}", "Not reached, still {quality}" or "Waiting. Still
{quality}"; "Making it again in {quality}…" while it is made; a failed one says why, with "Try
Again".

**Footer.** Where the new files are — "Saved as {name}" or "{n} new files in {folder}",
with a line saying whether that is beside the originals — and the next step, the one
filled button. The line says "with “-compressed” added to the name", adding ", and a number where
that name was taken" where any has one. With files added, it says that the files already done stay
as they are, or, where Start will read some, "Text will also be added to {n} of the {m} files you
already did."

| Waiting | Next step | Beside it |
|---|---|---|
| Added files | "Start" | "Show in Finder" |
| Files to redo at another quality | "Recompress {n} PDFs" | "Show in Finder" (and "Change Quality…") |
| Files a stopped change did not reach | "Change the Other File" / "Change the Other {n}" | "Show in Finder" |
| Rows a stop left | "Start the Other {n}", {n} counting files still to be read | "Show in Finder" |
| Rows a stop left, and files added since | "Start {n}" | "Show in Finder" |
| Text not read | "Finish Reading" | "Show in Finder" |
| Nothing | "Show in Finder" (▾ and a menu of folders when there are several) | "Change Quality…" (→ 07) |
| Nothing, and no new file | "Add Files…" | — |

When 08's tick box settles every scan, the footer says "Colour scans now keep {sharp text or
real paper}, without asking", "Also used for the {n} that were waiting." where any were, and
"Ask me each time instead", until something newer is done. The `⋯` menu has the same choice:
"Ask me each time", "Always keep sharp text" and "Always keep real paper".

Header numbers are always worked out from the rows, never hard-coded.

### 07 — Change quality

07 and 08 cover the whole window, over the list, which is untouched until a button is pressed.
While either is up, drops are refused and files opened from Finder wait. Escape leaves.

"Change quality" (`windowHeadline`) + "{n} files, {size} now", over three cards: quality, its
popover line, predicted total and difference, and "Now" or "{n} now". None is picked at first.

Each new size is one of three claims. "≈{size}" is a rough figure, given only while the estimate
is under 85% of the original. Anything nearer is "≤{size}", with "may stay as it is": compressing
never delivers more than the original, and may gain nothing. The size is the original's, or that
of a larger file already in use. Where the run also adds text, which goes on top, that is no
limit: "≈{size}", "may stay as it is, or grow with its text". A locked or limited file gets no
text, so its limit holds. A size already made is given as it is. A total with a figure in it reads
"about {size}", with a ceiling in it "up to {size}", with both "up to about {size}". Against a ceiling the card says "may be larger" or "no larger than now"
instead of a difference, or "may be smaller" with a rough figure in the total; with text to add
and a total not under the size now, it says "may be larger".

A file with no estimate reads "Not known" and is left out of both sides: "plus {n} not known". A
card says "Size not known" only when no file's size is known. A file edited since it was estimated
reads "Not known" too until it has been estimated again; the edit is noticed when a price is asked
for, when the app comes forward or when a run starts.

The ready list, its footer and the per-file settings make the same claims. A row that may not
shrink and gets text says "may stay as it is, or grow with its text" on its meta line, and its
per-file settings say it under the estimate. The footer reads "up to about {size}" when text is
added and no saving can be promised, and names the files with no estimate after the total of the
rest.

Below, one row per file: tick, thumbnail, name, what would happen and size now → after. Every
file starts ticked (shift-click ticks a run; ⌘A all); one file has no tick. More than eight
files add a filter and order menu and "Find a file" (⌘F). Footer: total → predicted total and
a sentence on what changes; "Cancel" + "Change {n} files", off with its reason when nothing
would change. The change makes the picked quality the batch's.

### 08 — Compare

One page at a time, two versions laid over each other with a line to drag across (arrow keys
move it), with zoom and page buttons.

For a scan still waiting: "Which one do you want to keep?", "Sharp text" against "Real paper",
each with its size, what it is and "Keep sharp text" / "Keep real paper"; "Do this for every
colour scan from now on"; "Decide later". The next waiting scan follows. Otherwise: "Change
version", the version in use against another picked under "Compare with", "Use this one" and
"Done". A version no longer kept says whether it can be made again. Footer: "Other versions are
kept until you quit Toolbox." and "Open both in Preview".

A scan that came out two ways is not asked about unbidden: a banner under the header says "One
scan came out two ways" / "{n} scans came out two ways", "Have a look and pick the one you
like.", with "Choose" (→ 08). Its row's "Compare…" does the same.

### 09 — Remembered choice

"Ask me each time" (the default), "Always keep sharp text" or "Always keep real paper", set by
the tick box of 08 or the `⋯` menu (§9 06).

### 10 — Problems

Not a screen of its own: files that need a look rise to the top of 06, under "{n} need a
look", each tinted `danger` 7% with its reason and its way out. "Needs a password to open"
offers a `PasswordEntry` and "Skip", and reads "Opening…" while the password is tried. The
right one turns the row ordinary, along with any other row it opens, and the row says the new
file will have the same password (a weaker lock for an AES original). A file that opens for
anyone but limits its use has no field, and says the new file keeps those limits. "Locked" is
said only of a file a password opens. Neither kind can take text, which the row says before
Start, and its settings offer neither sharp text nor OCR.
No password is taken during a run. A file that cannot be read offers "Skip"; a moved file
offers "Locate…" and "Skip"; any other failure offers "Try Again" and "Skip" (not a lost version switch, whose
message says where the file is). "Locate…" and "Try Again" run the file at once
when nothing else is waiting in a list that has run; otherwise it joins "ready to start".
A skipped row reads "Skipped. The original hasn't been changed." with "Undo". Any row can be
removed while nothing is working on it.

### 11 — Recent batches / Update banner / About

**Recent batches** (`⋯` menu): `SheetChrome` (520pt, 52px below the titlebar, over a
`black 22%` dim). Title + "{total} saved in total". Grouped by `sectionLabel`
TODAY/YESTERDAY; rows: a status square, "{n} files in {folder}" (`bodyStrong`), "{time} ·
{preset} · one made searchable" (`caption`), a right-aligned savings figure
(`bodyStrong`, success — "no change" in grey for an OCR-only batch) via `BatchCard`'s
`trailingValue`. A row's figure and file count are of the files that run compressed, redone
ones with their whole saving; the total counts each file's saving once, as it is now. Row
click opens the folder. Footer: "Kept on this Mac. Clearing it
doesn't delete any files." + a "Clear list" link + a `PrimaryButton` "Done".
**Update banner** (`UpdateBannerChrome`, under the titlebar): a download-circle icon, "A
newer version {version} is available" with a `LinkButton` "See what changed" (→ the
release's tag page) beside it on the leading side, trailing a `PrimaryButton` "Update" +
a × dismiss (persists per-version).
While the update runs the headline becomes "Updating to {version}…" and the button's slot
swaps (fade + 0.92 settle on `hover`; a hard cut under Reduce Motion — no transition) to
a stage group: a `caption` stage label ("Downloading… {pct}%", then "Verifying…" /
"Installing…" / "Restarting…") beside a 150pt `CapsuleProgressBar`. Download drives the
bar with the real received fraction (whole-percent steps); until the first percent — or
for the whole download when the server declares no Content-Length — the label renders
alone, with no bar, because an empty static track reads as hung. The later stages hold
the bar full: with motion on, the sweep and cap glow keep it visibly alive; under Reduce
Motion it is a static full bar and the stage label alone carries the state (the fraction
FILL animation keeps §8's real-progress carve-out; sweep/glow do not — they are
decoration). When the install cannot self-replace, the button reads "Download…" and opens
the release page. The swap slot is sized by an invisible compact `PrimaryButton`, so the
banner's height never changes across resting ↔ updating states, and the stage label is
width-pinned to its widest readout so percent ticks never shove the cluster sideways.
**About** (`⋯` menu and app menu): `SheetChrome` (330pt) — the app icon at 84pt (same
parallax), "Toolbox" (19/semibold), "Version {version} · macOS 14 or later" (12.5,
`textTertiary`), "Compress PDFs and make scans searchable. / Free forever, entirely on your
Mac." (`body13`, `textSecondary`, centred, `lineLimit(2)` — each line must fit the 330pt card
on one line), links "Source Code" · "Licence" ·
"Contact me", "© 2026 Vilmar Rosset · AGPL-3.0" (11, `textTertiary`), × close.

### 12 — Dark

Structurally identical to every screen above; every token in §2 resolves to its dark
value. Row hover uses `background`'s dark value; check glyphs stroke against `surface`'s
dark value for contrast; `SecondaryButton`'s dark fill is the component-local `#3A3A3C`
(§2), not `surface`.

## 10. Copy Register

Fixed strings, verbatim. `{}` marks a computed value — never hard-code the number it
stands for.

| Context | Copy |
|---|---|
| Empty-state headline | "Drop PDFs to begin" |
| Empty-state subtitle | "Compress them, OCR them, or both." |
| Empty-state privacy note | "Nothing leaves this Mac" |
| Empty-state history label | "EARLIER TODAY" (and other date groups) |
| Empty-state lifetime total | "{total} saved since you installed Toolbox" |
| Drag-over headline | "Drop {n} PDFs" |
| Drag-over subtitle | "Nothing runs until you press Start." |
| Header — clear the list | "Clear" |
| Ready — add more | "+ Add" |
| Ready — save destination | "Saving beside the originals ⌄" |
| Ready — drop hint | "Drop more PDFs anywhere in this window" |
| Ready — footer note | "Your originals stay exactly where they are." |
| Ready — footer sizes | "{size} total" / "{size} → {total}" / "up to about {size}" / "{size} → {total}, plus {n} not known" |
| Ready — row and per-file settings, text to add | "may stay as it is, or grow with its text" |
| Quality popover — Smallest | "For email limits. Photographs soften." |
| Quality popover — Balanced | "Indistinguishable on screen." |
| Quality popover — High quality | "Safe to print at full size." |
| Quality popover — badge | "RECOMMENDED" |
| OCR popover — labels | "LANGUAGE ON THE PAGE", "HOW CAREFULLY TO READ" |
| OCR popover — accuracy caption | "Accurate takes about three times as long and is worth it for handwriting, faint fax paper and small print." |
| OCR popover — footnote | "Pages that already contain text are left alone." |
| Per-file settings — subtitle | "Overrides just this file" |
| Per-file settings — sharp text toggle | "Sharp text" / off: "Real paper only" |
| Per-file settings — reset override | "Reset override" (shown only while the row overrides something) |
| Per-file settings — override note | "Its own settings" / "One file has its own settings, so its estimate differs from the batch." |
| Working — footer | "Toolbox works several files at once on your Mac's fastest cores." (§11 divergence) |
| Working — active row meta | "Reading page {n} of {m}" |
| Working — queued row meta | "Waiting its turn" |
| Working — while cancelling | "Stopping…" |
| Finished — headlines, detail line, groups, row words | §9 06 |
| Finished — next step | "Start" / "Start {n}" / "Start the Other {n}" / "Finish Reading" / "Show in Finder" / "Add Files…" |
| Finished — other buttons | "Change Quality…" / "Open" / "Skip All" / "Compare…" / "Try Again" |
| Finished — file gone since | "The new file has been moved or deleted since." |
| Finished — kept an edited file | "The new version is {name}. You changed {name}, so it was left as it is." |
| Finished — kept the result of an older original | "The new version is {name}. The original has changed, so {name} was kept." |
| Finished — old version not kept | "Your previous {quality} version could not be kept." |
| Finished — form fields lost | "This copy’s form fields can’t be filled in any more." |
| Finished — some pages in letters the text cannot hold | "Some pages aren't searchable. Toolbox can't add this alphabet yet." |
| Change quality — title and buttons | "Change quality" / "Cancel" / "Change {n} files" |
| Change quality — row lines | "Ready at once, kept from earlier" / "Already {quality}" / "Tried before, can't get any smaller" / "Not ticked, stays {quality}" / "The original was moved or deleted, so this stays as it is" / "… · may stay as it is" / "… · may stay as it is, or grow with its text" |
| Change quality — sizes | "≈{size}" / "≤{size}" / "Not known" / "Estimating…"; totals "about {size}" / "up to {size}" / "up to about {size}" / "plus {n} not known" |
| Change quality — cards | "Size not known" / "may be larger" / "may be smaller" / "no larger than now" |
| Compare — titles | "Which one do you want to keep?" / "Change version" |
| Compare — what each version is | "Letters stay crisp. The paper turns plain: no grain, stains or shadows." / "A picture of the sheet itself. Best for stamps and signatures." / "The scan as you gave it to Toolbox." ("file" where it is no scan) |
| Compare — made from an earlier original | "Made from the original before it changed." |
| Compare — footer | "Do this for every colour scan from now on" / "Other versions are kept until you quit Toolbox." / "Open both in Preview" |
| Scan banner | "One scan came out two ways" / "{n} scans came out two ways" / "Have a look and pick the one you like." / "Choose" |
| Footer — every scan settled | "Colour scans now keep {sharp text or real paper}, without asking" / "Also used for the {n} that were waiting." / "Ask me each time instead" |
| Problems — locked | "Needs a password to open" / "Opening…" / "Needs a password to open. You can type it when this run finishes." |
| Password field | "Password" / "Unlock" (spoken "Password for {name}", row action "Enter password") |
| Unlocked | "{n} pages, {kind}. The new file will have the same password." / "…, with a weaker lock than the original." (spoken "{name} unlocked", "{n} files unlocked") |
| Limits only | "{n} pages, {kind}. The new file keeps the same limits on its use." |
| Locked or limited, with text asked for | "It will be compressed with no text added." / "Toolbox can't add text to a locked file." (or "a file with limits on its use") |
| Settings of a locked or limited file | "A locked file gets no sharp text or OCR." (or "A file with limits on its use") |
| Password field, after the file was replaced | "That password no longer opens this file." (until something is typed) |
| Finished — locked | "Same password." / "Weaker lock than the original." / "Locked with the password you typed." / "No text could be added to a locked file." (or "a file with limits on its use") |
| Problems — moved/renamed | "Moved or renamed since you added it" |
| Problems — fix affordances | "Locate…" / "Try Again" / "Skip" / "Undo" |
| Row menu — remove | "Remove from List" / "Files on your Mac stay where they are." |
| Recent batches — title/footer | "{total} saved in total" / "Kept on this Mac. Clearing it doesn't delete any files." |
| Recent batches — controls | "Clear list" / "Done" |
| Update banner | "A newer version {version} is available" / "See what changed" / "Update" |
| Update banner — updating | "Updating to {version}…" headline; stage labels "Downloading… {pct}%" (percent only once known) / "Verifying…" / "Installing…" / "Restarting…" |
| Update banner — can't self-replace | "Download…" (opens the release page; the status line says why) |
| About — identity | "Toolbox" / "Version {version} · macOS 14 or later" |
| About — tagline | "Compress PDFs and make scans searchable. / Free forever, entirely on your Mac." (two rendered lines, never more) |
| About — links | "Source Code" · "Licence" · "Contact me" |
| About — copyright | "© 2026 Vilmar Rosset · AGPL-3.0" |

## 11. Divergences from the Handoff

Every deliberate departure from the handoff's visual/copy law, each with its authority.
A divergence is recorded here or it does not exist (`CODE_GUIDELINES.md` §8.4).

- **`LinkButton` renders at 14pt; the handoff specifies 13pt** ("+ Add"/"⊗ Clear" links,
  README: "13/link"). App-wide, not one screen — every `LinkButton` call site (the header's
  "+ Add"/"Clear", "Reset override", "See what changed", a row's "Skip", `BatchCard`'s
  "Open folder"). Only the **size** diverges — tracking stays
  the incumbent −0.224 (§3). Plan-pinned (Task F7); not a defect to silently correct.
- **`PDFThumbnail`'s two-layer shadow** (tight contact + wide soft) rather than a single
  treatment (DECISIONS 2026-07-25) — a single mid-radius shadow reads as a grey smudge at
  thumbnail size.
- **The finished screen is not the handoff's 06 and 10.** The list stays and settles into
  groups under one header, footer and set of row words (§9 06), so that nobody scrolls
  through a long list to find the files that need them. Chosen by the human from drawn
  directions, 2026-12-22.
- **A result that came out bigger** (spec §6.3): when text was added and the file could not
  be made smaller, the row shows both sizes with "Now searchable, but couldn't be made
  smaller" and a warning mark. The handoff has no such state — honesty over fidelity.
- **Working-screen footer copy** (spec §6.8): "Toolbox works several files at once on
  your Mac's fastest cores." replaces the handoff's "Toolbox uses one core at a time, so
  your Mac stays responsive." — the app runs P-core-parallel by design (human decision
  D2), so the handoff's line would be false.
- **Change quality and Compare are not the handoff's 07–09** (§9 07, 08). Where only one of
  two compared versions can be searched, each says "You can search its text." or "You can’t
  search its text." Sizes and percentages are always the true ones.
- **Compress-failure rescue copy** (spec §6.5) — the handoff has no state for a
  compress-specific engine failure: "Now searchable, but couldn't be made smaller",
  "Already searchable, but couldn't be made smaller", "Couldn't be made smaller, and too
  faint to read", and, with OCR off, "Couldn’t compress this PDF safely. Your file is unchanged."
- **The switch re-run's no-such-version line**: "That version is no longer available.
  “{name}” is still the version in use." {name} is what the row's capsule calls the version in use
  ("Sharp text", "Real paper", "Original" or a quality), with its size where another version has the same
  name. A failed switch says why, such as "The file is locked in Finder, so nothing was changed.",
  then "“{name}” is still the version in use." Only with no reason to give does it say "Switch failed.
  “{name}” is still the version in use. Try again." A lost previous version says "That version is
  no longer available", and adds "— recompress at {quality} to get it back." only where that can be
  done. A new press on a version clears what the last one said. While a lost version is being made
  again the footer's buttons give way to "Cancel", and File > Cancel is on; cancelling leaves the
  delivered file as it was. Once the file in use has gone, none of these claims it:
  the note ends at its reason, or at "Switch failed. Try again."

- **A row's way out vanishes for the duration of a run.** "Locate…", "Try Again", Skip and
  Undo are absent while `model.isRunning`, rather than disabled: a button that silently does
  nothing is worse than none, and it comes back the instant the run ends.

- **Motion polish beyond the handoff's own hover/active CSS** — human instruction,
  2026-08-01: "Make sure all the animations are very polished… feel free to polish it even
  further where we could add animations that would fit the design." The handoff defines a
  hover style for most controls but an *active* (pressed) style for only its six primary
  buttons, and none at all for secondary buttons, links, chips, rows, cards, radio rows,
  tick boxes or the version capsule. Every button in the app therefore gets the §8
  `pressScale` press state.

  It does pin two entrance motions and one hover reveal: rows land rising 26px
  (`@keyframes landRow`, .45s on the standard curve, 90ms per-row stagger, also scaling
  .985→1), the header settles from −8px (`@keyframes landHead`, .4s), and the row gear fades
  in on hover (README: "a 26px gear button fades in before the sizes"). The app carries the
  26pt row rise (`QueueRowsView`) and the gear's fade (`QueueRow`) on the shared `standard`
  curve, with two deliberate simplifications: one spring drives the whole list rather than a
  per-row stagger, and `landRow`'s .985 scale is dropped (the gear's fade gains a 0.7 scale
  instead). The header settle is not carried: its words swap in one frame (§8).

  What the handoff leaves genuinely static or undefined is the rest — the tick box's draw
  (the handoff draws no tick box anywhere), a radio row's selection dot, row *removal*,
  and the change between screen states (the prototype renders one static screen per state
  and defines no transition between them, in markup or in `support.js`) — and those gain
  motion here in the §8 vocabulary. Beyond the two `landRow` details named above, where the
  handoff *does* state a value it is reproduced verbatim — this divergence adds motion, it
  never re-values motion the handoff pins. Authority: the human instruction above, recorded
  in `.claude/DECISIONS.md` (2026-08-01).

- **The active status ring does not rotate** — `StatusIndicator`'s `active(fraction)`
  (`ring(fraction:)`) draws a determinate accent arc trimmed to the row's progress, starting
  at twelve o'clock (a static −90°) and animating its trim 0.2s linear as `fraction` ticks.
  The handoff's README states "ring arc rotates .9s linear", but the handoff's own markup
  draws that arc static — a fixed `stroke-dasharray`/`stroke-dashoffset` pair under
  `transform="rotate(-90 9 9)"`, no animation — and its `@keyframes ringTurn` is defined in
  every prototype HTML and applied to nothing. The markup is followed over the prose: the
  arc's length already carries the file's progress, and spinning it would make that length
  harder to read. The same precedence settles the one other place the two disagree: the
  README says the bar's "light sweep crossing every 1.6s" where the markup writes
  `animation:sweep 1.9s linear` (1.6s being the `capGlow` pulse's value), so §8 pins 1.9s.
  Authority: review-team r6 adjudication, `.claude/DECISIONS.md` (2026-08-01 addendum).

- **`VerbChip` presses per half, not per pill.** §8 states chrome lives *inside* its
  `Button` label so the shared `MotionButtonStyle` press scale reaches the whole control —
  true everywhere else, but `VerbChip`'s pill background/overlay/hover fill are applied to
  the `HStack` wrapping its two `Button`s, not inside either label, because one background
  is shared by two independent targets (the verb toggle and the options chevron) and no
  single `configuration.label` can cover both. Pressing therefore squeezes only the half
  actually tapped, never the whole pill — see `VerbChip`'s own doc comment for why this is
  also the more honest read of a two-target control.

**Reported, not resolved** (found while writing this document; for whoever owns the
named surface next):

- `Theme.Typography.sectionLabel` (11/semibold/+0.4, §3) is correctly specified and
  matches the handoff, but nothing renders through it yet: the `SectionLabel` view
  (`Components.swift`) still hard-codes `.microBold` (12pt) with a manual `.tracking(0.4)`
  override. `SectionLabel` has six call sites (`OCRPopover`, `PerFileSettingsPopover`, `QueueRowsView`,
  `EmptyStateView`, `QueueComponents`'s `DropdownRow` label, `RecentBatchesSheet`).
  Whoever retones `SectionLabel` onto the `sectionLabel` case should update all six.
- Two prior recorded divergences no longer apply and should not be re-added: per-tool
  sidebar tints (DECISIONS 2026-07-23) and the non-interactive `accent` uses on
  `SuccessBanner`/`FileRow` (DECISIONS 2026-07-26) — their subjects (`SidebarView`,
  `Tool.tint`, `SuccessBanner`, `FileRow`) are all deleted by this redesign.
