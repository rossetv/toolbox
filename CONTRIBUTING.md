# Contributing

## Build

You need Xcode 26 or later and [XcodeGen](https://github.com/yonaskolb/XcodeGen).

```sh
scripts/build-ghostscript.sh   # once; takes 5 to 10 minutes
xcodegen generate              # again whenever files are added or removed
open Toolbox.xcodeproj
```

## Test

```sh
xcodebuild -project Toolbox.xcodeproj -scheme Toolbox -configuration Debug test \
  -parallel-testing-enabled YES -parallel-testing-worker-count 8
```

If you changed a screen, open the app and use it too: the tests can pass while a button does nothing.

## Before you open a pull request

| Read | For |
|---|---|
| [How it works](docs/how-it-works.md) | Finding your way around |
| [Code guidelines](CODE_GUIDELINES.md) | The rules a review checks |
| [Design](DESIGN.md) | Anything a person sees |

Never commit a real document. Tests make their own PDFs, in `Tests/ToolboxTests/Fixtures.swift`.

## Release

```sh
scripts/package-dmg.sh         # try it first: makes dist/Toolbox.dmg
git tag v1.2.3 && git push origin v1.2.3
```

The tag sets the app's version. GitHub Actions tests, packages and publishes it.
