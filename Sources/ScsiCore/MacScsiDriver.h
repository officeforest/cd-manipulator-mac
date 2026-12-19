#pragma once

#include "include/ScsiBridge.h"
#include <cstdint>
#include <memory>
#include <string>
#include <vector>

namespace cdm {

class MacScsiDriver {
public:
    MacScsiDriver();
    ~MacScsiDriver();

    MacScsiDriver(const MacScsiDriver&) = delete;
    MacScsiDriver& operator=(const MacScsiDriver&) = delete;

    static std::vector<CDMDriveInfo> listDrives();

    bool open(uint64_t registryId, bool unmountAndExclusive, std::string& outError);
    void close();

    bool executeScsi(
        const uint8_t* cdb,
        uint8_t cdbLen,
        void* buffer,
        uint32_t bufferLen,
        int direction,
        uint32_t timeoutMs,
        uint32_t* outTransferred,
        uint8_t* outScsiStatus,
        uint8_t outSense[32],
        std::string* outError = nullptr
    );

    bool exactRead(
        const uint8_t* cdb,
        uint8_t cdbLen,
        void* buffer,
        uint32_t bufferLen,
        uint32_t timeoutMs,
        uint8_t outSense[32],
        std::string* outError = nullptr
    );

    bool waitUnitReady(int maxAttempts = 4);
    bool setReadSpeed(int32_t speedX); // 0 or >=255: MAX, else 1/4/8...
    bool setMaxSpeed() { return setReadSpeed(0); }
    bool ejectMedia(std::string& outError);

private:
    struct Impl;
    std::unique_ptr<Impl> m_impl;
};

} // namespace cdm
