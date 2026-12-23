# Wording

The exact words the app uses. This is §10 of [DESIGN.md](../../DESIGN.md), and "§9 06" is a [screen](screens.md). `{}` marks a value worked out at run time.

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
| Ready — add more | "+ Add" (spoken "Add files") |
| Not PDFs | "Only PDFs can be added" / "Only PDFs can be added. {n} files were left out." ("1 file was") |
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
| OCR popover — first language | "Automatic" |
| OCR popover — accuracy caption | "Accurate takes about three times as long and is worth it for handwriting, faint fax paper and small print." |
| OCR popover — footnote | "Pages that already contain text are left alone." |
| Per-file settings — subtitle | "Overrides just this file" |
| Per-file settings — sharp text toggle | "Sharp text" / off: "Real paper only" |
| Per-file settings — OCR while Compress is off | "Stays on while Compress is off" |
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
| Finished — compressing ran out of time | "Compressing took too long, but the text was added" |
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
| Problems — locked, not yet tried (spoken) | "Waiting for a password" |
| Unlocked | "{n} pages, {kind}. The new file will have the same password." / "…, with a weaker lock than the original." (spoken "{name} unlocked", "{n} files unlocked") |
| Limits only | "{n} pages, {kind}. The new file keeps the same limits on its use." |
| Locked or limited, with text asked for | "It will be compressed with no text added." / "Toolbox can't add text to a locked file." (or "a file with limits on its use") |
| Settings of a locked or limited file | "A locked file gets no sharp text or OCR." (or "A file with limits on its use") |
| Password field, after the file was replaced | "That password no longer opens this file." (until something is typed) |
| Finished — locked | "Same password." / "Weaker lock than the original." / "Locked with the password you typed." / "No text could be added to a locked file." (or "a file with limits on its use") |
| Problems — moved/renamed | "Moved or renamed since you added it" |
| Problems — fix affordances | "Locate…" / "Try Again" / "Skip" / "Undo" |
| Problems — attached files | "Has files attached that compressing would lose. Left unchanged." or "Has an attached file too large to check. Left unchanged.", with "Try Again" only when changed settings could give another result. With text asked for, a scan that can take it says "Now searchable, but couldn't be made smaller". A typed, locked, limited or too faint PDF keeps the reason |
| Problems — no permission | "Toolbox isn't allowed to open this file. Check its permissions." |
| Problems — the save folder refused | "Choose Folder…", tooltip "Choose another folder for the files that couldn't be saved. Finished files stay where they are." |
| Folder panel | "Choose where to save the files not saved yet. Finished files stay where they are." / "Use Folder" |
| File menu | "Change Quality…" |
| Row, on the keyboard | "Show in Finder" (⇧⌘R) |
| Row menu — remove | "Remove from List" / "Files on your Mac stay where they are." |
| Recent batches — title/footer | "{total} saved in total" / "Kept on this Mac. Clearing it doesn't delete any files." |
| Recent batches — controls | "Clear list" / "Done" |
| Recent batches — asking to clear | "Clear the list of recent batches?" / "Only the list is cleared. No files are deleted." / "Clear list" / "Cancel" |
| Recent batches — folder gone | "Folder not found" / "“{folder}” can't be found. It may have been moved or deleted, or its disk is not connected." / "OK" |
| Update banner | "A newer version {version} is available" / "See what changed" / "Update" |
| Update banner — updating | "Updating to {version}…"; "Downloading… {pct}%" / "Verifying…" / "Cancelling…" / "Installing…" / "Restarting…" |
| Update banner — ready | "Version {version} is ready to install" / "Restart to update" / "Restarting clears your list." |
| Update banner — while a batch runs | "You can update when this batch finishes." / "You can restart to update when this batch finishes." |
| Update banner — failed | "Version {version} wasn't installed" / "Try Again" / "Download…" |
| About — identity | "Toolbox" / "Version {version} · macOS 14 or later" |
| About — tagline | "Compress PDFs and make scans searchable. / Free forever, entirely on your Mac." (two rendered lines, never more) |
| About — links | "Source Code" · "Licence" · "Contact me" |
| About — copyright | "© 2026 Vilmar Rosset · AGPL-3.0" |
