#include "BinCueRipper.h"
#include "MacScsiDriver.h"
#include "TocReader.h"

#include <algorithm>
#include <array>
#include <cstdarg>
#include <cstdio>
#include <cstring>
#include <fcntl.h>
#include <sstream>
#include <sys/stat.h>
#include <unistd.h>
#include <vector>

namespace cdm {

namespace {

using Sector = std::array<uint8_t, 2352>;
using QFrame = std::array<uint8_t, 12>;

constexpr int32_t kRawSectorBytes = 2352;
constexpr int32_t kBatchSectors   = 24;   // 56,448 bytes (< 64 KiB USB転送上限)
constexpr int32_t kMaxVerifiedGap = 1500; // 最大20秒のプリギャップ検証範囲

struct CueTrack {
    int32_t trackNo   = 0;
    int32_t mode      = 0; // 0: AUDIO, 1: MODE1/2352, 2: MODE2/2352
    int32_t startLba  = 0;
    int32_t endLba    = 0;
    int32_t omitted   = 0; // 仮想 PREGAP フレーム数 (BINに含めない)
    int32_t storedGap = 0; // BINに含まれる INDEX 00 フレーム数
};

void emitLog(CDMLogFn fn, void* ctx, int32_t level, const char* fmt, ...) {
    if (!fn) return;
    char buf[512];
    va_list args;
    va_start(args, fmt);
    std::vsnprintf(buf, sizeof(buf), fmt, args);
    va_end(args);
    fn(level, buf, ctx);
}

inline uint8_t toBcd(int32_t n) {
    return static_cast<uint8_t>((n / 10) * 16 + (n % 10));
}

inline bool matchAddress(const uint8_t* p, int32_t lba) {
    int32_t f = lba + 150;
    return p[0] == toBcd(f / 4500) && p[1] == toBcd((f / 75) % 60) && p[2] == toBcd(f % 75);
}

inline bool isDataHeader(const Sector& s, int32_t lba) {
    if (s[0] != 0x00 || s[11] != 0x00 || (s[15] != 1 && s[15] != 2)) return false;
    for (int i = 1; i <= 10; ++i) {
        if (s[i] != 0xFF) return false;
    }
    return matchAddress(s.data() + 12, lba);
}

inline QFrame unpackRawPW(const uint8_t* pw) {
    QFrame q{};
    for (int i = 0; i < 96; ++i) {
        q[i / 8] |= static_cast<uint8_t>(((pw[i] >> 6) & 1) << (7 - (i % 8)));
    }
    return q;
}

inline bool validQCrc(const QFrame& q) {
    unsigned crc = 0;
    for (int i = 0; i < 10; ++i) {
        crc ^= static_cast<unsigned>(q[i]) << 8;
        for (int bit = 0; bit < 8; ++bit) {
            crc = (crc << 1) ^ ((crc & 0x8000) ? 0x1021 : 0);
        }
    }
    return ((~crc) & 0xFFFF) == static_cast<unsigned>(q[10] * 256 + q[11]);
}

inline bool matchQPosition(const QFrame& q, int32_t lba, int32_t trackNo, int32_t index, bool isData) {
    return (q[0] & 0x0F) == 1 &&
           ((q[0] & 0x40) != 0) == isData &&
           q[1] == toBcd(trackNo) &&
           q[2] == toBcd(index) &&
           matchAddress(q.data() + 7, lba) &&
           validQCrc(q);
}

bool readCd(
    MacScsiDriver& driver,
    int32_t lba,
    int32_t frames,
    uint8_t sectorType,
    uint8_t fields,
    uint8_t sub,
    void* dst,
    uint32_t size,
    uint32_t timeoutMs,
    uint8_t sense[32]
) {
    uint8_t cdb[12] = {};
    cdb[0] = 0xBE; // READ CD
    cdb[1] = static_cast<uint8_t>(sectorType << 2);
    uint32_t u = static_cast<uint32_t>(lba);
    cdb[2] = static_cast<uint8_t>(u >> 24);
    cdb[3] = static_cast<uint8_t>(u >> 16);
    cdb[4] = static_cast<uint8_t>(u >> 8);
    cdb[5] = static_cast<uint8_t>(u);
    cdb[7] = static_cast<uint8_t>((frames >> 8) & 0xFF);
    cdb[8] = static_cast<uint8_t>(frames & 0xFF);
    cdb[9] = fields;
    cdb[10] = sub;
    return driver.exactRead(cdb, 12, dst, size, timeoutMs, sense, nullptr);
}

bool probeSubQ(MacScsiDriver& driver, int32_t lba, int32_t trackNo, int32_t index, bool isData) {
    uint8_t sense[32] = {};
    // 1) Q16 (sub=2)
    uint8_t q16[16] = {};
    if (readCd(driver, lba, 1, 0, 0x00, 0x02, q16, sizeof(q16), 6000, sense)) {
        QFrame q{};
        std::memcpy(q.data(), q16, 12);
        if (matchQPosition(q, lba, trackNo, index, isData)) return true;
    }
    // 2) Raw P-W 96 (sub=1)
    uint8_t pw[96] = {};
    if (readCd(driver, lba, 1, 0, 0x00, 0x01, pw, sizeof(pw), 6000, sense)) {
        QFrame q = unpackRawPW(pw);
        if (matchQPosition(q, lba, trackNo, index, isData)) return true;
    }
    return false;
}

// 音声 -> データ境界で事前にSubQウィンドウをスキャンして INDEX 00 開始位置を検出
int32_t findAudioToDataPregap(MacScsiDriver& driver, int32_t trackStart, int32_t nextStart, int32_t trackNo) {
    for (int32_t window : {300, 450, 750}) {
        int32_t start = std::max<int32_t>(trackStart, nextStart - window - 1);
        int32_t count = nextStart - start + 1;
        if (count <= 2 || count > kMaxVerifiedGap + 2) continue;

        std::vector<uint8_t> raw(static_cast<size_t>(count) * 16);
        uint8_t sense[32] = {};
        if (!readCd(driver, start, count, 0, 0x00, 0x02, raw.data(), static_cast<uint32_t>(raw.size()), 8000, sense)) {
            continue;
        }
        for (int32_t at = start + 1; at < nextStart; ++at) {
            QFrame prev{}, cur{};
            std::memcpy(prev.data(), raw.data() + static_cast<size_t>(at - 1 - start) * 16, 12);
            std::memcpy(cur.data(),  raw.data() + static_cast<size_t>(at - start) * 16, 12);
            bool curIsData = (cur[0] & 0x40) != 0;
            if (matchQPosition(prev, at - 1, trackNo, 1, false) &&
                matchQPosition(cur, at, trackNo + 1, 0, curIsData)) {
                return nextStart - at;
            }
        }
        if (start == trackStart) break;
    }
    return 0;
}

bool readSingleRawSector(MacScsiDriver& driver, int32_t lba, int32_t mode, Sector& out, uint8_t sense[32]) {
    // 0: Audio(type=1, 0x10), 1: Raw(type=0, 0xF8), 2: Mode1(type=2, 0xB8), 3: Mode2(type=3, 0xF8)
    struct Method { uint8_t type; uint8_t fields; };
    const Method methods[] = {
        {1, 0x10},
        {0, 0xF8},
        {2, 0xB8},
        {3, 0xF8}
    };
    int order[4];
    if (mode == 0) {
        order[0] = 0; order[1] = 1; order[2] = 2; order[3] = 3;
    } else if (mode == 1) {
        order[0] = 1; order[1] = 2; order[2] = 3; order[3] = 0;
    } else {
        order[0] = 1; order[1] = 3; order[2] = 2; order[3] = 0;
    }
    for (int idx : order) {
        if (readCd(driver, lba, 1, methods[idx].type, methods[idx].fields, 0x00,
                   out.data(), kRawSectorBytes, 15000, sense)) {
            return true;
        }
    }
    return false;
}

bool writeAll(int fd, const void* data, size_t len) {
    const auto* ptr = static_cast<const uint8_t*>(data);
    size_t written = 0;
    while (written < len) {
        ssize_t n = ::write(fd, ptr + written, len - written);
        if (n <= 0) return false;
        written += static_cast<size_t>(n);
    }
    return true;
}

std::string formatCueTime(int32_t frames) {
    char buf[16];
    std::snprintf(buf, sizeof(buf), "%02d:%02d:%02d", frames / 4500, (frames / 75) % 60, frames % 75);
    return buf;
}

std::string buildCueText(const std::string& binFileName, const std::vector<CueTrack>& tracks) {
    std::ostringstream out;
    out << "FILE \"" << binFileName << "\" BINARY\r\n";
    int32_t removed = 0;
    for (const auto& t : tracks) {
        out << "  TRACK " << (t.trackNo < 10 ? "0" : "") << t.trackNo << " "
            << (t.mode == 0 ? "AUDIO" : (t.mode == 1 ? "MODE1/2352" : "MODE2/2352")) << "\r\n";
        if (t.omitted > 0) {
            out << "    PREGAP " << formatCueTime(t.omitted) << "\r\n";
            removed += t.omitted;
        }
        if (t.storedGap > 0) {
            out << "    INDEX 00 " << formatCueTime(t.startLba - removed - t.storedGap) << "\r\n";
        }
        out << "    INDEX 01 " << formatCueTime(t.startLba - removed) << "\r\n";
    }
    return out.str();
}

} // namespace

bool ripBinCueDisc(
    uint64_t registryId,
    const std::string& outputCuePath,
    int32_t readSpeed,
    const volatile bool* cancelFlag,
    CDMProgressFn progressCb,
    CDMLogFn logCb,
    void* cbCtx,
    std::string& outError
) {
    if (outputCuePath.size() < 4 ||
        (outputCuePath.substr(outputCuePath.size() - 4) != ".cue" &&
         outputCuePath.substr(outputCuePath.size() - 4) != ".CUE")) {
        outError = "出力先には .cue ファイル名を指定してください。";
        return false;
    }

    const std::string basePath = outputCuePath.substr(0, outputCuePath.size() - 4);
    const std::string binPath  = basePath + ".bin";
    const size_t slashPos = binPath.find_last_of('/');
    const std::string binFileName = (slashPos == std::string::npos) ? binPath : binPath.substr(slashPos + 1);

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

    // セッション1の連続トラックを構築 (CD-DAハイブリッド / 音楽CD / MODE1 / MODE2 全対応)
    std::vector<CueTrack> tracks;
    int32_t leadout = toc.leadout_lba;
    for (int i = 0; i < toc.track_count; ++i) {
        if (toc.tracks[i].session > 1) {
            leadout = toc.tracks[i - 1].end_lba;
            break;
        }
        CueTrack ct;
        ct.trackNo  = toc.tracks[i].track_no;
        ct.mode     = toc.tracks[i].is_data ? toc.tracks[i].track_mode : 0;
        ct.startLba = toc.tracks[i].start_lba;
        ct.endLba   = toc.tracks[i].end_lba;
        tracks.push_back(ct);
    }
    if (tracks.empty() || leadout <= 0) {
        outError = "有効なトラック構成を取得できませんでした。";
        return false;
    }

    driver.setReadSpeed(readSpeed);
    emitLog(logCb, cbCtx, CDM_LOG_INFO,
            "BIN+CUE 吸い出し開始: %zu トラック, Lead-out LBA %d (約 %.2f MB)",
            tracks.size(), leadout, (static_cast<double>(leadout) * kRawSectorBytes) / (1024.0 * 1024.0));

    const std::string binPart = binPath + ".part";
    const std::string cuePart = outputCuePath + ".part";
    ::unlink(binPart.c_str());
    ::unlink(cuePart.c_str());

    int binFd = ::open(binPart.c_str(), O_CREAT | O_EXCL | O_WRONLY, 0644);
    if (binFd < 0) {
        outError = "一時イメージファイルを作成できませんでした: " + binPart;
        emitLog(logCb, cbCtx, CDM_LOG_ERROR, "%s", outError.c_str());
        return false;
    }

    std::vector<Sector> batch(kBatchSectors);
    uint8_t sense[32] = {};
    int32_t writtenFrames = 0;

    for (size_t ti = 0; ti < tracks.size(); ++ti) {
        CueTrack& tr = tracks[ti];
        CueTrack* next = (ti + 1 < tracks.size()) ? &tracks[ti + 1] : nullptr;
        int32_t trackEnd = next ? next->startLba : leadout;

        const bool audioToData = next && tr.mode == 0 && next->mode != 0;
        const bool dataToAudio = next && tr.mode != 0 && next->mode == 0;

        // 音声 -> データ境界では SubQ ウィンドウでプリギャップを事前確認
        if (audioToData) {
            if (progressCb) progressCb(tr.startLba, leadout, "プリギャップ SubQ 境界確認中...", cbCtx);
            int32_t gap = findAudioToDataPregap(driver, tr.startLba, trackEnd, tr.trackNo);
            if (gap > 0) {
                next->omitted = gap;
                trackEnd -= gap;
                emitLog(logCb, cbCtx, CDM_LOG_INFO,
                        "Track %02d PREGAP 検出 (SubQ): %d フレーム (LBA %d .. %d)",
                        next->trackNo, gap, trackEnd, next->startLba - 1);
            }
        }

        emitLog(logCb, cbCtx, CDM_LOG_INFO,
                "Track %02d (%s) LBA %d .. %d を読み取り中...",
                tr.trackNo,
                tr.mode == 0 ? "AUDIO" : (tr.mode == 1 ? "MODE1/2352" : "MODE2/2352"),
                tr.startLba, trackEnd - 1);

        const uint8_t batchType   = (tr.mode == 0) ? 1 : 0;
        const uint8_t batchFields = (tr.mode == 0) ? 0x10 : 0xF8;
        const int32_t batchLimit  = (dataToAudio || (audioToData && next->omitted == 0))
                                    ? std::max<int32_t>(tr.startLba, trackEnd - 300)
                                    : trackEnd;

        int32_t lba = tr.startLba;
        while (lba < trackEnd) {
            if (cancelFlag && *cancelFlag) {
                ::close(binFd);
                ::unlink(binPart.c_str());
                outError = "ユーザーによってキャンセルされました。";
                emitLog(logCb, cbCtx, CDM_LOG_WARN, "%s", outError.c_str());
                return false;
            }

            // 末尾MODE1セクタは単独読みに分離
            const bool isolateFinal = (!next && tr.mode == 1);
            const int32_t safeEnd = isolateFinal ? (trackEnd - 1) : trackEnd;
            int32_t count = (lba < batchLimit && lba < safeEnd)
                            ? std::min<int32_t>(kBatchSectors, std::min<int32_t>(batchLimit, safeEnd) - lba)
                            : 1;

            bool batchOk = (count > 1) &&
                           readCd(driver, lba, count, batchType, batchFields, 0x00,
                                  batch.data(), static_cast<uint32_t>(count * kRawSectorBytes), 15000, sense);

            if (batchOk) {
                if (!writeAll(binFd, batch.data(), static_cast<size_t>(count * kRawSectorBytes))) {
                    ::close(binFd);
                    ::unlink(binPart.c_str());
                    outError = "BINファイルの書き込みに失敗しました。";
                    return false;
                }
                lba += count;
                writtenFrames += count;
            } else {
                Sector sec{};
                bool ok = readSingleRawSector(driver, lba, tr.mode, sec, sense);

                if (!ok && !next && tr.mode == 1 && lba == leadout - 1) {
                    // Kai仕様: 混在CD等のディスク最終MODE1セクタ1つが訂正不能な場合は0補完
                    sec.fill(0);
                    ok = true;
                    emitLog(logCb, cbCtx, CDM_LOG_WARN,
                            "Track %02d 最終セクタ (LBA %d) が読めないため2352バイトの0で補完しました。",
                            tr.trackNo, lba);
                }

                if (!ok && dataToAudio && (trackEnd - lba) <= 150) {
                    // データ -> 音声切り替わり直前の150セクタプリギャップ保護
                    sec.fill(0);
                    ok = true;
                    if (next->storedGap == 0) {
                        next->storedGap = trackEnd - lba;
                        emitLog(logCb, cbCtx, CDM_LOG_WARN,
                                "Track %02d 音声プリギャップ境界 (LBA %d) を0補完し INDEX 00 を記録します。",
                                next->trackNo, lba);
                    }
                }

                if (!ok && audioToData && (trackEnd - lba) <= kMaxVerifiedGap) {
                    // 音声 -> データ境界で読み取り不能に当たった場合、SubQで次トラックのINDEX 00を確認してPREGAP化
                    if (probeSubQ(driver, lba, next->trackNo, 0, true) ||
                        probeSubQ(driver, lba, next->trackNo, 0, false)) {
                        next->omitted = trackEnd - lba;
                        emitLog(logCb, cbCtx, CDM_LOG_WARN,
                                "Track %02d PREGAP 確定 (LBA %d .. %d, %d フレームを省略)",
                                next->trackNo, lba, trackEnd - 1, next->omitted);
                        break;
                    }
                }

                if (!ok) {
                    char msg[160];
                    std::snprintf(msg, sizeof(msg),
                                  "Track %02d LBA %d で読み取りエラー (Sense %02X/%02X/%02X)",
                                  tr.trackNo, lba, sense[2] & 0x0F, sense[12], sense[13]);
                    ::close(binFd);
                    ::unlink(binPart.c_str());
                    outError = msg;
                    emitLog(logCb, cbCtx, CDM_LOG_ERROR, "%s", outError.c_str());
                    return false;
                }

                if (lba == tr.startLba && tr.mode != 0 && isDataHeader(sec, lba)) {
                    tr.mode = sec[15];
                }

                if (!writeAll(binFd, sec.data(), kRawSectorBytes)) {
                    ::close(binFd);
                    ::unlink(binPart.c_str());
                    outError = "BINファイルの書き込みに失敗しました。";
                    return false;
                }
                ++lba;
                ++writtenFrames;
            }

            if (progressCb) {
                char status[96];
                std::snprintf(status, sizeof(status), "Track %02d / %zu (%s) 読み取り中...",
                              tr.trackNo, tracks.size(), tr.mode == 0 ? "AUDIO" : "DATA");
                progressCb(lba, leadout, status, cbCtx);
            }
        }
    }

    if (::fsync(binFd) != 0 || ::close(binFd) != 0) {
        ::unlink(binPart.c_str());
        outError = "BINファイルのフラッシュに失敗しました。";
        return false;
    }

    const std::string cueText = buildCueText(binFileName, tracks);
    int cueFd = ::open(cuePart.c_str(), O_CREAT | O_EXCL | O_WRONLY, 0644);
    if (cueFd < 0 || !writeAll(cueFd, cueText.data(), cueText.size()) || ::fsync(cueFd) != 0 || ::close(cueFd) != 0) {
        if (cueFd >= 0) ::close(cueFd);
        ::unlink(binPart.c_str());
        ::unlink(cuePart.c_str());
        outError = "CUEシートの保存に失敗しました。";
        return false;
    }

    ::unlink(binPath.c_str());
    ::unlink(outputCuePath.c_str());
    if (::rename(binPart.c_str(), binPath.c_str()) != 0 ||
        ::rename(cuePart.c_str(), outputCuePath.c_str()) != 0) {
        ::unlink(binPart.c_str());
        ::unlink(cuePart.c_str());
        outError = "BIN/CUEファイルの確定に失敗しました。";
        return false;
    }

    if (progressCb) progressCb(leadout, leadout, "完了", cbCtx);
    emitLog(logCb, cbCtx, CDM_LOG_INFO,
            "BIN+CUE 保存完了: %s (%d セクタ)", outputCuePath.c_str(), writtenFrames);
    return true;
}

} // namespace cdm
