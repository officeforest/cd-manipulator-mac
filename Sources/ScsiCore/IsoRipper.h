#pragma once

#include "include/ScsiBridge.h"
#include <string>

namespace cdm {

bool ripIso9660Track(
    uint64_t registryId,
    const std::string& outputIsoPath,
    int32_t readSpeed,
    const volatile bool* cancelFlag,
    CDMProgressFn progressCb,
    CDMLogFn logCb,
    void* cbCtx,
    std::string& outError
);

} // namespace cdm
