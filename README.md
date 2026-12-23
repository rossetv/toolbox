<div align="center">

<img src="docs/icon.png" width="120" alt="Toolbox app icon">

# Toolbox

Makes PDFs smaller and scans searchable, on your Mac.<br>
Free and open source. Your files never leave it.

</div>

![You drop in a 12.3 MB scan. Toolbox compresses it and reads its words on your Mac. You get a new 1.4 MB file you can search.](docs/images/one-scan.svg)

## Install

You need macOS 14 or later and Apple Silicon.

```sh
curl -fsSL https://raw.githubusercontent.com/rossetv/toolbox/main/scripts/install.sh | bash
```

Or [download the DMG](https://github.com/rossetv/toolbox/releases/latest) and drag Toolbox into Applications. If macOS then refuses to open it, run:

```sh
xattr -dr com.apple.quarantine /Applications/Toolbox.app
```

## Use

1. Drop in your PDFs.
2. Turn on **Compress**, **OCR** or both.
3. Press **Start**.

The new files appear beside your originals. When it opens, Toolbox asks GitHub whether there is a newer version; it sends nothing about you or your files.

## Read more

| | |
|---|---|
| [Using Toolbox](docs/guide.md) | Quality, scans, locked files, shortcuts |
| [How it works](docs/how-it-works.md) | What happens to a file, and where the code is |
| [Contributing](CONTRIBUTING.md) | Build, test, release |

[AGPL-3.0-or-later](LICENSE) © 2026 Vilmar Rosset. Includes [Ghostscript](https://www.ghostscript.com/), under the same licence.
