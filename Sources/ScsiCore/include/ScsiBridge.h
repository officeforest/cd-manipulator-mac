#pragma once

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

enum {
    CDM_DIR_NONE = 0,
    CDM_DIR_IN   = 1,
    CDM_DIR_OUT  = 2
};

enum {
    CDM_DISC_NONE    = 0,
    CDM_DISC_ISO9660 = 1, // 単一データCD (MODE1 / ISO9660)
    CDM_DISC_MIXED   = 2, // データ + CD-DA ハイブリッド盤 (BIN+CUE推奨)
    CDM_DISC_AUDIO   = 3, // 音楽CD (CD-DAのみ)
    CDM_DISC_MODE2   = 4, // MODE2/XA (2352B RAW必須)
    CDM_DISC_DVD_BD  = 5  // データDVD / BD-ROM (2048B ISO)
};

enum {
    CDM_LOG_INFO  = 0,
    CDM_LOG_WARN  = 1,
    CDM_LOG_ERROR = 2
};

typedef struct CDMDriveInfo {
    int32_t  index;
    uint64_t registry_id;
    char     vendor[16];
    char     product[32];
    char     revision[16];
    char     bsd_name[32];
} CDMDriveInfo;

typedef struct CDMTrackInfo {
    uint8_t track_no;
    uint8_t session;
    uint8_t is_data;
    uint8_t track_mode; // 0: Audio, 1: Mode1/DVD/BD, 2: Mode2
    int32_t start_lba;
    int32_t end_lba;
} CDMTrackInfo;

typedef struct CDMTocInfo {
    int32_t      track_count;
    int32_t      leadout_lba;
    int32_t      pvd_volume_sectors;
    int32_t      disc_kind;
    char         volume_id[64];
    CDMTrackInfo tracks[100];
} CDMTocInfo;

typedef void (*CDMProgressFn)(int32_t current_lba, int32_t total_lba, const char* status_text, void* ctx);
typedef void (*CDMLogFn)(int32_t level, const char* message, void* ctx);

int32_t cdm_list_drives(CDMDriveInfo* out_drives, int32_t max_drives);

bool cdm_inspect_disc(uint64_t registry_id, CDMTocInfo* out_toc, char* err_buf, size_t err_len);

bool cdm_eject_drive(uint64_t registry_id, char* err_buf, size_t err_len);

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
);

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
);

#ifdef __cplusplus
}
#endif
