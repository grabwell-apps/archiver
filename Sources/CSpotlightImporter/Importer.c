// Spotlight importer plug-in (G-A8.31): the plug-in interface Spotlight loads from
// Contents/Library/Spotlight/<name>.mdimporter, written from Apple's documented MDImporter interface. It only hands
// each file to GrabwellArchiverImport (SpotlightImporter/Import.swift), which reads the names inside the archive.
// Spotlight import extensions (CSImportExtension) don't run on macOS, so this older plug-in form is used.
#include <CoreFoundation/CoreFoundation.h>
#include <CoreFoundation/CFPlugInCOM.h>
#include <CoreServices/CoreServices.h>
#include <stdbool.h>
#include <stdlib.h>
#include "CSpotlightImporter.h"

extern bool GrabwellArchiverImport(CFMutableDictionaryRef attributes, CFStringRef contentTypeUTI, CFStringRef pathToFile);

#define FACTORY_ID CFSTR("A2E90BE8-1909-4B05-8488-2B7C5BBF009A")

typedef struct {
    MDImporterInterfaceStruct *interface;
    CFUUIDRef factoryID;
    UInt32 refCount;
} Importer;

static HRESULT ImporterQueryInterface(void *thisInstance, REFIID iid, LPVOID *ppv);
static ULONG ImporterAddRef(void *thisInstance);
static ULONG ImporterRelease(void *thisInstance);

static Boolean ImporterImportData(void *thisInterface, CFMutableDictionaryRef attributes, CFStringRef contentTypeUTI,
                                  CFStringRef pathToFile) {
    (void)thisInterface;
    return GrabwellArchiverImport(attributes, contentTypeUTI, pathToFile) ? TRUE : FALSE;
}

static MDImporterInterfaceStruct importerInterface = {
    NULL,
    ImporterQueryInterface,
    ImporterAddRef,
    ImporterRelease,
    ImporterImportData
};

static HRESULT ImporterQueryInterface(void *thisInstance, REFIID iid, LPVOID *ppv) {
    CFUUIDRef asked = CFUUIDCreateFromUUIDBytes(kCFAllocatorDefault, iid);
    HRESULT result = E_NOINTERFACE;
    *ppv = NULL;
    if (CFEqual(asked, kMDImporterInterfaceID) || CFEqual(asked, IUnknownUUID)) {
        ImporterAddRef(thisInstance);
        *ppv = thisInstance;
        result = S_OK;
    }
    CFRelease(asked);
    return result;
}

static ULONG ImporterAddRef(void *thisInstance) {
    Importer *me = (Importer *)thisInstance;
    return ++me->refCount;
}

static ULONG ImporterRelease(void *thisInstance) {
    Importer *me = (Importer *)thisInstance;
    if (--me->refCount > 0) return me->refCount;
    CFPlugInRemoveInstanceForFactory(me->factoryID);
    CFRelease(me->factoryID);
    free(me);
    return 0;
}

void *GrabwellArchiverImporterFactory(CFAllocatorRef allocator, CFUUIDRef typeID) {
    (void)allocator;
    if (!CFEqual(typeID, kMDImporterTypeID)) return NULL;
    Importer *me = (Importer *)calloc(1, sizeof(Importer));
    if (!me) return NULL;
    me->interface = &importerInterface;
    me->factoryID = CFUUIDCreateFromString(kCFAllocatorDefault, FACTORY_ID);
    me->refCount = 1;
    CFPlugInAddInstanceForFactory(me->factoryID);
    return me;
}
