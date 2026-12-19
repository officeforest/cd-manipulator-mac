#include "include/ScsiBridge.h"
#include "BinCueRipper.h"
#include "IsoRipper.h"
#include "MacScsiDriver.h"
#include "TocReader.h"

#include <algorithm>
#include <cstdio>
#include <cstring>

namespace {
void writeErr(char* buf, size_t len, const std::string& msg) {
    if (!buf || len == 0) return;
    std::snprintf(buf, len, "%s", msg.c_str());
}
} // namespace

extern "C" {

int32_t cdm_list_drives(CDMDriveInfo* out_drives, int32_t max_drives) {
    auto drives = cdm::MacScsiDriver::listDrives();
    if (out_drives && max_drives > 0) {
        int32_t n = std::min<int32_t>(static_cast<int32_t>(drives.size()), max_drives);
        for (int32_t i = 0; i < n; ++i) {
            out_drives[i] = drives[static_cast<size_t>(i)];
        }
    }
    return static_cast<int32_t>(drives.size());
}

bool cdm_inspect_disc(uint64_t registry_id, CDMTocInfo* out_toc, char* err_buf, size_t err_len) {
    if (!out_toc) return false;
    cdm::MacScsiDriver driver;
    std::string err;
    if (!driver.open(registry_id, true, err)) {
        writeErr(err_buf, err_len, err);
        return false;
    }
    if (!cdm::readDiscTocAndClassify(driver, *out_toc, err)) {
        writeErr(err_buf, err_len, err);
        return false;
    }
    return true;
}

bool cdm_eject_drive(uint64_t registry_id, char* err_buf, size_t err_len) {
    cdm::MacScsiDriver driver;
    std::string err;
    if (!driver.open(registry_id, true, err)) {
        writeErr(err_buf, err_len, err);
        return false;
    }
    if (!driver.ejectMedia(err)) {
        writeErr(err_buf, err_len, err);
        return false;
    }
    return true;
}

bool cdm_rip_iso9660(
    uint64_t registry_id,
    const char* output_iso_path,
    int32_t read_speed,
    const volatile bool* cancel_flag,
    CDMProgressFn progress_cb,
    CDMLogFn log_cb,
    void* cb_ctx,
    char* err_buf,
    size_t err_len
) {
    if (!output_iso_path || output_iso_path[0] == '\0') {
        writeErr(err_buf, err_len, "出力先パスが指定されていません。");
        return false;
    }
    std::string err;
    bool ok = cdm::ripIso9660Track(
        registry_id, output_iso_path, read_speed, cancel_flag, progress_cb, log_cb, cb_ctx, err
    );
    if (!ok) {
        writeErr(err_buf, err_len, err);
    }
    return ok;
}

bool cdm_rip_bincue(
    uint64_t registry_id,
    const char* output_cue_path,
    int32_t read_speed,
    const volatile bool* cancel_flag,
    CDMProgressFn progress_cb,
    CDMLogFn log_cb,
    void* cb_ctx,
    char* err_buf,
    size_t err_len
) {
    if (!output_cue_path || output_cue_path[0] == '\0') {
        writeErr(err_buf, err_len, "出力先CUEパスが指定されていません。");
        return false;
    }
    std::string err;
    bool ok = cdm::ripBinCueDisc(
        registry_id, output_cue_path, read_speed, cancel_flag, progress_cb, log_cb, cb_ctx, err
    );
    if (!ok) {
        writeErr(err_buf, err_len, err);
    }
    return ok;
}

} // extern "C"
