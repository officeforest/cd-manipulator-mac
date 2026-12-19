import Foundation

struct VirtualEntry: Sendable {
    let name: String
    let path: String          // "/FILE.EXE" or "/SUBDIR"
    let isDirectory: Bool
    let size: UInt64
    let isAudioTrack: Bool
    let binByteOffset: UInt64 // 音声トラック時のBIN先頭オフセット
    let startLba: UInt32      // データファイル時のISO9660開始LBA
    let sectorStride: Int     // 2352
    let dataOffsetInSector: Int // MODE1=16, MODE2=24
}

struct ParsedCueTrack {
    let number: Int
    let mode: String          // "AUDIO", "MODE1/2352", "MODE2/2352"
    let index01Frame: Int     // BIN内の開始フレーム位置
    var frameCount: Int = 0
}

final class CueDiscImage: @unchecked Sendable {
    let volumeName: String
    let cueURL: URL
    let binURL: URL
    private let binHandle: FileHandle
    private let lock = NSLock()
    private var entriesByPath: [String: VirtualEntry] = [:]
    private var childrenByDir: [String: [VirtualEntry]] = [:]

    init(cueURL: URL) throws {
        self.cueURL = cueURL
        let cueText = try String(contentsOf: cueURL, encoding: .utf8)
        let dirURL = cueURL.deletingLastPathComponent()

        var binFileName: String?
        var tracks: [ParsedCueTrack] = []
        var curTrackNo = 0
        var curMode = ""

        for rawLine in cueText.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.isEmpty { continue }
            if line.uppercased().hasPrefix("FILE ") {
                if let q1 = line.firstIndex(of: "\""),
                   let q2 = line[line.index(after: q1)...].firstIndex(of: "\"") {
                    binFileName = String(line[line.index(after: q1)..<q2])
                }
            } else if line.uppercased().hasPrefix("TRACK ") {
                let parts = line.split(whereSeparator: { $0 == " " || $0 == "\t" })
                if parts.count >= 3, let num = Int(parts[1]) {
                    curTrackNo = num
                    curMode = String(parts[2]).uppercased()
                }
            } else if line.uppercased().hasPrefix("INDEX 01 ") && curTrackNo > 0 {
                let parts = line.split(whereSeparator: { $0 == " " || $0 == "\t" })
                if parts.count >= 3, let frames = Self.parseMsf(String(parts[2])) {
                    tracks.append(ParsedCueTrack(number: curTrackNo, mode: curMode, index01Frame: frames))
                }
            }
        }

        guard let binName = binFileName else {
            throw NSError(domain: "CueDiscImage", code: 1, userInfo: [NSLocalizedDescriptionKey: "CUE内にFILE指定が見つかりません。"])
        }
        let resolvedBin = dirURL.appendingPathComponent(binName)
        let attrs = try FileManager.default.attributesOfItem(atPath: resolvedBin.path)
        let binSize = (attrs[.size] as? UInt64) ?? 0
        let totalFrames = Int(binSize / 2352)

        for i in 0..<tracks.count {
            let nextStart = (i + 1 < tracks.count) ? tracks[i + 1].index01Frame : totalFrames
            tracks[i].frameCount = max(0, nextStart - tracks[i].index01Frame)
        }

        self.binURL = resolvedBin
        self.binHandle = try FileHandle(forReadingFrom: resolvedBin)

        var detectedName = cueURL.deletingPathExtension().lastPathComponent
        self.volumeName = detectedName

        // ルートディレクトリ登録
        registerEntry(VirtualEntry(
            name: "", path: "/", isDirectory: true, size: 0,
            isAudioTrack: false, binByteOffset: 0, startLba: 0, sectorStride: 2352, dataOffsetInSector: 16
        ))

        // 1. データトラック (ISO9660) のパース
        if let dataTrack = tracks.first(where: { $0.mode.contains("MODE1") || $0.mode.contains("MODE2") }) {
            let dataOffset = dataTrack.mode.contains("MODE2") ? 24 : 16
            if let vol = parseIso9660(trackBaseFrame: dataTrack.index01Frame, dataOffset: dataOffset), !vol.isEmpty {
                detectedName = vol
            }
        }

        // 2. CD-DA 音声トラックの配置 (音楽CDのみの場合はルート直下、混在CDは /Audio Tracks/)
        let hasDataTrack = tracks.contains(where: { $0.mode.contains("MODE1") || $0.mode.contains("MODE2") })
        let audioTracks = tracks.filter { $0.mode == "AUDIO" && $0.frameCount > 0 }
        if !audioTracks.isEmpty {
            if hasDataTrack {
                let audioDir = VirtualEntry(
                    name: "Audio Tracks", path: "/Audio Tracks", isDirectory: true, size: 0,
                    isAudioTrack: false, binByteOffset: 0, startLba: 0, sectorStride: 2352, dataOffsetInSector: 0
                )
                registerEntry(audioDir)
            }
            for tr in audioTracks {
                let pcmBytes = UInt64(tr.frameCount) * 2352
                let name = hasDataTrack
                    ? String(format: "Track %02d.wav", tr.number)
                    : "\(tr.number) Audio Track.wav"
                let path = hasDataTrack ? "/Audio Tracks/\(name)" : "/\(name)"
                let entry = VirtualEntry(
                    name: name,
                    path: path,
                    isDirectory: false,
                    size: pcmBytes + 44,
                    isAudioTrack: true,
                    binByteOffset: UInt64(tr.index01Frame) * 2352,
                    startLba: 0,
                    sectorStride: 2352,
                    dataOffsetInSector: 0
                )
                registerEntry(entry)
            }
        }
    }

    deinit {
        try? binHandle.close()
    }

    func entry(at path: String) -> VirtualEntry? {
        entriesByPath[normalize(path)]
    }

    func children(of dirPath: String) -> [VirtualEntry] {
        childrenByDir[normalize(dirPath)] ?? []
    }

    func readData(entry: VirtualEntry, offset: UInt64, length: Int) -> Data {
        guard !entry.isDirectory, offset < entry.size, length > 0 else { return Data() }
        let actualLen = Int(min(UInt64(length), entry.size - offset))

        if entry.isAudioTrack {
            return readVirtualWav(entry: entry, offset: offset, length: actualLen)
        } else {
            return readIsoFile(entry: entry, offset: offset, length: actualLen)
        }
    }

    private func readVirtualWav(entry: VirtualEntry, offset: UInt64, length: Int) -> Data {
        var result = Data(capacity: length)
        var curOffset = offset
        var remaining = length

        if curOffset < 44 {
            let header = Self.makeWavHeader(pcmDataSize: UInt32(min(entry.size - 44, UInt64(UInt32.max - 36))))
            let take = min(remaining, 44 - Int(curOffset))
            result.append(header[Int(curOffset)..<(Int(curOffset) + take)])
            curOffset += UInt64(take)
            remaining -= take
        }

        if remaining > 0 {
            let pcmOffset = entry.binByteOffset + (curOffset - 44)
            let chunk = readBinBytes(at: pcmOffset, count: remaining)
            result.append(chunk)
        }
        return result
    }

    private func readIsoFile(entry: VirtualEntry, offset: UInt64, length: Int) -> Data {
        var result = Data(capacity: length)
        var curOffset = offset
        var remaining = length

        while remaining > 0 {
            let sectorIdx = curOffset / 2048
            let inSector = Int(curOffset % 2048)
            let take = min(remaining, 2048 - inSector)
            let lba = UInt64(entry.startLba) + sectorIdx
            let binPos = lba * UInt64(entry.sectorStride) + UInt64(entry.dataOffsetInSector) + UInt64(inSector)
            let chunk = readBinBytes(at: binPos, count: take)
            if chunk.isEmpty { break }
            result.append(chunk)
            curOffset += UInt64(chunk.count)
            remaining -= chunk.count
        }
        return result
    }

    private func readBinBytes(at offset: UInt64, count: Int) -> Data {
        lock.lock()
        defer { lock.unlock() }
        do {
            try binHandle.seek(toOffset: offset)
            return try binHandle.read(upToCount: count) ?? Data()
        } catch {
            return Data()
        }
    }

    private func readIsoSector(trackBaseFrame: Int, lba: UInt32, dataOffset: Int) -> Data {
        let pos = (UInt64(trackBaseFrame) + UInt64(lba)) * 2352 + UInt64(dataOffset)
        return readBinBytes(at: pos, count: 2048)
    }

    private func parseIso9660(trackBaseFrame: Int, dataOffset: Int) -> String? {
        var pvdSector: Data?
        var jolietSector: Data?
        var volName: String?

        for s in UInt32(16)..<UInt32(32) {
            let sec = readIsoSector(trackBaseFrame: trackBaseFrame, lba: s, dataOffset: dataOffset)
            if sec.count < 2048 { break }
            let type = sec[0]
            if sec[1] != 0x43 || sec[2] != 0x44 || sec[3] != 0x30 || sec[4] != 0x30 || sec[5] != 0x31 {
                break
            }
            if type == 1 && pvdSector == nil {
                pvdSector = sec
                let rawVol = String(data: sec[40..<72], encoding: .ascii) ?? ""
                volName = rawVol.trimmingCharacters(in: CharacterSet.whitespaces.union(.controlCharacters))
            } else if type == 2 {
                // Joliet Escape Sequence (UCS-2)
                if sec[88] == 0x25 && sec[89] == 0x2F && (sec[90] == 0x40 || sec[90] == 0x43 || sec[90] == 0x45) {
                    jolietSector = sec
                }
            } else if type == 255 {
                break
            }
        }

        let useJoliet = (jolietSector != nil)
        guard let desc = jolietSector ?? pvdSector else { return volName }

        let rootLba = readU32LE(desc, 156 + 2)
        let rootSize = readU32LE(desc, 156 + 10)
        parseDirectory(
            dirPath: "/",
            extentLba: rootLba,
            extentSize: rootSize,
            trackBaseFrame: trackBaseFrame,
            dataOffset: dataOffset,
            isJoliet: useJoliet,
            depth: 0
        )
        return volName
    }

    private func parseDirectory(
        dirPath: String,
        extentLba: UInt32,
        extentSize: UInt32,
        trackBaseFrame: Int,
        dataOffset: Int,
        isJoliet: Bool,
        depth: Int
    ) {
        if depth > 16 || extentSize == 0 { return }
        let sectorCount = (extentSize + 2047) / 2048
        var dirData = Data(capacity: Int(sectorCount * 2048))
        for i in 0..<sectorCount {
            dirData.append(readIsoSector(trackBaseFrame: trackBaseFrame, lba: extentLba + i, dataOffset: dataOffset))
        }

        var pos = 0
        while pos < Int(extentSize) && pos < dirData.count {
            let recLen = Int(dirData[pos])
            if recLen == 0 {
                pos = ((pos / 2048) + 1) * 2048
                continue
            }
            if pos + recLen > dirData.count || recLen < 34 { break }

            let lba = readU32LE(dirData, pos + 2)
            let size = readU32LE(dirData, pos + 10)
            let flags = dirData[pos + 25]
            let isDir = (flags & 0x02) != 0
            let nameLen = Int(dirData[pos + 32])

            if nameLen > 0 && pos + 33 + nameLen <= dirData.count {
                let nameBytes = dirData[(pos + 33)..<(pos + 33 + nameLen)]
                // "." (0x00) / ".." (0x01) はスキップ
                if !(nameLen == 1 && (nameBytes.first == 0x00 || nameBytes.first == 0x01)) {
                    var name: String
                    if isJoliet {
                        name = String(data: nameBytes, encoding: .utf16BigEndian) ?? ""
                    } else {
                        name = String(data: nameBytes, encoding: .ascii) ?? ""
                    }
                    if let semi = name.firstIndex(of: ";") {
                        name = String(name[..<semi])
                    }
                    if name.hasSuffix(".") { name.removeLast() }
                    name = name.trimmingCharacters(in: .controlCharacters)

                    if !name.isEmpty {
                        let childPath = dirPath == "/" ? "/\(name)" : "\(dirPath)/\(name)"
                        let entry = VirtualEntry(
                            name: name,
                            path: childPath,
                            isDirectory: isDir,
                            size: UInt64(size),
                            isAudioTrack: false,
                            binByteOffset: 0,
                            startLba: UInt32(trackBaseFrame) + lba,
                            sectorStride: 2352,
                            dataOffsetInSector: dataOffset
                        )
                        registerEntry(entry)
                        if isDir {
                            parseDirectory(
                                dirPath: childPath,
                                extentLba: lba,
                                extentSize: size,
                                trackBaseFrame: trackBaseFrame,
                                dataOffset: dataOffset,
                                isJoliet: isJoliet,
                                depth: depth + 1
                            )
                        }
                    }
                }
            }
            pos += recLen
        }
    }

    private func registerEntry(_ entry: VirtualEntry) {
        let norm = normalize(entry.path)
        entriesByPath[norm] = entry
        if norm != "/" {
            let parent = parentPath(of: norm)
            var list = childrenByDir[parent] ?? []
            if !list.contains(where: { $0.path == norm }) {
                list.append(entry)
                childrenByDir[parent] = list
            }
        }
    }

    private func normalize(_ p: String) -> String {
        var s = p.removingPercentEncoding ?? p
        if !s.hasPrefix("/") { s = "/" + s }
        while s.count > 1 && s.hasSuffix("/") { s.removeLast() }
        return s
    }

    private func parentPath(of p: String) -> String {
        guard let idx = p.lastIndex(of: "/"), idx != p.startIndex else { return "/" }
        return String(p[..<idx])
    }

    private func readU32LE(_ data: Data, _ offset: Int) -> UInt32 {
        UInt32(data[offset]) |
        (UInt32(data[offset + 1]) << 8) |
        (UInt32(data[offset + 2]) << 16) |
        (UInt32(data[offset + 3]) << 24)
    }

    private static func parseMsf(_ s: String) -> Int? {
        let p = s.split(separator: ":")
        guard p.count == 3, let m = Int(p[0]), let sec = Int(p[1]), let f = Int(p[2]) else { return nil }
        return (m * 60 + sec) * 75 + f
    }

    private static func makeWavHeader(pcmDataSize: UInt32) -> Data {
        var d = Data(capacity: 44)
        func appendLE32(_ v: UInt32) { var x = v.littleEndian; d.append(Data(bytes: &x, count: 4)) }
        func appendLE16(_ v: UInt16) { var x = v.littleEndian; d.append(Data(bytes: &x, count: 2)) }
        d.append(contentsOf: [0x52, 0x49, 0x46, 0x46]) // "RIFF"
        appendLE32(pcmDataSize + 36)
        d.append(contentsOf: [0x57, 0x41, 0x56, 0x45]) // "WAVE"
        d.append(contentsOf: [0x66, 0x6D, 0x74, 0x20]) // "fmt "
        appendLE32(16)
        appendLE16(1)      // PCM
        appendLE16(2)      // Stereo
        appendLE32(44100)  // 44.1 kHz
        appendLE32(176400) // Byte rate
        appendLE16(4)      // Block align
        appendLE16(16)     // 16-bit
        d.append(contentsOf: [0x64, 0x61, 0x74, 0x61]) // "data"
        appendLE32(pcmDataSize)
        return d
    }
}
