#pragma once

#include "MacScsiDriver.h"
#include "include/ScsiBridge.h"
#include <string>

namespace cdm {

bool readDiscTocAndClassify(MacScsiDriver& driver, CDMTocInfo& outToc, std::string& outError);

} // namespace cdm
