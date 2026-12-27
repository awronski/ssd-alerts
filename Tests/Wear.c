// Exercise the actual reader with a single-client SMART plug-in, without touching a disk.
#include <assert.h>
#include <stdbool.h>
#include <stdio.h>
#include <IOKit/IOKitLib.h>
#include <IOKit/storage/nvme/NVMeSMARTLibExternal.h>

static bool openClient, failOpen, failQuery, failRead;
static NVMeSMARTData fixture;
static int smartReleases, pluginReleases;

static IOReturn stop(void *self) {
    assert(openClient);
    openClient = false;
    return kIOReturnSuccess;
}

static ULONG releasePlugin(void *self) { pluginReleases++; return 0; }
static ULONG releaseSmart(void *self) { smartReleases++; return 0; }

static IOReturn readData(void *self, NVMeSMARTData *data) {
    assert(openClient);
    if (failRead) return kIOReturnOffline;
    *data = fixture;
    return kIOReturnSuccess;
}

static HRESULT query(void *self, REFIID iid, LPVOID *out) {
    static IONVMeSMARTInterface smart = { .Release = releaseSmart, .SMARTReadData = readData };
    static IONVMeSMARTInterface *interface = &smart;
    if (failQuery) return E_NOINTERFACE;
    *out = &interface;
    return S_OK;
}

static IOReturn create(io_service_t device, CFUUIDRef type, CFUUIDRef id,
                       IOCFPlugInInterface ***out, SInt32 *score) {
    static IOCFPlugInInterface plugin = { .QueryInterface = query, .Release = releasePlugin, .Stop = stop };
    static IOCFPlugInInterface *interface = &plugin;
    if (failOpen || openClient) return kIOReturnNoResources;
    openClient = true;
    *out = &interface;
    return kIOReturnSuccess;
}

#define IOCreatePlugInInterfaceForService create
#include "../Sources/Wear.h"

int main(void) {
    uint64_t units;
    bool warning, temperature;
    fixture.PERCENTAGE_USED = 4;
    fixture.DATA_UNITS_WRITTEN[0] = 123;
    assert(readNVMeWear(1, &units, &warning, &temperature) == 4 && units == 123 && !warning && !temperature);
    if (readNVMeWear(1, &units, &warning, &temperature) != 4) {
        puts("FAIL: the first SMART read blocked the second read");
        return 1;
    }
    failOpen = true;
    assert(readNVMeWear(1, &units, &warning, &temperature) == -1 && !openClient && units == 0);
    failOpen = false;
    failRead = true;
    assert(readNVMeWear(1, &units, &warning, &temperature) == -1 && !openClient && units == 0);
    failRead = false;
    failQuery = true;
    assert(readNVMeWear(1, &units, &warning, &temperature) == -1 && !openClient);
    failQuery = false;
    assert(readNVMeWear(1, &units, &warning, &temperature) == 4 && !openClient);
    assert(pluginReleases == 5 && smartReleases == 4);
    fixture.CRITICAL_WARNING = 2;
    assert(readNVMeWear(1, &units, &warning, &temperature) == 4 && temperature && !warning);
    fixture.CRITICAL_WARNING = 3;
    assert(readNVMeWear(1, &units, &warning, &temperature) == 4 && temperature && warning);
    fixture.CRITICAL_WARNING = 0;
    fixture.MEDIA_ERRORS[1] = 1;
    assert(readNVMeWear(1, &units, &warning, &temperature) == 4 && !temperature && warning);
    fixture.MEDIA_ERRORS[1] = 0;
    fixture.AVAILABLE_SPARE_THRESHOLD = 10;
    fixture.AVAILABLE_SPARE = 5;
    assert(readNVMeWear(1, &units, &warning, &temperature) == 4 && warning);
    fixture.AVAILABLE_SPARE = 10;
    fixture.DATA_UNITS_WRITTEN[1] = 1;
    assert(readNVMeWear(1, &units, &warning, &temperature) == 4 && units == 0 && !warning && !openClient);
    puts("Passed: SMART cleanup, critical flags, temperature, media errors, spare and overflow");
}
