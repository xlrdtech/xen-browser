import AppKit
import WebKit

class AppDelegate: NSObject, NSApplicationDelegate {
    var window: NSWindow!
    var browserVC: BrowserViewController!
    var automationServer: AutomationServer!
    var streamServer: StreamServer!

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)

        browserVC = BrowserViewController()
        window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1280, height: 900),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = "XenBrowser"
        window.contentViewController = browserVC
        window.minSize = NSSize(width: 300, height: 200)
        // iOS 26 liquid glass: transparent titlebar, full-size content
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.styleMask.insert(.fullSizeContentView)
        window.isMovableByWindowBackground = true
        if UserDefaults.standard.bool(forKey: "xen-ontop") { window.level = .floating }
        // Persist window frame across launches — restores to last size+position on reopen
        if !window.setFrameUsingName("XenBrowserMain") { window.center() }
        window.setFrameAutosaveName("XenBrowserMain")
        window.makeKeyAndOrderFront(nil)

        automationServer = AutomationServer(browser: browserVC)
        automationServer.start(port: 9998)
        streamServer = StreamServer(browser: browserVC)
        streamServer.start(port: 9999)

        NSApp.activate(ignoringOtherApps: true)
        buildMenuBar()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    private func vc() -> BrowserViewController? { browserVC }

    private func buildMenuBar() {
        let mainMenu = NSMenu()

        // ── App menu ──────────────────────────────────────────────────────
        let appItem = NSMenuItem(); mainMenu.addItem(appItem)
        let appMenu = NSMenu()
        appMenu.addItem(NSMenuItem(title: "About XenBrowser", action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: ""))
        appMenu.addItem(.separator())
        appMenu.addItem(NSMenuItem(title: "Settings…", action: #selector(openSettings), keyEquivalent: ","))
        appMenu.addItem(.separator())
        appMenu.addItem(NSMenuItem(title: "Quit XenBrowser", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        appItem.submenu = appMenu

        // ── File menu ─────────────────────────────────────────────────────
        let fileItem = NSMenuItem(); mainMenu.addItem(fileItem)
        let fileMenu = NSMenu(title: "File")
        fileMenu.addItem(withTitle: "New Tab",    action: #selector(menuNewTab),    keyEquivalent: "t")
        fileMenu.addItem(withTitle: "Close Tab",  action: #selector(menuCloseTab),  keyEquivalent: "w")
        fileMenu.addItem(.separator())
        fileMenu.addItem(withTitle: "Bookmark This Page", action: #selector(menuBookmark), keyEquivalent: "d")
        fileItem.submenu = fileMenu

        // ── Edit menu ─────────────────────────────────────────────────────
        let editItem = NSMenuItem(); mainMenu.addItem(editItem)
        let editMenu = NSMenu(title: "Edit")
        editMenu.addItem(withTitle: "Undo",  action: Selector(("undo:")),  keyEquivalent: "z")
        editMenu.addItem(withTitle: "Redo",  action: Selector(("redo:")),  keyEquivalent: "Z")
        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: "Cut",   action: #selector(NSText.cut(_:)),   keyEquivalent: "x")
        editMenu.addItem(withTitle: "Copy",  action: #selector(NSText.copy(_:)),  keyEquivalent: "c")
        editMenu.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: "Find in Page…", action: #selector(menuFind), keyEquivalent: "f")
        editItem.submenu = editMenu

        // ── View menu ─────────────────────────────────────────────────────
        let viewItem = NSMenuItem(); mainMenu.addItem(viewItem)
        let viewMenu = NSMenu(title: "View")
        viewMenu.addItem(withTitle: "Reload",          action: #selector(menuReload),    keyEquivalent: "r")
        viewMenu.addItem(withTitle: "Stop",            action: #selector(menuStop),      keyEquivalent: ".")
        viewMenu.addItem(.separator())
        viewMenu.addItem(withTitle: "Zoom In",         action: #selector(menuZoomIn),    keyEquivalent: "+")
        viewMenu.addItem(withTitle: "Zoom Out",        action: #selector(menuZoomOut),   keyEquivalent: "-")
        viewMenu.addItem(withTitle: "Actual Size",     action: #selector(menuZoomReset), keyEquivalent: "0")
        viewMenu.addItem(.separator())
        let vTabItem = NSMenuItem(title: "Vertical Tabs", action: #selector(menuToggleTabs), keyEquivalent: "")
        viewMenu.addItem(vTabItem)
        viewMenu.addItem(.separator())
        viewMenu.addItem(withTitle: "Enter Full Screen", action: #selector(NSWindow.toggleFullScreen(_:)), keyEquivalent: "f").keyEquivalentModifierMask = [.command, .control]
        viewItem.submenu = viewMenu

        // ── History menu ──────────────────────────────────────────────────
        let histItem = NSMenuItem(); mainMenu.addItem(histItem)
        let histMenu = NSMenu(title: "History")
        histMenu.addItem(withTitle: "Back",    action: #selector(menuBack),    keyEquivalent: "[")
        histMenu.addItem(withTitle: "Forward", action: #selector(menuForward), keyEquivalent: "]")
        histItem.submenu = histMenu

        // ── Tabs menu ─────────────────────────────────────────────────────
        let tabsItem = NSMenuItem(); mainMenu.addItem(tabsItem)
        let tabsMenu = NSMenu(title: "Tabs")
        tabsMenu.addItem(withTitle: "Next Tab",     action: #selector(menuNextTab),     keyEquivalent: "\t")
        tabsMenu.addItem(withTitle: "Previous Tab", action: #selector(menuPrevTab),     keyEquivalent: "\t").keyEquivalentModifierMask = [.command, .shift]
        tabsItem.submenu = tabsMenu

        // ── Window menu ───────────────────────────────────────────────────
        let winItem = NSMenuItem(); mainMenu.addItem(winItem)
        let winMenu = NSMenu(title: "Window")
        winMenu.addItem(withTitle: "Minimize", action: #selector(NSWindow.miniaturize(_:)), keyEquivalent: "m")
        winMenu.addItem(withTitle: "Zoom",     action: #selector(NSWindow.zoom(_:)),        keyEquivalent: "")
        winItem.submenu = winMenu
        NSApp.windowsMenu = winMenu

        NSApp.mainMenu = mainMenu
    }

    // Menu actions — forward to vc
    @objc func openSettings()   { vc()?.navigate(to: "xen://settings") }
    @objc func menuNewTab()     { vc()?.newTabClicked() }
    @objc func menuCloseTab()   { if let v = vc() { v.closeTab(v.activeTabIndex) } }
    @objc func menuBookmark()   { vc()?.ctxBookmarkPage() }
    @objc func menuReload()     { vc()?.webView?.reload() }
    @objc func menuStop()       { vc()?.webView?.stopLoading() }
    @objc func menuFind()       { vc()?.webView?.evaluateJavaScript("window.find('')") { _, _ in } }
    @objc func menuBack()       { vc()?.webView?.goBack() }
    @objc func menuForward()    { vc()?.webView?.goForward() }
    @objc func menuNextTab()    { if let v = vc() { v.switchToTab(min(v.tabs.count-1, v.activeTabIndex+1)) } }
    @objc func menuPrevTab()    { if let v = vc() { v.switchToTab(max(0, v.activeTabIndex-1)) } }
    @objc func menuToggleTabs() { vc()?.toggleTabLayout() }
    @objc func menuZoomIn()     { vc()?.webView?.evaluateJavaScript("document.body.style.zoom=(parseFloat(document.body.style.zoom||1)+0.1).toFixed(1)") { _,_ in } }
    @objc func menuZoomOut()    { vc()?.webView?.evaluateJavaScript("document.body.style.zoom=Math.max(0.3,parseFloat(document.body.style.zoom||1)-0.1).toFixed(1)") { _,_ in } }
    @objc func menuZoomReset()  { vc()?.webView?.evaluateJavaScript("document.body.style.zoom=1") { _,_ in } }
}
