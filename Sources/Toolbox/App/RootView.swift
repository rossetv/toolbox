// Toolbox
// Copyright (C) 2026 Vilmar Rosset (toolbox@rosset.ie)
// SPDX-License-Identifier: AGPL-3.0-or-later
//
// This file is part of Toolbox, released under the GNU Affero General
// Public License v3.0 or later. See the LICENSE file in the project root.

import AppKit
import SwiftUI

/// The window's single pane (handoff: "the window is one thing"): the update banner, when a
/// newer release exists, above the unified queue.
///
/// This is where the app's long-lived objects are owned — the queue view model, the update
/// checker and the self-updater. `QueueView` constructs its own popovers and sheets against
/// `model` directly; `showAbout` is owned higher still, by `ToolboxApp`, because the app menu's
/// About command toggles the same presentation state as the `⋯` menu's.
struct RootView: View {
    @Binding private var showAbout: Bool
    @StateObject private var model: QueueViewModel
    @StateObject private var updater: SelfUpdater
    @StateObject private var updateChecker = UpdateChecker()
    @AppStorage(UpdateBannerView.dismissKey) private var dismissedVersion = ""
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// Weak boxes carry the forward reference without a strong retain cycle: `model`'s
    /// `isUpdating` closure reads `updaterBox.value` and `updater`'s `isBusy` closure reads
    /// `modelBox.value`. Neither closure captures the sibling object itself — only this box,
    /// which holds it weakly — so `model` and `updater` don't keep each other alive.
    private let modelBox = WeakBox<QueueViewModel>()
    private let updaterBox = WeakBox<SelfUpdater>()

    /// `_model`/`_updater` must be assigned from an expression that constructs the object
    /// directly inline, not from a local `let` evaluated first: `StateObject`'s `wrappedValue:`
    /// parameter is `@autoclosure`, so only an unevaluated construction expression there is
    /// deferred and run exactly once (on first materialisation of this view's identity). A local
    /// `let m = QueueViewModel(...)` runs the constructor immediately and unconditionally, every
    /// time `RootView.init` runs — i.e. on every `ToolboxApp.body` re-evaluation — re-triggering
    /// `QueueViewModel.init`'s disk side effects (`RunnerUpStore()`, `sweepStale()`) against the
    /// live session and throwing the freshly built object away. Each IIFE below stays inside its
    /// `StateObject`'s autoclosure end to end: it builds the object AND populates that object's
    /// own weak box in the same deferred call, so the box is guaranteed populated by the time
    /// anything on the other side reads it.
    init(showAbout: Binding<Bool>) {
        _showAbout = showAbout
        let modelBox = self.modelBox
        let updaterBox = self.updaterBox
        _model = StateObject(wrappedValue: {
            // `?? true`: a nil box means the interlock isn't wired up yet (only possible during
            // construction) — refuse the racing action rather than silently allow it. Fails
            // closed, never open.
            let m = QueueViewModel(isUpdating: { updaterBox.value?.phase.isActiveUpdate ?? true })
            modelBox.value = m
            return m
        }())
        _updater = StateObject(wrappedValue: {
            let u = SelfUpdater(isBusy: { modelBox.value?.isBusyForUpdate ?? true })
            updaterBox.value = u
            return u
        }())
    }

    /// The release the banner is showing, or nil while there is none to show.
    private var bannerRelease: UpdateChecker.Release? {
        guard let release = updateChecker.available,
              !UpdateBannerView.isHidden(release.version, dismissed: dismissedVersion,
                                         hiddenForNow: updateChecker.hiddenForNow) else { return nil }
        return release
    }

    private func close(_ release: UpdateChecker.Release, _ close: UpdateBannerView.Close) {
        switch close {
        case .dismissVersion: dismissedVersion = release.version
        case .hideForNow: updateChecker.hiddenForNow = release.version
        case .cancel, .none: break
        }
    }

    var body: some View {
        let release = bannerRelease
        let isShown = release != nil
        // Under Reduce Motion only the banner fades; the content takes its place at once.
        let slide: Animation = .easeOut(duration: reduceMotion ? Theme.Motion.hover : Theme.Motion.banner)
        let message = release.map {
            UpdateBannerView.content(for: updater.phase, version: $0.version,
                                     isBusy: model.isBusyForUpdate, hasList: !model.jobs.isEmpty).message
        }
        VStack(spacing: 0) {
            VStack(spacing: 0) {
                if let release {
                    UpdateBannerView(release: release, isBusy: model.isBusyForUpdate,
                                     hasList: !model.jobs.isEmpty, updater: updater,
                                     onClose: { close(release, $0) })
                        .transition(reduceMotion ? .opacity : .move(edge: .top))
                }
            }
            // Clips the slide at the top edge; the fade needs no clip, and one would wipe it.
            .clipShape(Rectangle().inset(by: reduceMotion ? -200 : 0))
            QueueView(model: model, history: model.history, showAbout: $showAbout)
                .animation(reduceMotion ? nil : slide, value: isShown)
        }
        .animation(slide, value: isShown)
        // A message taking or leaving its own line moves the content too.
        .animation(Theme.Motion.standardCurve(reduceMotion: reduceMotion), value: message)
        .onChange(of: model.isBusyForUpdate) { _, isBusy in
            if !isBusy { updater.workFinished() }
        }
        // A download of the earlier release is no use once a newer one turns up.
        .onChange(of: updateChecker.available) { updater.cancel() }
        // The content hint alone cannot hold the window open at this size — `.frame` constrains
        // the CONTENT, so a window restored smaller simply clips. `applyMinimumSize` below is
        // the binding constraint: it is the only code that assigns `NSWindow.minSize`.
        .frame(minWidth: 900, minHeight: 640)
        .onAppear {
            WindowSetup.applyMinimumSize(NSSize(width: 900, height: 640))
            QuitGuard.shared.watch(model)
            OpenedFiles.shared.connect { [weak model] in model?.add($0) }
        }
        .focusedSceneValue(\.updateChecker, updateChecker)
        .task { await updateChecker.check() }
    }
}

private extension QueueViewModel {
    /// A run, or a version being rebuilt: both need the bundled `gs` the swap would replace.
    var isBusyForUpdate: Bool { isRunning || !switchesInFlight.isEmpty }
}

/// A weak, single-slot holder used to pass a not-yet-constructed sibling's eventual reference
/// into a closure without that closure retaining the sibling strongly (see `RootView.init`).
private final class WeakBox<T: AnyObject> {
    weak var value: T?
}
