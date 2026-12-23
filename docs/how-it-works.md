# How it works

![One file, top to bottom: look inside, compress a private copy, check the result, read the words, save beside the original](images/one-pass.svg)

If a step fails, that file says why and the others carry on. Nothing half-made is left behind.

## Where each step lives

Everything is under `Sources/Toolbox/`.

| Step | Start reading at |
|---|---|
| The list, and running a batch | `Queue/QueueViewModel.swift`, `Shared/ToolQueue.swift` |
| 1. Look inside | `Services/OpenGuard.swift`, `Services/PDFService.swift` |
| 2. Compress | `Compress/CompressEngine.swift` |
| Ghostscript and its sandbox | `Services/GhostscriptRunner.swift`, `Services/SeatbeltProfile.swift` |
| Black and white scans | `Compress/BilevelScan.swift`, `Compress/CCITTEncoder.swift` |
| Colour scans in layers | `Compress/MRC/` |
| 3. Check it | `Services/OutputValidator.swift` |
| 4. Read the words | `OCR/OCREngine.swift`, `Services/PDFWriter.swift` |
| Locked files | `Services/LockedPDF.swift` |
| Updates | `App/UpdateChecker.swift`, `App/SelfUpdater.swift` |

## Why it is built this way

**Ghostscript gets a copy, never your file.** A PDF from a stranger can be hostile, so Ghostscript runs with no network and can reach only a temporary folder.

**A result is checked before you get it.** A compressed copy must have the same number of pages and its attached files, byte for byte. Files held only by its tags or inside rich media, such as video, are not checked. A few sample pages of it, or of an OCR result, are compared with yours, and a result that comes back blank, flooded or without a mark such as a stamp is thrown away. The check does not see everything: small or faint marks, and white words on a dark page, can be missed.

**A scan turns black and white only if nothing pale would vanish.** Every page is looked at first. One grey stamp or pencilled signature keeps the whole file grey, which makes a larger result, or none. So does a small sheet scanned on a darker lid, or clear of every edge on a lid that is not white: it could be a tinted panel.

**OCR only adds.** The words go after the last byte of the file, and the save is refused if any earlier byte changed.

**Updates rely on HTTPS to GitHub.** Builds have no Apple developer signature, so a checksum shows the download is whole, not who made it.
