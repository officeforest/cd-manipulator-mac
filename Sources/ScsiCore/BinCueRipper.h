#pragma once

#include "include/ScsiBridge.h"
#include <string>

namespace cdm {

bool ripBinCueDisc(
    uint64_t registryId,
    const std::string& outputCuePath,
    int32_t readSpeed,
    const volatile bool* cancelFlag,
    CDMProgressFn progressCb,
    CDMLogFn logCb,
    void* cbCtx,
    std::string& outError
);

} // namespace cdm
