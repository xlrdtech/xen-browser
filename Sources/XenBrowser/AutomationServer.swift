import Foundation
import Network

// HTTP automation server on port 9998
// Xen sends: POST /cmd  body: {"action":"navigate","url":"https://..."}
// Returns JSON response for every command

class AutomationServer {
    weak var browser: BrowserViewController?
    private var listener: NWListener?

    init(browser: BrowserViewController) {
        self.browser = browser
    }

    func start(port: UInt16) {
        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        guard let p = NWEndpoint.Port(rawValue: port) else { return }
        listener = try? NWListener(using: params, on: p)
        listener?.newConnectionHandler = { [weak self] conn in
            self?.handle(conn)
        }
        listener?.start(queue: .global())
        print("[XenBrowser] Automation server listening on port \(port)")
    }

    private func handle(_ conn: NWConnection) {
        conn.start(queue: .global())
        readHTTP(conn)
    }

    private func readHTTP(_ conn: NWConnection) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, error in
            guard let self, let data, !data.isEmpty else { return }
            let raw = String(data: data, encoding: .utf8) ?? ""

            // Parse HTTP body
            guard let bodyStart = raw.range(of: "\r\n\r\n") else { return }
            let body = String(raw[bodyStart.upperBound...])

            guard
                let bodyData = body.data(using: .utf8),
                let cmd = try? JSONSerialization.jsonObject(with: bodyData) as? [String: Any],
                let action = cmd["action"] as? String
            else {
                self.respond(conn, status: 400, body: #"{"error":"invalid json"}"#)
                return
            }

            self.dispatch(action: action, cmd: cmd, conn: conn)
        }
    }

    private func dispatch(action: String, cmd: [String: Any], conn: NWConnection) {
        guard let browser else { respond(conn, status: 503, body: #"{"error":"no browser"}"#); return }

        switch action {

        case "navigate":
            let url = cmd["url"] as? String ?? "about:blank"
            browser.navigate(to: url)
            respond(conn, status: 200, body: #"{"ok":true,"action":"navigate"}"#)

        case "eval", "inject_js":
            let js = cmd["js"] as? String ?? ""
            browser.evaluateJS(js) { result, err in
                if let err { self.respond(conn, status: 200, body: #"{"ok":false,"error":"\#(err.localizedDescription)"}"#); return }
                let val = result.map { "\($0)" } ?? "null"
                self.respond(conn, status: 200, body: #"{"ok":true,"result":\#(safeJSON(val))}"#)
            }

        case "click":
            let sel = cmd["selector"] as? String ?? ""
            browser.click(selector: sel)
            respond(conn, status: 200, body: #"{"ok":true,"action":"click"}"#)

        case "type":
            let sel = cmd["selector"] as? String ?? ""
            let text = cmd["text"] as? String ?? ""
            browser.typeInto(selector: sel, text: text)
            respond(conn, status: 200, body: #"{"ok":true,"action":"type"}"#)

        case "extract":
            let sel = cmd["selector"] as? String ?? "body"
            browser.extractDOM(selector: sel) { html in
                self.respond(conn, status: 200, body: #"{"ok":true,"html":\#(safeJSON(html))}"#)
            }

        case "screenshot":
            browser.screenshot { data in
                let b64 = data?.base64EncodedString() ?? ""
                self.respond(conn, status: 200, body: #"{"ok":true,"image":"\#(b64)"}"#)
            }

        case "cookies_get":
            let domain = cmd["domain"] as? String ?? ""
            browser.getCookies(for: domain) { cookies in
                let json = (try? JSONSerialization.data(withJSONObject: cookies)).flatMap { String(data: $0, encoding: .utf8) } ?? "[]"
                self.respond(conn, status: 200, body: #"{"ok":true,"cookies":\#(json)}"#)
            }

        case "cookie_set":
            let name = cmd["name"] as? String ?? ""
            let value = cmd["value"] as? String ?? ""
            let domain = cmd["domain"] as? String ?? ""
            browser.setCookie(name: name, value: value, domain: domain)
            respond(conn, status: 200, body: #"{"ok":true,"action":"cookie_set"}"#)

        case "url":
            DispatchQueue.main.async {
                let url = browser.webView.url?.absoluteString ?? ""
                self.respond(conn, status: 200, body: #"{"ok":true,"url":\#(safeJSON(url))}"#)
            }

        case "back":
            DispatchQueue.main.async { browser.webView.goBack() }
            respond(conn, status: 200, body: #"{"ok":true}"#)

        case "forward":
            DispatchQueue.main.async { browser.webView.goForward() }
            respond(conn, status: 200, body: #"{"ok":true}"#)

        case "reload":
            DispatchQueue.main.async { browser.webView.reload() }
            respond(conn, status: 200, body: #"{"ok":true}"#)

        case "status":
            DispatchQueue.main.async {
                let url = browser.webView.url?.absoluteString ?? ""
                let title = browser.webView.title ?? ""
                self.respond(conn, status: 200, body: #"{"ok":true,"url":\#(safeJSON(url)),"title":\#(safeJSON(title))}"#)
            }

        case "tabs_list":
            DispatchQueue.main.async {
                let list = browser.tabsList()
                let json = (try? JSONSerialization.data(withJSONObject: list)).flatMap { String(data: $0, encoding: .utf8) } ?? "[]"
                self.respond(conn, status: 200, body: #"{"ok":true,"tabs":\#(json),"active":\#(browser.activeTabIndex)}"#)
            }

        case "tab_new":
            let url = cmd["url"] as? String ?? "https://google.com"
            DispatchQueue.main.async {
                let tab = browser.createTab(url: url, activate: true)
                browser.addTabView(tab)
                browser.navigate(to: url)
                self.respond(conn, status: 200, body: #"{"ok":true,"index":\#(browser.tabs.count - 1),"id":\#(safeJSON(tab.id))}"#)
            }

        case "tab_close":
            let idx = cmd["index"] as? Int ?? browser.activeTabIndex
            DispatchQueue.main.async {
                browser.closeTab(idx)
                self.respond(conn, status: 200, body: #"{"ok":true,"active":\#(browser.activeTabIndex)}"#)
            }

        case "tab_switch":
            let idx = cmd["index"] as? Int ?? 0
            DispatchQueue.main.async {
                browser.switchToTab(idx)
                self.respond(conn, status: 200, body: #"{"ok":true,"active":\#(browser.activeTabIndex)}"#)
            }

        case "user_agent", "desktop_mode":
            let isDesktop = (cmd["enabled"] as? Bool) ?? (action == "desktop_mode" ? true : false)
            let ua = cmd["ua"] as? String ?? (isDesktop
                ? "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Safari/605.1.15"
                : "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Mobile/15E148 Safari/604.1")
            DispatchQueue.main.async {
                browser.webView.customUserAgent = ua
                browser.webView.reload()
            }
            respond(conn, status: 200, body: #"{"ok":true,"desktop":\#(isDesktop)}"#)

        default:
            respond(conn, status: 400, body: #"{"error":"unknown action: \#(action)"}"#)
        }
    }

    private func respond(_ conn: NWConnection, status: Int, body: String) {
        let bodyData = body.data(using: .utf8) ?? Data()
        let header = "HTTP/1.1 \(status) OK\r\nContent-Type: application/json\r\nContent-Length: \(bodyData.count)\r\nAccess-Control-Allow-Origin: *\r\nConnection: close\r\n\r\n"
        var response = header.data(using: .utf8)!
        response.append(bodyData)
        conn.send(content: response, completion: .contentProcessed { _ in conn.cancel() })
    }
}

private func safeJSON(_ s: String) -> String {
    let escaped = s
        .replacingOccurrences(of: "\\", with: "\\\\")
        .replacingOccurrences(of: "\"", with: "\\\"")
        .replacingOccurrences(of: "\n", with: "\\n")
        .replacingOccurrences(of: "\r", with: "\\r")
    return "\"\(escaped)\""
}
