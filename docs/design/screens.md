# Screens

What each screen shows and does. This is §9 of [DESIGN.md](../../DESIGN.md): "§9 04" in a code comment means 04 here. Other § numbers are sections of DESIGN.md, and §10 is [the wording](copy.md).

## 01 — Empty

Centred: the real app icon at 76pt (parallax on hover — §8), "Drop PDFs to begin"
(`windowHeadline`-scale display text), "Compress them, OCR them, or both." (`textSecondary`),
a `PrimaryButton` "Choose Files…" (files that are not PDFs: see 03), and "Nothing leaves this Mac" beside a lock glyph
(`textTertiary`). Below a 1px `sep`: a history strip — `sectionLabel` "EARLIER TODAY" with
a right-aligned lifetime total ("1.4 GB saved since you installed Toolbox", once something is saved), two
`BatchCard`s side by side with a `trailingLink` "Open folder". Hidden entirely when there
is no history. A batch whose folder has gone says "Folder not found".

## 02 — Drag-over

The content area tints `accent` at 5%; an inset dashed 2px `accent` ring (`row` radius)
pulses opacity 0.55→1→0.55 over 1.8s. A fan of mock PDF pages floats mid-window — count
mirrors the drag (1, 2, 3, or 3 + "+N" badge) — entering with a stagger then looping a
float. Headline: "Drop {n} PDFs" in `link`; subtitle "Nothing runs until you press
Start." (`textSecondary`).

## 03 — Ready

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
a `PrimaryButton` "Start", disabled with zero verbs on or zero healthy rows. A locked row
waiting for its password is neutral, with a lock (10).

Files that are not PDFs are never taken. A small capsule says so for 5 seconds, at the foot of
the empty screen's centre or of the list, and moves nothing: "Only PDFs can be added", plus
". {n} files were left out." when others were taken. Each addition counts its own, and the
drop hint hides while the capsule shows.

The File menu holds Add Files (⌘O), Start (⌘↩), Cancel (⌘.), Clear List (⇧⌘K), Change Quality…
(→ 07) and Recent Batches (⌘Y). A sheet turns them off, and the update banner too. While an alert
or a file panel is up, they and About do nothing. ⌘W does nothing under an alert; under a file
panel it goes to the panel.

## 04 — Quality popover

`PopoverChrome` (440pt) anchored under the Compress chip, wrapping three `RadioRow`s
(no glyph on an unselected row), each with a
right-aligned predicted total. Every row keeps room for the tick:

- **Smallest** — "For email limits. Photographs soften." — predicted total
- **Balanced** (selected — accent-9% row, RECOMMENDED badge) — "Indistinguishable on
  screen." — predicted total
- **High quality** — "Safe to print at full size." — predicted total

Totals recompute from the estimator against the actual queue. Beyond the first 60 waiting
files only the chosen quality is priced, the others once the choice changes, so a long list
shows a dash for the other two until then. The words are those of the cards in 07: "about",
"up to" or the plain size, with "plus {n} not known" under it. No figure is worked out while a run is on. The queue behind dims to 40% while open.

## 04b — OCR popover

Chip reads "OCR · {language} ⌄". `PopoverChrome` (350pt): `sectionLabel` "LANGUAGE ON THE
PAGE" + a `DropdownRow` ("Automatic", the default, then a curated list), `sectionLabel` "HOW CAREFULLY TO
READ" + a `SegmentedRow` (Fast/Accurate, Accurate default), a caption "Accurate takes
about three times as long and is worth it for handwriting, faint fax paper and small
print.", a hairline, and the footnote "Pages that already contain text are left alone."

## 04c — Per-file settings

`PopoverChrome` (300pt) anchored to the row's gear, right-aligned. Header: thumbnail +
filename (`bodyStrong`) + "Overrides just this file" (`textTertiary`) + close ×. A
`SegmentedRow` for quality with a context caption ("The batch is on {preset}.") — always
rendered, whether or not this row has left the batch, so the popover's height never moves
as the quality segments are clicked. Two `ToggleRow`s: "Sharp text" (default
ON — a scan is rebuilt unless the user opts out; off reads "Real paper only") and "Read the
text (OCR)" (state line names language +
accuracy; while Compress is off it stays on and disabled, with a dimmed title and "Stays on while
Compress is off"). Footer: "Estimate **{size}**" left, a `LinkButton` "Reset override" right
(clears them). That link is drawn only while the row actually overrides something — hidden,
never removed, so the popover's height stays put. A field that says exactly what the batch
says is not an override: setting a row's quality back to the batch's preset (or its OCR
back to the batch's verb) leaves the row unmarked and following the batch again. An
overridden row's meta line turns accent "Its own settings" and its gear stops hiding — it stays on the row in `accent` rather than waiting for hover, so the
overridden rows are identifiable at a glance; the batch footer notes "One file has its own
settings, so its estimate differs from the batch."

## 05 — Working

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

## 06 — Finished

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
| Every file skipped | amber "!" | "{n} files skipped" |
| Only files waiting for a password left (and any skipped) | none, as before the run | the ready header, with "needs a password" |
| No new file, none failed, a password waited for beside files that needed nothing | amber "!" | "{n} files need a look" |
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
searchable or not. The reason stays with the row when its version is switched. Where compressing ran out of time but
the text was added: "Compressing took too long, but the text was added". A new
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
already did." ("the {n} files you already did" when all of them).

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

## 07 — Change quality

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

## 08 — Compare

One page at a time, two versions laid over each other with a line to drag across (arrow keys
move it), with zoom and page buttons. ↑ ↓ move a zoomed page, ⌘+ and ⌘− zoom, Page Up and Page
Down change page, and Return is "Done".

For a scan still waiting: "Which one do you want to keep?", "Sharp text" against "Real paper",
each with its size, what it is and "Keep sharp text" / "Keep real paper"; "Do this for every
colour scan from now on"; "Decide later". The next waiting scan follows. Otherwise: "Change
version", the version in use against another picked under "Compare with", "Use this one" and
"Done". A version no longer kept says whether it can be made again. Footer: "Other versions are
kept until you quit Toolbox." and "Open both in Preview".

A scan that came out two ways is not asked about unbidden: a banner under the header says "One
scan came out two ways" / "{n} scans came out two ways", "Have a look and pick the one you
like.", with "Choose" (→ 08). Its row's "Compare…" does the same.

## 09 — Remembered choice

"Ask me each time" (the default), "Always keep sharp text" or "Always keep real paper", set by
the tick box of 08 or the `⋯` menu (§9 06).

## 10 — Problems

Not a screen of its own: files that need a look rise to the top of 06, under "{n} need a
look", each tinted `danger` 7% with its reason and its way out. A locked file, even one a run left
locked, is not tinted: it has a grey lock, and VoiceOver says "Waiting for a password". "Needs a password to open"
offers a `PasswordEntry` and "Skip", and reads "Opening…" while the password is tried. The
right one turns the row ordinary, along with any other row it opens, and the row says the new
file will have the same password (a weaker lock for an AES original). A file that opens for
anyone but limits its use has no field, and says the new file keeps those limits. "Locked" is
said only of a file a password opens. Neither kind can take text, which the row says before
Start, and its settings offer neither sharp text nor OCR.
No password is taken during a run. A file that cannot be read, or that Toolbox isn't allowed to
open, offers "Skip" ("Try Again" too if a run found it out); a moved file
offers "Locate…" and "Skip"; any other failure offers "Try Again" and "Skip" (not a lost version switch, whose
message says where the file is). Where the save folder refused the file, "Choose Folder…" takes
"Try Again"'s place: the panel it opens holds the app until answered, the files not saved yet go
to the chosen folder, and every file the old one refused is tried again. Finished files stay. "Locate…" and "Try Again" run the file at once
when nothing else is waiting in a list that has run; otherwise it joins "ready to start".
A skipped row reads "Skipped. The original hasn't been changed." with "Undo". Any row can be
removed while nothing is working on it.

## 11 — Recent batches / Update banner / About

**Recent batches** (`⋯` menu): `SheetChrome` (520pt, 52px below the titlebar, over a
`black 22%` dim). Title + "{total} saved in total" (once something is saved). Grouped by `sectionLabel`
TODAY/YESTERDAY; rows: a status square, "{n} files in {folder}" (`bodyStrong`), "{time} ·
{preset} · one made searchable" (`caption`), a right-aligned savings figure
(`bodyStrong`, success — "no change" in grey for an OCR-only batch) via `BatchCard`'s
`trailingValue`. A row's figure and file count are of the files that run compressed, redone
ones with their whole saving; the total counts each file's saving once, as it is now. Row
click opens the folder, or says "Folder not found". Footer: "Kept on this Mac. Clearing it
doesn't delete any files." + a "Clear list" link (asks first; off when the list is empty) + a `PrimaryButton` "Done"
(Return).
**Update banner** (under the titlebar): a download-circle icon, "A
newer version {version} is available" with a `LinkButton` "See what changed" (→ the
release's tag page) beside it on the leading side, trailing a `PrimaryButton` "Update" +
a × dismiss (persists per-version).
**Update** downloads and checks the release: the headline becomes "Updating to {version}…", with a
`caption` stage label ("Downloading… {pct}%", then "Verifying…") beside a 150pt
`CapsuleProgressBar`, and "Cancel". No bar shows until the first percent, as an empty track looks
hung. Then it stops at "Version {version} is ready to install" with "Restart to update", and
"Restarting clears your list." where there is one. Only that press swaps the app ("Installing…",
"Restarting…"). While a batch runs both buttons are off, and the banner says why. Where the app
cannot replace itself the button is "Download…" and opens the release page; a failure reads "Version
{version} wasn't installed", with its reason. The banner keeps one height while it works, and
changing percentages never move what is beside them. Under Reduce Motion the sweep and glow stop and
the fill still moves. VoiceOver hears it arrive and each step, not each percent,
and hears it again when "Check for Updates…" finds that version.
**About** (`⋯` menu and app menu): `SheetChrome` (330pt) — the app icon at 84pt (same
parallax), "Toolbox" (19/semibold), "Version {version} · macOS 14 or later" (12.5,
`textTertiary`), "Compress PDFs and make scans searchable. / Free forever, entirely on your
Mac." (`body13`, `textSecondary`, centred, `lineLimit(2)` — each line must fit the 330pt card
on one line), links "Source Code" · "Licence" ·
"Contact me", "© 2026 Vilmar Rosset · AGPL-3.0" (11, `textTertiary`), × close (also Return).

## 12 — Dark

Structurally identical to every screen above; every token in §2 resolves to its dark
value. Row hover uses `background`'s dark value; check glyphs stroke against `surface`'s
dark value for contrast; `SecondaryButton`'s dark fill is the component-local `#3A3A3C`
(§2), not `surface`.
