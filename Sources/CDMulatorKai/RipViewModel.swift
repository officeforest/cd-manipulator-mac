import AppKit
import CryptoKit
import Foundation
import ScsiCore

func cStringFromTuple<T>(_ tuple: T) -> String {
    withUnsafePointer(to: tuple) { ptr in
        ptr.withMemoryRebound(to: CChar.self, capacity: MemoryLayout<T>.size) {
            String(cString: $0)
        }
    }
}

struct DriveItem: Identifiable, Hashable {
    let id: UInt64
    let index: Int
    let vendor: String
    let product: String
    let revision: String
    let bsdName: String

    var displayName: String {
        let bsd = bsdName.isEmpty ? "メディア未挿入" : "/dev/\(bsdName)"
        let title = [vendor, product, revision].filter { !$0.isEmpty }.joined(separator: " ")
        return "\(title) (\(bsd))"
    }
}

struct TrackItem: Identifiable, Sendable {
    let id: Int
    let trackNo: Int
    let session: Int
    let isData: Bool
    let trackMode: Int
    let startLba: Int
    let endLba: Int

    var lengthSectors: Int { max(0, endLba - startLba) }

    var typeLabel: String {
        if !isData { return "Audio (CD-DA)" }
        return trackMode == 2 ? "Data (MODE2)" : "Data (MODE1)"
    }

    var startMsf: String { Self.formatMsf(startLba + 150) }
    var durationMsf: String { Self.formatMsf(lengthSectors) }
    var sizeMB: String {
        let sectorSize = (!isData || trackMode == 2) ? 2352.0 : 2048.0
        return String(format: "%.2f MB", (Double(lengthSectors) * sectorSize) / (1024.0 * 1024.0))
    }

    static func formatMsf(_ frames: Int) -> String {
        let m = frames / 4500
        let s = (frames / 75) % 60
        let f = frames % 75
        return String(format: "%02d:%02d.%02d", m, s, f)
    }
}

struct LogEntry: Identifiable {
    let id = UUID()
    let timestamp: String
    let level: Int32
    let message: String
}

final class RipCallbackContext {
    let onProgress: (Int32, Int32, String) -> Void
    let onLog: (Int32, String) -> Void
    private var lastUpdate = Date.distantPast

    init(onProgress: @escaping (Int32, Int32, String) -> Void,
         onLog: @escaping (Int32, String) -> Void) {
        self.onProgress = onProgress
        self.onLog = onLog
    }

    func reportProgress(current: Int32, total: Int32, status: String) {
        let now = Date()
        if current == total || now.timeIntervalSince(lastUpdate) >= 0.08 {
            lastUpdate = now
            onProgress(current, total, status)
        }
    }
}

@MainActor
final class RipViewModel: ObservableObject {
    @Published var drives: [DriveItem] = []
    @Published var selectedDriveId: UInt64?
    @Published var tracks: [TrackItem] = []
    @Published var discKind: Int32 = Int32(CDM_DISC_NONE)
    @Published var volumeId: String = ""
    @Published var leadoutLba: Int = 0
    @Published var isBusy: Bool = false
    @Published var isRipping: Bool = false
    @Published var progressFraction: Double = 0.0
    @Published var statusText: String = "待機中"
    @Published var elapsedText: String = "00:00:00"
    @Published var logs: [LogEntry] = []
    @Published var mountedVolumePath: String? = nil
    @Published var selectedSpeed: Int32 = 0 // 0=MAX, 8, 4, 1

    private var cancelPtr: UnsafeMutablePointer<Bool>?
    private var elapsedTimer: Timer?
    private var ripStartDate: Date?
    private let mounter = CueMounter()

    var discKindBadge: String {
        switch discKind {
        case Int32(CDM_DISC_ISO9660): return "ISO9660 データCD (MODE1)"
        case Int32(CDM_DISC_MIXED):   return "CD-DA ハイブリッド混在CD (BIN+CUE推奨)"
        case Int32(CDM_DISC_AUDIO):   return "音楽CD / CD-DA (BIN+CUE推奨)"
        case Int32(CDM_DISC_MODE2):   return "MODE2 / XA ディスク (BIN+CUE推奨)"
        case Int32(CDM_DISC_DVD_BD):  return "データ DVD-ROM / BD-ROM (ISO推奨)"
        default:                      return "ディスク未認識"
        }
    }

    var canRipIso: Bool {
        !isBusy && selectedDriveId != nil &&
        (discKind == Int32(CDM_DISC_ISO9660) || discKind == Int32(CDM_DISC_MIXED) || discKind == Int32(CDM_DISC_DVD_BD))
    }

    var canRipBinCue: Bool {
        !isBusy && selectedDriveId != nil && discKind != Int32(CDM_DISC_NONE) && discKind != Int32(CDM_DISC_DVD_BD)
    }

    var preferBinCue: Bool {
        discKind == Int32(CDM_DISC_MIXED) ||
        discKind == Int32(CDM_DISC_AUDIO) ||
        discKind == Int32(CDM_DISC_MODE2)
    }

    func appendLog(level: Int32 = Int32(CDM_LOG_INFO), _ message: String) {
        let df = DateFormatter()
        df.dateFormat = "HH:mm:ss"
        logs.append(LogEntry(timestamp: df.string(from: Date()), level: level, message: message))
    }

    func refreshDrives() {
        var rawDrives = [CDMDriveInfo](repeating: CDMDriveInfo(), count: 16)
        let count = cdm_list_drives(&rawDrives, 16)
        let items: [DriveItem] = (0..<Int(min(count, 16))).map { i in
            let d = rawDrives[i]
            return DriveItem(
                id: d.registry_id,
                index: Int(d.index),
                vendor: cStringFromTuple(d.vendor),
                product: cStringFromTuple(d.product),
                revision: cStringFromTuple(d.revision),
                bsdName: cStringFromTuple(d.bsd_name)
            )
        }
        drives = items
        if selectedDriveId == nil || !items.contains(where: { $0.id == selectedDriveId }) {
            selectedDriveId = items.first?.id
        }
        appendLog("光学ドライブ検出数: \(items.count)")
        if let id = selectedDriveId {
            recognizeDisc(driveId: id)
        }
    }

    func recognizeDisc(driveId: UInt64? = nil) {
        guard let targetId = driveId ?? selectedDriveId, !isBusy else { return }
        isBusy = true
        statusText = "TOCを読み取り中..."
        tracks = []
        discKind = Int32(CDM_DISC_NONE)
        volumeId = ""

        Task.detached {
            var rawToc = CDMTocInfo()
            var errBuf = [CChar](repeating: 0, count: 512)
            let ok = cdm_inspect_disc(targetId, &rawToc, &errBuf, errBuf.count)
            let errMsg = String(cString: errBuf)

            var parsedTracks: [TrackItem] = []
            if ok {
                let count = Int(rawToc.track_count)
                withUnsafePointer(to: rawToc.tracks) { ptr in
                    let base = UnsafeRawPointer(ptr).assumingMemoryBound(to: CDMTrackInfo.self)
                    for i in 0..<min(count, 100) {
                        let t = base[i]
                        parsedTracks.append(TrackItem(
                            id: Int(t.track_no),
                            trackNo: Int(t.track_no),
                            session: Int(t.session),
                            isData: t.is_data != 0,
                            trackMode: Int(t.track_mode),
                            startLba: Int(t.start_lba),
                            endLba: Int(t.end_lba)
                        ))
                    }
                }
            }
            let finalTracks = parsedTracks
            let finalDiscKind = rawToc.disc_kind
            let finalLeadout = Int(rawToc.leadout_lba)
            let vol = cStringFromTuple(rawToc.volume_id)

            await MainActor.run {
                self.isBusy = false
                if ok {
                    self.tracks = finalTracks
                    self.discKind = finalDiscKind
                    self.volumeId = vol
                    self.leadoutLba = finalLeadout
                    self.statusText = "TOC認識完了 (\(finalTracks.count) トラック)"
                    self.appendLog("TOC認識完了: \(self.discKindBadge) / Volume: \(vol.isEmpty ? "(なし)" : vol)")
                } else {
                    self.statusText = "ディスク未認識"
                    self.appendLog(level: Int32(CDM_LOG_WARN), errMsg.isEmpty ? "TOCを読み取れませんでした。" : errMsg)
                }
            }
        }
    }

    func ejectSelectedDrive() {
        guard let targetId = selectedDriveId, !isBusy else { return }
        isBusy = true
        statusText = "イジェクト中..."
        Task.detached {
            var errBuf = [CChar](repeating: 0, count: 512)
            let ok = cdm_eject_drive(targetId, &errBuf, errBuf.count)
            let errMsg = String(cString: errBuf)
            await MainActor.run {
                self.isBusy = false
                if ok {
                    self.tracks = []
                    self.discKind = Int32(CDM_DISC_NONE)
                    self.volumeId = ""
                    self.statusText = "イジェクト完了"
                    self.appendLog("ディスクトレイをイジェクトしました。")
                } else {
                    self.statusText = "イジェクト失敗"
                    self.appendLog(level: Int32(CDM_LOG_ERROR), errMsg)
                }
            }
        }
    }

    func promptAndRipIso() {
        guard let targetId = selectedDriveId, canRipIso else { return }
        let panel = NSSavePanel()
        panel.title = "ISO9660 イメージの保存先を選択"
        panel.allowedContentTypes = [.init(filenameExtension: "iso")!]
        let baseName = volumeId.isEmpty ? "disc" : volumeId.replacingOccurrences(of: "/", with: "_")
        panel.nameFieldStringValue = "\(baseName).iso"
        guard panel.runModal() == .OK, let outUrl = panel.url else { return }
        startRip(driveId: targetId, outputPath: outUrl.path, isBinCue: false)
    }

    func promptAndRipBinCue() {
        guard let targetId = selectedDriveId, canRipBinCue else { return }
        let panel = NSSavePanel()
        panel.title = "BIN + CUE の保存先 (.cue) を選択"
        panel.allowedContentTypes = [.init(filenameExtension: "cue")!]
        let baseName = volumeId.isEmpty ? "disc" : volumeId.replacingOccurrences(of: "/", with: "_")
        panel.nameFieldStringValue = "\(baseName).cue"
        guard panel.runModal() == .OK, let outUrl = panel.url else { return }
        startRip(driveId: targetId, outputPath: outUrl.path, isBinCue: true)
    }

    func promptAndMountCue() {
        let panel = NSOpenPanel()
        panel.title = "マウントする .cue ファイルを選択"
        panel.allowedContentTypes = [.init(filenameExtension: "cue")!]
        panel.canChooseDirectories = false
        guard panel.runModal() == .OK, let cueUrl = panel.url else { return }
        do {
            let mp = try mounter.mount(cueURL: cueUrl)
            mountedVolumePath = mp.path
            appendLog("BIN+CUE をマウントしました: \(mp.path)")
            NSWorkspace.shared.open(mp)
        } catch {
            appendLog(level: Int32(CDM_LOG_ERROR), "マウントエラー: \(error.localizedDescription)")
        }
    }

    func unmountCue() {
        mounter.unmount()
        if let old = mountedVolumePath {
            appendLog("アンマウントしました: \(old)")
        }
        mountedVolumePath = nil
    }

    deinit {
        mounter.unmount()
    }

    private func startRip(driveId: UInt64, outputPath: String, isBinCue: Bool) {
        let speed = selectedSpeed
        isBusy = true
        isRipping = true
        progressFraction = 0.0
        statusText = "吸い出し準備中..."
        startElapsedTimer()

        let flagPtr = UnsafeMutablePointer<Bool>.allocate(capacity: 1)
        flagPtr.initialize(to: false)
        self.cancelPtr = flagPtr

        Task.detached {
            let ctx = RipCallbackContext(
                onProgress: { cur, tot, status in
                    Task { @MainActor in
                        self.progressFraction = tot > 0 ? Double(cur) / Double(tot) : 0
                        self.statusText = "\(status)  (\(cur) / \(tot) LBA)"
                    }
                },
                onLog: { level, msg in
                    Task { @MainActor in
                        self.appendLog(level: level, msg)
                    }
                }
            )

            let progressThunk: CDMProgressFn = { cur, tot, statusCStr, rawCtx in
                guard let rawCtx else { return }
                let box = Unmanaged<RipCallbackContext>.fromOpaque(rawCtx).takeUnretainedValue()
                let st = statusCStr.map { String(cString: $0) } ?? ""
                box.reportProgress(current: cur, total: tot, status: st)
            }

            let logThunk: CDMLogFn = { level, msgCStr, rawCtx in
                guard let rawCtx, let msgCStr else { return }
                let box = Unmanaged<RipCallbackContext>.fromOpaque(rawCtx).takeUnretainedValue()
                box.onLog(level, String(cString: msgCStr))
            }

            var errBuf = [CChar](repeating: 0, count: 512)
            let ok = withExtendedLifetime(ctx) {
                let opaque = Unmanaged.passUnretained(ctx).toOpaque()
                if isBinCue {
                    return cdm_rip_bincue(
                        driveId, outputPath, speed, flagPtr, progressThunk, logThunk, opaque, &errBuf, errBuf.count
                    )
                } else {
                    return cdm_rip_iso9660(
                        driveId, outputPath, speed, flagPtr, progressThunk, logThunk, opaque, &errBuf, errBuf.count
                    )
                }
            }
            let errMsg = String(cString: errBuf)

            flagPtr.deinitialize(count: 1)
            flagPtr.deallocate()

            await MainActor.run {
                self.cancelPtr = nil
                self.stopElapsedTimer()
                self.isRipping = false
                self.isBusy = false
                if ok {
                    self.progressFraction = 1.0
                    self.statusText = "ハッシュ値 (SHA-1 / MD5) を計算中..."
                    let hashTarget = isBinCue ? String(outputPath.dropLast(4)) + ".bin" : outputPath
                    self.computeHashes(for: hashTarget, doneLabel: isBinCue ? "BIN+CUE 吸い出し完了" : "ISO 吸い出し完了")
                } else {
                    self.statusText = errMsg.isEmpty ? "エラー終了" : errMsg
                }
            }
        }
    }


    private func computeHashes(for filePath: String, doneLabel: String) {
        Task.detached {
            do {
                let handle = try FileHandle(forReadingFrom: URL(fileURLWithPath: filePath))
                defer { try? handle.close() }
                var sha1 = Insecure.SHA1()
                var md5 = Insecure.MD5()
                while true {
                    let chunk = try handle.read(upToCount: 4 * 1024 * 1024) ?? Data()
                    if chunk.isEmpty { break }
                    sha1.update(data: chunk)
                    md5.update(data: chunk)
                }
                let sha1Hex = sha1.finalize().map { String(format: "%02x", $0) }.joined()
                let md5Hex = md5.finalize().map { String(format: "%02x", $0) }.joined()
                await MainActor.run {
                    self.appendLog("SHA-1: \(sha1Hex)")
                    self.appendLog("MD5  : \(md5Hex)")
                    self.statusText = doneLabel
                }
            } catch {
                await MainActor.run {
                    self.appendLog(level: Int32(CDM_LOG_WARN), "ハッシュ計算スキップ: \(error.localizedDescription)")
                    self.statusText = doneLabel
                }
            }
        }
    }

    func cancelRip() {
        cancelPtr?.pointee = true
        statusText = "キャンセル要求中..."
    }

    private func startElapsedTimer() {
        ripStartDate = Date()
        elapsedText = "00:00:00"
        elapsedTimer?.invalidate()
        elapsedTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, let start = self.ripStartDate else { return }
                let sec = Int(Date().timeIntervalSince(start))
                self.elapsedText = String(format: "%02d:%02d:%02d", sec / 3600, (sec / 60) % 60, sec % 60)
            }
        }
    }

    private func stopElapsedTimer() {
        elapsedTimer?.invalidate()
        elapsedTimer = nil
    }
}
