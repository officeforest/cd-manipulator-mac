#include "MacScsiDriver.h"

#import <Foundation/Foundation.h>
#include <CoreFoundation/CoreFoundation.h>
#include <DiskArbitration/DiskArbitration.h>
#include <IOKit/IOBSD.h>
#include <IOKit/IOCFPlugIn.h>
#include <IOKit/IOKitLib.h>
#include <IOKit/scsi/SCSITaskLib.h>
#include <IOKit/storage/IOMedia.h>
#include <dispatch/dispatch.h>

#include <algorithm>
#include <chrono>
#include <cstring>
#include <set>
#include <thread>

namespace cdm {

namespace {

std::string cfStringToStd(CFStringRef str) {
    if (!str) return {};
    char buf[256] = {};
    if (CFStringGetCString(str, buf, sizeof(buf), kCFStringEncodingUTF8)) {
        std::string s(buf);
        while (!s.empty() && (s.back() == ' ' || s.back() == '\t')) s.pop_back();
        return s;
    }
    return {};
}

void copyTrimmed(char* dst, size_t cap, const std::string& src) {
    if (cap == 0) return;
    std::snprintf(dst, cap, "%s", src.c_str());
}

std::string findBsdName(io_service_t service) {
    CFTypeRef prop = IORegistryEntrySearchCFProperty(
        service,
        kIOServicePlane,
        CFSTR(kIOBSDNameKey),
        kCFAllocatorDefault,
        kIORegistryIterateRecursively
    );
    if (!prop) return {};
    std::string name;
    if (CFGetTypeID(prop) == CFStringGetTypeID()) {
        name = cfStringToStd(static_cast<CFStringRef>(prop));
    }
    CFRelease(prop);
    return name;
}

void readDeviceCharacteristics(io_service_t service, CDMDriveInfo& info) {
    CFTypeRef prop = IORegistryEntrySearchCFProperty(
        service,
        kIOServicePlane,
        CFSTR("Device Characteristics"),
        kCFAllocatorDefault,
        kIORegistryIterateRecursively | kIORegistryIterateParents
    );
    if (prop && CFGetTypeID(prop) == CFDictionaryGetTypeID()) {
        auto dict = static_cast<CFDictionaryRef>(prop);
        auto vendor = static_cast<CFStringRef>(CFDictionaryGetValue(dict, CFSTR("Vendor Name")));
        auto product = static_cast<CFStringRef>(CFDictionaryGetValue(dict, CFSTR("Product Name")));
        auto rev = static_cast<CFStringRef>(CFDictionaryGetValue(dict, CFSTR("Product Revision Level")));
        copyTrimmed(info.vendor, sizeof(info.vendor), cfStringToStd(vendor));
        copyTrimmed(info.product, sizeof(info.product), cfStringToStd(product));
        copyTrimmed(info.revision, sizeof(info.revision), cfStringToStd(rev));
    }
    if (prop) CFRelease(prop);
    if (info.product[0] == '\0') {
        copyTrimmed(info.product, sizeof(info.product), "Optical Drive");
    }
}

struct DaSyncResult {
    dispatch_semaphore_t sem;
    bool ok = false;
    DAReturn status = kDAReturnSuccess;
};

void onDiskCallback(DADiskRef, DADissenterRef dissenter, void* context) {
    auto* res = static_cast<DaSyncResult*>(context);
    if (dissenter) {
        res->ok = false;
        res->status = DADissenterGetStatus(dissenter);
    } else {
        res->ok = true;
        res->status = kDAReturnSuccess;
    }
    dispatch_semaphore_signal(res->sem);
}

DADissenterRef onClaimReleaseRequest(DADiskRef, void*) {
    return DADissenterCreate(
        kCFAllocatorDefault,
        kDAReturnBusy,
        CFSTR("CD Manipulator Kai is currently accessing the optical drive.")
    );
}

bool tryAcquireScsiInterface(
    io_service_t target,
    IOCFPlugInInterface*** outPlugIn,
    MMCDeviceInterface*** outMmc,
    SCSITaskDeviceInterface*** outScsi,
    std::string& diag
) {
    io_name_t clsName = {};
    IOObjectGetClass(target, clsName);

    IOCFPlugInInterface** plugIn = nullptr;
    SInt32 score = 0;

    // 1) MMCDeviceUserClient 経由 (plugIn は close() まで破棄せず保持する)
    IOReturn kr = IOCreatePlugInInterfaceForService(
        target, kIOMMCDeviceUserClientTypeID, kIOCFPlugInInterfaceID, &plugIn, &score
    );
    if (kr == kIOReturnSuccess && plugIn) {
        MMCDeviceInterface** mmc = nullptr;
        HRESULT hr = (*plugIn)->QueryInterface(
            plugIn,
            CFUUIDGetUUIDBytes(kIOMMCDeviceInterfaceID),
            reinterpret_cast<LPVOID*>(&mmc)
        );
        if (hr == S_OK && mmc) {
            SCSITaskDeviceInterface** scsi = (*mmc)->GetSCSITaskDeviceInterface(mmc);
            if (scsi) {
                *outPlugIn = plugIn;
                *outMmc = mmc;
                *outScsi = scsi;
                return true;
            }
            (*mmc)->Release(mmc);
            diag += std::string("[") + clsName + ": GetSCSITaskDeviceInterface=NULL] ";
        } else {
            char buf[96];
            std::snprintf(buf, sizeof(buf), "[%s: MMC QueryInterface hr=0x%08x] ", clsName, static_cast<unsigned>(hr));
            diag += buf;
        }
        IODestroyPlugInInterface(plugIn);
        plugIn = nullptr;
    } else {
        char buf[96];
        std::snprintf(buf, sizeof(buf), "[%s: MMC PlugIn kr=0x%08x] ", clsName, static_cast<unsigned>(kr));
        diag += buf;
    }

    // 2) SCSITaskDeviceUserClient 直接取得フォールバック
    kr = IOCreatePlugInInterfaceForService(
        target, kIOSCSITaskDeviceUserClientTypeID, kIOCFPlugInInterfaceID, &plugIn, &score
    );
    if (kr == kIOReturnSuccess && plugIn) {
        SCSITaskDeviceInterface** scsi = nullptr;
        HRESULT hr = (*plugIn)->QueryInterface(
            plugIn,
            CFUUIDGetUUIDBytes(kIOSCSITaskDeviceInterfaceID),
            reinterpret_cast<LPVOID*>(&scsi)
        );
        if (hr == S_OK && scsi) {
            *outPlugIn = plugIn;
            *outScsi = scsi;
            return true;
        }
        char buf[96];
        std::snprintf(buf, sizeof(buf), "[%s: SCSI QueryInterface hr=0x%08x] ", clsName, static_cast<unsigned>(hr));
        diag += buf;
        IODestroyPlugInInterface(plugIn);
    } else {
        char buf[96];
        std::snprintf(buf, sizeof(buf), "[%s: SCSI PlugIn kr=0x%08x] ", clsName, static_cast<unsigned>(kr));
        diag += buf;
    }

    return false;
}

} // namespace

struct MacScsiDriver::Impl {
    IOCFPlugInInterface**     plugInInterface = nullptr;
    MMCDeviceInterface**      mmcInterface    = nullptr;
    SCSITaskDeviceInterface** scsiDevice      = nullptr;
    bool                      exclusive       = false;

    DASessionRef              daSession       = nullptr;
    DADiskRef                 daDisk          = nullptr;
    dispatch_queue_t          daQueue         = nullptr;
    bool                      diskClaimed     = false;
};

MacScsiDriver::MacScsiDriver() : m_impl(std::make_unique<Impl>()) {}

MacScsiDriver::~MacScsiDriver() {
    close();
}

std::vector<CDMDriveInfo> MacScsiDriver::listDrives() {
    std::vector<CDMDriveInfo> result;
    std::set<uint64_t> seenIds;

    const char* categories[] = {
        "SCSITaskAuthoringDevice",
        "SCSITaskUserClientDevice"
    };

    for (const char* cat : categories) {
        CFMutableDictionaryRef matching = CFDictionaryCreateMutable(
            kCFAllocatorDefault, 0, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks
        );
        CFMutableDictionaryRef propMatch = CFDictionaryCreateMutable(
            kCFAllocatorDefault, 0, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks
        );
        CFStringRef catStr = CFStringCreateWithCString(kCFAllocatorDefault, cat, kCFStringEncodingUTF8);
        CFDictionarySetValue(propMatch, CFSTR("SCSITaskDeviceCategory"), catStr);
        CFDictionarySetValue(matching, CFSTR(kIOPropertyMatchKey), propMatch);
        CFRelease(catStr);
        CFRelease(propMatch);

        io_iterator_t iter = IO_OBJECT_NULL;
        if (IOServiceGetMatchingServices(kIOMainPortDefault, matching, &iter) != KERN_SUCCESS) {
            continue;
        }

        io_service_t service = IO_OBJECT_NULL;
        while ((service = IOIteratorNext(iter)) != IO_OBJECT_NULL) {
            uint64_t entryId = 0;
            if (IORegistryEntryGetRegistryEntryID(service, &entryId) == KERN_SUCCESS &&
                seenIds.insert(entryId).second) {
                bool isOptical =
                    IOObjectConformsTo(service, "IOBDServices") ||
                    IOObjectConformsTo(service, "IODVDServices") ||
                    IOObjectConformsTo(service, "IOCDServices") ||
                    std::strcmp(cat, "SCSITaskAuthoringDevice") == 0;

                if (isOptical) {
                    CDMDriveInfo info{};
                    info.index = static_cast<int32_t>(result.size());
                    info.registry_id = entryId;
                    readDeviceCharacteristics(service, info);
                    copyTrimmed(info.bsd_name, sizeof(info.bsd_name), findBsdName(service));
                    result.push_back(info);
                }
            }
            IOObjectRelease(service);
        }
        IOObjectRelease(iter);
    }
    return result;
}

bool MacScsiDriver::open(uint64_t registryId, bool unmountAndExclusive, std::string& outError) {
    close();

    io_service_t service = IOServiceGetMatchingService(
        kIOMainPortDefault, IORegistryEntryIDMatching(registryId)
    );
    if (service == IO_OBJECT_NULL) {
        outError = "指定された光学ドライブが見つかりません。USB接続を確認してください。";
        return false;
    }

    std::string bsdName = findBsdName(service);

    // 1. 先に DiskArbitration でマウント解除 & 排他クレームを実行
    if (unmountAndExclusive && !bsdName.empty()) {
        m_impl->daSession = DASessionCreate(kCFAllocatorDefault);
        m_impl->daQueue = dispatch_queue_create("io.cdmanipulatorkai.da", DISPATCH_QUEUE_SERIAL);
        DASessionSetDispatchQueue(m_impl->daSession, m_impl->daQueue);

        m_impl->daDisk = DADiskCreateFromBSDName(kCFAllocatorDefault, m_impl->daSession, bsdName.c_str());
        if (m_impl->daDisk) {
            DaSyncResult unmountRes{dispatch_semaphore_create(0)};
            DADiskUnmount(
                m_impl->daDisk,
                kDADiskUnmountOptionWhole | kDADiskUnmountOptionForce,
                onDiskCallback,
                &unmountRes
            );
            dispatch_semaphore_wait(unmountRes.sem, dispatch_time(DISPATCH_TIME_NOW, 10LL * NSEC_PER_SEC));

            DaSyncResult claimRes{dispatch_semaphore_create(0)};
            DADiskClaim(
                m_impl->daDisk,
                kDADiskClaimOptionDefault,
                onClaimReleaseRequest,
                nullptr,
                onDiskCallback,
                &claimRes
            );
            dispatch_semaphore_wait(claimRes.sem, dispatch_time(DISPATCH_TIME_NOW, 5LL * NSEC_PER_SEC));
            m_impl->diskClaimed = claimRes.ok;
        }
        std::this_thread::sleep_for(std::chrono::milliseconds(150));
    }

    // 2. SCSITaskDeviceInterface 取得 (自身 -> 親ノード -> 子ノードの順に試行)
    std::string diag;
    bool acquired = tryAcquireScsiInterface(
        service, &m_impl->plugInInterface, &m_impl->mmcInterface, &m_impl->scsiDevice, diag
    );

    if (!acquired) {
        io_registry_entry_t parent = IO_OBJECT_NULL;
        if (IORegistryEntryGetParentEntry(service, kIOServicePlane, &parent) == KERN_SUCCESS && parent != IO_OBJECT_NULL) {
            acquired = tryAcquireScsiInterface(
                parent, &m_impl->plugInInterface, &m_impl->mmcInterface, &m_impl->scsiDevice, diag
            );
            IOObjectRelease(parent);
        }
    }

    if (!acquired) {
        io_iterator_t childIter = IO_OBJECT_NULL;
        if (IORegistryEntryGetChildIterator(service, kIOServicePlane, &childIter) == KERN_SUCCESS) {
            io_service_t child = IO_OBJECT_NULL;
            while (!acquired && (child = IOIteratorNext(childIter)) != IO_OBJECT_NULL) {
                acquired = tryAcquireScsiInterface(
                    child, &m_impl->plugInInterface, &m_impl->mmcInterface, &m_impl->scsiDevice, diag
                );
                IOObjectRelease(child);
            }
            IOObjectRelease(childIter);
        }
    }

    IOObjectRelease(service);

    if (!m_impl->scsiDevice) {
        close();
        outError = "SCSITaskDeviceInterface 取得失敗: " + diag;
        return false;
    }

    // 3. 排他アクセス取得
    if (unmountAndExclusive) {
        IOReturn exKr = (*m_impl->scsiDevice)->ObtainExclusiveAccess(m_impl->scsiDevice);
        if (exKr != kIOReturnSuccess) {
            char hex[32];
            std::snprintf(hex, sizeof(hex), "0x%08x", static_cast<unsigned>(exKr));
            close();
            outError = std::string("ObtainExclusiveAccess 失敗 (kr=") + hex + ", bsd=" + bsdName + ")";
            return false;
        }
        m_impl->exclusive = true;
    }

    return true;
}

void MacScsiDriver::close() {
    if (m_impl->scsiDevice) {
        if (m_impl->exclusive) {
            (*m_impl->scsiDevice)->ReleaseExclusiveAccess(m_impl->scsiDevice);
            m_impl->exclusive = false;
        }
        (*m_impl->scsiDevice)->Release(m_impl->scsiDevice);
        m_impl->scsiDevice = nullptr;
    }
    if (m_impl->mmcInterface) {
        (*m_impl->mmcInterface)->Release(m_impl->mmcInterface);
        m_impl->mmcInterface = nullptr;
    }
    if (m_impl->plugInInterface) {
        IODestroyPlugInInterface(m_impl->plugInInterface);
        m_impl->plugInInterface = nullptr;
    }
    if (m_impl->daDisk) {
        if (m_impl->diskClaimed) {
            DADiskUnclaim(m_impl->daDisk);
            m_impl->diskClaimed = false;
        }
        CFRelease(m_impl->daDisk);
        m_impl->daDisk = nullptr;
    }
    if (m_impl->daSession) {
        DASessionSetDispatchQueue(m_impl->daSession, nullptr);
        CFRelease(m_impl->daSession);
        m_impl->daSession = nullptr;
    }
    m_impl->daQueue = nullptr;
}

bool MacScsiDriver::executeScsi(
    const uint8_t* cdb,
    uint8_t cdbLen,
    void* buffer,
    uint32_t bufferLen,
    int direction,
    uint32_t timeoutMs,
    uint32_t* outTransferred,
    uint8_t* outScsiStatus,
    uint8_t outSense[32],
    std::string* outError
) {
    if (outTransferred) *outTransferred = 0;
    if (outScsiStatus) *outScsiStatus = 0xFF;
    if (outSense) std::memset(outSense, 0, 32);

    if (!m_impl->scsiDevice || !m_impl->exclusive) {
        if (outError) *outError = "SCSI device is not open with exclusive access.";
        return false;
    }

    SCSITaskInterface** task = (*m_impl->scsiDevice)->CreateSCSITask(m_impl->scsiDevice);
    if (!task) {
        if (outError) *outError = "CreateSCSITask failed.";
        return false;
    }

    SCSICommandDescriptorBlock cdbBlock = {};
    std::memcpy(cdbBlock, cdb, std::min<size_t>(cdbLen, sizeof(cdbBlock)));
    (*task)->SetCommandDescriptorBlock(task, cdbBlock, cdbLen);

    IOVirtualRange range{};
    if (buffer && bufferLen > 0 && direction != CDM_DIR_NONE) {
        range.address = reinterpret_cast<IOVirtualAddress>(buffer);
        range.length  = static_cast<IOByteCount>(bufferLen);
        UInt8 dir = (direction == CDM_DIR_IN)
            ? kSCSIDataTransfer_FromTargetToInitiator
            : kSCSIDataTransfer_FromInitiatorToTarget;
        (*task)->SetScatterGatherEntries(task, &range, 1, bufferLen, dir);
    } else {
        (*task)->SetScatterGatherEntries(task, nullptr, 0, 0, kSCSIDataTransfer_NoDataTransfer);
    }

    (*task)->SetTimeoutDuration(task, timeoutMs ? timeoutMs : 15000);

    SCSI_Sense_Data senseData{};
    SCSITaskStatus taskStatus = kSCSITaskStatus_No_Status;
    UInt64 realized = 0;

    IOReturn kr = (*task)->ExecuteTaskSync(task, &senseData, &taskStatus, &realized);
    (*task)->Release(task);

    if (outTransferred) *outTransferred = static_cast<uint32_t>(realized);
    if (outScsiStatus) *outScsiStatus = static_cast<uint8_t>(taskStatus);
    if (outSense) {
        std::memcpy(outSense, &senseData, std::min<size_t>(sizeof(senseData), 32));
    }

    if (kr != kIOReturnSuccess || taskStatus != kSCSITaskStatus_GOOD) {
        if (outError) {
            char msg[128];
            uint8_t sk   = outSense ? (outSense[2] & 0x0F) : 0;
            uint8_t asc  = outSense ? outSense[12] : 0;
            uint8_t ascq = outSense ? outSense[13] : 0;
            std::snprintf(msg, sizeof(msg), "SCSI command 0x%02X failed (status=0x%02X, sense=%02X/%02X/%02X)",
                          cdb[0], static_cast<unsigned>(taskStatus), sk, asc, ascq);
            *outError = msg;
        }
        return false;
    }

    return true;
}

bool MacScsiDriver::exactRead(
    const uint8_t* cdb,
    uint8_t cdbLen,
    void* buffer,
    uint32_t bufferLen,
    uint32_t timeoutMs,
    uint8_t outSense[32],
    std::string* outError
) {
    uint32_t transferred = 0;
    uint8_t status = 0;
    bool ok = executeScsi(cdb, cdbLen, buffer, bufferLen, CDM_DIR_IN, timeoutMs,
                          &transferred, &status, outSense, outError);
    return ok && transferred == bufferLen;
}

bool MacScsiDriver::waitUnitReady(int maxAttempts) {
    uint8_t cdb[6] = {0x00, 0, 0, 0, 0, 0}; // TEST UNIT READY
    uint8_t sense[32] = {};
    for (int i = 0; i < maxAttempts; ++i) {
        uint32_t xfer = 0;
        uint8_t status = 0;
        if (executeScsi(cdb, 6, nullptr, 0, CDM_DIR_NONE, 5000, &xfer, &status, sense, nullptr)) {
            return true;
        }
        uint8_t sk = sense[2] & 0x0F;
        uint8_t asc = sense[12];
        if (sk == 0x02 && asc == 0x3A) return false;
        std::this_thread::sleep_for(std::chrono::milliseconds(350));
    }
    return false;
}

bool MacScsiDriver::setReadSpeed(int32_t speedX) {
    uint16_t kbps = 0xFFFF;
    if (speedX > 0 && speedX < 255) {
        uint32_t calc = static_cast<uint32_t>(speedX) * 176;
        kbps = (calc > 0xFFFF) ? 0xFFFF : static_cast<uint16_t>(calc);
    }
    uint8_t cdb[12] = {
        0xBB, 0x00,
        static_cast<uint8_t>((kbps >> 8) & 0xFF),
        static_cast<uint8_t>(kbps & 0xFF),
        0xFF, 0xFF, 0, 0, 0, 0, 0, 0
    };
    uint8_t sense[32] = {};
    uint32_t xfer = 0;
    uint8_t status = 0;
    return executeScsi(cdb, 12, nullptr, 0, CDM_DIR_NONE, 5000, &xfer, &status, sense, nullptr);
}

bool MacScsiDriver::ejectMedia(std::string& outError) {
    waitUnitReady(2);
    uint8_t unlockCdb[6] = {0x1E, 0, 0, 0, 0x00, 0};
    uint8_t sense[32] = {};
    uint32_t xfer = 0;
    uint8_t status = 0;
    executeScsi(unlockCdb, 6, nullptr, 0, CDM_DIR_NONE, 5000, &xfer, &status, sense, nullptr);

    uint8_t ejectCdb[6] = {0x1B, 0x00, 0, 0, 0x02, 0};
    return executeScsi(ejectCdb, 6, nullptr, 0, CDM_DIR_NONE, 15000, &xfer, &status, sense, &outError);
}

} // namespace cdm
