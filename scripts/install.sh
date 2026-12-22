#!/bin/bash
# Toolbox
# Copyright (C) 2026 Vilmar Rosset (toolbox@rosset.ie)
# SPDX-License-Identifier: AGPL-3.0-or-later
#
# One-line installer: downloads the latest Toolbox DMG from GitHub Releases, verifies its
# checksum, copies the app to /Applications (or ~/Applications if that isn't writable),
# removes the quarantine attribute if the build isn't notarised, and launches it.
#
#   curl -fsSL https://raw.githubusercontent.com/rossetv/toolbox/main/scripts/install.sh | bash
#
# Deliberately boring: no sudo, fails loud, cleans up after itself. The whole body
# lives in main(), invoked on the last line, so a connection that drops mid-download
# can never execute a truncated script.
set -euo pipefail

REPO="rossetv/toolbox"
BUNDLE_ID="com.toolbox.app"
QUIT_WAIT_SECONDS=60

# Global, not local to main: the EXIT trap still needs them after main has returned.
workdir="" target="" staged="" aside=""

fail() { echo "error: $*" >&2; exit 1; }

toolbox_is_running() {
    [ "$(osascript -e "application id \"$BUNDLE_ID\" is running" 2>/dev/null)" = "true" ]
}

# Asks, never kills: Toolbox may have work in hand and want an answer first.
quit_toolbox() {
    toolbox_is_running || return 0
    echo "Asking Toolbox to quit…"
    echo "macOS may ask to let Terminal control Toolbox; allow it, or quit Toolbox yourself."
    # In the background: the request does not return while the app is showing a question.
    osascript -e "tell application id \"$BUNDLE_ID\" to quit" >/dev/null 2>&1 &
    local deadline=$((SECONDS + QUIT_WAIT_SECONDS))
    while toolbox_is_running; do
        [ "$SECONDS" -lt "$deadline" ] ||
            fail "Toolbox is still running, so nothing was changed. Quit it, then run the installer again."
        sleep 1
    done
}

# Copies beside the target first, so the installed app stays whole until the new one is ready.
install_app() {
    local source="$1" dest="$2"
    target="$dest/Toolbox.app"
    # The app clears up leftovers of an interrupted install only if they carry a UUID.
    staged="$dest/.Toolbox-$(uuidgen).staged.app"
    aside="$dest/.Toolbox-$(uuidgen).aside.app"

    { ditto "$source" "$staged" && codesign --verify --deep --strict "$staged"; } ||
        fail "could not copy Toolbox to ${dest}, so nothing was changed. Check the free space and try again."

    # Builds are only notarised once the repo owner has added signing secrets (see
    # .github/workflows/build.yml); until then Gatekeeper blocks the first launch, so strip
    # quarantine only when the app isn't already Gatekeeper-accepted (i.e. isn't notarised).
    if ! spctl -a -t exec "$staged" >/dev/null 2>&1; then
        xattr -dr com.apple.quarantine "$staged"
    fi

    quit_toolbox

    if [ -e "$target" ]; then
        mv "$target" "$aside" || fail "could not move the old Toolbox aside, so nothing was changed."
    fi
    mv "$staged" "$target" || fail "could not put the new Toolbox in place."
}

# Runs on every way out, including an interrupt between the two renames of the swap.
cleanup() {
    if [ -n "$aside" ] && [ -e "$aside" ]; then
        if [ -e "$target" ]; then
            rm -rf "$aside" || echo "warning: could not delete the old version at $aside" >&2
        elif mv "$aside" "$target"; then
            echo "The version you had is still in place." >&2
        else
            echo "Your previous version is safe at $aside — move it to $target" >&2
        fi
    fi
    if [ -n "$staged" ]; then
        rm -rf "$staged" || true
    fi
    if [ -s "$workdir/mount" ]; then
        hdiutil detach "$(cat "$workdir/mount")" -quiet 2>/dev/null || true
    fi
    rm -rf "$workdir"
}

main() {
    [ "$(uname -s)" = "Darwin" ] || fail "Toolbox is a macOS app."
    [ "$(uname -m)" = "arm64" ] || fail "Toolbox requires Apple Silicon."
    local macos_major
    macos_major=$(sw_vers -productVersion | cut -d. -f1)
    [ "$macos_major" -ge 14 ] || fail "Toolbox requires macOS 14 or later (you have $(sw_vers -productVersion))."

    # Force https on every request and redirect hop, and refuse to fetch from anywhere
    # but GitHub — belt-and-braces against a compromised mirror or a downgraded redirect.
    local curl_safe=(curl --proto '=https' --proto-redir '=https')

    echo "Finding the latest release…"
    local dmg_url
    dmg_url=$("${curl_safe[@]}" -fsSL "https://api.github.com/repos/${REPO}/releases/latest" |
        grep -o '"browser_download_url": *"[^"]*\.dmg"' | head -1 | cut -d'"' -f4)
    [ -n "$dmg_url" ] || fail "no DMG found in the latest release — see https://github.com/${REPO}/releases"
    case "$dmg_url" in
        https://github.com/*) ;;
        *) fail "refusing to download from an unexpected host: $dmg_url" ;;
    esac
    local sha_url="${dmg_url}.sha256"

    local mount=""
    workdir=$(mktemp -d)
    # The mount point is re-read at trap time via the file.
    trap cleanup EXIT

    echo "Downloading $(basename "$dmg_url")…"
    "${curl_safe[@]}" -fL --progress-bar -o "$workdir/Toolbox.dmg" "$dmg_url"

    echo "Verifying checksum…"
    "${curl_safe[@]}" -fsSL -o "$workdir/Toolbox.dmg.sha256" "$sha_url" ||
        fail "could not download the checksum file — see https://github.com/${REPO}/releases"
    (cd "$workdir" && shasum -a 256 -c Toolbox.dmg.sha256) >/dev/null ||
        fail "checksum verification failed — the download may be corrupt or tampered with"

    # Ask hdiutil where it actually mounted the volume rather than assuming a name:
    # a busy /Volumes/Toolbox would otherwise silently become "/Volumes/Toolbox 1".
    # Parsed with sed alone — a stock Mac has no developer tools to lean on.
    mount=$(hdiutil attach "$workdir/Toolbox.dmg" -nobrowse -plist |
        grep -A1 '<key>mount-point</key>' |
        sed -n 's/.*<string>\(.*\)<\/string>.*/\1/p' | head -1)
    [ -n "$mount" ] || fail "could not mount the DMG"
    printf '%s' "$mount" > "$workdir/mount"
    [ -d "$mount/Toolbox.app" ] || fail "the DMG did not contain Toolbox.app"

    local dest="/Applications"
    [ -w "$dest" ] || { dest="$HOME/Applications"; mkdir -p "$dest"; }
    echo "Installing to ${dest}…"
    install_app "$mount/Toolbox.app" "$dest"

    # Best-effort: Spotlight can hold the volume busy for a moment; the EXIT trap retries,
    # and a still-mounted volume must not fail an install that has already succeeded.
    hdiutil detach "$mount" -quiet 2>/dev/null || true

    echo "Done — launching Toolbox."
    open "$dest/Toolbox.app"
}

main "$@"
