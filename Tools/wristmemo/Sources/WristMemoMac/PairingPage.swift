import Foundation
import Network
import SyncKit

/// 配对网页显示的进度。只有状态，没有任何密钥。
public struct PairingStatus: Codable, Equatable, Sendable {
    public var state: String
    public var deviceName: String?
    public var receivedFiles: Int
    public var totalFiles: Int
    public var secondsLeft: Int
}

/// 配对用的本机网页：只监听 127.0.0.1，地址里带随机令牌，只在等待配对的几分钟里存在。
/// 二维码只出现在这个页面上，不会进入命令行输出，所以 AI 助手和它背后的云端模型都看不到。
final class PairingPageServer: @unchecked Sendable {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "wristmemo.pairing.page")
    private let token: String
    private let html: String
    private let status: @Sendable () async -> PairingStatus

    init(pending: PendingPairing, computerName: String, status: @escaping @Sendable () async -> PairingStatus) throws {
        let parameters = NWParameters.tcp
        // 明确绑在 127.0.0.1 上（端口由系统分配），局域网里的其他设备连不到这个页面
        parameters.requiredLocalEndpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: .any)
        parameters.acceptLocalOnly = true
        listener = try NWListener(using: parameters)
        token = pending.token
        self.status = status
        html = PairingPageHTML.render(
            qrPNG: QRCode.png(for: (try? pending.qrOffer.qrText()) ?? ""), manualCode: pending.manualCode, computerName: computerName
        )
    }

    /// 启动并返回实际监听的端口。
    func start() async throws -> Int {
        listener.newConnectionHandler = { [weak self] connection in self?.accept(connection) }
        return try await withCheckedThrowingContinuation { continuation in
            listener.stateUpdateHandler = { [listener] state in
                switch state {
                case .ready:
                    listener.stateUpdateHandler = nil
                    continuation.resume(returning: Int(listener.port?.rawValue ?? 0))
                case .failed(let error):
                    listener.stateUpdateHandler = nil
                    continuation.resume(throwing: error)
                default: break
                }
            }
            listener.start(queue: queue)
        }
    }

    func stop() {
        listener.cancel()
    }

    private func accept(_ connection: NWConnection) {
        connection.start(queue: queue)
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16 * 1024) { [weak self] data, _, _, _ in
            guard let self, let data, let request = HTTPRequest(data) else {
                connection.cancel()
                return
            }
            Task {
                let response = await self.respond(to: request)
                connection.send(content: response, completion: .contentProcessed { _ in connection.cancel() })
            }
        }
    }

    func respond(to request: HTTPRequest) async -> Data {
        let port = Int(listener.port?.rawValue ?? 0)
        // 只认本机地址，挡住把别的域名解析到 127.0.0.1 的手法（DNS 重绑定）
        guard request.method == "GET", ["127.0.0.1:\(port)", "localhost:\(port)"].contains(request.host) else {
            return HTTPResponse.make(status: "403 Forbidden", contentType: "text/plain; charset=utf-8", body: Data("forbidden".utf8))
        }
        switch request.path {
        case "/\(token)/":
            return HTTPResponse.make(status: "200 OK", contentType: "text/html; charset=utf-8", body: Data(html.utf8))
        case "/\(token)/status":
            let body = (try? JSONEncoder().encode(await status())) ?? Data("{}".utf8)
            return HTTPResponse.make(status: "200 OK", contentType: "application/json", body: body)
        default:
            return HTTPResponse.make(status: "404 Not Found", contentType: "text/plain; charset=utf-8", body: Data("not found".utf8))
        }
    }
}

struct HTTPRequest {
    let method: String
    let path: String
    let host: String

    init?(_ data: Data) {
        let lines = String(decoding: data, as: UTF8.self).components(separatedBy: "\r\n")
        let parts = (lines.first ?? "").split(separator: " ")
        guard parts.count >= 2 else { return nil }
        method = String(parts[0])
        path = String(parts[1].split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false).first ?? "")
        host = lines.dropFirst().first { $0.lowercased().hasPrefix("host:") }
            .map { $0.dropFirst(5).trimmingCharacters(in: .whitespaces).lowercased() } ?? ""
    }
}

enum HTTPResponse {
    static func make(status: String, contentType: String, body: Data) -> Data {
        let head = [
            "HTTP/1.1 \(status)",
            "Content-Type: \(contentType)",
            "Content-Length: \(body.count)",
            "Cache-Control: no-store",
            "X-Content-Type-Options: nosniff",
            "Referrer-Policy: no-referrer",
            "Content-Security-Policy: default-src 'none'; img-src data:; style-src 'unsafe-inline'; script-src 'unsafe-inline'; connect-src 'self'",
            "Connection: close",
        ].joined(separator: "\r\n") + "\r\n\r\n"
        return Data(head.utf8) + body
    }
}

enum PairingPageHTML {
    static func escape(_ text: String) -> String {
        text.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;").replacingOccurrences(of: "\"", with: "&quot;")
    }

    static func render(qrPNG: Data?, manualCode: String?, computerName: String) -> String {
        let image = qrPNG.map { "<img class=\"qr\" alt=\"配对二维码\" src=\"data:image/png;base64,\($0.base64EncodedString())\">" }
            ?? "<p class=\"error\">二维码生成失败，请用下面的手动码。</p>"
        let manual = manualCode.map {
            "<details><summary>扫不了？手动输入</summary><p>在手机的「同步到 Mac」页面选「手动输入配对码」，填入：</p><p class=\"code\">\(escape($0))</p></details>"
        } ?? ""
        return """
            <!doctype html>
            <html lang="zh-Hans">
            <head>
            <meta charset="utf-8">
            <meta name="viewport" content="width=device-width, initial-scale=1">
            <title>WristMemo 配对</title>
            <style>
            :root { --bg: #f6f4ef; --card: #fffdf8; --ink: #23302f; --muted: #6b7675; --accent: #2f5d62; --line: #e3ded3; --ok: #2e7d5b; --warn: #b4552d; }
            @media (prefers-color-scheme: dark) {
              :root { --bg: #151a1a; --card: #1e2525; --ink: #e9ece9; --muted: #9aa5a3; --accent: #7fb7bd; --line: #2e3837; --ok: #6ecb9f; --warn: #e79a76; }
            }
            * { box-sizing: border-box; }
            body { margin: 0; background: var(--bg); color: var(--ink); font: 16px/1.6 -apple-system, "PingFang SC", system-ui, sans-serif; }
            main { max-width: 520px; margin: 0 auto; padding: 48px 16px; }
            h1 { font-size: 24px; margin: 0 0 4px; letter-spacing: 0.02em; }
            .sub { color: var(--muted); margin: 0 0 24px; }
            .card { background: var(--card); border: 1px solid var(--line); border-radius: 16px; padding: 24px; text-align: center; }
            .qr { width: 240px; height: 240px; image-rendering: pixelated; background: #fff; padding: 12px; border-radius: 12px; }
            ol { text-align: left; padding-left: 1.3em; margin: 20px 0 0; }
            li { margin: 4px 0; }
            .status { margin: 20px 0 0; padding: 12px 16px; border-radius: 12px; border: 1px solid var(--line); font-weight: 600; }
            .status.ok { color: var(--ok); border-color: var(--ok); }
            .status.warn { color: var(--warn); border-color: var(--warn); }
            .hint { color: var(--muted); font-size: 14px; margin: 8px 0 0; font-weight: 400; }
            details { margin-top: 20px; text-align: left; color: var(--muted); font-size: 14px; }
            summary { cursor: pointer; }
            .code { font: 600 18px/1.4 ui-monospace, "SF Mono", Menlo, monospace; color: var(--ink); letter-spacing: 0.04em; word-break: break-all; }
            .foot { color: var(--muted); font-size: 13px; margin-top: 20px; }
            .done .qr, .done ol, .done details { display: none; }
            </style>
            </head>
            <body>
            <main>
            <h1>把 iPhone 配对到这台 Mac</h1>
            <p class="sub">\(escape(computerName))</p>
            <div class="card" id="card">
            \(image)
            <ol>
            <li>在 iPhone 上打开 WristMemo</li>
            <li>进入「设置 → 同步到 Mac」</li>
            <li>点「扫一扫」，对准上面的二维码</li>
            </ol>
            <div class="status" id="status">等待扫码…</div>
            \(manual)
            </div>
            <p class="foot">二维码只能用一次，5 分钟内有效。只同步文字，原始录音不会离开手机；数据只在你的局域网里加密传输，不经过任何服务器。</p>
            </main>
            <script>
            const card = document.getElementById('card'), box = document.getElementById('status');
            function show(text, cls, hint) {
              box.className = 'status' + (cls ? ' ' + cls : '');
              box.textContent = text;
              if (hint) { const p = document.createElement('p'); p.className = 'hint'; p.textContent = hint; box.appendChild(p); }
            }
            async function poll() {
              try {
                const r = await fetch('status', { cache: 'no-store' });
                const s = await r.json();
                if (s.state === 'waiting') {
                  show('等待扫码…', '', '剩余 ' + Math.max(0, Math.floor(s.secondsLeft / 60)) + ' 分 ' + (s.secondsLeft % 60) + ' 秒');
                } else if (s.state === 'paired') {
                  card.classList.add('done');
                  show('已配对：' + (s.deviceName || 'iPhone'), 'ok', s.totalFiles > 0 ? '正在同步 ' + s.receivedFiles + ' / ' + s.totalFiles + ' 个文件' : '正在准备第一次同步…');
                } else if (s.state === 'done') {
                  card.classList.add('done');
                  show('已配对：' + (s.deviceName || 'iPhone'), 'ok', '第一次同步完成，可以关掉这个页面了。');
                  return;
                } else if (s.state === 'sync_failed') {
                  card.classList.add('done');
                  show('已配对：' + (s.deviceName || 'iPhone'), 'warn', '第一次同步没有传完。打开手机上的 WristMemo，它会自动接着传。');
                  return;
                } else {
                  card.classList.add('done');
                  show('二维码已过期', 'warn', '请让助手重新运行配对。');
                  return;
                }
              } catch (e) {
                show('页面已失效', 'warn', '配对窗口已经关闭。');
                return;
              }
              setTimeout(poll, 1000);
            }
            poll();
            </script>
            </body>
            </html>
            """
    }
}
