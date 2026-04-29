import Foundation
import Network
import AppKit

// WebSocket server on port 9999
// Streams JPEG frames to web.xlrd.org frontend
// Also accepts commands from browser UI (click, type, navigate)

class StreamServer {
    weak var browser: BrowserViewController?
    private var listener: NWListener?
    private var sseClients: [NWConnection] = []  // /state SSE (tab JSON)
    private var wsClients: [NWConnection] = []   // WebSocket (binary JPEG)
    private var streamTimer: Timer?
    // Uncapped URLSession for proxy — no connection limit
    private static let proxySession: URLSession = {
        let cfg = URLSessionConfiguration.default
        cfg.httpMaximumConnectionsPerHost = 1000
        cfg.timeoutIntervalForRequest = 15
        return URLSession(configuration: cfg)
    }()
    private let clientsLock = NSLock()

    init(browser: BrowserViewController) {
        self.browser = browser
    }

    func start(port: UInt16) {
        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        guard let p = NWEndpoint.Port(rawValue: port) else { return }
        listener = try? NWListener(using: params, on: p)
        listener?.newConnectionHandler = { [weak self] conn in
            self?.acceptWebSocket(conn)
        }
        listener?.start(queue: .global(qos: .userInteractive))

        // Stream frames at ~10fps
        DispatchQueue.main.async {
            self.streamTimer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
                self?.broadcastFrame()
            }
        }
        print("[XenBrowser] Stream server on port \(port)")
    }

    // MJPEG clients (persistent connections for /stream)
    private var mjpegClients: [NWConnection] = []

    private func acceptWebSocket(_ conn: NWConnection) {
        conn.start(queue: .global(qos: .userInteractive))
        readHTTPRequest(conn)
    }

    private func readHTTPRequest(_ conn: NWConnection) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 16384) { [weak self] data, _, _, error in
            guard let self, let data, error == nil else { conn.cancel(); return }
            let req = String(data: data, encoding: .utf8) ?? ""
            let reqLower = req.lowercased()

            // WebSocket upgrade (works for direct ws:// access)
            if reqLower.contains("upgrade: websocket"),
               let keyRange = req.range(of: "Sec-WebSocket-Key: ", options: .caseInsensitive),
               let keyEnd = req[keyRange.upperBound...].range(of: "\r\n") {
                let key = String(req[keyRange.upperBound..<keyEnd.lowerBound])
                let accept = webSocketAccept(key: key)
                let response = "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: \(accept)\r\n\r\n"
                conn.send(content: response.data(using: .utf8)!, completion: .contentProcessed { _ in })
                self.clientsLock.lock()
                self.wsClients.append(conn)
                self.clientsLock.unlock()
                self.readWebSocketFrames(conn)
                return
            }

            // Parse HTTP method + path
            let firstLine = req.components(separatedBy: "\r\n").first ?? ""
            let parts = firstLine.components(separatedBy: " ")
            let method = parts.count > 0 ? parts[0] : "GET"
            let rawPath = parts.count > 1 ? parts[1] : "/"
            let pathParts = rawPath.split(separator: "?", maxSplits: 1)
            let path = String(pathParts[0])
            let query = pathParts.count > 1 ? String(pathParts[1]) : ""

            switch path {
            case "/stream":
                // MJPEG stream — keep connection open, push frames
                let header = "HTTP/1.1 200 OK\r\nContent-Type: multipart/x-mixed-replace; boundary=xenframe\r\nCache-Control: no-cache\r\nConnection: keep-alive\r\nAccess-Control-Allow-Origin: *\r\n\r\n"
                conn.send(content: header.data(using: .utf8)!, completion: .contentProcessed { _ in })
                self.clientsLock.lock()
                self.mjpegClients.append(conn)
                self.clientsLock.unlock()
                // Connection stays open; frames pushed by broadcastFrame()

            case "/state":
                // SSE — push tab state updates
                let header = "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nCache-Control: no-cache\r\nConnection: keep-alive\r\nAccess-Control-Allow-Origin: *\r\n\r\n"
                conn.send(content: header.data(using: .utf8)!, completion: .contentProcessed { _ in })
                self.clientsLock.lock()
                self.sseClients.append(conn)
                self.clientsLock.unlock()
                // Push current state immediately so new client doesn't wait for next change
                DispatchQueue.main.async { [weak self] in
                    guard let self, let browser = self.browser else { return }
                    let tabs = browser.tabs.map { ["title": $0.title, "url": $0.url] }
                    if let stateData = try? JSONSerialization.data(withJSONObject: ["type": "state", "tabs": tabs, "active": browser.activeTabIndex]),
                       let stateStr = String(data: stateData, encoding: .utf8) {
                        let sseData = "data: \(stateStr)\n\n".data(using: .utf8)!
                        conn.send(content: sseData, completion: .contentProcessed { _ in })
                    }
                }

            case "/frame":
                // Single JPEG snapshot — Safari-compatible polled mode
                DispatchQueue.main.async { [weak self] in
                    guard let self, let browser = self.browser else {
                        let resp = "HTTP/1.1 503 Service Unavailable\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
                        conn.send(content: resp.data(using: .utf8)!, completion: .contentProcessed { _ in conn.cancel() })
                        return
                    }
                    browser.screenshot { tiff in
                        if let tiff,
                           let rep = NSBitmapImageRep(data: tiff),
                           let jpeg = rep.representation(using: .jpeg, properties: [.compressionFactor: 0.75]) {
                            var resp = Data()
                            let hdr = "HTTP/1.1 200 OK\r\nContent-Type: image/jpeg\r\nContent-Length: \(jpeg.count)\r\nCache-Control: no-store\r\nAccess-Control-Allow-Origin: *\r\nConnection: close\r\n\r\n"
                            resp.append(hdr.data(using: .utf8)!)
                            resp.append(jpeg)
                            conn.send(content: resp, completion: .contentProcessed { _ in conn.cancel() })
                        } else {
                            let resp = "HTTP/1.1 503 Service Unavailable\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
                            conn.send(content: resp.data(using: .utf8)!, completion: .contentProcessed { _ in conn.cancel() })
                        }
                    }
                }

            case "/cmd":
                // HTTP POST command
                if method == "OPTIONS" {
                    let resp = "HTTP/1.1 204 No Content\r\nAccess-Control-Allow-Origin: *\r\nAccess-Control-Allow-Methods: POST\r\nAccess-Control-Allow-Headers: Content-Type\r\n\r\n"
                    conn.send(content: resp.data(using: .utf8)!, completion: .contentProcessed { _ in conn.cancel() })
                    return
                }
                // Extract JSON body (after \r\n\r\n)
                if let bodyRange = req.range(of: "\r\n\r\n") {
                    let body = String(req[bodyRange.upperBound...])
                    self.handleClientCommand(body)
                }
                let resp = "HTTP/1.1 200 OK\r\nAccess-Control-Allow-Origin: *\r\nContent-Length: 2\r\nConnection: close\r\n\r\nok"
                conn.send(content: resp.data(using: .utf8)!, completion: .contentProcessed { _ in conn.cancel() })

            case "/proxy":
                // Server-side proxy — strips X-Frame-Options so any site loads in the mobile iframe
                let blocked = ["x-frame-options","content-security-policy","cross-origin-opener-policy","cross-origin-embedder-policy"]
                guard let encodedURL = query.components(separatedBy: "url=").last,
                      let decoded = encodedURL.removingPercentEncoding,
                      let targetURL = URL(string: decoded) else {
                    let r = "HTTP/1.1 400 Bad Request\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
                    conn.send(content: r.data(using: .utf8)!, completion: .contentProcessed { _ in conn.cancel() })
                    break
                }
                var req2 = URLRequest(url: targetURL, timeoutInterval: 15)
                req2.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15", forHTTPHeaderField: "User-Agent")
                StreamServer.proxySession.dataTask(with: req2) { data, resp2, _ in
                    guard let data, let http = resp2 as? HTTPURLResponse else {
                        let r = "HTTP/1.1 502 Bad Gateway\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
                        conn.send(content: r.data(using: .utf8)!, completion: .contentProcessed { _ in conn.cancel() })
                        return
                    }
                    let ct = http.value(forHTTPHeaderField: "Content-Type") ?? "text/html"
                    var hdrs = "HTTP/1.1 \(http.statusCode) OK\r\nContent-Type: \(ct)\r\nContent-Length: \(data.count)\r\nAccess-Control-Allow-Origin: *\r\nConnection: close\r\n\r\n"
                    var out = hdrs.data(using: .utf8)!
                    out.append(data)
                    conn.send(content: out, completion: .contentProcessed { _ in conn.cancel() })
                }.resume()

            default:
                // Serve mobile frontend HTML for all other GET paths
                let html = StreamServer.mobileFrontendHTML()
                let body = html.data(using: .utf8)!
                let header = "HTTP/1.1 200 OK\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: \(body.count)\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n"
                var resp = header.data(using: .utf8)!
                resp.append(body)
                conn.send(content: resp, completion: .contentProcessed { _ in conn.cancel() })
            }
        }
    }

    private func readWebSocketFrames(_ conn: NWConnection) {
        conn.receive(minimumIncompleteLength: 2, maximumLength: 65536) { [weak self] data, _, isComplete, error in
            guard let self, let data, error == nil else {
                self?.removeClient(conn)
                return
            }
            if let cmd = parseWebSocketFrame(data) {
                self.handleClientCommand(cmd)
            }
            self.readWebSocketFrames(conn)
        }
    }

    private func handleClientCommand(_ json: String) {
        guard
            let data = json.data(using: .utf8),
            let cmd = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let action = cmd["action"] as? String,
            let browser
        else { return }

        switch action {
        case "navigate":
            browser.navigate(to: cmd["url"] as? String ?? "")
        case "click_xy":
            let x = cmd["x"] as? CGFloat ?? 0
            let y = cmd["y"] as? CGFloat ?? 0
            clickAt(x: x, y: y, in: browser)
        case "type":
            browser.typeInto(selector: cmd["selector"] as? String ?? "input:focus", text: cmd["text"] as? String ?? "")
        case "eval":
            browser.evaluateJS(cmd["js"] as? String ?? "")
        case "back":
            DispatchQueue.main.async { browser.webView.goBack() }
        case "forward":
            DispatchQueue.main.async { browser.webView.goForward() }
        case "new_tab":
            DispatchQueue.main.async { browser.newTabClicked() }
        case "close_tab":
            DispatchQueue.main.async { browser.closeTab(browser.activeTabIndex) }
        case "switch_tab":
            if let idx = cmd["index"] as? Int {
                DispatchQueue.main.async { browser.switchToTab(idx) }
            }
        case "scroll":
            let x = cmd["x"] as? CGFloat ?? 0.5
            let y = cmd["y"] as? CGFloat ?? 0.5
            let dx = cmd["dx"] as? CGFloat ?? 0
            let dy = cmd["dy"] as? CGFloat ?? 0
            DispatchQueue.main.async {
                let bounds = browser.webView.bounds
                let js = """
                (function(){
                  var el=document.elementFromPoint(\(x)*\(bounds.width),\(y)*\(bounds.height));
                  var t=el;
                  while(t&&t!==document.body){
                    var s=getComputedStyle(t);
                    var oy=s.overflowY;
                    if((oy==='auto'||oy==='scroll')&&t.scrollHeight>t.clientHeight){t.scrollBy(\(dx),\(dy));return;}
                    t=t.parentElement;
                  }
                  window.scrollBy(\(dx),\(dy));
                })()
                """
                browser.webView.evaluateJavaScript(js)
            }
        case "double_click":
            let x = cmd["x"] as? CGFloat ?? 0
            let y = cmd["y"] as? CGFloat ?? 0
            DispatchQueue.main.async {
                let bounds = browser.webView.bounds
                let js = """
                (function(){
                  var el=document.elementFromPoint(\(x)*\(bounds.width),\(y)*\(bounds.height));
                  if(el){el.dispatchEvent(new MouseEvent('dblclick',{bubbles:true,clientX:\(x)*\(bounds.width),clientY:\(y)*\(bounds.height)}));}
                })()
                """
                browser.webView.evaluateJavaScript(js)
            }
        case "right_click":
            let x = cmd["x"] as? CGFloat ?? 0
            let y = cmd["y"] as? CGFloat ?? 0
            DispatchQueue.main.async {
                let bounds = browser.webView.bounds
                let js = """
                (function(){
                  var el=document.elementFromPoint(\(x)*\(bounds.width),\(y)*\(bounds.height));
                  if(el){el.dispatchEvent(new MouseEvent('contextmenu',{bubbles:true,clientX:\(x)*\(bounds.width),clientY:\(y)*\(bounds.height)}));}
                })()
                """
                browser.webView.evaluateJavaScript(js)
            }
        case "zoom":
            if let scale = cmd["scale"] as? Double {
                DispatchQueue.main.async {
                    let clamped = min(max(scale, 0.25), 5.0)
                    browser.webView.evaluateJavaScript("document.body.style.zoom=\(clamped)")
                }
            }
        case "key":
            if let k = cmd["key"] as? String {
                DispatchQueue.main.async {
                    let js = """
                    (function(){
                      var el=document.activeElement||document.body;
                      el.dispatchEvent(new KeyboardEvent('keydown',{key:'\(k)',bubbles:true}));
                      el.dispatchEvent(new KeyboardEvent('keyup',{key:'\(k)',bubbles:true}));
                    })()
                    """
                    browser.webView.evaluateJavaScript(js)
                }
            }
        case "desktop_mode":
            let enabled = cmd["enabled"] as? Bool ?? true
            DispatchQueue.main.async {
                if enabled {
                    browser.webView.customUserAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Safari/605.1.15"
                } else {
                    browser.webView.customUserAgent = "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Mobile/15E148 Safari/604.1"
                }
                browser.webView.reload()
            }
        default: break
        }
    }

    private func clickAt(x: CGFloat, y: CGFloat, in browser: BrowserViewController) {
        DispatchQueue.main.async {
            let bounds = browser.webView.bounds
            let px = x * bounds.width
            let py = y * bounds.height
            let js = """
            (function() {
              var x = \(px), y = \(py);
              var el = document.elementFromPoint(x, y);
              if (!el) return;
              var opts = {bubbles:true,cancelable:true,clientX:x,clientY:y,view:window};
              el.dispatchEvent(new MouseEvent('mouseover', opts));
              el.dispatchEvent(new MouseEvent('mousedown', opts));
              el.dispatchEvent(new MouseEvent('mouseup', opts));
              el.dispatchEvent(new MouseEvent('click', opts));
              var isText = el.tagName === 'INPUT' || el.tagName === 'TEXTAREA' || el.contentEditable === 'true';
              if (isText) { el.focus(); }
              return isText ? 'input' : 'none';
            })()
            """
            browser.webView.evaluateJavaScript(js) { result, _ in
                let isInput = (result as? String) == "input"
                let evt = isInput ? "focus_input" : "blur_input"
                if let evtData = try? JSONSerialization.data(withJSONObject: ["type": evt]),
                   let evtStr = String(data: evtData, encoding: .utf8) {
                    let sseData = "data: \(evtStr)\n\n".data(using: .utf8)!
                    self.clientsLock.lock()
                    let sses = self.sseClients
                    self.clientsLock.unlock()
                    for conn in sses { conn.send(content: sseData, completion: .contentProcessed { _ in }) }
                }
            }
        }
    }

    private var lastTabCount = -1
    private var lastActiveTab = -1

    private func broadcastFrame() {
        guard let browser else { return }

        // Push tab state via SSE (clients list) and WebSocket when it changes
        let tabCount = browser.tabs.count
        let activeIdx = browser.activeTabIndex
        if tabCount != lastTabCount || activeIdx != lastActiveTab {
            lastTabCount = tabCount
            lastActiveTab = activeIdx
            let tabs = browser.tabs.map { ["title": $0.title, "url": $0.url] }
            if let stateData = try? JSONSerialization.data(withJSONObject: ["type": "state", "tabs": tabs, "active": activeIdx]),
               let stateStr = String(data: stateData, encoding: .utf8) {
                // SSE format
                let sseData = "data: \(stateStr)\n\n".data(using: .utf8)!
                // WebSocket text frame
                let wsFrame = encodeWebSocketTextFrame(stateStr)
                clientsLock.lock()
                let sses = sseClients
                let wss = wsClients
                clientsLock.unlock()
                for conn in sses {
                    conn.send(content: sseData, completion: .contentProcessed { _ in })
                }
                for conn in wss {
                    conn.send(content: wsFrame, completion: .contentProcessed { _ in })
                }
            }
        }

        let hasMjpeg: Bool = { self.clientsLock.lock(); let r = !self.mjpegClients.isEmpty; self.clientsLock.unlock(); return r }()
        let hasWs: Bool = { self.clientsLock.lock(); let r = !self.wsClients.isEmpty; self.clientsLock.unlock(); return r }()
        guard hasMjpeg || hasWs else { return }

        browser.screenshot { [weak self] tiff in
            guard let self, let tiff else { return }
            guard let rep = NSBitmapImageRep(data: tiff),
                  let jpeg = rep.representation(using: .jpeg, properties: [.compressionFactor: 0.7])
            else { return }

            // MJPEG push
            self.clientsLock.lock()
            let mjpegs = self.mjpegClients
            self.clientsLock.unlock()
            if !mjpegs.isEmpty {
                var boundary = Data()
                boundary.append("--xenframe\r\nContent-Type: image/jpeg\r\nContent-Length: \(jpeg.count)\r\n\r\n".data(using: .utf8)!)
                boundary.append(jpeg)
                boundary.append("\r\n".data(using: .utf8)!)
                for conn in mjpegs {
                    conn.send(content: boundary, completion: .contentProcessed { [weak self] err in
                        if err != nil { self?.removeMjpegClient(conn) }
                    })
                }
            }

            // WebSocket binary push
            self.clientsLock.lock()
            let wss = self.wsClients
            self.clientsLock.unlock()
            if !wss.isEmpty {
                let frame = encodeWebSocketFrame(jpeg)
                for conn in wss {
                    conn.send(content: frame, completion: .contentProcessed { _ in })
                }
            }
        }
    }

    private func removeClient(_ conn: NWConnection) {
        clientsLock.lock()
        wsClients.removeAll { $0 === conn }
        sseClients.removeAll { $0 === conn }
        clientsLock.unlock()
    }

    private func removeMjpegClient(_ conn: NWConnection) {
        clientsLock.lock()
        mjpegClients.removeAll { $0 === conn }
        clientsLock.unlock()
    }
}

// MARK: - WebSocket frame codec

private func webSocketAccept(key: String) -> String {
    let magic = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"
    let combined = key + magic
    var digest = [UInt8](repeating: 0, count: 20)
    combined.withCString { ptr in
        _ = CC_SHA1(ptr, CC_LONG(strlen(ptr)), &digest)
    }
    return Data(digest).base64EncodedString()
}

private func encodeWebSocketTextFrame(_ text: String) -> Data {
    let payload = text.data(using: .utf8)!
    var frame = Data()
    frame.append(0x81) // text frame, FIN
    let len = payload.count
    if len < 126 { frame.append(UInt8(len)) }
    else if len < 65536 { frame.append(126); frame.append(UInt8((len >> 8) & 0xFF)); frame.append(UInt8(len & 0xFF)) }
    frame.append(contentsOf: payload)
    return frame
}

private func encodeWebSocketFrame(_ data: Data) -> Data {
    var frame = Data()
    frame.append(0x82) // binary frame, FIN
    let len = data.count
    if len < 126 {
        frame.append(UInt8(len))
    } else if len < 65536 {
        frame.append(126)
        frame.append(UInt8((len >> 8) & 0xFF))
        frame.append(UInt8(len & 0xFF))
    } else {
        frame.append(127)
        for i in stride(from: 56, through: 0, by: -8) {
            frame.append(UInt8((len >> i) & 0xFF))
        }
    }
    frame.append(contentsOf: data)
    return frame
}

private func parseWebSocketFrame(_ data: Data) -> String? {
    guard data.count >= 2 else { return nil }
    let b1 = data[1]
    let masked = (b1 & 0x80) != 0
    var payloadLen = Int(b1 & 0x7F)
    var offset = 2
    if payloadLen == 126 { payloadLen = Int(data[2]) << 8 | Int(data[3]); offset = 4 }
    else if payloadLen == 127 { return nil } // too large
    let maskOffset = offset
    offset += masked ? 4 : 0
    guard data.count >= offset + payloadLen else { return nil }
    var payload = data.subdata(in: offset..<(offset + payloadLen))
    if masked {
        let mask = [data[maskOffset], data[maskOffset+1], data[maskOffset+2], data[maskOffset+3]]
        for i in 0..<payload.count { payload[i] ^= mask[i % 4] }
    }
    return String(data: payload, encoding: .utf8)
}

extension StreamServer {
    static func mobileFrontendHTML() -> String {
        return xenMobileHTML
    }
}

// swiftlint:disable all
// swiftlint:disable all
private let xenMobileHTML = """
<!DOCTYPE html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1,maximum-scale=1,user-scalable=no,viewport-fit=cover">
<meta name="apple-mobile-web-app-capable" content="yes">
<meta name="apple-mobile-web-app-status-bar-style" content="black-translucent">
<title>Xen | L7S</title>
<style>
*{box-sizing:border-box;margin:0;padding:0;-webkit-tap-highlight-color:transparent}
body{background:#111;overflow:hidden;height:100dvh;font-family:-apple-system,sans-serif}
/* Viewport — full screen, pill floats above */
#vp{position:fixed;inset:0;touch-action:none;overflow:hidden;background:#000}
#stream{display:block;width:100%;height:100%;pointer-events:none;object-fit:contain}
#dbg{position:fixed;top:6px;right:6px;background:rgba(0,0,0,.6);color:#0f0;font-size:10px;padding:2px 6px;border-radius:4px;z-index:99;font-family:monospace}
/* Top chrome removed — pill is the unified URL+type bar */
#chrome{display:none}
.cbtn{display:none}
#urlwrap{display:none}
#urlbar{display:none}
#urlgo{display:none}
/* UNIFIED PILL — bottom-center liquid glass. Doubles as URL bar AND type relay.
 * - Default mode: address/search (Enter navigates streamed page)
 * - When site has a focused text field: type-relay (each keystroke streams to that field)
 * - Pill value clears after each keystroke → no draft buffer, text appears only on the site */
#typepill-wrap{position:fixed;left:50%;bottom:calc(env(safe-area-inset-bottom,0px) + 18px);transform:translateX(-50%);z-index:80;width:min(620px,94vw);pointer-events:auto}
#typepill{display:flex;align-items:center;gap:6px;background:rgba(20,20,28,.55);backdrop-filter:blur(28px) saturate(180%);-webkit-backdrop-filter:blur(28px) saturate(180%);border:1px solid rgba(255,255,255,.16);border-radius:24px;padding:6px 6px 6px 14px;box-shadow:0 8px 32px rgba(0,0,0,.5)}
#typepill[data-mode="type"]{border-color:rgba(91,156,246,.55);box-shadow:0 8px 32px rgba(91,156,246,.18),0 8px 32px rgba(0,0,0,.4)}
#typepill .pill-mode{font-size:11px;color:rgba(255,255,255,.45);letter-spacing:.06em;text-transform:uppercase;padding:0 6px 0 0;flex-shrink:0;font-weight:600}
#typepill[data-mode="type"] .pill-mode{color:#5b9cf6}
#typepill input{flex:1;background:transparent;border:none;outline:none;color:#fff;font-size:16px;height:34px;padding:0;-webkit-appearance:none;caret-color:#5b9cf6}
#typepill input::placeholder{color:rgba(255,255,255,.42)}
#typepill button{width:32px;height:32px;border-radius:50%;border:none;background:#5b9cf6;color:#fff;font-size:16px;cursor:pointer;-webkit-appearance:none;display:flex;align-items:center;justify-content:center;flex-shrink:0}
#typepill button:active{transform:scale(.92)}
#hidden-typer{position:fixed;left:-9999px;top:0;width:1px;height:1px;opacity:0;pointer-events:none;font-size:16px}
/* Vertical tab sidebar */
#sidebar-overlay{position:fixed;inset:0;z-index:60;display:none;pointer-events:none}
#sidebar-overlay.open{display:block;pointer-events:auto}
#sidebar-bg{position:absolute;inset:0;background:rgba(0,0,0,.35);backdrop-filter:blur(12px);-webkit-backdrop-filter:blur(12px);pointer-events:none}
#sidebar{position:absolute;top:0;left:0;bottom:0;width:230px;background:#181818;border-right:1px solid rgba(255,255,255,.09);display:flex;flex-direction:column;transform:translateX(-100%);transition:transform .22s ease}
#sidebar-overlay.open #sidebar{transform:translateX(0)}
#sidebar-head{display:flex;align-items:center;gap:6px;padding:14px 10px 10px;border-bottom:1px solid rgba(255,255,255,.09)}
#sidebar-title{font-size:12px;font-weight:600;color:#888;letter-spacing:.06em;flex:1}
.sdbtn{width:30px;height:30px;border-radius:8px;background:rgba(255,255,255,.07);border:none;color:#888;font-size:14px;cursor:pointer;display:flex;align-items:center;justify-content:center;-webkit-appearance:none}
#vtab-list{flex:1;overflow-y:auto;padding:4px 0}
#vtab-list::-webkit-scrollbar{display:none}
.vtab-row{display:flex;align-items:center;gap:8px;padding:0 10px;height:46px;cursor:pointer;border-radius:8px;margin:2px 6px}
.vtab-row.active{background:rgba(91,156,246,.18)}
.vtab-thumb{width:36px;height:28px;border-radius:5px;object-fit:cover;background:#222;flex-shrink:0;border:1px solid rgba(255,255,255,.08)}
.vtab-info{flex:1;overflow:hidden}
.vtab-title{font-size:13px;color:#ccc;white-space:nowrap;overflow:hidden;text-overflow:ellipsis}
.vtab-url{font-size:10px;color:#666;white-space:nowrap;overflow:hidden;text-overflow:ellipsis}
.vtab-close{width:24px;height:24px;border-radius:6px;border:none;background:transparent;color:rgba(255,255,255,.25);font-size:13px;cursor:pointer;flex-shrink:0;-webkit-appearance:none}
.vtab-row.active .vtab-close{color:rgba(255,255,255,.5)}
#vtab-new{display:flex;align-items:center;gap:10px;padding:0 16px;height:46px;cursor:pointer;color:#888;font-size:13px;border-top:1px solid rgba(255,255,255,.07);margin-top:4px}
</style>
</head>
<body>
<div id="vp"><img id="stream" alt=""></div>
<div id="dbg">connecting...</div>
<div id="chrome">
  <button class="cbtn" id="tabs-btn">&#9776;</button>
  <div id="urlwrap">
    <input id="urlbar" type="url" placeholder="Enter address or search" autocomplete="off" autocorrect="off" autocapitalize="off" spellcheck="false">
    <button id="urlgo">&#9654;</button>
  </div>
  <button class="cbtn" id="ua-btn" title="Toggle mobile/desktop">&#128241;</button>
  <button class="cbtn" id="back-btn">&#8592;</button>
  <button class="cbtn" id="reload-btn">&#8635;</button>
</div>
<!-- Unified pill — URL bar + type relay. Tap = fresh gesture = iOS keyboard.
     Pill clears after every keystroke → no draft buffer, text streams direct. -->
<div id="typepill-wrap">
  <div id="typepill" data-mode="url">
    <span class="pill-mode" id="pill-mode-label">URL</span>
    <input id="typepill-input" type="text" placeholder="Address or search" autocomplete="off" autocorrect="off" autocapitalize="sentences" spellcheck="false">
    <button id="typepill-go" title="Go (Enter)">&#9654;</button>
  </div>
</div>
<input id="hidden-typer" type="text" autocorrect="off" autocapitalize="off" spellcheck="false">
<div id="sidebar-overlay">
  <div id="sidebar-bg"></div>
  <div id="sidebar">
    <div id="sidebar-head">
      <span id="sidebar-title">TABS</span>
      <button class="sdbtn" id="vtab-new-btn">+</button>
      <button class="sdbtn" id="close-sidebar-btn">&#10005;</button>
    </div>
    <div id="vtab-list"></div>
    <div id="vtab-new">+ New Tab</div>
  </div>
</div>
<script>
var streamImg=document.getElementById('stream');
var dbg=document.getElementById('dbg');
var urlbar=document.getElementById('urlbar');
var vp=document.getElementById('vp');
var framePending=false,frameErrors=0,frameCount=0;
var imgW=0,imgH=0;

function pollFrame(){
  if(framePending)return;
  framePending=true;
  var src='/frame?t='+Date.now();
  streamImg.onload=function(){
    if(streamImg.naturalWidth>0){imgW=streamImg.naturalWidth;imgH=streamImg.naturalHeight;}
    framePending=false;frameErrors=0;frameCount++;
    if(!dbgLock)dbg.textContent=frameCount+'f '+imgW+'x'+imgH;
  };
  streamImg.onerror=function(){
    framePending=false;frameErrors++;
    dbg.textContent='err '+frameErrors;
    streamImg.removeAttribute('src');
  };
  streamImg.src=src;
}
setInterval(function(){
  var delay=frameErrors>5?2000:frameErrors>0?400:0;
  if(delay)setTimeout(pollFrame,delay);else pollFrame();
},150);

var touchStartX=0,touchStartY=0,touchStartT=0,scrolling=false;
function toMac(cx,cy){
  var r=vp.getBoundingClientRect();
  if(!imgW||!imgH)return null;
  var vpW=r.width,vpH=r.height;
  var scale=Math.min(vpW/imgW,vpH/imgH);
  var rW=imgW*scale,rH=imgH*scale;
  var ox=(vpW-rW)/2,oy=(vpH-rH)/2;
  var rx=cx-r.left,ry=cy-r.top;
  var mx=Math.round((rx-ox)/scale),my=Math.round((ry-oy)/scale);
  if(mx<0||my<0||mx>imgW||my>imgH)return null;
  return{x:mx,y:my};
}
function mcmd(obj){fetch('/cmd',{method:'POST',headers:{'Content-Type':'application/json'},body:JSON.stringify(obj)}).catch(function(){});}

vp.addEventListener('touchstart',function(e){
  var t=e.touches[0];
  touchStartX=t.clientX;touchStartY=t.clientY;touchStartT=Date.now();scrolling=false;
},{passive:true});
vp.addEventListener('touchmove',function(e){
  e.preventDefault();
  var t=e.touches[0];
  var dx=t.clientX-touchStartX,dy=t.clientY-touchStartY;
  if(!scrolling&&(Math.abs(dy)>8||Math.abs(dx)>8))scrolling=true;
  if(scrolling){
    var pt=toMac(t.clientX,t.clientY);
    if(pt)mcmd({action:'scroll',x:pt.x/imgW,y:pt.y/imgH,dx:-dx*2,dy:-dy*2});
    touchStartX=t.clientX;touchStartY=t.clientY;
  }
},{passive:false});
vp.addEventListener('touchend',function(e){
  var dt=Date.now()-touchStartT;
  if(!scrolling&&dt<300){
    var t=e.changedTouches[0];
    var pt=toMac(t.clientX,t.clientY);
    if(pt){
      // Speculatively focus the hidden native input INSIDE the user gesture so
      // iOS shows the native keyboard if the tap lands on a streamed text field.
      // SSE blur_input dismisses if it wasn't a text-field tap.
      try{var ht=document.getElementById('hidden-typer');if(ht)ht.focus({preventScroll:true});}catch(x){}
      mcmd({action:'click_xy',x:pt.x/imgW,y:pt.y/imgH});
    }
  }
},{passive:true});

document.getElementById('urlgo').addEventListener('click',function(){
  var v=urlbar.value.trim();
  if(!v)return;
  var u=v;
  if(!/^https?:\\/\\//i.test(u)){u=u.includes('.')&&!u.includes(' ')?'https://'+u:'https://www.google.com/search?q='+encodeURIComponent(u);}
  mcmd({action:'navigate',url:u});
  urlbar.blur();
});
urlbar.addEventListener('keydown',function(e){if(e.key==='Enter'||e.keyCode===13)document.getElementById('urlgo').click();});
document.getElementById('reload-btn').addEventListener('click',function(){mcmd({action:'eval',js:'window.location.reload()'});});
document.getElementById('back-btn').addEventListener('click',function(){mcmd({action:'back'});});
var desktopMode=false;
document.getElementById('ua-btn').addEventListener('click',function(){
  desktopMode=!desktopMode;
  this.textContent=desktopMode?'🖥':'📱';
  this.style.background=desktopMode?'rgba(91,156,246,.3)':'rgba(255,255,255,.08)';
  mcmd({action:'desktop_mode',enabled:desktopMode});
});
// Sidebar toggle
var lastTabsData={tabs:[],active:0};
function openSidebar(){
  document.getElementById('sidebar-overlay').className='open';
  renderTabs(lastTabsData.tabs,lastTabsData.active);
}
function closeSidebar(){document.getElementById('sidebar-overlay').className='';}
document.getElementById('tabs-btn').addEventListener('click',openSidebar);
document.getElementById('close-sidebar-btn').addEventListener('click',closeSidebar);
// Close when tapping the dim area outside the sidebar panel
document.getElementById('sidebar-overlay').addEventListener('click',function(e){
  if(!e.target.closest('#sidebar'))closeSidebar();
});
document.getElementById('vtab-new-btn').addEventListener('click',function(){mcmd({action:'new_tab'});closeSidebar();});

// Pinch-to-zoom — sends zoom level to Mac page (CSS zoom via /cmd)
var pageZoom=1,pinchDist0=0,pinchSending=false;
function pinchDist(e){
  var dx=e.touches[0].clientX-e.touches[1].clientX;
  var dy=e.touches[0].clientY-e.touches[1].clientY;
  return Math.sqrt(dx*dx+dy*dy);
}
vp.addEventListener('touchstart',function(e){
  if(e.touches.length===2){pinchDist0=pinchDist(e);}
},{passive:true,capture:true});
vp.addEventListener('touchmove',function(e){
  if(e.touches.length===2){
    e.preventDefault();
    var d=pinchDist(e);
    if(pinchDist0>0){
      var ratio=d/pinchDist0;
      pageZoom=Math.min(4,Math.max(0.25,pageZoom*ratio));
      pinchDist0=d;
      if(!pinchSending){
        pinchSending=true;
        mcmd({action:'zoom',scale:pageZoom});
        setTimeout(function(){pinchSending=false;},80);
      }
    }
  }
},{passive:false,capture:true});
vp.addEventListener('touchend',function(e){
  if(e.touches.length<2)pinchDist0=0;
},{passive:true,capture:true});

var dbgLock=false;
function dbgSet(msg){dbgLock=true;dbg.textContent=msg;setTimeout(function(){dbgLock=false;},3000);}

// SSE tab sync — diff before re-render, never rebuild while sidebar open
var lastTabsJSON='';
var es=new EventSource('/state');
es.onmessage=function(e){
  try{
    var msg=JSON.parse(e.data);
    if(msg.type==='state'){
      var tabs=msg.tabs||[];
      var active=msg.active||0;
      if(tabs[active])urlbar.value=tabs[active].url||'';
      var sig=JSON.stringify(tabs.map(function(t){return t.url+t.title;}))+active;
      lastTabsData={tabs:tabs,active:active};
      if(sig===lastTabsJSON)return;
      lastTabsJSON=sig;
      // Don't disrupt sidebar while user is scrolling through it
      var sidebarOpen=document.getElementById('sidebar-overlay').className==='open';
      if(!sidebarOpen)renderTabs(tabs,active);
    } else if(msg.type==='focus_input'){
      // Mac reports a real text-field tap → flip pill into TYPE mode so input streams to that field.
      if(window.__pillSetMode)window.__pillSetMode('type');
    } else if(msg.type==='blur_input'){
      if(window.__pillSetMode)window.__pillSetMode('url');
    }
  }catch(x){}
};
// Use touchstart/touchend (not click) — overflow:auto scrollable containers eat click on mobile
var vtabTouchStart={x:0,y:0,t:0,target:null};
document.getElementById('vtab-list').addEventListener('touchstart',function(e){
  var t=e.touches[0];
  vtabTouchStart={x:t.clientX,y:t.clientY,t:Date.now(),target:e.target};
},{passive:true});
document.getElementById('vtab-list').addEventListener('touchend',function(e){
  var t=e.changedTouches[0];
  var dx=t.clientX-vtabTouchStart.x, dy=t.clientY-vtabTouchStart.y;
  var dt=Date.now()-vtabTouchStart.t;
  // Only fire if minimal movement (tap, not scroll) and quick
  if(Math.abs(dy)>12||Math.abs(dx)>12||dt>400)return;
  e.preventDefault();
  var tgt=vtabTouchStart.target;
  var close=tgt.closest('.vtab-close');
  if(close){
    var idx=parseInt(close.closest('.vtab-row').dataset.idx,10);
    if(!isNaN(idx)){dbgSet('close '+idx);mcmd({action:'close_tab',index:idx});}
    return;
  }
  var row=tgt.closest('.vtab-row');
  if(row){
    var idx=parseInt(row.dataset.idx,10);
    if(!isNaN(idx)){dbgSet('switch '+idx);mcmd({action:'switch_tab',index:idx});closeSidebar();}
  }
},{passive:false});
document.getElementById('vtab-new').addEventListener('click',function(){mcmd({action:'new_tab'});closeSidebar();});

// Unified pill — URL nav + type relay. Two modes auto-switch.
// Mode 'url': Enter → navigate streamed page.
// Mode 'type': site has focused text field. Each input event streams char to Mac, then pill clears
//   so there's no visible draft buffer — text appears only on the site.
(function(){
  var pill=document.getElementById('typepill-input');
  var pillBox=document.getElementById('typepill');
  var modeLbl=document.getElementById('pill-mode-label');
  var btnGo=document.getElementById('typepill-go');
  if(!pill)return;
  var mode='url';
  function setMode(m){
    mode=m;
    pillBox.dataset.mode=m;
    modeLbl.textContent=(m==='type')?'TYPE':'URL';
    pill.placeholder=(m==='type')?'Type here · streams to focused field':'Address or search';
  }
  // Expose a setter so the SSE focus_input/blur_input handlers can flip mode.
  window.__pillSetMode=setMode;

  // Type-mode: every keystroke streams immediately, pill clears so no buffer accumulates.
  pill.addEventListener('beforeinput',function(e){
    if(mode!=='type')return;
    if(e.inputType==='insertText' && e.data){
      mcmd({action:'type',text:e.data});
      e.preventDefault();
      pill.value='';
    } else if(e.inputType==='deleteContentBackward'){
      mcmd({action:'key',key:'Backspace'});
      e.preventDefault();
      pill.value='';
    } else if(e.inputType==='insertLineBreak'){
      mcmd({action:'key',key:'Return'});
      e.preventDefault();
      pill.value='';
    }
  });

  pill.addEventListener('keydown',function(e){
    var k=e.key;
    if(mode==='url'){
      if(k==='Enter'){
        e.preventDefault();
        var v=pill.value.trim();
        if(!v)return;
        var url=v;
        if(!/^https?:\\/\\//i.test(v) && !/^[a-z][a-z0-9+\\-.]*:/i.test(v)){
          if(/\\.[a-z]{2,}/i.test(v) && !/\\s/.test(v)) url='https://'+v;
          else url='https://www.google.com/search?q='+encodeURIComponent(v);
        }
        mcmd({action:'navigate',url:url});
        pill.value='';
      }
    } else {
      if(k==='Enter'){ e.preventDefault(); mcmd({action:'key',key:'Return'}); pill.value=''; }
      else if(k==='Tab'){ e.preventDefault(); mcmd({action:'key',key:'Tab'}); pill.value=''; }
      else if(k==='Escape'){ e.preventDefault(); mcmd({action:'key',key:'Escape'}); pill.value=''; setMode('url'); }
    }
  });

  btnGo.addEventListener('click',function(e){
    e.preventDefault();
    if(mode==='url'){
      var v=pill.value.trim();
      if(!v){pill.focus();return;}
      var url=v;
      if(!/^https?:\\/\\//i.test(v) && !/^[a-z][a-z0-9+\\-.]*:/i.test(v)){
        if(/\\.[a-z]{2,}/i.test(v) && !/\\s/.test(v)) url='https://'+v;
        else url='https://www.google.com/search?q='+encodeURIComponent(v);
      }
      mcmd({action:'navigate',url:url});
      pill.value='';
    } else {
      mcmd({action:'key',key:'Return'});
      pill.value='';
    }
    pill.focus();
  });
})();

function renderTabs(tabs,active){
  var vlist=document.getElementById('vtab-list');
  vlist.innerHTML='';
  (tabs||[]).forEach(function(t,i){
    var row=document.createElement('div');
    row.className='vtab-row'+(i===active?' active':'');
    row.dataset.idx=i;
    var title=t.title||t.url||'New Tab';
    var host='';try{host=new URL(t.url||'').hostname;}catch(x){}
    row.innerHTML='<div class="vtab-info"><div class="vtab-title">'+title+'</div><div class="vtab-url">'+host+'</div></div>'
      +'<button class="vtab-close">&#10005;</button>';
    vlist.appendChild(row);
    if(i===active)row.scrollIntoView({block:'nearest',behavior:'instant'});
  });
}
</script>
</body>
</html>
"""

// CommonCrypto for SHA1
import CommonCrypto
