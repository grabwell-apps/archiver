// Defines the SDK's COM interface IDs once for the whole app (7-Zip does this in its DLL export file, which we don't
// use). MyInitGuid.h must come before every interface header in this file only.
#include "../../Vendor/lzma-sdk/CPP/Common/Common.h"
#include "../../Vendor/lzma-sdk/CPP/Common/MyInitGuid.h"

#include "../../Vendor/lzma-sdk/CPP/7zip/ICoder.h"
#include "../../Vendor/lzma-sdk/CPP/7zip/IPassword.h"
#include "../../Vendor/lzma-sdk/CPP/7zip/IProgress.h"
#include "../../Vendor/lzma-sdk/CPP/7zip/IStream.h"
#include "../../Vendor/lzma-sdk/CPP/7zip/Archive/IArchive.h"

// The 7z handler registers itself in 7-Zip's list of formats at start-up. We create the handler directly and have
// no such list, so registering does nothing.
#include "../../Vendor/lzma-sdk/CPP/7zip/Common/RegisterArc.h"
void RegisterArc(const CArcInfo *) throw() {}
