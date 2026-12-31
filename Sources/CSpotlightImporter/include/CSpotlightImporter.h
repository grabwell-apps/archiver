#pragma once
#include <CoreFoundation/CoreFoundation.h>

/// The factory named in the importer's Info.plist (CFPlugInFactories).
void *GrabwellArchiverImporterFactory(CFAllocatorRef allocator, CFUUIDRef typeID);
