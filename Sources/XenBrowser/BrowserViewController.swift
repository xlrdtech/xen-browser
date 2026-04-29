import AppKit
import WebKit

// WKWebView's intrinsicContentSize resists horizontal compression — zero it out so manual frame wins.
class XenWebView: WKWebView {
    override var intrinsicContentSize: NSSize { .zero }

    weak var xenDelegate: BrowserViewController?

    override func menu(for event: NSEvent) -> NSMenu? {
        let base = super.menu(for: event) ?? NSMenu()
        guard let vc = xenDelegate else { return base }

        base.addItem(.separator())

        // Page actions
        vc.addMenuItem(base, "Reload",               #selector(BrowserViewController.ctxReload))
        vc.addMenuItem(base, "Bookmark This Page",   #selector(BrowserViewController.ctxBookmarkPage))
        vc.addMenuItem(base, "Copy Page URL",        #selector(BrowserViewController.ctxCopyPageURL))
        base.addItem(.separator())
        vc.addMenuItem(base, "Back",                 #selector(BrowserViewController.ctxBack))
        vc.addMenuItem(base, "Forward",              #selector(BrowserViewController.ctxForward))
        base.addItem(.separator())
        vc.addMenuItem(base, "Open in New Tab",      #selector(BrowserViewController.ctxOpenNewTab), object: url?.absoluteString)
        vc.addMenuItem(base, "View Source",          #selector(BrowserViewController.ctxViewSource))
        vc.addMenuItem(base, "Settings…",            #selector(BrowserViewController.ctxSettings))

        return base
    }
}

class Tab {
    let id: String
    var webView: WKWebView
    var title: String = "New Tab"
    var url: String

    init(webView: WKWebView, url: String) {
        self.id = UUID().uuidString.lowercased().prefix(8).description
        self.webView = webView
        self.url = url
    }
}

class BrowserViewController: NSViewController, WKNavigationDelegate, WKUIDelegate {
    var tabs: [Tab] = []
    var activeTabIndex: Int = 0
    var urlBar: NSTextField!
    var currentURL: String = "https://google.com"
    var homepageURL: String = "https://google.com"
    var searchEngineURL: String = "https://www.perplexity.ai/search?q=%s"
    var defaultZoom: Double = 1.0
    var isVerticalTabs: Bool = true
    var pinnedSites: [(title: String, url: String)] = []
    var autoSortEnabled: Bool = false
    var excludedDomains: Set<String> = []
    var domainColorMap: [String: Int] = [:]   // domain → color palette index, persisted

    // Chrome containers
    var toolsSidebar: NSView!
    var tabSidebarVFX: NSVisualEffectView!   // glass background for tab sidebar
    var tabSidebarScroll: NSScrollView!
    var tabSidebarStack: NSStackView!
    var horizontalTabBar: NSView!     // legacy — never shown
    var pinnedSiteStack: NSStackView!
    var urlBarVFX: NSVisualEffectView!       // liquid-glass wrap for bottom URL pill
    var urlBarContainer: NSView!             // holds urlBar + vfx, animated
    var sidebarHovered: Bool = false
    var sidebarHoverTrack: NSTrackingArea?

    // Layout constants
    private let toolsW: CGFloat = 48
    private let tabSidebarW: CGFloat = 220
    private let urlBarH: CGFloat = 44
    private let urlBarMaxW: CGFloat = 640
    private let urlBarBottomMargin: CGFloat = 22
    private let sidebarHoverEdge: CGFloat = 24    // px from left edge that triggers slide-in
    private let hTabBarH: CGFloat = 36
    private let tabRowH: CGFloat = 36

    // Legacy accessor — automation API uses this
    var webView: WKWebView! { tabs.indices.contains(activeTabIndex) ? tabs[activeTabIndex].webView : nil }
    // Legacy compat for settings HTML handler
    var tabBar: NSStackView! { tabSidebarStack }

    static let dataStore: WKWebsiteDataStore = {
        let id = UUID(uuidString: "A1B2C3D4-E5F6-7890-ABCD-EF1234567890")!
        return WKWebsiteDataStore(forIdentifier: id)
    }()

    override func loadView() {
        view = NSView(frame: NSRect(x: 0, y: 0, width: 1280, height: 900))
        view.autoresizingMask = [.width, .height]
        view.autoresizesSubviews = false
    }

    override func viewDidLayout() { super.viewDidLayout(); updateLayout() }

    func updateLayout() {
        let w = view.bounds.width
        let h = view.bounds.height
        guard w > 0, h > 0 else { return }

        // BOTH tools strip AND tab list are hover-only — slide in together as one unit.
        horizontalTabBar?.isHidden = true
        let sidebarVisible = sidebarHovered
        let toolsX: CGFloat = sidebarVisible ? 0 : -(toolsW + 8)
        toolsSidebar?.frame = NSRect(x: toolsX, y: 0, width: toolsW, height: h)
        toolsSidebar?.alphaValue = sidebarVisible ? 1.0 : 0.0
        let tabX: CGFloat = sidebarVisible ? toolsW : -(tabSidebarW + 8)
        let sidebarFrame = NSRect(x: tabX, y: 0, width: tabSidebarW, height: h)
        tabSidebarScroll?.frame = sidebarFrame
        tabSidebarVFX?.frame = sidebarFrame
        tabSidebarScroll?.alphaValue = sidebarVisible ? 1.0 : 0.0
        tabSidebarVFX?.alphaValue = sidebarVisible ? 1.0 : 0.0

        // Webview fills entire content area (the floating chrome rides on top)
        for t in tabs { t.webView.frame = NSRect(x: 0, y: 0, width: w, height: h) }

        // Bottom-centered liquid-glass URL pill — floats above webview
        let pillW = min(urlBarMaxW, w - 80)
        let pillX = (w - pillW) / 2
        let pillY = urlBarBottomMargin
        urlBarContainer?.frame = NSRect(x: pillX, y: pillY, width: pillW, height: urlBarH)
        urlBarVFX?.frame = urlBarContainer?.bounds ?? .zero
        urlBar?.frame = NSRect(x: 14, y: 6, width: pillW - 28, height: urlBarH - 12)

        // Keep floating chrome on top of webview content
        if let c = urlBarContainer { view.addSubview(c, positioned: .above, relativeTo: nil) }
        if let vfx = tabSidebarVFX { view.addSubview(vfx, positioned: .above, relativeTo: nil) }
        if let s = tabSidebarScroll { view.addSubview(s, positioned: .above, relativeTo: nil) }
        if let t = toolsSidebar { view.addSubview(t, positioned: .above, relativeTo: nil) }

        // Refresh tracking area for hover detection on left edge + sidebar itself
        installSidebarHoverTracking()
    }

    private func installSidebarHoverTracking() {
        if let old = sidebarHoverTrack { view.removeTrackingArea(old) }
        let h = view.bounds.height
        // Hot zone: thin strip on the very left edge when sidebar is hidden; when open, expand to cover entire sidebar so it stays open while in use.
        let hotW: CGFloat = sidebarHovered ? (toolsW + tabSidebarW + 32) : sidebarHoverEdge
        let rect = NSRect(x: 0, y: 0, width: hotW, height: h)
        let track = NSTrackingArea(rect: rect, options: [.activeAlways, .mouseEnteredAndExited, .mouseMoved, .inVisibleRect], owner: self, userInfo: nil)
        view.addTrackingArea(track)
        sidebarHoverTrack = track
    }

    override func mouseEntered(with event: NSEvent) {
        if !sidebarHovered { sidebarHovered = true; animateSidebar() }
    }

    override func mouseExited(with event: NSEvent) {
        if sidebarHovered { sidebarHovered = false; animateSidebar() }
    }

    private func animateSidebar() {
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.18
            ctx.allowsImplicitAnimation = true
            updateLayout()
        }
    }

    private static var sessionPath: String {
        (NSHomeDirectory() as NSString).appendingPathComponent(".xen/xenbrowser_session.json")
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        isVerticalTabs   = UserDefaults.standard.object(forKey: "xen-vertical-tabs") as? Bool ?? true
        autoSortEnabled  = UserDefaults.standard.bool(forKey: "xen-autosort")
        excludedDomains  = Set(UserDefaults.standard.stringArray(forKey: "xen-excluded-domains") ?? [])
        domainColorMap   = (UserDefaults.standard.dictionary(forKey: "xen-domain-colors") as? [String: Int]) ?? [:]
        if let saved = UserDefaults.standard.string(forKey: "xen-search-engine-url") { searchEngineURL = saved }
        if let saved = UserDefaults.standard.string(forKey: "xen-homepage"), !saved.isEmpty { homepageURL = saved }
        if UserDefaults.standard.object(forKey: "xen-zoom") != nil {
            let zStr = UserDefaults.standard.string(forKey: "xen-zoom") ?? "100%"
            defaultZoom = Double(zStr.replacingOccurrences(of: "%", with: "")) ?? 100.0
            defaultZoom /= 100.0
        }
        setupToolsSidebar()
        setupTabSidebar()
        setupHorizontalTabBar()
        setupURLBar()
        let restored = loadSession()
        if restored.isEmpty {
            let t = createTab(url: currentURL, activate: true); addTabView(t); navigate(to: currentURL)
        } else {
            for url in restored { _ = createTab(url: url, activate: false) }
            activeTabIndex = 0; addTabView(tabs[0])
            for t in tabs { if let u = URL(string: t.url) { t.webView.load(URLRequest(url: u)) } }
            urlBar.stringValue = tabs[0].url
        }
        NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { [weak self] _ in self?.saveSession() }
        view.postsFrameChangedNotifications = true
        NotificationCenter.default.addObserver(forName: NSView.frameDidChangeNotification, object: view, queue: .main) { [weak self] _ in self?.updateLayout() }
        setupKeyboardShortcuts()
    }

    func saveSession() {
        let urls = tabs.map { $0.url }
        let dir = (BrowserViewController.sessionPath as NSString).deletingLastPathComponent
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        if let data = try? JSONSerialization.data(withJSONObject: ["tabs": urls, "active": activeTabIndex]) {
            try? data.write(to: URL(fileURLWithPath: BrowserViewController.sessionPath))
        }
    }

    func loadSession() -> [String] {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: BrowserViewController.sessionPath)),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let urls = obj["tabs"] as? [String], !urls.isEmpty else { return [] }
        return urls
    }

    // MARK: - Chrome setup

    private func setupToolsSidebar() {
        let vfx = NSVisualEffectView(frame: NSRect(x: 0, y: 0, width: toolsW, height: view.bounds.height))
        vfx.material = .sidebar
        vfx.blendingMode = .behindWindow
        vfx.state = .active
        toolsSidebar = vfx
        toolsSidebar.autoresizingMask = []
        view.addSubview(toolsSidebar)

        // Pinned sites stack (top region)
        pinnedSiteStack = NSStackView(frame: NSRect(x: 4, y: toolsW + 8, width: toolsW - 8, height: 0))
        pinnedSiteStack.orientation = .vertical
        pinnedSiteStack.spacing = 6
        pinnedSiteStack.autoresizingMask = []
        toolsSidebar.addSubview(pinnedSiteStack)

        // Bottom tool buttons
        let toolButtons: [(String, Selector)] = [
            ("🔖", #selector(toolBookmarks)),
            ("🕐", #selector(toolHistory)),
            ("⬇", #selector(toolDownloads)),
            ("⚙️", #selector(toolSettings)),
        ]
        for (i, (title, sel)) in toolButtons.enumerated() {
            let btn = NSButton(title: title, target: self, action: sel)
            btn.frame = NSRect(x: 4, y: 4 + i * Int(toolsW), width: Int(toolsW) - 8, height: Int(toolsW) - 8)
            btn.bezelStyle = .roundRect
            btn.font = NSFont.systemFont(ofSize: 16)
            toolsSidebar.addSubview(btn)
        }

        // Layout toggle at top
        let toggleBtn = NSButton(title: isVerticalTabs ? "⇔" : "⇕", target: self, action: #selector(toggleTabLayout))
        toggleBtn.tag = 99
        toggleBtn.frame = NSRect(x: 4, y: Int(view.bounds.height) - Int(toolsW), width: Int(toolsW) - 8, height: Int(toolsW) - 8)
        toggleBtn.bezelStyle = .roundRect
        toggleBtn.font = NSFont.systemFont(ofSize: 14)
        toolsSidebar.addSubview(toggleBtn)

        // New tab button
        let newTab = NSButton(title: "+", target: self, action: #selector(newTabClicked))
        newTab.frame = NSRect(x: 4, y: Int(view.bounds.height) - Int(toolsW) * 2, width: Int(toolsW) - 8, height: Int(toolsW) - 8)
        newTab.bezelStyle = .roundRect
        newTab.font = NSFont.boldSystemFont(ofSize: 18)
        toolsSidebar.addSubview(newTab)
    }

    private func setupTabSidebar() {
        // Start OFF-SCREEN — sidebar hover-only per canon. updateLayout() will animate in.
        let initialFrame = NSRect(x: toolsW - tabSidebarW - 6, y: 0, width: tabSidebarW, height: view.bounds.height)
        tabSidebarScroll = NSScrollView(frame: initialFrame)
        tabSidebarScroll.autoresizingMask = []
        tabSidebarScroll.hasVerticalScroller = true
        tabSidebarScroll.hasHorizontalScroller = false
        tabSidebarScroll.drawsBackground = false   // let NSVisualEffectView show through
        tabSidebarScroll.borderType = .noBorder
        tabSidebarScroll.alphaValue = 0
        // Liquid glass sidebar background behind the scroll view
        tabSidebarVFX = NSVisualEffectView(frame: initialFrame)
        tabSidebarVFX.material = .sidebar
        tabSidebarVFX.blendingMode = .behindWindow
        tabSidebarVFX.state = .active
        tabSidebarVFX.autoresizingMask = []
        tabSidebarVFX.alphaValue = 0
        view.addSubview(tabSidebarVFX)   // must be added BEFORE scroll so scroll draws on top

        tabSidebarStack = NSStackView()
        tabSidebarStack.orientation = .vertical
        tabSidebarStack.spacing = 2
        tabSidebarStack.alignment = .leading
        tabSidebarStack.distribution = .fill
        tabSidebarStack.setHuggingPriority(.defaultLow, for: .horizontal)
        tabSidebarScroll.documentView = tabSidebarStack
        view.addSubview(tabSidebarScroll)
    }

    private func setupHorizontalTabBar() {
        // Horizontal tab bar removed per canon — vertical hover sidebar only.
        // Stub kept for compatibility with rebuildTabBar() references.
        horizontalTabBar = NSView(frame: .zero)
        horizontalTabBar.isHidden = true
    }

    private func setupURLBar() {
        // Liquid-glass pill at bottom-center
        urlBarContainer = NSView(frame: .zero)
        urlBarContainer.wantsLayer = true
        urlBarContainer.layer?.cornerRadius = urlBarH / 2
        urlBarContainer.layer?.masksToBounds = true
        urlBarContainer.layer?.borderWidth = 1
        urlBarContainer.layer?.borderColor = NSColor(white: 1, alpha: 0.16).cgColor
        urlBarContainer.layer?.shadowColor = NSColor.black.cgColor
        urlBarContainer.layer?.shadowOpacity = 0.45
        urlBarContainer.layer?.shadowOffset = CGSize(width: 0, height: -6)
        urlBarContainer.layer?.shadowRadius = 18
        urlBarContainer.layer?.masksToBounds = false
        urlBarContainer.autoresizingMask = []

        urlBarVFX = NSVisualEffectView(frame: .zero)
        urlBarVFX.material = .hudWindow
        urlBarVFX.blendingMode = .withinWindow
        urlBarVFX.state = .active
        urlBarVFX.wantsLayer = true
        urlBarVFX.layer?.cornerRadius = urlBarH / 2
        urlBarVFX.layer?.masksToBounds = true
        urlBarContainer.addSubview(urlBarVFX)

        urlBar = NSTextField(frame: .zero)
        urlBar.autoresizingMask = []
        urlBar.placeholderString = "Search or enter address..."
        urlBar.target = self; urlBar.action = #selector(urlBarSubmitted)
        urlBar.bezelStyle = .roundedBezel
        urlBar.isBordered = false
        urlBar.drawsBackground = false
        urlBar.font = NSFont.systemFont(ofSize: 14)
        urlBar.textColor = .white
        urlBar.focusRingType = .none
        if let cell = urlBar.cell as? NSTextFieldCell { cell.placeholderAttributedString = NSAttributedString(string: "Search or enter address...", attributes: [.foregroundColor: NSColor(white:1,alpha:0.4)]) }
        urlBarContainer.addSubview(urlBar)

        view.addSubview(urlBarContainer, positioned: .above, relativeTo: nil)
    }

    // MARK: - Tab management

    private func makeWebView() -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = Self.dataStore
        let bridgeScript = WKUserScript(source: xenBridgeJS, injectionTime: .atDocumentStart, forMainFrameOnly: false)
        config.userContentController.addUserScript(bridgeScript)
        config.userContentController.add(ScriptMessageHandler(), name: "xen")
        let wv = XenWebView(frame: .zero, configuration: config)
        wv.autoresizingMask = []
        wv.navigationDelegate = self; wv.uiDelegate = self
        wv.allowsBackForwardNavigationGestures = true
        wv.xenDelegate = self
        return wv
    }

    @discardableResult
    func createTab(url: String, activate: Bool = true) -> Tab {
        let wv = makeWebView()
        let tab = Tab(webView: wv, url: url)
        tabs.append(tab)
        if activate { activeTabIndex = tabs.count - 1 }
        rebuildTabBar()
        return tab
    }

    func addTabView(_ tab: Tab) {
        for (i, t) in tabs.enumerated() {
            if i == activeTabIndex {
                t.webView.isHidden = false
                if t.webView.superview == nil { view.addSubview(t.webView) }
            } else { t.webView.isHidden = true }
        }
        // Always keep exactly one mode visible — explicit hide/show prevents both showing
        tabSidebarVFX?.isHidden    = !isVerticalTabs
        tabSidebarScroll?.isHidden = !isVerticalTabs
        horizontalTabBar?.isHidden = isVerticalTabs
        // Re-raise chrome above webviews
        view.addSubview(urlBar)
        view.addSubview(toolsSidebar)
        if isVerticalTabs { view.addSubview(tabSidebarVFX); view.addSubview(tabSidebarScroll) }
        else               { view.addSubview(horizontalTabBar) }
        updateLayout()
    }

    func switchToTab(_ index: Int) {
        guard tabs.indices.contains(index) else { return }
        activeTabIndex = index
        addTabView(tabs[index])
        urlBar.stringValue = tabs[index].url
        rebuildTabBar()
    }

    func closeTab(_ index: Int) {
        guard tabs.indices.contains(index), tabs.count > 1 else { return }
        let tab = tabs.remove(at: index)
        tab.webView.removeFromSuperview()
        if activeTabIndex >= tabs.count { activeTabIndex = tabs.count - 1 }
        addTabView(tabs[activeTabIndex])
        urlBar.stringValue = tabs[activeTabIndex].url
        rebuildTabBar()
    }

    private func tabHost(_ tab: Tab) -> String {
        URL(string: tab.url)?.host?.replacingOccurrences(of: "www.", with: "") ?? "new tab"
    }

    // Group colors — cycles through a fixed palette per domain
    private let groupColors: [NSColor] = [ // palette index matches domainColorMap values
        NSColor(red: 0.49, green: 0.24, blue: 0.93, alpha: 1),
        NSColor(red: 0.15, green: 0.39, blue: 0.92, alpha: 1),
        NSColor(red: 0.06, green: 0.57, blue: 0.69, alpha: 1),
        NSColor(red: 0.13, green: 0.60, blue: 0.44, alpha: 1),
        NSColor(red: 0.85, green: 0.55, blue: 0.08, alpha: 1),
        NSColor(red: 0.85, green: 0.27, blue: 0.27, alpha: 1),
    ]

    // MARK: - Tab grouping

    // Groups same-domain tabs adjacent to each other (stable: preserves within-group order).
    // Excluded domains stay where they are. This is grouping, not alphabetical sorting.
    func sortTabsByDomain() {
        let activeURL = tabs.indices.contains(activeTabIndex) ? tabs[activeTabIndex].url : ""
        var seen: [String: Bool] = [:]
        var domainOrder: [String] = []
        var groups: [String: [Tab]] = [:]
        for tab in tabs {
            let h = tabHost(tab)
            if seen[h] == nil { seen[h] = true; domainOrder.append(h); groups[h] = [] }
            groups[h]!.append(tab)
        }
        // Rebuild: excluded domains keep position, rest grouped by first-seen order
        var result: [Tab] = []
        var placed = Set<ObjectIdentifier>()
        for tab in tabs {
            let h = tabHost(tab)
            guard !excludedDomains.contains(h) else { result.append(tab); placed.insert(ObjectIdentifier(tab)); continue }
            if placed.contains(ObjectIdentifier(tab)) { continue }
            for sibling in groups[h] ?? [] {
                result.append(sibling)
                placed.insert(ObjectIdentifier(sibling))
            }
        }
        tabs = result
        activeTabIndex = tabs.firstIndex(where: { $0.url == activeURL }) ?? 0
        rebuildTabBar()
        addTabView(tabs[activeTabIndex])
    }

    func rebuildTabBar() {
        rebuildVerticalSidebar()
        rebuildHorizontalBar()
    }

    private func rebuildVerticalSidebar() {
        tabSidebarStack.arrangedSubviews.forEach { $0.removeFromSuperview() }

        // Build domain order and groups preserving current tab array order
        var domainOrder: [String] = []
        var groups: [String: [Int]] = [:]
        for i in tabs.indices {
            let h = tabHost(tabs[i])
            if groups[h] == nil { domainOrder.append(h); groups[h] = [] }
            groups[h]!.append(i)
        }

        // Assign stable colors per domain
        var colorIndex = 0
        var domainColors: [String: NSColor] = [:]
        for d in domainOrder {
            if let saved = domainColorMap[d] {
                domainColors[d] = groupColors[saved % groupColors.count]
            } else {
                domainColors[d] = groupColors[colorIndex % groupColors.count]
                domainColorMap[d] = colorIndex
            }
            colorIndex += 1
        }
        UserDefaults.standard.set(domainColorMap, forKey: "xen-domain-colors")

        let multiDomain = domainOrder.count > 1

        for domain in domainOrder {
            let indices = groups[domain] ?? []
            let color = domainColors[domain]!

            // Show group header whenever there are multiple domains OR multiple tabs in one domain
            if multiDomain || indices.count > 1 {
                let header = makeGroupHeader(domain: domain, color: color, count: indices.count)
                tabSidebarStack.addArrangedSubview(header)
                header.widthAnchor.constraint(equalToConstant: tabSidebarW).isActive = true
                header.heightAnchor.constraint(equalToConstant: 28).isActive = true
            }

            for i in indices {
                let row = makeTabRow(index: i, color: color, inGroup: multiDomain || indices.count > 1)
                tabSidebarStack.addArrangedSubview(row)
                row.widthAnchor.constraint(equalToConstant: tabSidebarW).isActive = true
                row.heightAnchor.constraint(equalToConstant: tabRowH).isActive = true
            }
        }

        // Fit document view height
        let itemCount = tabSidebarStack.arrangedSubviews.count
        let totalH = max(tabSidebarScroll.bounds.height, CGFloat(itemCount) * (tabRowH + 2) + 12)
        tabSidebarStack.frame = NSRect(x: 0, y: 0, width: tabSidebarW, height: totalH)
    }

    // MARK: - Tab row/group visual builders

    private func makeGroupHeader(domain: String, color: NSColor, count: Int) -> NSView {
        let h: CGFloat = 28
        let pad: CGFloat = 8
        let container = NSView(frame: NSRect(x: 0, y: 0, width: tabSidebarW, height: h))
        container.wantsLayer = true

        // Colored left accent pill
        let pill = NSView(frame: NSRect(x: pad, y: 6, width: 3, height: h - 12))
        pill.wantsLayer = true
        pill.layer?.backgroundColor = color.cgColor
        pill.layer?.cornerRadius = 1.5
        container.addSubview(pill)

        // Domain label
        let lbl = NSTextField(labelWithString: domain)
        lbl.font = NSFont.systemFont(ofSize: 10, weight: .semibold)
        lbl.textColor = color.withAlphaComponent(0.85)
        lbl.frame = NSRect(x: pad + 8, y: 7, width: tabSidebarW - pad - 8 - 28, height: 14)
        container.addSubview(lbl)

        // Count badge
        let badge = NSTextField(labelWithString: "\(count)")
        badge.font = NSFont.monospacedDigitSystemFont(ofSize: 9, weight: .bold)
        badge.textColor = color.withAlphaComponent(0.7)
        badge.alignment = .center
        badge.wantsLayer = true
        badge.layer?.backgroundColor = color.withAlphaComponent(0.15).cgColor
        badge.layer?.cornerRadius = 7
        let bW: CGFloat = 18
        badge.frame = NSRect(x: tabSidebarW - bW - pad, y: (h - 14) / 2, width: bW, height: 14)
        container.addSubview(badge)

        return container
    }

    private func makeTabRow(index: Int, color: NSColor, inGroup: Bool) -> NSView {
        let tab = tabs[index]
        let isActive = index == activeTabIndex
        let indent: CGFloat = inGroup ? 16 : 8
        let rowH: CGFloat = tabRowH

        let container = NSView(frame: NSRect(x: 0, y: 0, width: tabSidebarW, height: rowH))
        container.wantsLayer = true

        // Active pill background
        if isActive {
            let bg = NSView(frame: NSRect(x: indent - 4, y: 3, width: tabSidebarW - indent - 4, height: rowH - 6))
            bg.wantsLayer = true
            bg.layer?.backgroundColor = color.withAlphaComponent(0.18).cgColor
            bg.layer?.cornerRadius = 7
            container.addSubview(bg)

            // Active accent left edge inside pill
            let accent = NSView(frame: NSRect(x: indent - 4, y: 6, width: 3, height: rowH - 12))
            accent.wantsLayer = true
            accent.layer?.backgroundColor = color.cgColor
            accent.layer?.cornerRadius = 1.5
            container.addSubview(accent)
        }

        // Title — truncated, clicking activates tab
        let title = tab.title.isEmpty ? (URL(string: tab.url)?.host ?? tab.url) : tab.title
        let titleBtn = NSButton(title: String(title.prefix(26)), target: self, action: #selector(tabRowClicked(_:)))
        titleBtn.tag = index
        titleBtn.isBordered = false
        titleBtn.alignment = .left
        titleBtn.font = NSFont.systemFont(ofSize: 12, weight: isActive ? .medium : .regular)
        titleBtn.contentTintColor = isActive ? .white : NSColor(white: 0.6, alpha: 1)
        titleBtn.lineBreakMode = .byTruncatingTail
        titleBtn.frame = NSRect(x: indent + 2, y: 0, width: tabSidebarW - indent - 28, height: rowH)
        container.addSubview(titleBtn)

        // Close — appears on the right
        let closeBtn = NSButton(title: "×", target: self, action: #selector(tabCloseClicked(_:)))
        closeBtn.tag = index
        closeBtn.isBordered = false
        closeBtn.font = NSFont.systemFont(ofSize: 14, weight: .light)
        closeBtn.contentTintColor = NSColor(white: 0.4, alpha: 1)
        closeBtn.frame = NSRect(x: tabSidebarW - 24, y: (rowH - 20) / 2, width: 20, height: 20)
        container.addSubview(closeBtn)

        return container
    }

    private func rebuildHorizontalBar() {
        horizontalTabBar.subviews.forEach { $0.removeFromSuperview() }
        guard !isVerticalTabs else { return }
        var x: CGFloat = 4
        for i in tabs.indices {
            let tab = tabs[i]
            let isActive = i == activeTabIndex
            let title = String((tab.title.isEmpty ? tab.url : tab.title).prefix(16))
            let chip = NSView(frame: NSRect(x: x, y: 3, width: 140, height: hTabBarH - 6))
            chip.wantsLayer = true
            chip.layer?.backgroundColor = isActive ? NSColor(white: 0.22, alpha: 1).cgColor : NSColor(white: 0.13, alpha: 1).cgColor
            chip.layer?.cornerRadius = 5

            let lbl = NSButton(title: title, target: self, action: #selector(tabRowClicked(_:)))
            lbl.tag = i; lbl.isBordered = false; lbl.alignment = .left
            lbl.font = NSFont.systemFont(ofSize: 11.5, weight: isActive ? .medium : .regular)
            lbl.frame = NSRect(x: 6, y: 0, width: 108, height: hTabBarH - 6)
            chip.addSubview(lbl)

            let closeBtn = NSButton(title: "✕", target: self, action: #selector(tabCloseClicked(_:)))
            closeBtn.tag = i; closeBtn.isBordered = false
            closeBtn.font = NSFont.systemFont(ofSize: 10)
            closeBtn.frame = NSRect(x: 118, y: (hTabBarH - 6 - 18) / 2, width: 18, height: 18)
            chip.addSubview(closeBtn)

            horizontalTabBar.addSubview(chip)
            x += 144
        }
    }

    @objc func tabRowClicked(_ sender: NSButton) { switchToTab(sender.tag) }
    @objc func tabCloseClicked(_ sender: NSButton) { closeTab(sender.tag) }
    @objc func newTabClicked() {
        let tab = createTab(url: homepageURL, activate: true)
        addTabView(tab); navigate(to: tab.url)
    }
    @objc func pinTabClicked(_ sender: NSButton) {
        let i = sender.tag; guard tabs.indices.contains(i) else { return }
        let tab = tabs[i]
        if !pinnedSites.contains(where: { $0.url == tab.url }) {
            pinnedSites.append((title: tab.title, url: tab.url))
            rebuildPinnedSites()
        }
    }
    @objc func pinnedSiteClicked(_ sender: NSButton) {
        let url = sender.toolTip ?? ""; if !url.isEmpty { navigate(to: url) }
    }
    @objc func toggleTabLayout() {
        isVerticalTabs.toggle()
        UserDefaults.standard.set(isVerticalTabs, forKey: "xen-vertical-tabs")
        updateLayout(); rebuildTabBar()
        if let btn = toolsSidebar.subviews.first(where: { ($0 as? NSButton)?.tag == 99 }) as? NSButton {
            btn.title = isVerticalTabs ? "⇔" : "⇕"
        }
    }
    @objc func toolBookmarks() { navigate(to: "xen://settings") }
    @objc func toolHistory()   { navigate(to: "xen://settings") }
    @objc func toolDownloads() { navigate(to: "xen://settings") }
    @objc func toolSettings()  { navigate(to: "xen://settings") }

    private func rebuildPinnedSites() {
        pinnedSiteStack.arrangedSubviews.forEach { $0.removeFromSuperview() }
        for site in pinnedSites {
            let btn = NSButton(title: String(site.title.prefix(1)).uppercased(), target: self, action: #selector(pinnedSiteClicked(_:)))
            btn.toolTip = site.url
            btn.frame = NSRect(x: 0, y: 0, width: toolsW - 8, height: toolsW - 8)
            btn.bezelStyle = .circular
            btn.font = NSFont.boldSystemFont(ofSize: 13)
            pinnedSiteStack.addArrangedSubview(btn)
        }
        let totalPinnedH = CGFloat(pinnedSites.count) * (toolsW + 6)
        pinnedSiteStack.frame.size.height = totalPinnedH
        pinnedSiteStack.frame.origin.y = (toolsSidebar.bounds.height) - toolsW * 3 - totalPinnedH
    }

    // MARK: - Keyboard shortcuts

    private func setupKeyboardShortcuts() {
        NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self else { return event }
            let cmd  = event.modifierFlags.contains(.command)
            let shift = event.modifierFlags.contains(.shift)
            let key  = event.charactersIgnoringModifiers ?? ""
            let code = event.keyCode

            if cmd {
                switch key {
                case "t":                                   // ⌘T  new tab
                    self.newTabClicked(); return nil
                case "w":                                   // ⌘W  close tab
                    self.closeTab(self.activeTabIndex); return nil
                case "l":                                   // ⌘L  focus URL bar
                    self.view.window?.makeFirstResponder(self.urlBar)
                    self.urlBar.selectText(nil); return nil
                case "r":                                   // ⌘R  reload
                    self.webView?.reload(); return nil
                case "k" where shift:                       // ⌘⇧K  sort tabs now (TabZen canonical shortcut)
                    self.sortTabsByDomain(); return nil
                case "n" where shift:                       // ⌘⇧N  new window (no-op stub)
                    return nil
                case "[":                                   // ⌘[  back
                    self.webView?.goBack(); return nil
                case "]":                                   // ⌘]  forward
                    self.webView?.goForward(); return nil
                case ",":                                   // ⌘,  settings
                    self.navigate(to: "xen://settings"); return nil
                case "d":                                   // ⌘D  bookmark
                    if let tab = self.tabs.indices.contains(self.activeTabIndex) ? self.tabs[self.activeTabIndex] : nil {
                        let host = URL(string: tab.url)?.host?.replacingOccurrences(of: "www.", with: "") ?? "other"
                        let folder = host.split(separator: ".").dropLast().last.map(String.init) ?? host
                        self.webView?.evaluateJavaScript("""
                            var bm=JSON.parse(localStorage.getItem('xen-bookmarks')||'{}');
                            if(!bm['\(folder)']) bm['\(folder)']=[];
                            if(!bm['\(folder)'].find(b=>b.url==='\(tab.url)'))
                                bm['\(folder)'].push({title:'\(tab.title.replacingOccurrences(of:"'",with:"\\'"))',url:'\(tab.url)'});
                            localStorage.setItem('xen-bookmarks',JSON.stringify(bm));
                            'saved';
                        """) { _, _ in }
                    }
                    return nil
                case "f":                                   // ⌘F  find in page
                    self.webView?.evaluateJavaScript("window.find('',false,false,true,false,true,false)") { _, _ in }
                    return nil
                case "+" where shift, "=":                  // ⌘+  zoom in
                    self.webView?.evaluateJavaScript("document.body.style.zoom=(parseFloat(document.body.style.zoom||1)+0.1).toFixed(1)") { _, _ in }
                    return nil
                case "-":                                   // ⌘-  zoom out
                    self.webView?.evaluateJavaScript("document.body.style.zoom=Math.max(0.3,(parseFloat(document.body.style.zoom||1)-0.1)).toFixed(1)") { _, _ in }
                    return nil
                case "0":                                   // ⌘0  reset zoom
                    self.webView?.evaluateJavaScript("document.body.style.zoom=1") { _, _ in }
                    return nil
                case "k":                                   // ⌘K  focus URL bar (alias)
                    self.view.window?.makeFirstResponder(self.urlBar)
                    self.urlBar.selectText(nil); return nil
                default: break
                }

                // ⌘1–⌘9  switch to tab by index
                if let n = Int(key), n >= 1, n <= 9 {
                    self.switchToTab(n - 1); return nil
                }
                // ⌘9 = last tab
                if key == "9" { self.switchToTab(self.tabs.count - 1); return nil }
            }

            // ⌥⌘← / ⌥⌘→  previous / next tab
            if event.modifierFlags.contains(.option) && cmd {
                if code == 123 { self.switchToTab(max(0, self.activeTabIndex - 1)); return nil }
                if code == 124 { self.switchToTab(min(self.tabs.count - 1, self.activeTabIndex + 1)); return nil }
            }

            // Ctrl+Tab / Ctrl+⇧Tab  cycle tabs
            if event.modifierFlags.contains(.control) && code == 48 {
                let next = shift
                    ? max(0, self.activeTabIndex - 1)
                    : min(self.tabs.count - 1, self.activeTabIndex + 1)
                self.switchToTab(next); return nil
            }

            // Escape — blur URL bar back to webview
            if code == 53, self.urlBar.currentEditor() != nil {
                self.view.window?.makeFirstResponder(self.webView)
                return nil
            }

            return event
        }
    }

    @objc func urlBarSubmitted() {
        let raw = urlBar.stringValue.trimmingCharacters(in: .whitespaces)
        if raw.contains("://") || raw.hasPrefix("xen://") {
            navigate(to: raw)
        } else if raw.contains(".") && !raw.contains(" ") {
            navigate(to: "https://\(raw)")
        } else {
            let encoded = raw.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? raw
            navigate(to: searchEngineURL.replacingOccurrences(of: "%s", with: encoded))
        }
    }

    func navigate(to urlString: String) {
        guard let url = URL(string: urlString) else { return }
        currentURL = urlString
        if let i = tabs.indices.first(where: { $0 == activeTabIndex }) { tabs[i].url = urlString }
        DispatchQueue.main.async {
            self.urlBar?.stringValue = urlString
            self.webView?.load(URLRequest(url: url))
        }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        DispatchQueue.main.async {
            // Update active tab metadata
            if let idx = self.tabs.firstIndex(where: { $0.webView === webView }) {
                self.tabs[idx].url = webView.url?.absoluteString ?? self.tabs[idx].url
                self.tabs[idx].title = webView.title ?? self.tabs[idx].title
                self.rebuildTabBar()
                if idx == self.activeTabIndex {
                    self.urlBar.stringValue = self.tabs[idx].url
                    self.view.window?.title = self.tabs[idx].title
                }
            }
            if self.autoSortEnabled { self.sortTabsByDomain() }
            // Apply default zoom from settings
            if self.defaultZoom != 1.0 {
                webView.evaluateJavaScript("document.body.style.zoom=\(self.defaultZoom)") { _, _ in }
            }
            self.saveSession()
        }
    }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction, decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        if let url = action.request.url, url.scheme == "xen" {
            decisionHandler(.cancel)
            handleXenURL(url, in: webView)
            return
        }
        decisionHandler(.allow)
    }

    // MARK: - Context menu

    func addMenuItem(_ menu: NSMenu, _ title: String, _ action: Selector, object: Any? = nil) {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        item.target = self; item.representedObject = object
        menu.addItem(item)
    }

    @objc func ctxOpenLink(_ item: NSMenuItem)      { if let u = item.representedObject as? String { navigate(to: u) } }
    @objc func ctxOpenNewTab(_ item: NSMenuItem)    { if let u = item.representedObject as? String { let t = createTab(url: u, activate: true); addTabView(t); navigate(to: u) } }
    @objc func ctxCopyLink(_ item: NSMenuItem)      { if let u = item.representedObject as? String { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(u, forType: .string) } }
    @objc func ctxBookmarkLink(_ item: NSMenuItem)  {
        guard let u = item.representedObject as? String, let host = URL(string: u)?.host else { return }
        let folder = host.replacingOccurrences(of: "www.", with: "").split(separator: ".").dropLast().last.map(String.init) ?? host
        webView?.evaluateJavaScript("var b=JSON.parse(localStorage.getItem('xen-bookmarks')||'{}');if(!b['\(folder)'])b['\(folder)']=[]; if(!b['\(folder)'].find(x=>x.url==='\(u)'))b['\(folder)'].push({title:'\(host)',url:'\(u)'});localStorage.setItem('xen-bookmarks',JSON.stringify(b))") { _, _ in }
    }
    @objc func ctxReload()        { webView?.reload() }
    @objc func ctxBack()          { webView?.goBack() }
    @objc func ctxForward()       { webView?.goForward() }
    @objc func ctxCopyPageURL()   { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(tabs.indices.contains(activeTabIndex) ? tabs[activeTabIndex].url : "", forType: .string) }
    @objc func ctxBookmarkPage()  { view.window?.makeFirstResponder(nil) }
    @objc func ctxSettings()      { navigate(to: "xen://settings") }
    @objc func ctxViewSource()    { if let u = webView?.url { navigate(to: "view-source:\(u.absoluteString)") } }

    private func handleXenURL(_ url: URL, in webView: WKWebView) {
        switch url.host {
        case "settings": webView.loadHTMLString(settingsHTML(), baseURL: URL(string: "https://xen.local"))
        default: break
        }
    }

    private func settingsHTML() -> String {
        return """
        <!DOCTYPE html><html><head><meta charset="utf-8">
        <title>XenBrowser Settings</title>
        <style>
        @import url('https://fonts.googleapis.com/css2?family=Inter:wght@300;400;500;600&display=swap');
        *{box-sizing:border-box;margin:0;padding:0}
        :root{
          --black:#050507;--obsidian:#0a0a0f;--smoked:#0f0f17;--graphite:#141420;
          --gunmetal:#1a1a28;--surface:#1e1e2e;--border:rgba(255,255,255,.06);
          --border-bright:rgba(255,255,255,.12);--text:#e2e8f0;--muted:#64748b;
          --chrome:linear-gradient(135deg,rgba(255,255,255,.15) 0%,rgba(255,255,255,.03) 50%,rgba(255,255,255,.08) 100%);
          --iridescent:linear-gradient(135deg,#7c3aed 0%,#2563eb 30%,#0891b2 60%,#7c3aed 100%);
          --glow-purple:rgba(124,58,237,.3);--glow-blue:rgba(37,99,235,.2);
        }
        html{background:var(--black)}
        body{font-family:'Inter',-apple-system,BlinkMacSystemFont,sans-serif;background:radial-gradient(ellipse 80% 60% at 20% 0%,rgba(124,58,237,.08) 0%,transparent 60%),radial-gradient(ellipse 60% 80% at 80% 100%,rgba(37,99,235,.06) 0%,transparent 60%),var(--black);color:var(--text);display:flex;height:100vh;overflow:hidden}
        nav{width:232px;background:linear-gradient(180deg,rgba(20,20,32,.95) 0%,rgba(10,10,15,.98) 100%);padding:20px 10px;flex-shrink:0;overflow-y:auto;border-right:1px solid var(--border);backdrop-filter:blur(24px);-webkit-backdrop-filter:blur(24px);position:relative}
        nav::after{content:'';position:absolute;top:0;right:0;width:1px;height:100%;background:linear-gradient(180deg,transparent,rgba(124,58,237,.4),rgba(37,99,235,.3),transparent)}
        nav h2{font-size:10px;font-weight:600;color:rgba(255,255,255,.25);text-transform:uppercase;letter-spacing:.12em;padding:10px 14px 5px}
        nav a{display:flex;align-items:center;gap:10px;padding:9px 14px;border-radius:10px;text-decoration:none;color:rgba(255,255,255,.55);font-size:13px;font-weight:400;cursor:pointer;transition:all .2s;position:relative}
        nav a:hover{color:rgba(255,255,255,.85);background:rgba(255,255,255,.05)}
        nav a.active{color:#fff;background:linear-gradient(135deg,rgba(124,58,237,.2),rgba(37,99,235,.15));border:1px solid rgba(124,58,237,.25);box-shadow:0 0 20px rgba(124,58,237,.1),inset 0 1px 0 rgba(255,255,255,.08)}
        nav a.active::before{content:'';position:absolute;left:0;top:20%;height:60%;width:2px;background:var(--iridescent);border-radius:2px}
        nav a .icon{font-size:14px;width:18px;text-align:center;opacity:.8}
        nav .sep{height:1px;background:linear-gradient(90deg,transparent,var(--border-bright),transparent);margin:10px 14px}
        main{flex:1;padding:36px 48px;overflow-y:auto;scrollbar-width:thin;scrollbar-color:rgba(255,255,255,.08) transparent}
        main::-webkit-scrollbar{width:4px}
        main::-webkit-scrollbar-thumb{background:rgba(255,255,255,.08);border-radius:4px}
        main h1{font-size:24px;font-weight:600;color:#fff;margin-bottom:28px;letter-spacing:-.02em;text-shadow:0 0 40px rgba(124,58,237,.4)}
        .card{background:linear-gradient(135deg,rgba(255,255,255,.04) 0%,rgba(255,255,255,.01) 100%);border:1px solid var(--border);border-radius:16px;padding:22px 24px;margin-bottom:14px;position:relative;overflow:hidden;backdrop-filter:blur(8px)}
        .card::before{content:'';position:absolute;top:0;left:0;right:0;height:1px;background:linear-gradient(90deg,transparent,rgba(255,255,255,.12),transparent)}
        .card h3{font-size:10px;font-weight:600;color:rgba(255,255,255,.3);text-transform:uppercase;letter-spacing:.14em;margin-bottom:14px}
        .row{display:flex;align-items:center;justify-content:space-between;padding:10px 0;border-bottom:1px solid rgba(255,255,255,.04)}
        .row:last-child{border-bottom:none}
        .row label{font-size:13.5px;color:rgba(255,255,255,.8);font-weight:400}
        .row small{font-size:11.5px;color:rgba(255,255,255,.3);display:block;margin-top:2px}
        input[type=text]{background:rgba(0,0,0,.4);border:1px solid rgba(255,255,255,.1);border-radius:8px;color:rgba(255,255,255,.9);padding:7px 12px;font-size:13px;width:260px;outline:none;transition:border .2s,box-shadow .2s;font-family:inherit}
        input[type=text]:focus{border-color:rgba(124,58,237,.6);box-shadow:0 0 0 3px rgba(124,58,237,.15)}
        select{background:rgba(0,0,0,.4);border:1px solid rgba(255,255,255,.1);border-radius:8px;color:rgba(255,255,255,.8);padding:7px 12px;font-size:13px;outline:none;font-family:inherit}
        .toggle{position:relative;width:42px;height:24px;flex-shrink:0}
        .toggle input{opacity:0;width:0;height:0}
        .slider{position:absolute;inset:0;background:rgba(255,255,255,.12);border-radius:24px;cursor:pointer;transition:.25s;border:1px solid rgba(255,255,255,.08)}
        .slider:before{content:'';position:absolute;width:18px;height:18px;left:2px;bottom:2px;background:#fff;border-radius:50%;transition:.25s;box-shadow:0 2px 8px rgba(0,0,0,.5)}
        input:checked+.slider{background:linear-gradient(135deg,#7c3aed,#2563eb);border-color:rgba(124,58,237,.5);box-shadow:0 0 12px rgba(124,58,237,.35)}
        input:checked+.slider:before{transform:translateX(18px)}
        .theme-grid{display:flex;gap:12px;flex-wrap:wrap;margin-top:8px;padding-bottom:20px}
        .theme-swatch{width:56px;height:40px;border-radius:10px;cursor:pointer;border:1.5px solid transparent;transition:all .2s;position:relative;box-shadow:0 4px 16px rgba(0,0,0,.4)}
        .theme-swatch.active{border-color:rgba(124,58,237,.8);box-shadow:0 0 0 3px rgba(124,58,237,.2),0 4px 16px rgba(0,0,0,.4)}
        .theme-swatch span{position:absolute;bottom:-20px;left:50%;transform:translateX(-50%);font-size:10px;color:rgba(255,255,255,.35);white-space:nowrap}
        .profile-card{display:flex;align-items:center;gap:14px;padding:12px 0;border-bottom:1px solid rgba(255,255,255,.04)}
        .profile-card:last-child{border-bottom:none}
        .avatar{width:38px;height:38px;border-radius:50%;display:flex;align-items:center;justify-content:center;font-weight:700;font-size:14px;flex-shrink:0;box-shadow:0 0 0 1px rgba(255,255,255,.1)}
        .btn{padding:7px 18px;border-radius:9px;border:none;font-size:13px;cursor:pointer;font-weight:500;transition:all .2s;font-family:inherit}
        .btn-primary{background:linear-gradient(135deg,#7c3aed,#2563eb);color:#fff;box-shadow:0 0 16px rgba(124,58,237,.3)}
        .btn-primary:hover{box-shadow:0 0 24px rgba(124,58,237,.5);filter:brightness(1.1)}
        .btn-ghost{background:rgba(255,255,255,.07);color:rgba(255,255,255,.7);border:1px solid rgba(255,255,255,.1)}
        .btn-ghost:hover{background:rgba(255,255,255,.11)}
        .btn-danger{background:linear-gradient(135deg,#7f1d1d,#991b1b);color:rgba(255,100,100,.9);border:1px solid rgba(255,100,100,.2)}
        section{display:none}
        section.active{display:block}
        .ext-row{display:flex;align-items:center;gap:14px;padding:12px 0;border-bottom:1px solid rgba(255,255,255,.04)}
        .ext-row:last-child{border-bottom:none}
        .ext-icon{width:34px;height:34px;border-radius:8px;background:rgba(255,255,255,.06);display:flex;align-items:center;justify-content:center;font-size:16px;border:1px solid rgba(255,255,255,.08)}
        code{font-family:'SF Mono',monospace;font-size:12px;color:rgba(100,220,140,.8);background:rgba(100,220,140,.08);padding:2px 7px;border-radius:5px}
        .engine-grid{display:grid;grid-template-columns:repeat(auto-fill,minmax(110px,1fr));gap:10px;margin-top:4px}
        .engine-tile{display:flex;flex-direction:column;align-items:center;gap:8px;padding:14px 10px;border-radius:12px;cursor:pointer;border:1.5px solid rgba(255,255,255,.06);background:rgba(255,255,255,.03);transition:all .2s;position:relative}
        .engine-tile:hover{background:rgba(255,255,255,.07);border-color:rgba(255,255,255,.12)}
        .engine-tile.active{border-color:rgba(124,58,237,.7);background:rgba(124,58,237,.1);box-shadow:0 0 20px rgba(124,58,237,.15)}
        .engine-tile.active::after{content:'✓';position:absolute;top:6px;right:8px;font-size:10px;color:rgba(124,58,237,.9)}
        .engine-tile .elogo{width:28px;height:28px;border-radius:6px;object-fit:contain}
        .engine-tile .ename{font-size:11.5px;color:rgba(255,255,255,.6);font-weight:500;text-align:center}
        </style></head><body>
        <nav>
          <h2>XenBrowser</h2>
          <a class="active" onclick="show('themes',this)"><span class="icon">🎨</span>Themes</a>
          <a onclick="show('profiles',this)"><span class="icon">👤</span>Profiles</a>
          <div class="sep"></div>
          <h2>Browser</h2>
          <a onclick="show('tabs',this)"><span class="icon">🗂</span>Tabs</a>
          <a onclick="show('bookmarks',this)"><span class="icon">🔖</span>Bookmarks</a>
          <a onclick="show('passwords',this)"><span class="icon">🔑</span>Passwords</a>
          <a onclick="show('history',this)"><span class="icon">🕐</span>History</a>
          <a onclick="show('downloads',this)"><span class="icon">⬇️</span>Downloads</a>
          <div class="sep"></div>
          <a onclick="show('extensions',this)"><span class="icon">🧩</span>Extensions</a>
          <a onclick="show('moretools',this)"><span class="icon">🔧</span>More tools</a>
          <div class="sep"></div>
          <a onclick="show('help',this)"><span class="icon">❓</span>Help</a>
          <a onclick="show('settings',this)"><span class="icon">⚙️</span>Settings</a>
        </nav>
        <main>

        <section class="active" id="themes">
          <h1>Themes</h1>
          <div class="card">
            <h3>Color Scheme</h3>
            <div class="theme-grid">
              <div class="theme-swatch active" style="background:linear-gradient(135deg,#1e1e2e,#cba6f7)" onclick="setTheme(this,'catppuccin')"><span>Catppuccin</span></div>
              <div class="theme-swatch" style="background:linear-gradient(135deg,#0d1117,#58a6ff)" onclick="setTheme(this,'github-dark')"><span>GitHub Dark</span></div>
              <div class="theme-swatch" style="background:linear-gradient(135deg,#002b36,#268bd2)" onclick="setTheme(this,'solarized')"><span>Solarized</span></div>
              <div class="theme-swatch" style="background:linear-gradient(135deg,#282c34,#61afef)" onclick="setTheme(this,'one-dark')"><span>One Dark</span></div>
              <div class="theme-swatch" style="background:linear-gradient(135deg,#ffffff,#0078d4)" onclick="setTheme(this,'light')"><span>Light</span></div>
            </div>
          </div>
          <div class="card" style="margin-top:32px">
            <h3>Appearance</h3>
            <div class="row"><div><label>Compact toolbar</label><small>Reduce tab bar height</small></div><label class="toggle"><input type="checkbox"><span class="slider"></span></label></div>
            <div class="row"><div><label>Show favicons</label></div><label class="toggle"><input type="checkbox" id="s-favicons" onchange="save('xen-favicons',this.checked)" checked><span class="slider"></span></label></div>
            <div class="row"><div><label>Font size</label></div><select id="s-fontsize" onchange="save('xen-fontsize',this.value)"><option>Small</option><option selected>Medium</option><option>Large</option></select></div>
          </div>
        </section>

        <section id="profiles">
          <h1>Profiles</h1>
          <div class="card">
            <h3>Active Profiles</h3>
            <div class="profile-card"><div class="avatar" style="background:#cba6f7;color:#1e1e2e">X</div><div style="flex:1"><div style="font-size:14px;font-weight:500">Xen</div><div style="font-size:12px;color:#6c7086">xen@xlrd.org · Active</div></div><button class="btn btn-ghost">Edit</button></div>
            <div class="profile-card"><div class="avatar" style="background:#89b4fa;color:#1e1e2e">Q</div><div style="flex:1"><div style="font-size:14px;font-weight:500">Qi</div><div style="font-size:12px;color:#6c7086">admin@xlrd.org</div></div><button class="btn btn-ghost">Edit</button></div>
            <div class="profile-card"><div class="avatar" style="background:#f38ba8;color:#1e1e2e">L</div><div style="flex:1"><div style="font-size:14px;font-weight:500">L7S Inc.</div><div style="font-size:12px;color:#6c7086">hero@l7sinc.com · Luckie Goggins</div></div><button class="btn btn-ghost">Edit</button></div>
          </div>
          <div class="card"><h3>Add Profile</h3><div style="display:flex;gap:10px;margin-top:4px"><input type="text" placeholder="Profile name"><button class="btn btn-primary">Create</button></div></div>
        </section>

        <section id="tabs">
          <h1>Tabs</h1>
          <div class="card">
            <h3>Auto-Sort &amp; Grouping <span style="font-size:9px;color:rgba(124,58,237,.8);background:rgba(124,58,237,.15);padding:2px 7px;border-radius:20px;margin-left:6px;vertical-align:middle">TabZen</span></h3>
            <div class="row"><div><label>Auto mode</label><small>Sort by domain on every navigation</small></div><label class="toggle"><input type="checkbox" id="autoSortToggle" onchange="setAutoSort(this.checked)"><span class="slider"></span></label></div>
            <div class="row"><div><label>Sort now</label><small>⌘⇧K anytime</small></div><button class="btn btn-primary" onclick="sortNow()" style="padding:6px 14px">Sort Tabs</button></div>
            <div class="row"><div><label>Group colors</label><small>Consistent color per domain across sessions</small></div><label class="toggle"><input type="checkbox" checked><span class="slider"></span></label></div>
          </div>
          <div class="card">
            <h3>Excluded Domains</h3>
            <div style="font-size:12px;color:rgba(255,255,255,.35);margin-bottom:10px">Tabs from these domains won't be moved during auto-sort.</div>
            <div id="excludedList" style="margin-bottom:10px"></div>
            <div style="display:flex;gap:8px">
              <input type="text" id="excludeInput" placeholder="notion.so" style="flex:1">
              <button class="btn btn-ghost" onclick="addExclude()">Add</button>
            </div>
          </div>
          <div class="card"><h3>Behavior</h3>
            <div class="row"><div><label>Open new tabs in background</label></div><label class="toggle"><input type="checkbox" id="s-bgtab" onchange="save('xen-bgtab',this.checked)"><span class="slider"></span></label></div>
            <div class="row"><div><label>Restore tabs on launch</label></div><label class="toggle"><input type="checkbox" id="s-restore" onchange="save('xen-restore',this.checked)" checked><span class="slider"></span></label></div>
          </div>
          <div class="card"><h3>Homepage</h3><div style="display:flex;gap:10px;margin-top:4px"><input type="text" id="s-homepage" value="https://xlrdtrech.com" style="flex:1"><button class="btn btn-primary" onclick="save('xen-homepage',document.getElementById('s-homepage').value)">Save</button></div></div>
        </section>

        <section id="bookmarks">
          <h1>Bookmarks</h1>
          <div class="card">
            <h3>Bulk Import &amp; Auto-Sort</h3>
            <div style="font-size:12.5px;color:rgba(255,255,255,.4);margin-bottom:10px">Paste any list of URLs — one per line, or mixed with titles. Xen extracts domains, auto-groups into folders, and dedupes.</div>
            <textarea id="bmkPaste" placeholder="https://example.com&#10;https://notion.so — My Workspace&#10;github.com/xlrdtech/xen&#10;..." style="width:100%;height:120px;background:rgba(0,0,0,.4);border:1px solid rgba(255,255,255,.1);border-radius:8px;color:rgba(255,255,255,.85);padding:10px 12px;font-size:13px;font-family:inherit;resize:vertical;outline:none"></textarea>
            <div style="display:flex;gap:8px;margin-top:10px">
              <button class="btn btn-primary" onclick="importBookmarks()">Import &amp; Sort</button>
              <button class="btn btn-ghost" onclick="document.getElementById('bmkPaste').value=''">Clear</button>
            </div>
          </div>
          <div class="card"><h3>Saved Bookmarks</h3><div id="bmkList" style="max-height:320px;overflow-y:auto"></div></div>
        </section>

        <section id="passwords">
          <h1>Passwords</h1>
          <div class="card">
            <h3>Bulk Import from Password Manager</h3>
            <div style="font-size:12.5px;color:rgba(255,255,255,.4);margin-bottom:10px">Paste exported CSV (1Password, Bitwarden, LastPass, Dashlane, Chrome) or plain <code>site · username · password</code> lines. Parsed locally — never leaves your device.</div>
            <textarea id="pwdPaste" placeholder="Title,URL,Username,Password&#10;GitHub,https://github.com,qi@xlrd.org,••••&#10;..." style="width:100%;height:130px;background:rgba(0,0,0,.4);border:1px solid rgba(255,255,255,.1);border-radius:8px;color:rgba(255,255,255,.85);padding:10px 12px;font-size:13px;font-family:'SF Mono',monospace;resize:vertical;outline:none"></textarea>
            <div style="display:flex;gap:8px;margin-top:10px">
              <button class="btn btn-primary" onclick="importPasswords()">Import</button>
              <button class="btn btn-ghost" onclick="clearPasswordPaste()">Clear</button>
            </div>
          </div>
          <div class="card" id="pwdSummaryCard" style="display:none">
            <h3>Imported — <span id="pwdCount">0</span> entries</h3>
            <div id="pwdList" style="max-height:360px;overflow-y:auto"></div>
          </div>
          <div class="card">
            <h3>Auto-fill</h3>
            <div class="row"><div><label>Fill credentials on page load</label><small>Matches stored site to current URL</small></div><label class="toggle"><input type="checkbox" id="autofillToggle" checked><span class="slider"></span></label></div>
            <div class="row"><div><label>Require confirmation before fill</label></div><label class="toggle"><input type="checkbox" id="confirmFill"><span class="slider"></span></label></div>
          </div>
        </section>

        <section id="history">
          <h1>History</h1>
          <div class="card"><h3>Browse History</h3><div style="color:#6c7086;font-size:14px;padding:16px 0;text-align:center">History stored per-session</div><div style="margin-top:12px"><button class="btn btn-danger" onclick="if(confirm('Clear all history?')){}">Clear History</button></div></div>
        </section>

        <section id="downloads">
          <h1>Downloads</h1>
          <div class="card"><h3>Save Location</h3><div style="display:flex;gap:10px;margin-top:4px"><input type="text" value="~/Downloads" style="flex:1"><button class="btn btn-ghost">Browse…</button></div></div>
          <div class="card"><h3>Recent Downloads</h3><div style="color:#6c7086;font-size:14px;padding:16px 0;text-align:center">No downloads this session</div></div>
        </section>

        <section id="extensions">
          <h1>Extensions</h1>
          <div class="card"><h3>Installed</h3>
            <div class="ext-row"><div class="ext-icon">🔍</div><div style="flex:1"><div style="font-size:14px;font-weight:500">Xen Bridge</div><div style="font-size:12px;color:#6c7086">Native ↔ JS messaging · Built-in</div></div><label class="toggle"><input type="checkbox" checked><span class="slider"></span></label></div>
            <div class="ext-row"><div class="ext-icon">📡</div><div style="flex:1"><div style="font-size:14px;font-weight:500">Raycast MCP</div><div style="font-size:12px;color:#6c7086">:3481 · Connected</div></div><label class="toggle"><input type="checkbox" checked><span class="slider"></span></label></div>
          </div>
          <div class="card"><h3>Add Extension</h3><div style="color:#6c7086;font-size:13px">Drop a .xen extension bundle here or enter a URL</div><div style="display:flex;gap:10px;margin-top:10px"><input type="text" placeholder="Extension URL" style="flex:1"><button class="btn btn-primary">Install</button></div></div>
        </section>

        <section id="moretools">
          <h1>More tools</h1>
          <div class="card"><h3>Developer</h3>
            <div class="row"><label>Automation API</label><code style="color:#a6e3a1;font-size:12px">http://127.0.0.1:9998</code></div>
            <div class="row"><label>Stream server</label><code style="color:#a6e3a1;font-size:12px">http://127.0.0.1:9999</code></div>
            <div class="row"><label>Clear website data</label><button class="btn btn-danger" style="padding:5px 12px">Clear All Data</button></div>
          </div>
        </section>

        <section id="help">
          <h1>Help</h1>
          <div class="card"><h3>XenBrowser</h3>
            <div class="row"><label>Version</label><span style="color:#6c7086;font-size:13px">1.0.0-xenv40</span></div>
            <div class="row"><label>Automation port</label><span style="color:#6c7086;font-size:13px">9998</span></div>
            <div class="row"><label>Keyboard shortcut</label><span style="color:#6c7086;font-size:13px">⌘, → Settings</span></div>
          </div>
        </section>

        <section id="settings">
          <h1>Settings</h1>
          <div class="card"><h3>Search Engine</h3>
            <div class="engine-grid" id="engineGrid"></div>
            <div class="row" style="margin-top:14px"><div><label>Custom search URL</label><small>Use %s as the query placeholder</small></div><input type="text" id="customUrl" placeholder="https://example.com/search?q=%s" style="width:220px"></div>
          </div>
          <div class="card"><h3>General</h3>
            <div class="row"><div><label>User agent</label><small>Sent to all websites</small></div><select id="s-ua" onchange="save('xen-useragent',this.value)"><option selected>Mac Desktop</option><option>Mobile</option><option>Custom</option></select></div>
            <div class="row"><div><label>Default zoom</label></div><select id="s-zoom" onchange="save('xen-zoom',this.value)"><option>75%</option><option selected>100%</option><option>125%</option><option>150%</option></select></div>
            <div class="row"><div><label>Always on top</label></div><label class="toggle"><input type="checkbox" id="s-ontop" onchange="save('xen-ontop',this.checked)"><span class="slider"></span></label></div>
          </div>
          <div class="card"><h3>Privacy</h3>
            <div class="row"><div><label>Block third-party cookies</label></div><label class="toggle"><input type="checkbox" id="s-3pcookie" onchange="save('xen-block3p',this.checked)" checked><span class="slider"></span></label></div>
            <div class="row"><div><label>Send Do Not Track</label></div><label class="toggle"><input type="checkbox" id="s-dnt" onchange="save('xen-dnt',this.checked)"><span class="slider"></span></label></div>
          </div>
        </section>

        </main>
        <script>
        const ENGINES=[
          {id:'perplexity',name:'Perplexity',url:'https://www.perplexity.ai/search?q=%s',favicon:'https://www.perplexity.ai/favicon.ico'},
          {id:'google',name:'Google',url:'https://www.google.com/search?q=%s',favicon:'https://www.google.com/favicon.ico'},
          {id:'brave',name:'Brave',url:'https://search.brave.com/search?q=%s',favicon:'https://cdn.search.brave.com/serp/v2/_app/immutable/assets/brave-search-icon.GVSzGvqt.svg'},
          {id:'ddg',name:'DuckDuckGo',url:'https://duckduckgo.com/?q=%s',favicon:'https://duckduckgo.com/favicon.ico'},
          {id:'bing',name:'Bing',url:'https://www.bing.com/search?q=%s',favicon:'https://www.bing.com/favicon.ico'},
          {id:'kagi',name:'Kagi',url:'https://kagi.com/search?q=%s',favicon:'https://kagi.com/favicon.ico'},
          {id:'phind',name:'Phind',url:'https://www.phind.com/search?q=%s',favicon:'https://www.phind.com/favicon.ico'},
          {id:'custom',name:'Custom',url:'',favicon:''}
        ];
        let activeEngine=localStorage.getItem('xen-engine')||'perplexity';

        function buildEngineGrid(){
          const grid=document.getElementById('engineGrid');
          grid.replaceChildren();
          ENGINES.forEach(e=>{
            const tile=document.createElement('div');
            tile.className='engine-tile'+(e.id===activeEngine?' active':'');
            tile.onclick=()=>pickEngine(e.id,tile);
            if(e.favicon){
              const img=document.createElement('img');
              img.className='elogo';img.src=e.favicon;
              img.onerror=()=>img.remove();
              tile.appendChild(img);
            }else{
              const d=document.createElement('div');
              d.className='elogo';d.style.cssText='background:rgba(255,255,255,.08);display:flex;align-items:center;justify-content:center;font-size:14px';
              d.textContent='🔍';tile.appendChild(d);
            }
            const lbl=document.createElement('span');lbl.className='ename';lbl.textContent=e.name;
            tile.appendChild(lbl);grid.appendChild(tile);
          });
        }

        function pickEngine(id,tile){
          activeEngine=id;
          localStorage.setItem('xen-engine',id);
          document.querySelectorAll('.engine-tile').forEach(t=>t.classList.remove('active'));
          tile.classList.add('active');
          const e=ENGINES.find(x=>x.id===id);
          if(e&&e.url) document.getElementById('customUrl').value=e.url;
          if(window.webkit&&window.webkit.messageHandlers.xen)
            window.webkit.messageHandlers.xen.postMessage({type:'setEngine',engineId:id,url:e?e.url:''});
        }

        // Restore all saved settings on load
        function restoreSettings(){
          const map = {
            'xen-favicons':  ['s-favicons','toggle'],
            'xen-fontsize':  ['s-fontsize','select'],
            'xen-bgtab':     ['s-bgtab','toggle'],
            'xen-restore':   ['s-restore','toggle'],
            'xen-homepage':  ['s-homepage','text'],
            'xen-useragent': ['s-ua','select'],
            'xen-zoom':      ['s-zoom','select'],
            'xen-ontop':     ['s-ontop','toggle'],
            'xen-block3p':   ['s-3pcookie','toggle'],
            'xen-dnt':       ['s-dnt','toggle'],
            'xen-autosort':  ['autoSortToggle','toggle'],
          };
          Object.entries(map).forEach(([key,[id,type]])=>{
            const val=localStorage.getItem(key); if(val===null) return;
            const el=document.getElementById(id); if(!el) return;
            if(type==='toggle') el.checked = val==='true';
            else el.value = val;
          });
        }
        restoreSettings();

        // Universal save — writes to both localStorage AND Swift UserDefaults
        function save(key, value){
          try { localStorage.setItem(key, typeof value==='object'?JSON.stringify(value):String(value)); } catch(e){}
          if(window.webkit&&window.webkit.messageHandlers.xen)
            window.webkit.messageHandlers.xen.postMessage({type:'saveSetting',key,value});
        }

        function show(id,el){
          document.querySelectorAll('section').forEach(s=>s.classList.remove('active'));
          document.querySelectorAll('nav a').forEach(a=>a.classList.remove('active'));
          document.getElementById(id).classList.add('active');
          el.classList.add('active');
          if(id==='settings') buildEngineGrid();
        }
        function setTheme(el,name){
          document.querySelectorAll('.theme-swatch').forEach(s=>s.classList.remove('active'));
          el.classList.add('active');
          save('xen-theme', name);
        }

        // ── TABZEN ─────────────────────────────────────────────────────────
        let autoSortToggle = document.getElementById('autoSortToggle');
        if(autoSortToggle) autoSortToggle.checked = localStorage.getItem('xen-autosort')==='true';

        function setAutoSort(on){
          localStorage.setItem('xen-autosort', on);
          if(window.webkit&&window.webkit.messageHandlers.xen)
            window.webkit.messageHandlers.xen.postMessage({type:'setAutoSort',value:on});
        }
        function sortNow(){
          if(window.webkit&&window.webkit.messageHandlers.xen)
            window.webkit.messageHandlers.xen.postMessage({type:'sortTabs'});
        }

        let excludedDomains = JSON.parse(localStorage.getItem('xen-excluded-domains')||'[]');
        function renderExcluded(){
          const list=document.getElementById('excludedList');
          if(!list) return; list.replaceChildren();
          excludedDomains.forEach(d=>{
            const row=document.createElement('div');
            row.style.cssText='display:flex;align-items:center;justify-content:space-between;padding:5px 0;border-bottom:1px solid rgba(255,255,255,.04);font-size:13px;color:rgba(255,255,255,.7)';
            const lbl=document.createElement('span'); lbl.textContent=d;
            const del=document.createElement('button'); del.textContent='✕'; del.className='btn btn-ghost';
            del.style.cssText='padding:2px 8px;font-size:11px';
            del.onclick=()=>removeExclude(d);
            row.appendChild(lbl); row.appendChild(del); list.appendChild(row);
          });
        }
        function addExclude(){
          const inp=document.getElementById('excludeInput');
          const d=inp.value.trim().toLowerCase().replace(/^https?:\\/\\//,'').replace(/\\/.*/,'');
          if(!d||excludedDomains.includes(d)) return;
          excludedDomains.push(d);
          localStorage.setItem('xen-excluded-domains',JSON.stringify(excludedDomains));
          inp.value='';
          if(window.webkit&&window.webkit.messageHandlers.xen)
            window.webkit.messageHandlers.xen.postMessage({type:'setExcluded',domains:excludedDomains});
          renderExcluded();
        }
        function removeExclude(d){
          excludedDomains=excludedDomains.filter(x=>x!==d);
          localStorage.setItem('xen-excluded-domains',JSON.stringify(excludedDomains));
          if(window.webkit&&window.webkit.messageHandlers.xen)
            window.webkit.messageHandlers.xen.postMessage({type:'setExcluded',domains:excludedDomains});
          renderExcluded();
        }
        renderExcluded();

        // ── BOOKMARKS ──────────────────────────────────────────────────────
        let bookmarks = JSON.parse(localStorage.getItem('xen-bookmarks')||'{}');

        function importBookmarks(){
          const raw = document.getElementById('bmkPaste').value;
          const lines = raw.split('\\n').map(l=>l.trim()).filter(Boolean);
          lines.forEach(line=>{
            let url='', title='';
            const m = line.match(/https?:\\/\\/[^\\s]+/);
            if(m){ url=m[0]; title=line.replace(url,'').replace(/[—\\-–]/,'').trim()||url; }
            else if(line.includes('.')){
              url = 'https://'+line.replace(/^[^a-zA-Z]+/,'').split(/\\s/)[0];
              title = line;
            }
            if(!url) return;
            try{
              const host = new URL(url).hostname.replace(/^www\\./,'');
              const folder = host.split('.').slice(-2,-1)[0]||host;
              if(!bookmarks[folder]) bookmarks[folder]=[];
              if(!bookmarks[folder].find(b=>b.url===url))
                bookmarks[folder].push({title:title||url, url});
            }catch(e){}
          });
          localStorage.setItem('xen-bookmarks', JSON.stringify(bookmarks));
          document.getElementById('bmkPaste').value='';
          renderBookmarks();
        }

        function renderBookmarks(){
          const list=document.getElementById('bmkList');
          list.replaceChildren();
          const folders=Object.keys(bookmarks).sort();
          if(!folders.length){
            const empty=document.createElement('div');
            empty.style.cssText='color:rgba(255,255,255,.3);font-size:14px;padding:16px 0;text-align:center';
            empty.textContent='No bookmarks yet';
            list.appendChild(empty); return;
          }
          folders.forEach(folder=>{
            const hdr=document.createElement('div');
            hdr.style.cssText='font-size:10px;font-weight:600;color:rgba(255,255,255,.3);text-transform:uppercase;letter-spacing:.12em;padding:10px 0 4px';
            hdr.textContent=folder; list.appendChild(hdr);
            (bookmarks[folder]||[]).forEach(bm=>{
              const row=document.createElement('div');
              row.style.cssText='display:flex;align-items:center;justify-content:space-between;padding:6px 0;border-bottom:1px solid rgba(255,255,255,.04)';
              const a=document.createElement('a');
              a.href=bm.url; a.textContent=bm.title;
              a.style.cssText='font-size:13px;color:rgba(255,255,255,.75);text-decoration:none;flex:1;overflow:hidden;text-overflow:ellipsis;white-space:nowrap';
              a.onclick=e=>{e.preventDefault();if(window.webkit&&window.webkit.messageHandlers.xen)window.webkit.messageHandlers.xen.postMessage({type:'navigate',url:bm.url});};
              const del=document.createElement('button');
              del.textContent='✕'; del.className='btn btn-ghost';
              del.style.cssText='padding:2px 8px;font-size:11px;margin-left:8px;flex-shrink:0';
              del.onclick=()=>{bookmarks[folder]=bookmarks[folder].filter(b=>b.url!==bm.url);if(!bookmarks[folder].length)delete bookmarks[folder];localStorage.setItem('xen-bookmarks',JSON.stringify(bookmarks));renderBookmarks();};
              row.appendChild(a); row.appendChild(del); list.appendChild(row);
            });
          });
        }
        renderBookmarks();

        // ── PASSWORDS ──────────────────────────────────────────────────────
        let passwords = JSON.parse(sessionStorage.getItem('xen-passwords')||'[]');

        function importPasswords(){
          const raw = document.getElementById('pwdPaste').value;
          const lines = raw.split('\\n').map(l=>l.trim()).filter(Boolean);
          const added=[];
          lines.forEach((line,i)=>{
            if(i===0 && line.toLowerCase().includes('title,url')) return; // CSV header
            // Try CSV (quoted or plain)
            const csv = line.match(/^"?([^",]*)"?,?"?([^",]*)"?,?"?([^",]*)"?,?"?([^"]*)"?$/);
            if(csv){
              const [,title,url,user,pass]=csv;
              if(url||title){ added.push({title:title||url,url:url||'',user,pass:pass||''}); return; }
            }
            // Bitwarden / pipe / tab separated
            const parts = line.split(/[|\\t]/).map(p=>p.trim());
            if(parts.length>=3){ added.push({title:parts[0],url:parts[1],user:parts[2],pass:parts[3]||''}); return; }
            // dot-separated fallback: site · user · pass
            const dot = line.split('·').map(p=>p.trim());
            if(dot.length>=2){ added.push({title:dot[0],url:'',user:dot[1],pass:dot[2]||''}); }
          });
          // Merge deduped by url+user
          added.forEach(entry=>{
            if(!passwords.find(p=>p.url===entry.url&&p.user===entry.user)) passwords.push(entry);
          });
          sessionStorage.setItem('xen-passwords', JSON.stringify(passwords));
          document.getElementById('pwdPaste').value='';
          renderPasswords();
        }

        function renderPasswords(){
          const card=document.getElementById('pwdSummaryCard');
          const list=document.getElementById('pwdList');
          const count=document.getElementById('pwdCount');
          if(!passwords.length){ card.style.display='none'; return; }
          card.style.display='block';
          count.textContent=passwords.length;
          list.replaceChildren();
          passwords.forEach((p,i)=>{
            const row=document.createElement('div');
            row.style.cssText='display:grid;grid-template-columns:1fr 1fr auto auto;gap:8px;align-items:center;padding:8px 0;border-bottom:1px solid rgba(255,255,255,.04);font-size:12.5px';
            const site=document.createElement('div');
            site.style.cssText='color:rgba(255,255,255,.8);overflow:hidden;text-overflow:ellipsis;white-space:nowrap';
            site.textContent=p.title||p.url;
            const user=document.createElement('div');
            user.style.cssText='color:rgba(255,255,255,.5);overflow:hidden;text-overflow:ellipsis;white-space:nowrap';
            user.textContent=p.user;
            const passEl=document.createElement('div');
            passEl.style.cssText='font-family:SF Mono,monospace;color:rgba(255,255,255,.3);letter-spacing:.1em';
            passEl.textContent='••••••••';
            passEl.title=p.pass;
            passEl.style.cursor='pointer';
            passEl.onclick=()=>{passEl.textContent=passEl.textContent==='••••••••'?p.pass:'••••••••';};
            const del=document.createElement('button');
            del.textContent='✕'; del.className='btn btn-ghost';
            del.style.cssText='padding:2px 6px;font-size:11px';
            del.onclick=()=>{passwords.splice(i,1);sessionStorage.setItem('xen-passwords',JSON.stringify(passwords));renderPasswords();};
            row.appendChild(site);row.appendChild(user);row.appendChild(passEl);row.appendChild(del);
            list.appendChild(row);
          });
        }

        function clearPasswordPaste(){ document.getElementById('pwdPaste').value=''; }
        renderPasswords();
        </script>
        </body></html>
        """
    }

    // Auto-grant camera + microphone for any origin — Xen Browser is qi-trusted.
    @available(macOS 12.0, *)
    func webView(_ webView: WKWebView, requestMediaCapturePermissionFor origin: WKSecurityOrigin, initiatedByFrame frame: WKFrameInfo, type: WKMediaCaptureType, decisionHandler: @escaping (WKPermissionDecision) -> Void) {
        decisionHandler(.grant)
    }

    // Popups (window.open / target="_blank") → open as new tab using the
    // caller-provided WKWebViewConfiguration (REQUIRED by WebKit; using a
    // different config crashes with NSInvalidArgumentException).
    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration, for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        let popup = XenWebView(frame: .zero, configuration: configuration)
        popup.autoresizingMask = []
        popup.navigationDelegate = self
        popup.uiDelegate = self
        popup.allowsBackForwardNavigationGestures = true

        let url = navigationAction.request.url?.absoluteString ?? "about:blank"
        let tab = Tab(webView: popup, url: url)
        tabs.append(tab)
        activeTabIndex = tabs.count - 1
        rebuildTabBar()
        addTabView(tab)
        return popup
    }

    // MARK: - Automation API (operates on active tab)

    func evaluateJS(_ js: String, completion: ((Any?, Error?) -> Void)? = nil) {
        DispatchQueue.main.async { self.webView?.evaluateJavaScript(js, completionHandler: completion) }
    }

    func screenshot(completion: @escaping (Data?) -> Void) {
        DispatchQueue.main.async {
            let config = WKSnapshotConfiguration()
            self.webView?.takeSnapshot(with: config) { image, _ in
                guard let img = image else { completion(nil); return }
                completion(img.tiffRepresentation)
            }
        }
    }

    func getCookies(for domain: String, completion: @escaping ([[String: String]]) -> Void) {
        Self.dataStore.httpCookieStore.getAllCookies { cookies in
            let filtered = cookies
                .filter { $0.domain.contains(domain) }
                .map { ["name": $0.name, "value": $0.value, "domain": $0.domain, "path": $0.path] }
            completion(filtered)
        }
    }

    func setCookie(name: String, value: String, domain: String, path: String = "/") {
        let props: [HTTPCookiePropertyKey: Any] = [.name: name, .value: value, .domain: domain, .path: path]
        if let cookie = HTTPCookie(properties: props) { Self.dataStore.httpCookieStore.setCookie(cookie) }
    }

    func extractDOM(selector: String, completion: @escaping (String) -> Void) {
        let js = """
        (function() {
          var el = document.querySelector(\(jsonString(selector)));
          return el ? el.outerHTML : null;
        })()
        """
        evaluateJS(js) { result, _ in completion(result as? String ?? "") }
    }

    func click(selector: String) {
        let js = """
        (function() {
          var el = document.querySelector(\(jsonString(selector)));
          if (el) { el.click(); return true; }
          return false;
        })()
        """
        evaluateJS(js)
    }

    func typeInto(selector: String, text: String) {
        let js = """
        (function() {
          var sel = \(jsonString(selector));
          var el = (sel.indexOf('focus') >= 0) ? (document.activeElement || document.body) : document.querySelector(sel);
          if (!el) return false;
          el.focus();
          var t = \(jsonString(text));
          if (el.isContentEditable) { document.execCommand('insertText', false, t); return true; }
          var inputSetter = Object.getOwnPropertyDescriptor(window.HTMLInputElement.prototype, 'value').set;
          var taSetter = Object.getOwnPropertyDescriptor(window.HTMLTextAreaElement.prototype, 'value').set;
          var setter = (el.tagName === 'TEXTAREA') ? taSetter : inputSetter;
          var newVal = (el.value || '') + t;
          if (setter) { setter.call(el, newVal); } else { el.value = newVal; }
          el.dispatchEvent(new Event('input', {bubbles:true}));
          el.dispatchEvent(new Event('change', {bubbles:true}));
          return true;
        })()
        """
        evaluateJS(js)
    }

    // MARK: - Tab automation API
    func tabsList() -> [[String: Any]] {
        return tabs.enumerated().map { (i, t) in
            ["index": i, "id": t.id, "title": t.title, "url": t.url, "active": i == activeTabIndex]
        }
    }

    private func jsonString(_ s: String) -> String {
        let escaped = s.replacingOccurrences(of: "\\", with: "\\\\")
                       .replacingOccurrences(of: "\"", with: "\\\"")
        return "\"\(escaped)\""
    }

    private var xenBridgeJS: String {
        """
        window.__xen = {
          version: '1.0',
          ready: true,
          notify: function(type, data) {
            window.webkit.messageHandlers.xen.postMessage({type: type, data: data});
          }
        };
        document.addEventListener('submit', function(e) {
          window.__xen.notify('form_submit', {action: e.target.action, id: e.target.id});
        }, true);
        var __xenLastURL = location.href;
        setInterval(function() {
          if (location.href !== __xenLastURL) {
            __xenLastURL = location.href;
            window.__xen.notify('navigation', {url: location.href});
          }
        }, 500);
        """
    }
}

class ScriptMessageHandler: NSObject, WKScriptMessageHandler {
    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        if let body = message.body as? [String: Any], let type = body["type"] as? String {
            if type == "setEngine", let url = body["url"] as? String {
                DispatchQueue.main.async {
                    if let vc = NSApp.mainWindow?.contentViewController as? BrowserViewController { vc.searchEngineURL = url }
                    UserDefaults.standard.set(url, forKey: "xen-search-engine-url")
                }
                return
            }
            if type == "navigate", let url = body["url"] as? String {
                DispatchQueue.main.async {
                    if let vc = NSApp.mainWindow?.contentViewController as? BrowserViewController { vc.navigate(to: url) }
                }
                return
            }
            if type == "saveSetting", let key = body["key"] as? String {
                let val = body["value"]
                DispatchQueue.main.async {
                    if let b = val as? Bool   { UserDefaults.standard.set(b, forKey: key) }
                    else if let s = val as? String { UserDefaults.standard.set(s, forKey: key) }
                    else if let n = val as? Double { UserDefaults.standard.set(n, forKey: key) }
                    else if let a = val as? [Any]  { UserDefaults.standard.set(a, forKey: key) }

                    // Apply real effects immediately
                    if let vc = NSApp.mainWindow?.contentViewController as? BrowserViewController {
                        if key == "xen-homepage", let s = val as? String, !s.isEmpty {
                            vc.homepageURL = s
                        }
                        if key == "xen-zoom", let s = val as? String {
                            let pct = Double(s.replacingOccurrences(of: "%", with: "")) ?? 100.0
                            vc.defaultZoom = pct / 100.0
                            vc.webView?.evaluateJavaScript("document.body.style.zoom=\(vc.defaultZoom)") { _, _ in }
                        }
                        if key == "xen-ontop", let b = val as? Bool {
                            NSApp.mainWindow?.level = b ? .floating : .normal
                        }
                    }
                }
                return
            }
            if type == "sortTabs" {
                DispatchQueue.main.async {
                    (NSApp.mainWindow?.contentViewController as? BrowserViewController)?.sortTabsByDomain()
                }
                return
            }
            if type == "setAutoSort", let val = body["value"] as? Bool {
                DispatchQueue.main.async {
                    if let vc = NSApp.mainWindow?.contentViewController as? BrowserViewController {
                        vc.autoSortEnabled = val
                        UserDefaults.standard.set(val, forKey: "xen-autosort")
                    }
                }
                return
            }
            if type == "setExcluded", let domains = body["domains"] as? [String] {
                DispatchQueue.main.async {
                    if let vc = NSApp.mainWindow?.contentViewController as? BrowserViewController {
                        vc.excludedDomains = Set(domains)
                        UserDefaults.standard.set(domains, forKey: "xen-excluded-domains")
                    }
                }
                return
            }
        }
        NotificationCenter.default.post(name: .xenPageEvent, object: message.body)
    }
}

extension Notification.Name {
    static let xenPageEvent = Notification.Name("xenPageEvent")
}
