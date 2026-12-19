import AppKit
import Foundation
import Network

final class CueMounter: @unchecked Sendable {
    private var listener: NWListener?
    private var disc: CueDiscImage?
    private(set) var mountPoint: URL?
    private let queue = DispatchQueue(label: "io.cdmanipulatorkai.webdav", attributes: .concurrent)

    var isMounted: Bool { mountPoint != nil }

    func mount(cueURL: URL) throws -> URL {
        unmount()

        let image = try CueDiscImage(cueURL: cueURL)
        self.disc = image

        let params = NWParameters.tcp
        params.requiredLocalEndpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: .any)
        let listener = try NWListener(using: params)
        self.listener = listener

        let readySem = DispatchSemaphore(value: 0)
        var listenPort: UInt16 = 0

        listener.stateUpdateHandler = { state in
            if case .ready = state {
                listenPort = listener.port?.rawValue ?? 0
                readySem.signal()
            } else if case .failed = state {
                readySem.signal()
            }
        }
        listener.newConnectionHandler = { [weak self] conn in
            self?.handleConnection(conn)
        }
        listener.start(queue: queue)
        _ = readySem.wait(timeout: .now() + 5.0)

        guard listenPort > 0 else {
            unmount()
            throw NSError(domain: "CueMounter", code: 2, userInfo: [NSLocalizedDescriptionKey: "ローカルWebDAVサーバーの起動に失敗しました。"])
        }

        // マウント先ディレクトリを作成 (/tmp ではなくユーザー配下の安全なマウントポイントを使用)
        let safeVol = image.volumeName.replacingOccurrences(of: "/", with: "_")
        let baseDir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".cdm-mounts", isDirectory: true)
        try FileManager.default.createDirectory(at: baseDir, withIntermediateDirectories: true)
        let mp = baseDir.appendingPathComponent(safeVol, isDirectory: true)
        try? FileManager.default.removeItem(at: mp)
        try FileManager.default.createDirectory(at: mp, withIntermediateDirectories: true)

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/sbin/mount_webdav")
        proc.arguments = ["-S", "http://127.0.0.1:\(listenPort)/", mp.path]
        let errPipe = Pipe()
        proc.standardError = errPipe
        try proc.run()
        proc.waitUntilExit()

        if proc.terminationStatus != 0 {
            let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
            let errText = String(data: errData, encoding: .utf8) ?? "mount_webdav failed"
            try? FileManager.default.removeItem(at: mp)
            unmount()
            throw NSError(domain: "CueMounter", code: 3, userInfo: [NSLocalizedDescriptionKey: "マウント失敗: \(errText)"])
        }

        self.mountPoint = mp
        return mp
    }

    func unmount() {
        if let mp = mountPoint {
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/sbin/umount")
            proc.arguments = [mp.path]
            try? proc.run()
            proc.waitUntilExit()
            try? FileManager.default.removeItem(at: mp)
            mountPoint = nil
        }
        listener?.cancel()
        listener = nil
        disc = nil
    }

    private func handleConnection(_ conn: NWConnection) {
        conn.start(queue: queue)
        receiveRequest(on: conn, buffer: Data())
    }

    private func receiveRequest(on conn: NWConnection, buffer: Data) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, error in
            guard let self, let data, !data.isEmpty else {
                conn.cancel()
                return
            }
            var acc = buffer
            acc.append(data)
            let sep = Data("\r\n\r\n".utf8)
            if let range = acc.range(of: sep) {
                let headerData = acc[..<range.lowerBound]
                self.processHttpRequest(headerData: headerData, conn: conn)
            } else if !isComplete && error == nil && acc.count < 65536 {
                self.receiveRequest(on: conn, buffer: acc)
            } else {
                conn.cancel()
            }
        }
    }

    private func processHttpRequest(headerData: Data, conn: NWConnection) {
        guard let disc,
              let headerStr = String(data: headerData, encoding: .utf8) else {
            conn.cancel()
            return
        }
        let lines = headerStr.components(separatedBy: "\r\n")
        guard let reqLine = lines.first else { conn.cancel(); return }
        let parts = reqLine.split(separator: " ")
        guard parts.count >= 2 else { conn.cancel(); return }

        let method = String(parts[0]).uppercased()
        let rawTarget = String(parts[1])
        let pathOnly = rawTarget.split(separator: "?").first.map(String.init) ?? "/"

        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            if let colon = line.firstIndex(of: ":") {
                let k = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
                let v = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                headers[k] = v
            }
        }

        switch method {
        case "OPTIONS":
            let resp = "HTTP/1.1 200 OK\r\nDAV: 1,2\r\nAllow: OPTIONS, GET, HEAD, PROPFIND\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
            sendAndClose(conn, Data(resp.utf8))

        case "PROPFIND":
            guard let entry = disc.entry(at: pathOnly) else {
                sendAndClose(conn, Data("HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8))
                return
            }
            let depth = headers["depth"] ?? "1"
            var items = [entry]
            if entry.isDirectory && depth != "0" {
                items.append(contentsOf: disc.children(of: entry.path))
            }
            let xml = buildPropfindXml(items: items)
            let body = Data(xml.utf8)
            let hdr = "HTTP/1.1 207 Multi-Status\r\nContent-Type: application/xml; charset=utf-8\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n"
            var out = Data(hdr.utf8)
            out.append(body)
            sendAndClose(conn, out)

        case "HEAD", "GET":
            guard let entry = disc.entry(at: pathOnly), !entry.isDirectory else {
                sendAndClose(conn, Data("HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8))
                return
            }
            var start: UInt64 = 0
            var end: UInt64 = entry.size > 0 ? entry.size - 1 : 0
            var isPartial = false

            if let rangeHdr = headers["range"], rangeHdr.hasPrefix("bytes=") {
                let spec = rangeHdr.dropFirst(6).split(separator: "-").map(String.init)
                if let s = UInt64(spec[0]) {
                    start = s
                    if spec.count > 1, let e = UInt64(spec[1]) {
                        end = min(e, entry.size - 1)
                    }
                    isPartial = true
                }
            }
            let length = (entry.size == 0 || start > end) ? 0 : Int(end - start + 1)
            let statusLine = isPartial ? "HTTP/1.1 206 Partial Content" : "HTTP/1.1 200 OK"
            let contentType = entry.isAudioTrack ? "audio/wav" : "application/octet-stream"
            var hdr = "\(statusLine)\r\nAccept-Ranges: bytes\r\nContent-Type: \(contentType)\r\nContent-Length: \(length)\r\n"
            if isPartial {
                hdr += "Content-Range: bytes \(start)-\(end)/\(entry.size)\r\n"
            }
            hdr += "Connection: close\r\n\r\n"

            if method == "HEAD" || length == 0 {
                sendAndClose(conn, Data(hdr.utf8))
            } else {
                conn.send(content: Data(hdr.utf8), completion: .contentProcessed { [weak self] err in
                    if err != nil { conn.cancel(); return }
                    self?.streamFileBody(conn: conn, disc: disc, entry: entry, offset: start, remaining: length)
                })
            }

        default:
            sendAndClose(conn, Data("HTTP/1.1 405 Method Not Allowed\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8))
        }
    }

    private func streamFileBody(conn: NWConnection, disc: CueDiscImage, entry: VirtualEntry, offset: UInt64, remaining: Int) {
        if remaining <= 0 {
            conn.send(content: nil, isComplete: true, completion: .contentProcessed { _ in conn.cancel() })
            return
        }
        let chunkLen = min(remaining, 256 * 1024)
        let chunk = disc.readData(entry: entry, offset: offset, length: chunkLen)
        if chunk.isEmpty {
            conn.cancel()
            return
        }
        let nextRem = remaining - chunk.count
        conn.send(content: chunk, isComplete: nextRem == 0, completion: .contentProcessed { [weak self] err in
            if err != nil || nextRem == 0 {
                conn.cancel()
                return
            }
            self?.streamFileBody(conn: conn, disc: disc, entry: entry, offset: offset + UInt64(chunk.count), remaining: nextRem)
        })
    }

    private func sendAndClose(_ conn: NWConnection, _ data: Data) {
        conn.send(content: data, isComplete: true, completion: .contentProcessed { _ in
            conn.cancel()
        })
    }

    private func buildPropfindXml(items: [VirtualEntry]) -> String {
        var xml = "<?xml version=\"1.0\" encoding=\"utf-8\"?><D:multistatus xmlns:D=\"DAV:\">"
        for item in items {
            let encodedHref = item.path.split(separator: "/").map {
                String($0).addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? String($0)
            }.joined(separator: "/")
            let href = "/" + encodedHref + (item.isDirectory && !encodedHref.isEmpty ? "/" : "")
            xml += "<D:response><D:href>\(href)</D:href><D:propstat><D:prop>"
            if item.isDirectory {
                xml += "<D:resourcetype><D:collection/></D:resourcetype>"
            } else {
                xml += "<D:resourcetype/><D:getcontentlength>\(item.size)</D:getcontentlength>"
            }
            xml += "<D:getlastmodified>Sat, 01 Jan 2000 00:00:00 GMT</D:getlastmodified>"
            xml += "</D:prop><D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response>"
        }
        xml += "</D:multistatus>"
        return xml
    }
}
