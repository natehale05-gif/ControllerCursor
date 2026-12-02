import AppKit

/// Keeps the menu bar clean: icons you ⌘-drag to the left of the divider stay hidden until you
/// reveal them (from the Dynamic Island, the Console Mode menu, or a shortcut)
final class MenuBarHider {
    static let shared = MenuBarHider()
    private var divider: NSStatusItem?
    private var hideWork: DispatchWorkItem?
    private(set) var revealed = false

    private static let shownLength: CGFloat = 14
    private static let hiddenLength: CGFloat = 10_000   // pushes everything to its left off the screen

    func start() {
        guard AppSettings.shared.data.tools.menuBarHider else { stop(); return }
        if divider == nil {
            let item = NSStatusBar.system.statusItem(withLength: Self.shownLength)
            item.autosaveName = "ConsoleModeDivider"
            item.button?.image = NSImage(systemSymbolName: "line.diagonal", accessibilityDescription: "Hidden icons divider")?
                .withSymbolConfiguration(.init(pointSize: 11, weight: .regular))
            item.button?.appearsDisabled = true
            item.button?.toolTip = "⌘-drag menu bar icons to the left of this line to hide them"
            item.button?.target = self
            item.button?.action = #selector(toggle)
            divider = item
        }
        collapse()
    }

    func stop() {
        hideWork?.cancel()
        if let d = divider { NSStatusBar.system.removeStatusItem(d); divider = nil }
        revealed = false
    }

    @objc func toggle() { revealed ? collapse() : reveal() }

    /// Shows the hidden icons for a while
    func reveal(for seconds: TimeInterval = 15) {
        guard let d = divider else { return }
        revealed = true
        d.length = Self.shownLength
        hideWork?.cancel()
        let w = DispatchWorkItem { [weak self] in self?.collapse() }
        hideWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: w)
    }

    func collapse() {
        guard let d = divider else { return }
        hideWork?.cancel()
        revealed = false
        // Briefly visible first so a newly dragged icon lands on the right side
        d.length = Self.hiddenLength
    }
}
