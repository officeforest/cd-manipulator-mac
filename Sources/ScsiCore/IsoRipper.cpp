#include "IsoRipper.h"
#include "MacScsiDriver.h"
#include "TocReader.h"

#include <algorithm>
#include <cstdio>
#include <cstring>
#include <fcntl.h>
#include <sys/stat.h>
#include <unistd.h>
#include <vector>

namespace cdm {

namespace {

constexpr int32_t kIsoSectorBytes = 2048;
constexpr int32_t kBatchSectors   = 24; // 49,152 bytes (< 64 KiB USBブリッジ転送上限)

void emitLog(CDMLogFn fn, void* ctx, int32_t level, const char* fmt, ...) {
    if (!fn) return;
    char buf[512];
    va_list args;
    va_start(args, fmt);
    std::vsnprintf(buf, sizeof(buf), fmt, args);
    va_end(args);
    fn(level, buf, ctx);
}

bool read10(MacScsiDriver& driver, int32_t lba, int32_t count, void* dst, uint8_t sense[32]) {
    uint8_t cdb[10] = {};
    cdb[0] = 0x28; // READ (10)
    uint32_t u = static_cast<uint32_t>(lba);
    cdb[2] = static_cast<uint8_t>(u >> 24);
    cdb[3] = static_cast<uint8_t>(u >> 16);
    cdb[4] = static_cast<uint8_t>(u >> 8);
    cdb[5] = static_cast<uint8_t>(u);
    cdb[7] = static_cast<uint8_t>((count >> 8) & 0xFF);
    cdb[8] = static_cast<uint8_t>(count & 0xFF);
    uint32_t timeout = (count > 1) ? 15000 : 20000;
    return driver.exactRead(cdb, 10, dst, static_cast<uint32_t>(count * kIsoSectorBytes), timeout, sense, nullptr);
}

bool writeAll(int fd, const uint8_t* data, size_t len) {
    size_t written = 0;
    while (written < len) {
        ssize_t n = ::write(fd, data + written, len - written);
        if (n <= 0) return false;
        written += static_cast<size_t>(n);
    }
    return true;
}

} // namespace

bool ripIso9660Track(
    uint64_t registryId,
    const std::string& outputIsoPath,
    int32_t readSpeed,
    const volatile bool* cancelFlag,
    CDMProgressFn progressCb,
    CDMLogFn logCb,
    void* cbCtx,
    std::string& outError
) {
    MacScsiDriver driver;
    emitLog(logCb, cbCtx, CDM_LOG_INFO, "ドライブをアンマウントし、IOKit排他アクセスを取得しています...");
    if (!driver.open(registryId, true, outError)) {
        emitLog(logCb, cbCtx, CDM_LOG_ERROR, "%s", outError.c_str());
        return false;
    }

    CDMTocInfo toc{};
    if (!readDiscTocAndClassify(driver, toc, outError)) {
        emitLog(logCb, cbCtx, CDM_LOG_ERROR, "%s", outError.c_str());
        return false;
    }

    if (toc.disc_kind == CDM_DISC_AUDIO) {
        outError = "音楽CD (CD-DA) は ISO9660 (.iso) 形式では保存できません（Phase 2の BIN+CUE 対応対象）。";
        emitLog(logCb, cbCtx, CDM_LOG_ERROR, "%s", outError.c_str());
        return false;
    }
    if (toc.disc_kind == CDM_DISC_MODE2) {
        outError = "MODE2/XA ディスクは 2048バイトISO化するとデータが破損するため BIN+CUE が必要です（Phase 2対応対象）。";
        emitLog(logCb, cbCtx, CDM_LOG_ERROR, "%s", outError.c_str());
        return false;
    }

    // データトラックを探す (通常 Track 1)
    int dataTrackIdx = -1;
    for (int i = 0; i < toc.track_count; ++i) {
        if (toc.tracks[i].is_data && toc.tracks[i].track_mode == 1) {
            dataTrackIdx = i;
            break;
        }
    }
    if (dataTrackIdx < 0) {
        outError = "吸い出し可能な MODE1 データトラックが見つかりませんでした。";
        emitLog(logCb, cbCtx, CDM_LOG_ERROR, "%s", outError.c_str());
        return false;
    }

    if (toc.disc_kind == CDM_DISC_MIXED) {
        emitLog(logCb, cbCtx, CDM_LOG_WARN,
                "注意: CD-DA混在ハイブリッド盤です。Track %02d のデータ領域のみをISOとして抽出します（音声含む完全保存はPhase 2のBIN+CUEを使用）。",
                toc.tracks[dataTrackIdx].track_no);
    }

    const int32_t startLba = toc.tracks[dataTrackIdx].start_lba;
    int32_t endLba = toc.tracks[dataTrackIdx].end_lba;
    // PVD Volume Space Size が記録されており、TOC終端との差がTAOランアウト(<=152セクタ)以内の場合はPVDサイズを基準に保護
    const int32_t pvdEndLba = (toc.pvd_volume_sectors > 0) ? (startLba + toc.pvd_volume_sectors) : 0;

    driver.setReadSpeed(readSpeed);
    emitLog(logCb, cbCtx, CDM_LOG_INFO,
            "Track %02d (ISO9660 MODE1) LBA %d .. %d (%d セクタ, %.2f MB) の吸い出しを開始します。",
            toc.tracks[dataTrackIdx].track_no, startLba, endLba - 1, endLba - startLba,
            (static_cast<double>(endLba - startLba) * kIsoSectorBytes) / (1024.0 * 1024.0));
    if (pvdEndLba > startLba) {
        emitLog(logCb, cbCtx, CDM_LOG_INFO, "ISO9660 PVD Volume ID: \"%s\" (PVD論理終端 LBA: %d)",
                toc.volume_id, pvdEndLba);
    }

    std::string partPath = outputIsoPath + ".part";
    ::unlink(partPath.c_str());
    int fd = ::open(partPath.c_str(), O_CREAT | O_EXCL | O_WRONLY, 0644);
    if (fd < 0) {
        outError = "出力一時ファイル (.part) を作成できませんでした: " + partPath;
        emitLog(logCb, cbCtx, CDM_LOG_ERROR, "%s", outError.c_str());
        return false;
    }

    std::vector<uint8_t> buffer(kBatchSectors * kIsoSectorBytes);
    uint8_t sense[32] = {};
    int32_t lba = startLba;
    const int32_t totalSectors = endLba - startLba;

    while (lba < endLba) {
        if (cancelFlag && *cancelFlag) {
            ::close(fd);
            ::unlink(partPath.c_str());
            outError = "ユーザーによってキャンセルされました。";
            emitLog(logCb, cbCtx, CDM_LOG_WARN, "%s", outError.c_str());
            return false;
        }

        // PVD終端付近のランアウト境界手前では単一セクタ読みに切り替え、巻き込みエラーを防止
        int32_t limitEnd = (pvdEndLba > lba && pvdEndLba < endLba) ? pvdEndLba : endLba;
        int32_t count = std::min<int32_t>(kBatchSectors, limitEnd - lba);
        if (count <= 0) count = 1;

        bool batchOk = (count > 1) && read10(driver, lba, count, buffer.data(), sense);
        if (batchOk) {
            if (!writeAll(fd, buffer.data(), static_cast<size_t>(count * kIsoSectorBytes))) {
                ::close(fd);
                ::unlink(partPath.c_str());
                outError = "ディスクへの書き込みに失敗しました（空き容量を確認してください）。";
                emitLog(logCb, cbCtx, CDM_LOG_ERROR, "%s", outError.c_str());
                return false;
            }
            lba += count;
        } else {
            // 単一セクタフォールバック + 最大3回リトライ
            bool singleOk = false;
            for (int retry = 0; retry < 3; ++retry) {
                if (cancelFlag && *cancelFlag) break;
                if (progressCb && retry > 0) {
                    progressCb(lba - startLba, totalSectors, "セクタ再読み取り中...", cbCtx);
                }
                if (read10(driver, lba, 1, buffer.data(), sense)) {
                    singleOk = true;
                    break;
                }
            }

            if (!singleOk) {
                // ISO9660 PVD終端以降のTAO Run-out / Post-gap (最大152セクタ以内) なら正常終端としてトリム完了
                if (pvdEndLba > startLba && lba >= pvdEndLba && (endLba - lba) <= 152) {
                    emitLog(logCb, cbCtx, CDM_LOG_INFO,
                            "LBA %d でTAOランアウト領域を検出。ISO9660論理終端 (LBA %d) で正常完了します。",
                            lba, lba);
                    break;
                }

                uint8_t sk = sense[2] & 0x0F;
                uint8_t asc = sense[12];
                uint8_t ascq = sense[13];
                char errMsg[160];
                std::snprintf(errMsg, sizeof(errMsg),
                              "LBA %d で読み取り不能エラーが発生しました (Sense %02X/%02X/%02X)。",
                              lba, sk, asc, ascq);
                ::close(fd);
                ::unlink(partPath.c_str());
                outError = errMsg;
                emitLog(logCb, cbCtx, CDM_LOG_ERROR, "%s", outError.c_str());
                return false;
            }

            if (!writeAll(fd, buffer.data(), kIsoSectorBytes)) {
                ::close(fd);
                ::unlink(partPath.c_str());
                outError = "ファイル書き込みに失敗しました。";
                return false;
            }
            ++lba;
        }

        if (progressCb) {
            progressCb(lba - startLba, totalSectors, "ISO9660 データセクタ読み取り中...", cbCtx);
        }
    }

    if (::fsync(fd) != 0 || ::close(fd) != 0) {
        ::unlink(partPath.c_str());
        outError = "出力イメージのフラッシュに失敗しました。";
        return false;
    }

    ::unlink(outputIsoPath.c_str());
    if (::rename(partPath.c_str(), outputIsoPath.c_str()) != 0) {
        ::unlink(partPath.c_str());
        outError = "出力ファイルの確定(rename)に失敗しました: " + outputIsoPath;
        return false;
    }

    if (progressCb) {
        progressCb(totalSectors, totalSectors, "完了", cbCtx);
    }
    emitLog(logCb, cbCtx, CDM_LOG_INFO, "ISOイメージの保存が完了しました: %s", outputIsoPath.c_str());
    return true;
}

} // namespace cdm
