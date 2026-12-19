import AppKit
import CryptoKit
import Foundation
import ScsiCore
import SwiftUI

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        if let iconURL = Bundle.main.url(forResource: "AppIcon", withExtension: "icns"),
           let img = NSImage(contentsOf: iconURL) {
            NSApp.applicationIconImage = img
        } else if let img = NSImage(contentsOfFile: "Assets/AppIcon.icns") {
            NSApp.applicationIconImage = img
        }
        NSApp.activate(ignoringOtherApps: true)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }
}

struct CDMulatorKaiGUIApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate

    var body: some Scene {
        WindowGroup("CD Manipulator Kai (macOS arm64)") {
            MainView()
        }
    }
}

private final class CLICancelBox: @unchecked Sendable {
    let ptr: UnsafeMutablePointer<Bool>
    var interruptCount: Int = 0

    init() {
        ptr = UnsafeMutablePointer<Bool>.allocate(capacity: 1)
        ptr.initialize(to: false)
    }

    deinit {
        ptr.deinitialize(count: 1)
        ptr.deallocate()
    }
}

private final class CLIProgressBox {
    private var lastPrint = Date.distantPast
    private let startTime = Date()

    func onProgress(current: Int32, total: Int32, status: String) {
        let now = Date()
        guard current == total || now.timeIntervalSince(lastPrint) >= 0.15 else { return }
        lastPrint = now
        let pct = total > 0 ? (Double(current) * 100.0 / Double(total)) : 0.0
        let sec = Int(now.timeIntervalSince(startTime))
        let elapsed = String(format: "%02d:%02d:%02d", sec / 3600, (sec / 60) % 60, sec % 60)
        let pctStr = String(format: "%5.1f%%", pct)
        let line = "\r\u{001B}[K[\(elapsed)] \(pctStr) (\(current) / \(total) LBA) \(status)"
        fputs(line, stdout)
        fflush(stdout)
    }

    func onLog(level: Int32, message: String) {
        let prefix: String
        switch level {
        case Int32(CDM_LOG_ERROR): prefix = "[ERROR]"
        case Int32(CDM_LOG_WARN):  prefix = "[WARN ]"
        default:                   prefix = "[INFO ]"
        }
        fputs("\r\u{001B}[K\(prefix) \(message)\n", stdout)
        fflush(stdout)
    }
}

enum CLIRunner {
    static func run(arguments: [String]) -> Int32 {
        var driveIndex = 0
        var speed: Int32 = 0 // 0 = MAX
        var calcHash = true
        var openFinderOnMount = false

        enum Action {
            case help
            case list
            case toc
            case eject
            case ripIso(String)
            case ripBinCue(String)
            case mountCue(String)
            case unmountAll
            case hashFile(String)
        }

        var action: Action?
        var i = 0
        while i < arguments.count {
            let arg = arguments[i]
            switch arg {
            case "-h", "--help":
                action = .help
            case "-l", "--list":
                action = .list
            case "-t", "--toc", "--inspect":
                action = .toc
            case "--eject":
                action = .eject
            case "--unmount-all":
                action = .unmountAll
            case "--no-hash":
                calcHash = false
            case "--open":
                openFinderOnMount = true
            case "-d", "--drive":
                guard i + 1 < arguments.count, let idx = Int(arguments[i + 1]), idx >= 0 else {
                    fputs("エラー: --drive には 0 以上のドライブ番号を指定してください。\n", stderr)
                    return 2
                }
                driveIndex = idx
                i += 1
            case "-s", "--speed":
                guard i + 1 < arguments.count, let parsed = parseSpeed(arguments[i + 1]) else {
                    fputs("エラー: --speed には max, 8x, 4x, 1x (または正の整数) を指定してください。\n", stderr)
                    return 2
                }
                speed = parsed
                i += 1
            case "--rip-iso":
                guard i + 1 < arguments.count else {
                    fputs("エラー: --rip-iso の後に出力先 .iso パスを指定してください。\n", stderr)
                    return 2
                }
                action = .ripIso(expandPath(arguments[i + 1]))
                i += 1
            case "--rip-bincue":
                guard i + 1 < arguments.count else {
                    fputs("エラー: --rip-bincue の後に出力先 .cue パスを指定してください。\n", stderr)
                    return 2
                }
                action = .ripBinCue(expandPath(arguments[i + 1]))
                i += 1
            case "-m", "--mount":
                guard i + 1 < arguments.count else {
                    fputs("エラー: --mount の後に .cue ファイルのパスを指定してください。\n", stderr)
                    return 2
                }
                action = .mountCue(expandPath(arguments[i + 1]))
                i += 1
            case "--hash":
                guard i + 1 < arguments.count else {
                    fputs("エラー: --hash の後に対象ファイルのパスを指定してください。\n", stderr)
                    return 2
                }
                action = .hashFile(expandPath(arguments[i + 1]))
                i += 1
            default:
                fputs("不明なオプション: \(arg)\n\n", stderr)
                printUsage()
                return 2
            }
            i += 1
        }

        guard let selectedAction = action else {
            printUsage()
            return 0
        }

        switch selectedAction {
        case .help:
            printUsage()
            return 0

        case .list:
            let drives = fetchDrives()
            if drives.isEmpty {
                print("光学ドライブが見つかりませんでした。")
                return 1
            }
            for d in drives {
                let bsd = cStringFromTuple(d.bsd_name)
                let dev = bsd.isEmpty ? "メディア未挿入" : "/dev/\(bsd)"
                let title = [cStringFromTuple(d.vendor), cStringFromTuple(d.product), cStringFromTuple(d.revision)]
                    .filter { !$0.isEmpty }.joined(separator: " ")
                print("[\(d.index)] \(title) (\(dev))  [registry_id: \(d.registry_id)]")
            }
            return 0

        case .toc:
            guard let drive = resolveDrive(index: driveIndex) else { return 1 }
            return inspectDrive(drive)

        case .eject:
            guard let drive = resolveDrive(index: driveIndex) else { return 1 }
            var errBuf = [CChar](repeating: 0, count: 512)
            if cdm_eject_drive(drive.registry_id, &errBuf, errBuf.count) {
                print("ドライブ [\(driveIndex)] をイジェクトしました。")
                return 0
            } else {
                fputs("イジェクト失敗: \(String(cString: errBuf))\n", stderr)
                return 1
            }

        case .ripIso(let outPath):
            guard let drive = resolveDrive(index: driveIndex) else { return 1 }
            return runRip(drive: drive, outPath: outPath, isBinCue: false, speed: speed, calcHash: calcHash)

        case .ripBinCue(let outPath):
            guard let drive = resolveDrive(index: driveIndex) else { return 1 }
            return runRip(drive: drive, outPath: outPath, isBinCue: true, speed: speed, calcHash: calcHash)

        case .mountCue(let cuePath):
            return runMount(cuePath: cuePath, openFinder: openFinderOnMount)

        case .unmountAll:
            return unmountAllStale()

        case .hashFile(let filePath):
            return printHashes(for: filePath) ? 0 : 1
        }
    }

    private static func printUsage() {
        let bin = (CommandLine.arguments.first as NSString?)?.lastPathComponent ?? "CDMulatorKai"
        print("""
        CD Manipulator Kai (macOS arm64)
        引数なしで起動すると GUI モードで立ち上がります。

        使い方:
          \(bin) [オプション]

        ドライブ確認・操作:
          -l, --list                 光学ドライブ一覧を表示
          -t, --toc, --inspect       挿入されているディスクの種別とトラック一覧を表示
          -d, --drive <index>        使用するドライブ番号を指定 (既定: 0)
              --eject                ディスクトレイをイジェクト

        吸い出し (リッピング):
              --rip-iso <out.iso>    ISO9660 / DVD-ROM / BD-ROM を .iso として吸い出し
              --rip-bincue <out.cue> CD-DA混在 / 音楽CD / MODE2 を .bin + .cue として吸い出し
          -s, --speed <max|8x|4x|1x> 読み取り速度を指定 (既定: max)
              --no-hash              吸い出し完了後の SHA-1 / MD5 自動計算をスキップ
              --hash <file>          指定ファイルの SHA-1 / MD5 を単体計算して表示

        仮想マウント (WebDAV ユーザー空間マウント):
          -m, --mount <file.cue>     BIN+CUE をマウント (Ctrl+C で安全にアンマウントして終了)
              --open                 --mount 時に Finder でマウント先を自動的に開く
              --unmount-all          ~/.cdm-mounts 配下のマウントをすべて解除

        使用例:
          \(bin) --list
          \(bin) --toc
          \(bin) --speed 8x --rip-bincue ~/Desktop/DISC_IMAGE.cue
          \(bin) --rip-iso ~/Desktop/DISC_IMAGE.iso
          \(bin) --mount ~/Desktop/DISC_IMAGE.cue --open
        """)
    }

    private static func parseSpeed(_ raw: String) -> Int32? {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if s == "max" || s == "0" { return 0 }
        if s.hasSuffix("x") { s.removeLast() }
        guard let v = Int32(s), v > 0, v < 255 else { return nil }
        return v
    }

    private static func expandPath(_ raw: String) -> String {
        let expanded = (raw as NSString).expandingTildeInPath
        return URL(fileURLWithPath: expanded).path
    }

    private static func fetchDrives() -> [CDMDriveInfo] {
        var raw = [CDMDriveInfo](repeating: CDMDriveInfo(), count: 16)
        let count = Int(min(cdm_list_drives(&raw, 16), 16))
        return count > 0 ? Array(raw.prefix(count)) : []
    }

    private static func resolveDrive(index: Int) -> CDMDriveInfo? {
        let drives = fetchDrives()
        if drives.isEmpty {
            fputs("エラー: 光学ドライブが検出されませんでした。\n", stderr)
            return nil
        }
        guard index < drives.count else {
            fputs("エラー: ドライブ番号 \(index) は範囲外です (検出数: \(drives.count))。\n", stderr)
            return nil
        }
        return drives[index]
    }

    private static func discKindLabel(_ kind: Int32) -> String {
        switch kind {
        case Int32(CDM_DISC_ISO9660): return "ISO9660 データCD (MODE1)"
        case Int32(CDM_DISC_MIXED):   return "CD-DA ハイブリッド混在CD (BIN+CUE推奨)"
        case Int32(CDM_DISC_AUDIO):   return "音楽CD / CD-DA (BIN+CUE推奨)"
        case Int32(CDM_DISC_MODE2):   return "MODE2 / XA ディスク (BIN+CUE推奨)"
        case Int32(CDM_DISC_DVD_BD):  return "データ DVD-ROM / BD-ROM (ISO推奨)"
        default:                      return "ディスク未認識"
        }
    }

    private static func inspectDrive(_ drive: CDMDriveInfo) -> Int32 {
        var toc = CDMTocInfo()
        var errBuf = [CChar](repeating: 0, count: 512)
        guard cdm_inspect_disc(drive.registry_id, &toc, &errBuf, errBuf.count) else {
            fputs("TOC読み取り失敗: \(String(cString: errBuf))\n", stderr)
            return 1
        }
        let vol = cStringFromTuple(toc.volume_id)
        print("ディスク種別 : \(discKindLabel(toc.disc_kind))")
        print("Volume ID    : \(vol.isEmpty ? "(なし)" : vol)")
        print("Lead-out LBA : \(toc.leadout_lba)")
        print("----------------------------------------------------------------------")
        print("Tr  種類             開始(MSF)   長さ(MSF)   LBA範囲             推定サイズ")
        print("----------------------------------------------------------------------")

        let count = Int(min(toc.track_count, 100))
        withUnsafePointer(to: toc.tracks) { ptr in
            let base = UnsafeRawPointer(ptr).assumingMemoryBound(to: CDMTrackInfo.self)
            for idx in 0..<count {
                let t = base[idx]
                let item = TrackItem(
                    id: Int(t.track_no),
                    trackNo: Int(t.track_no),
                    session: Int(t.session),
                    isData: t.is_data != 0,
                    trackMode: Int(t.track_mode),
                    startLba: Int(t.start_lba),
                    endLba: Int(t.end_lba)
                )
                let trStr = String(format: "%02d", item.trackNo)
                let typeStr = item.typeLabel.padding(toLength: 15, withPad: " ", startingAt: 0)
                let lbaRange = "\(item.startLba) .. \(max(item.startLba, item.endLba - 1))"
                    .padding(toLength: 18, withPad: " ", startingAt: 0)
                print("\(trStr)  \(typeStr)  \(item.startMsf)   \(item.durationMsf)   \(lbaRange)  \(item.sizeMB)")
            }
        }
        return 0
    }

    private static func runRip(drive: CDMDriveInfo, outPath: String, isBinCue: Bool, speed: Int32, calcHash: Bool) -> Int32 {
        let speedLabel = speed == 0 ? "MAX" : "\(speed)x"
        print("吸い出し開始 [形式: \(isBinCue ? "BIN+CUE" : "ISO"), 速度: \(speedLabel)] -> \(outPath)")

        let cancelBox = CLICancelBox()
        signal(SIGINT, SIG_IGN)
        let sigSrc = DispatchSource.makeSignalSource(signal: SIGINT, queue: .global())
        sigSrc.setEventHandler {
            cancelBox.interruptCount += 1
            if cancelBox.interruptCount == 1 {
                cancelBox.ptr.pointee = true
                fputs("\n[WARN ] Ctrl+C を検出: 安全に中断しドライブの排他ロックを解放しています...\n", stderr)
            } else {
                fputs("\n強制終了します。\n", stderr)
                exit(130)
            }
        }
        sigSrc.resume()
        defer { sigSrc.cancel() }

        let progressBox = CLIProgressBox()
        let progressThunk: CDMProgressFn = { cur, tot, statusCStr, rawCtx in
            guard let rawCtx else { return }
            let box = Unmanaged<CLIProgressBox>.fromOpaque(rawCtx).takeUnretainedValue()
            let st = statusCStr.map { String(cString: $0) } ?? ""
            box.onProgress(current: cur, total: tot, status: st)
        }
        let logThunk: CDMLogFn = { level, msgCStr, rawCtx in
            guard let rawCtx, let msgCStr else { return }
            let box = Unmanaged<CLIProgressBox>.fromOpaque(rawCtx).takeUnretainedValue()
            box.onLog(level: level, message: String(cString: msgCStr))
        }

        var errBuf = [CChar](repeating: 0, count: 512)
        let ok = withExtendedLifetime(progressBox) {
            let opaque = Unmanaged.passUnretained(progressBox).toOpaque()
            if isBinCue {
                return cdm_rip_bincue(
                    drive.registry_id, outPath, speed, cancelBox.ptr, progressThunk, logThunk, opaque, &errBuf, errBuf.count
                )
            } else {
                return cdm_rip_iso9660(
                    drive.registry_id, outPath, speed, cancelBox.ptr, progressThunk, logThunk, opaque, &errBuf, errBuf.count
                )
            }
        }
        print("")

        guard ok else {
            let msg = String(cString: errBuf)
            fputs("エラー: \(msg.isEmpty ? "吸い出しが中断または失敗しました。" : msg)\n", stderr)
            return cancelBox.ptr.pointee ? 130 : 1
        }

        if calcHash {
            let hashTarget: String
            if isBinCue {
                let candidate = URL(fileURLWithPath: outPath).deletingPathExtension().appendingPathExtension("bin").path
                hashTarget = FileManager.default.fileExists(atPath: candidate) ? candidate : (outPath + ".bin")
            } else {
                hashTarget = outPath
            }
            _ = printHashes(for: hashTarget)
        }
        print("完了しました。")
        return 0
    }

    @discardableResult
    private static func printHashes(for filePath: String) -> Bool {
        guard FileManager.default.fileExists(atPath: filePath) else {
            fputs("エラー: ハッシュ計算対象ファイルが見つかりません: \(filePath)\n", stderr)
            return false
        }
        print("ハッシュ値 (SHA-1 / MD5) を計算中: \(filePath)")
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
            print("SHA-1: \(sha1Hex)")
            print("MD5  : \(md5Hex)")
            return true
        } catch {
            fputs("ハッシュ計算エラー: \(error.localizedDescription)\n", stderr)
            return false
        }
    }

    private static func runMount(cuePath: String, openFinder: Bool) -> Int32 {
        let cueURL = URL(fileURLWithPath: cuePath)
        guard FileManager.default.fileExists(atPath: cueURL.path) else {
            fputs("エラー: CUEファイルが見つかりません: \(cueURL.path)\n", stderr)
            return 1
        }

        let mounter = CueMounter()
        do {
            let mp = try mounter.mount(cueURL: cueURL)
            print("BIN+CUE をマウントしました: \(mp.path)")
            if let items = try? FileManager.default.contentsOfDirectory(atPath: mp.path) {
                print("ルート項目数: \(items.count) 項目 (\(items.prefix(6).joined(separator: ", "))\(items.count > 6 ? " ..." : ""))")
            }
            if openFinder {
                NSWorkspace.shared.open(mp)
            }
            print("マウントを維持しています。アンマウントして終了するには Ctrl+C を押してください...")

            let doneSem = DispatchSemaphore(value: 0)
            signal(SIGINT, SIG_IGN)
            signal(SIGTERM, SIG_IGN)
            let sigInt = DispatchSource.makeSignalSource(signal: SIGINT, queue: .global())
            let sigTerm = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .global())
            sigInt.setEventHandler { doneSem.signal() }
            sigTerm.setEventHandler { doneSem.signal() }
            sigInt.resume()
            sigTerm.resume()

            doneSem.wait()
            sigInt.cancel()
            sigTerm.cancel()

            print("\nアンマウントしています...")
            mounter.unmount()
            print("アンマウント完了: \(mp.path)")
            return 0
        } catch {
            fputs("マウントエラー: \(error.localizedDescription)\n", stderr)
            mounter.unmount()
            return 1
        }
    }

    private static func unmountAllStale() -> Int32 {
        let baseDir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".cdm-mounts", isDirectory: true)
        guard let dirs = try? FileManager.default.contentsOfDirectory(at: baseDir, includingPropertiesForKeys: nil) else {
            print("マウント中のボリュームはありません。")
            return 0
        }
        for dir in dirs {
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/sbin/umount")
            proc.arguments = [dir.path]
            try? proc.run()
            proc.waitUntilExit()
            try? FileManager.default.removeItem(at: dir)
            print("解除: \(dir.path)")
        }
        return 0
    }
}

@main
enum CDMulatorEntry {
    static func main() {
        let args = Array(CommandLine.arguments.dropFirst())
        if shouldRunCLI(args) {
            exit(CLIRunner.run(arguments: args))
        }
        CDMulatorKaiGUIApp.main()
    }

    private static func shouldRunCLI(_ args: [String]) -> Bool {
        var i = 0
        while i < args.count {
            let a = args[i]
            if a.hasPrefix("-psn_") {
                i += 1
                continue
            }
            if a == "-NSDocumentRevisionsDebugMode" || a == "-ApplePersistenceIgnoreState" {
                i += 2
                continue
            }
            return true
        }
        return false
    }
}
