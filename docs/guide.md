# Using Toolbox

This page follows the code on `main`, so the [latest release](https://github.com/rossetv/toolbox/releases/latest) may not have everything here yet.

## Pick a quality

Click the arrow on **Compress**. Each choice shows the size to expect before you start.

| Quality | Good for | Photos kept at |
|---|---|---|
| Smallest | Email limits; photos soften | 100 dpi |
| **Balanced** | Reading on screen | 150 dpi |
| High quality | Printing at full size | 300 dpi |

A file that can't be made smaller is left alone. To treat one file differently, point at its row and click the gear.

The smaller file keeps the document's language, how it opens and is shown, and its attached files. If one of those would be lost, your PDF is not compressed. Not kept: the tags that screen readers use, files attached only to those tags, and video and other rich media, with any files inside.

## Choose how a colour scan looks

![The compare screen: the same page as Sharp text and as Real paper, with a line to drag between them](images/two-ways.svg)

This can happen on Smallest and Balanced. Until you choose, you have the smaller of the two. Tick **Do this for every colour scan from now on** to stop being asked.

## Make a scan searchable

Turn on **OCR**. Pages look the same, but you can search and copy their words; pages that already have text are skipped. On a cropped page, words outside the crop are read too. **Accurate** is slower than **Fast**, and better for handwriting and faint print.

Only Latin letters can be added for now, so a page in Chinese, for example, stays unsearchable.

## Change your mind

**Change Quality…** makes finished files again from the originals. Earlier versions are kept until you quit.

## When a file needs a look

| The row says | Do this |
|---|---|
| Needs a password to open | Type it. The new file has the same password, but can't be made searchable. |
| Moved or renamed since you added it | **Locate…** |
| Toolbox isn't allowed to open this file | Change the file's permissions, then **Try Again** where offered, or **Skip** it. |
| **Choose Folder…** is offered | Pick another folder for the files not saved yet. Finished files stay where they are. |
| This file can't be read as a PDF | **Skip** |
| This copy's form fields can't be filled in any more | Use your original to fill in the form. |
| Has files attached that compressing would lose | With **OCR** on, a scan that can be read gets a searchable copy that keeps them. A typed, locked or limited PDF gets no new file. |
| Has an attached file too large to check | The same: **OCR** gives a readable scan without a lock or limits a searchable copy that keeps the file. Any other PDF is left as it is. |
| Couldn't compress this PDF safely | Try another quality, or keep your original. Part of a page may have gone missing in the smaller copy, so it was thrown away. |
| Toolbox was moved or changed | Quit Toolbox and open it again. |

Open a second copy of Toolbox while one is running and it passes your PDFs to the first, then quits. If it can't, it tells you.

## Find your new files

`report.pdf` becomes `report-compressed.pdf`, or `report-ocr.pdf` if you only used OCR. To save somewhere else, click **Saving beside the originals**.

## Shortcuts

| | |
|---|---|
| Add files | <kbd>⌘</kbd> <kbd>O</kbd> |
| Start | <kbd>⌘</kbd> <kbd>↩</kbd> |
| Cancel | <kbd>⌘</kbd> <kbd>.</kbd> |
| Clear the list | <kbd>⇧</kbd> <kbd>⌘</kbd> <kbd>K</kbd> |
| Recent batches | <kbd>⌘</kbd> <kbd>Y</kbd> |
| Show the selected row in Finder | <kbd>⇧</kbd> <kbd>⌘</kbd> <kbd>R</kbd> |
| Compare: zoom | <kbd>⌘</kbd> <kbd>+</kbd> and <kbd>⌘</kbd> <kbd>−</kbd> |
| Compare: change page | <kbd>Page Up</kbd> <kbd>Page Down</kbd> |
