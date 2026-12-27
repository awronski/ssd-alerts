#pragma once
#include <stdbool.h>
#include <IOKit/IOKitLib.h>
#if !__has_include(<IOKit/storage/nvme/NVMeSMARTLibExternal.h>)
#error "Automatic limits require a macOS SDK with NVMeSMARTLibExternal.h"
#endif
#include <IOKit/storage/nvme/NVMeSMARTLibExternal.h>

// NVMe SMART "Percentage Used" is a vendor estimate, not disk space occupied.
// An unsupported device or failed read is not 0% wear.
static inline int readNVMeWear(io_service_t device, uint64_t *units, bool *warning, bool *temperature) {
    *units = 0;
    *warning = false;
    *temperature = false;
    IOCFPlugInInterface **plugin = NULL;
    SInt32 score = 0;
    if (IOCreatePlugInInterfaceForService(device, kIONVMeSMARTUserClientTypeID,
            kIOCFPlugInInterfaceID, &plugin, &score) != kIOReturnSuccess || !plugin) return -1;

    IONVMeSMARTInterface **smart = NULL;
    HRESULT status = (*plugin)->QueryInterface(plugin, CFUUIDGetUUIDBytes(kIONVMeSMARTInterfaceID),
                                               (LPVOID *)&smart);
    if (status != S_OK || !smart) {
        IODestroyPlugInInterface(plugin);
        return -1;
    }
    NVMeSMARTData data = {0};
    IOReturn result = (*smart)->SMARTReadData(smart, &data);
    (*smart)->Release(smart);
    // Stop the SMART session as well as releasing the plug-in reference.
    // Otherwise this process can block the next read, including its own.
    IODestroyPlugInInterface(plugin);
    if (result == kIOReturnSuccess) {
        // NVMe fields are little-endian on both supported Mac architectures.
        // Never truncate a 128-bit count. Zero means unavailable.
        if (!data.DATA_UNITS_WRITTEN[1]) *units = data.DATA_UNITS_WRITTEN[0];
        // NVMe critical warning bit 1 is a temperature threshold excursion.
        *temperature = (data.CRITICAL_WARNING & 0x02) != 0;
        *warning = (data.CRITICAL_WARNING & ~0x02) || data.MEDIA_ERRORS[0] || data.MEDIA_ERRORS[1] ||
                   data.AVAILABLE_SPARE < data.AVAILABLE_SPARE_THRESHOLD;
        return data.PERCENTAGE_USED;
    }
    return -1;
}
