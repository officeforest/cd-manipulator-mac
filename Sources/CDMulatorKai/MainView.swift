import ScsiCore
import SwiftUI

struct MainView: View {
    @StateObject private var vm = RipViewModel()

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            // 1. ドライブ選択バー
            HStack(spacing: 10) {
                Text("ドライブ:")
                    .fontWeight(.semibold)

                Picker("", selection: $vm.selectedDriveId) {
                    if vm.drives.isEmpty {
                        Text("光学ドライブが見つかりません").tag(Optional<UInt64>.none)
                    } else {
                        ForEach(vm.drives) { drive in
                            Text(drive.displayName).tag(Optional(drive.id))
                        }
                    }
                }
                .labelsHidden()
                .disabled(vm.isBusy)
                .onChange(of: vm.selectedDriveId) { newId in
                    if let newId { vm.recognizeDisc(driveId: newId) }
                }

                Button("再検出") { vm.refreshDrives() }
                    .disabled(vm.isBusy)

                Button("TOC再読込") { vm.recognizeDisc() }
                    .disabled(vm.isBusy || vm.selectedDriveId == nil)

                Button("イジェクト") { vm.ejectSelectedDrive() }
                    .disabled(vm.isBusy || vm.selectedDriveId == nil)

                Divider().frame(height: 18)

                if vm.mountedVolumePath != nil {
                    Button("アンマウント") { vm.unmountCue() }
                } else {
                    Button("BIN+CUEマウント...") { vm.promptAndMountCue() }
                }
            }

            // 2. ディスク種別サマリ & アクションボタン
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 8) {
                        Text("種別:")
                            .foregroundColor(.secondary)
                        Text(vm.discKindBadge)
                            .fontWeight(.medium)
                    }
                    if !vm.volumeId.isEmpty || vm.leadoutLba > 0 {
                        Text("Volume ID: \(vm.volumeId.isEmpty ? "-" : vm.volumeId)   |   Lead-out LBA: \(vm.leadoutLba)")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                }
                Spacer()

                Picker("速度:", selection: $vm.selectedSpeed) {
                    Text("MAX").tag(Int32(0))
                    Text("8x").tag(Int32(8))
                    Text("4x").tag(Int32(4))
                    Text("1x").tag(Int32(1))
                }
                .frame(width: 110)
                .disabled(vm.isBusy)

                if vm.isRipping {
                    Button(role: .destructive) {
                        vm.cancelRip()
                    } label: {
                        Text("キャンセル")
                            .frame(minWidth: 100)
                    }
                } else {
                    HStack(spacing: 8) {
                        if vm.preferBinCue {
                            Button("ISO抽出...") { vm.promptAndRipIso() }
                                .disabled(!vm.canRipIso)
                            Button {
                                vm.promptAndRipBinCue()
                            } label: {
                                Label("BIN+CUEとして吸い出し...", systemImage: "opticaldisc.fill")
                                    .padding(.horizontal, 6)
                            }
                            .buttonStyle(.borderedProminent)
                            .disabled(!vm.canRipBinCue)
                        } else {
                            Button("BIN+CUEとして吸い出し...") { vm.promptAndRipBinCue() }
                                .disabled(!vm.canRipBinCue)
                            Button {
                                vm.promptAndRipIso()
                            } label: {
                                Label("ISOとして吸い出し...", systemImage: "opticaldisc")
                                    .padding(.horizontal, 6)
                            }
                            .buttonStyle(.borderedProminent)
                            .disabled(!vm.canRipIso)
                        }
                    }
                }
            }
            .padding(10)
            .background(Color(nsColor: .controlBackgroundColor))
            .cornerRadius(8)

            // 3. TOC トラックリスト
            Table(vm.tracks) {
                TableColumn("Tr") { t in
                    Text(String(format: "%02d", t.trackNo))
                        .monospacedDigit()
                }
                .width(36)

                TableColumn("種類") { t in
                    Text(t.typeLabel)
                }
                .width(120)

                TableColumn("開始 (MSF)") { t in
                    Text(t.startMsf).monospacedDigit()
                }
                .width(90)

                TableColumn("長さ (MSF)") { t in
                    Text(t.durationMsf).monospacedDigit()
                }
                .width(90)

                TableColumn("LBA範囲") { t in
                    Text("\(t.startLba) .. \(max(t.startLba, t.endLba - 1))")
                        .monospacedDigit()
                }
                .width(140)

                TableColumn("推定サイズ") { t in
                    Text(t.sizeMB).monospacedDigit()
                }
                .width(95)
            }
            .frame(minHeight: 180)

            // 4. 進捗バー & 経過時間
            VStack(alignment: .leading, spacing: 6) {
                ProgressView(value: vm.progressFraction, total: 1.0)
                HStack {
                    Text(vm.statusText)
                        .font(.callout)
                        .lineLimit(1)
                    Spacer()
                    Text(String(format: "%.1f%%   経過: %@", vm.progressFraction * 100.0, vm.elapsedText))
                        .font(.callout)
                        .monospacedDigit()
                        .foregroundColor(.secondary)
                }
            }

            // 5. ログコンソール
            VStack(alignment: .leading, spacing: 4) {
                Text("ログ")
                    .font(.caption)
                    .foregroundColor(.secondary)
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 3) {
                            ForEach(vm.logs) { entry in
                                Text("[\(entry.timestamp)] \(entry.message)")
                                    .font(.system(size: 11, design: .monospaced))
                                    .foregroundColor(colorForLevel(entry.level))
                                    .textSelection(.enabled)
                                    .id(entry.id)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(6)
                    }
                    .background(Color(nsColor: .textBackgroundColor))
                    .cornerRadius(6)
                    .frame(height: 130)
                    .onChange(of: vm.logs.count) { _ in
                        if let last = vm.logs.last {
                            proxy.scrollTo(last.id, anchor: .bottom)
                        }
                    }
                }
            }
        }
        .padding(16)
        .frame(minWidth: 700, minHeight: 540)
        .onAppear {
            vm.refreshDrives()
        }
    }

    private func colorForLevel(_ level: Int32) -> Color {
        switch level {
        case Int32(CDM_LOG_ERROR): return .red
        case Int32(CDM_LOG_WARN):  return .orange
        default:                   return .primary
        }
    }
}
