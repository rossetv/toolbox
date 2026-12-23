# Code guidelines

The rules a review checks. Cite them by number, such as "breaks §3.1"; code comments do too, so numbers never change. Almost every rule comes from a bug this project had.

[How it works](docs/how-it-works.md) shows where the code is, and [`.claude/GATES.md`](.claude/GATES.md) lists the checks that must pass.

## §1 Scope

- **§1.1** Every change follows these rules, small fixes included.
- **§1.2** Anyone may add a rule. Only the owner removes or weakens one.
- **§1.3** When you fix a bug, look for the same bug elsewhere before you close it.

## §2 Boundaries

- **§2.1** Ghostscript runs only through `GhostscriptRunner`, always in the sandbox. Prove a change to `SeatbeltProfile` by running Ghostscript under it.
- **§2.2** Never hand a sandboxed process a path in Documents, Downloads or Desktop: it hangs on a permission prompt nobody can answer. Copy through a private temporary folder.
- **§2.3** Folders depend one way, and only review enforces it. `Models/` uses nothing but Foundation; `ToolQueue` knows nothing of PDFs, Ghostscript or Vision; `Compress/` and `OCR/` never use each other. Breaking this needs the owner's agreement.
- **§2.4** The repository builds from a fresh clone. Only `Resources/ghostscript/` is built separately. Delete dead experiments.

## §3 The user's files

- **§3.1** Never overwrite the input. Reserve every output name before any work starts (`FileNaming`); a job without one fails.
- **§3.2** Write to a hidden temporary file in the destination folder, then rename. Check for cancellation as the very last step before the rename.
- **§3.3** Compression never delivers a larger file. Check that a result which isn't smaller is still a valid PDF before calling it "no gain".
- **§3.4** Validate every output before placing it (`OutputValidator`). Compare a page's ink with the same input page, with a floor and a ceiling: a flooded page is as wrong as a blank one.
- **§3.5** OCR appends. The original must be an exact byte-for-byte prefix of the output.
- **§3.6** Before a rebuild discards anything, prove on every page that there is nothing to lose. A sample may choose the route, never permit the loss.
- **§3.7** Never skip content you can't handle and report success. Fail the file.
- **§3.8** A memory limit must not quietly lower the quality of the result. Decline instead.

## §4 Every PDF is hostile

- **§4.1** Parse bytes, never `String` or `Character`: Swift reads CR+LF as one character. Use `PDFSyntax`.
- **§4.2** "Missing" and "unreadable" are different answers. Code that will modify a dictionary uses `PDFSyntax.dictLookup` and treats `.unparseable` as an error.
- **§4.3** Change the format by its own rules, and cite the PDF clause in the code. No duplicate keys, no page `/Resources` that hides an inherited one, and the same kind of cross-reference the file already uses.
- **§4.4** Anything the input can make bigger (memory, recursion, loops) has a named limit and a test. The list is in [`services.md`](.claude/docs/modules/services.md).
- **§4.5** Arithmetic on numbers from a file must not trap. Use `PDFSyntax.parseInt` and `PDFWriter.addingWithinBounds`.
- **§4.6** Bound any text that comes from the input before keeping or showing it, on stdout and stderr alike.

## §5 The platform

- **§5.1** Compare and scope paths with `URL.canonical`. Swift's own call leaves `/var` unresolved.
- **§5.2** `Report.pdf` and `report.pdf` are the same file. Compare names with `FileNaming.reservationKey`, and keep them within 255 bytes.
- **§5.3** Walk a `CGImage` by `bytesPerRow`, never as one flat buffer: the padding reads as black.
- **§5.4** Format numbers for a file without a locale. PDF needs `.` as its decimal point.
- **§5.5** Never depend on dictionary order. Sort first.

## §6 Concurrency

- **§6.1** A job suspends while it waits. Run blocking calls off the cooperative pool.
- **§6.2** Late progress must not bring a finished job back to life. `.running` follows only `.queued` or `.running`.
- **§6.3** Enforce a rule in the type that owns the state. "One batch at a time" lives in `ToolQueue.run`.
- **§6.4** Stop a child process with SIGTERM, then SIGKILL. Cancelling kills the process, not only the wait.

## §7 Honest failures

- **§7.1** Exit code 0 is not success. A valid output is.
- **§7.2** "We can't edit this file" and "this file is broken" are different errors. Every error a job throws has a message a person can read.
- **§7.3** One file fails and the batch goes on, with the failure shown.

## §8 Interface

- **§8.1** Prove a change by using the built app, and say in the pull request what you tried. This app once passed every test with a dead main button.
- **§8.2** One owner per behaviour. File dialogs go through `FilePicker`; extend it, don't add another.
- **§8.3** Window size, title and focus are enforced on the `NSWindow`, in `WindowConfigurator.swift` only.
- **§8.4** Follow [DESIGN.md](DESIGN.md) and use `Theme` tokens. A departure needs the owner's word and an entry in `.claude/DECISIONS.md`.
- **§8.5** Check an identifier (`UTType`, pasteboard type, Info.plist key) against what the system really sends. A wrong one fails silently.

## §9 Tests

- **§9.1** Tests make their own PDFs, in `Fixtures.swift`, the same every time. Nothing from a real person's machine enters the repository: no paths, names or descriptions of private documents.
- **§9.2** Assert what a fixture guarantees. Skip only for something in the environment.
- **§9.3** A test proves what its name says.
- **§9.4** Test parsers with hostile files, and measure memory limits rather than reasoning about them.
- **§9.5** A bug fix comes with a test that fails without it.

## §10 Comments and licence

- **§10.1** A comment says why, with the measurement or the clause behind it.
- **§10.2** A comment that no longer matches the code is a bug. Fix it in the same commit.
- **§10.3** Every Swift file starts with the licence header. Copy it exactly.

## §11 Language

- **§11.1** Write British English: colour, behaviour, organise.
- **§11.2** Keep platform names as they are (`CGColorSpace`), and ours British (`scanColour`), except where the thing is a SwiftUI `Color`.
- **§11.3** A test's name states the behaviour: `testCancelLeavesRemainingQueued`.
- **§11.4** There is no linter. Match the file you are in.
