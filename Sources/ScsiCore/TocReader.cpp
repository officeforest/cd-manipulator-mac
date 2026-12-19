#include "TocReader.h"
#include <algorithm>
#include <cstring>
#include <vector>

namespace cdm {

namespace {

inline int32_t msfToLba(uint8_t m, uint8_t s, uint8_t f) {
    return (static_cast<int32_t>(m) * 60 + static_cast<int32_t>(s)) * 75 + static_cast<int32_t>(f) - 150;
}

uint16_t getCurrentProfile(MacScsiDriver& driver) {
    // GET CONFIGURATION (0x46) でメディアプロファイルを取得 (0x0008-0x000A: CD, 0x0010+: DVD, 0x0040+: BD)
    uint8_t cdb[10] = {};
    cdb[0] = 0x46;
    cdb[1] = 0x02;
    cdb[8] = 8;
    uint8_t buf[8] = {};
    uint8_t sense[32] = {};
    uint32_t xfer = 0;
    uint8_t status = 0;
    if (driver.executeScsi(cdb, 10, buf, sizeof(buf), CDM_DIR_IN, 5000, &xfer, &status, sense, nullptr) && xfer >= 8) {
        return static_cast<uint16_t>((buf[6] << 8) | buf[7]);
    }
    return 0;
}

bool readCapacity(MacScsiDriver& driver, int32_t& outTotalSectors) {
    // READ CAPACITY (10) (0x25)
    uint8_t cdb[10] = {};
    cdb[0] = 0x25;
    uint8_t buf[8] = {};
    uint8_t sense[32] = {};
    if (!driver.exactRead(cdb, 10, buf, sizeof(buf), 8000, sense, nullptr)) {
        return false;
    }
    uint32_t lastLba = (static_cast<uint32_t>(buf[0]) << 24) |
                       (static_cast<uint32_t>(buf[1]) << 16) |
                       (static_cast<uint32_t>(buf[2]) << 8) |
                       static_cast<uint32_t>(buf[3]);
    if (lastLba == 0 || lastLba >= 0x7FFFFFF0u) return false;
    outTotalSectors = static_cast<int32_t>(lastLba + 1);
    return true;
}

uint8_t probeDataTrackMode(MacScsiDriver& driver, int32_t lba) {
    uint8_t cdb[12] = {};
    cdb[0] = 0xBE;
    uint32_t u = static_cast<uint32_t>(lba);
    cdb[2] = static_cast<uint8_t>(u >> 24);
    cdb[3] = static_cast<uint8_t>(u >> 16);
    cdb[4] = static_cast<uint8_t>(u >> 8);
    cdb[5] = static_cast<uint8_t>(u);
    cdb[8] = 1;
    cdb[9] = 0xF8;
    uint8_t raw[2352] = {};
    uint8_t sense[32] = {};
    if (driver.exactRead(cdb, 12, raw, sizeof(raw), 8000, sense, nullptr)) {
        const uint8_t sync[12] = {0x00,0xFF,0xFF,0xFF,0xFF,0xFF,0xFF,0xFF,0xFF,0xFF,0xFF,0x00};
        if (std::memcmp(raw, sync, 12) == 0 && (raw[15] == 1 || raw[15] == 2)) {
            return raw[15];
        }
    }
    return 1;
}

void probeIso9660Pvd(MacScsiDriver& driver, int32_t trackStartLba, CDMTocInfo& toc) {
    uint32_t pvdLba = static_cast<uint32_t>(trackStartLba + 16);
    uint8_t cdb[10] = {};
    cdb[0] = 0x28;
    cdb[2] = static_cast<uint8_t>(pvdLba >> 24);
    cdb[3] = static_cast<uint8_t>(pvdLba >> 16);
    cdb[4] = static_cast<uint8_t>(pvdLba >> 8);
    cdb[5] = static_cast<uint8_t>(pvdLba);
    cdb[8] = 1;

    uint8_t sector[2048] = {};
    uint8_t sense[32] = {};
    if (!driver.exactRead(cdb, 10, sector, sizeof(sector), 8000, sense, nullptr)) {
        return;
    }
    if (sector[0] == 0x01 && std::memcmp(sector + 1, "CD001", 5) == 0) {
        std::string vol(reinterpret_cast<const char*>(sector + 40), 32);
        while (!vol.empty() && (vol.back() == ' ' || vol.back() == '\0')) {
            vol.pop_back();
        }
        std::snprintf(toc.volume_id, sizeof(toc.volume_id), "%s", vol.c_str());

        uint32_t blocks = static_cast<uint32_t>(sector[80]) |
                          (static_cast<uint32_t>(sector[81]) << 8) |
                          (static_cast<uint32_t>(sector[82]) << 16) |
                          (static_cast<uint32_t>(sector[83]) << 24);
        toc.pvd_volume_sectors = static_cast<int32_t>(blocks);
    }
}

} // namespace

bool readDiscTocAndClassify(MacScsiDriver& driver, CDMTocInfo& outToc, std::string& outError) {
    std::memset(&outToc, 0, sizeof(outToc));

    if (!driver.waitUnitReady(4)) {
        outError = "ドライブにディスクが挿入されていないか、準備が完了していません。";
        return false;
    }

    // DVD / BD プロファイル判定 (0x0010以上は DVD / BD 系)
    uint16_t profile = getCurrentProfile(driver);
    if (profile >= 0x0010) {
        int32_t totalSectors = 0;
        if (readCapacity(driver, totalSectors)) {
            outToc.track_count = 1;
            outToc.leadout_lba = totalSectors;
            outToc.disc_kind = CDM_DISC_DVD_BD;
            outToc.tracks[0].track_no = 1;
            outToc.tracks[0].session = 1;
            outToc.tracks[0].is_data = 1;
            outToc.tracks[0].track_mode = 1;
            outToc.tracks[0].start_lba = 0;
            outToc.tracks[0].end_lba = totalSectors;
            probeIso9660Pvd(driver, 0, outToc);
            return true;
        }
    }

    // CD系: READ TOC (0x43, MSF=1, Format=0x02 Full TOC)
    std::vector<uint8_t> rawToc(2048, 0);
    uint8_t cdb[10] = {};
    cdb[0] = 0x43;
    cdb[1] = 0x02;
    cdb[2] = 0x02;
    cdb[7] = static_cast<uint8_t>((rawToc.size() >> 8) & 0xFF);
    cdb[8] = static_cast<uint8_t>(rawToc.size() & 0xFF);

    uint32_t transferred = 0;
    uint8_t status = 0;
    uint8_t sense[32] = {};
    bool tocOk = driver.executeScsi(cdb, 10, rawToc.data(), static_cast<uint32_t>(rawToc.size()),
                                    CDM_DIR_IN, 10000, &transferred, &status, sense, &outError) &&
                 transferred >= 15;

    if (!tocOk) {
        // TOCが読めないDVD/BDメディアのフォールバック
        int32_t totalSectors = 0;
        if (readCapacity(driver, totalSectors)) {
            outToc.track_count = 1;
            outToc.leadout_lba = totalSectors;
            outToc.disc_kind = CDM_DISC_DVD_BD;
            outToc.tracks[0].track_no = 1;
            outToc.tracks[0].session = 1;
            outToc.tracks[0].is_data = 1;
            outToc.tracks[0].track_mode = 1;
            outToc.tracks[0].start_lba = 0;
            outToc.tracks[0].end_lba = totalSectors;
            probeIso9660Pvd(driver, 0, outToc);
            outError.clear();
            return true;
        }
        if (outError.empty()) outError = "TOCの読み取りに失敗しました。";
        return false;
    }

    int dataLen = (static_cast<int>(rawToc[0]) << 8) | static_cast<int>(rawToc[1]);
    int availBytes = std::min<int>(static_cast<int>(transferred), dataLen + 2);
    int descriptorCount = (availBytes - 4) / 11;

    int maxTrack = 0;
    int32_t session1Leadout = 0;
    int32_t finalLeadout = 0;
    bool seenTrack[100] = {};

    for (int i = 0; i < descriptorCount; ++i) {
        const uint8_t* desc = rawToc.data() + 4 + i * 11;
        uint8_t session = desc[0];
        uint8_t adr = desc[1] >> 4;
        uint8_t ctrl = desc[1] & 0x0F;
        uint8_t point = desc[3];

        if (adr != 0x01) continue;

        if (point >= 1 && point <= 99) {
            int idx = point - 1;
            seenTrack[idx] = true;
            if (point > maxTrack) maxTrack = point;

            auto& tr = outToc.tracks[idx];
            tr.track_no = point;
            tr.session = session;
            tr.is_data = (ctrl & 0x04) ? 1 : 0;
            tr.track_mode = tr.is_data ? 1 : 0;
            tr.start_lba = msfToLba(desc[8], desc[9], desc[10]);
        } else if (point == 0xA2) {
            int32_t lo = msfToLba(desc[8], desc[9], desc[10]);
            if (session == 1) session1Leadout = lo;
            finalLeadout = lo;
        }
    }

    if (maxTrack == 0 || finalLeadout <= 0) {
        outError = "有効なCDトラック情報がTOC内に見つかりませんでした。";
        return false;
    }

    outToc.track_count = maxTrack;
    outToc.leadout_lba = finalLeadout;

    for (int i = 0; i < maxTrack; ++i) {
        if (!seenTrack[i]) continue;
        if (i + 1 < maxTrack && seenTrack[i + 1]) {
            if (outToc.tracks[i].session != outToc.tracks[i + 1].session && session1Leadout > 0) {
                outToc.tracks[i].end_lba = session1Leadout;
            } else if (outToc.tracks[i].is_data && !outToc.tracks[i + 1].is_data &&
                       outToc.tracks[i + 1].start_lba - outToc.tracks[i].start_lba > 150) {
                outToc.tracks[i].end_lba = outToc.tracks[i + 1].start_lba - 150;
            } else {
                outToc.tracks[i].end_lba = outToc.tracks[i + 1].start_lba;
            }
        } else {
            outToc.tracks[i].end_lba = finalLeadout;
        }
    }

    bool hasData = false;
    bool hasAudio = false;
    for (int i = 0; i < maxTrack; ++i) {
        if (outToc.tracks[i].is_data) {
            hasData = true;
            outToc.tracks[i].track_mode = probeDataTrackMode(driver, outToc.tracks[i].start_lba);
        } else {
            hasAudio = true;
        }
    }

    if (outToc.tracks[0].is_data && outToc.tracks[0].track_mode == 1) {
        probeIso9660Pvd(driver, outToc.tracks[0].start_lba, outToc);
    }

    if (hasData && hasAudio) {
        outToc.disc_kind = CDM_DISC_MIXED;
    } else if (!hasData && hasAudio) {
        outToc.disc_kind = CDM_DISC_AUDIO;
    } else if (outToc.tracks[0].track_mode == 2) {
        outToc.disc_kind = CDM_DISC_MODE2;
    } else {
        outToc.disc_kind = CDM_DISC_ISO9660;
    }

    return true;
}

} // namespace cdm
