#include <mach/mach_types.h>
#include <IOKit/IOLib.h>
#include <IOKit/IOService.h>
#include <IOKit/IOUserClient.h>
#include <IOKit/IOMemoryDescriptor.h>
#include "MMIOShiftShared.h"

extern "C" {
extern kern_return_t _start(kmod_info_t *ki, void *data);
extern kern_return_t _stop(kmod_info_t *ki, void *data);
__attribute__((visibility("default"))) kern_return_t (*_realmain)(kmod_info_t *ki, void *data) = 0;
__attribute__((visibility("default"))) kern_return_t (*_antimain)(kmod_info_t *ki, void *data) = 0;
__attribute__((visibility("default"))) KMOD_EXPLICIT_DECL(com.local.MMIOShift, "1.0", _start, _stop)
}

class MMIOShiftService : public IOService {
    OSDeclareDefaultStructors(MMIOShiftService)
public:
    bool start(IOService *provider) override;
    void stop(IOService *provider) override;
    IOReturn handleMMIO(MMIORequest *req);
};

class MMIOShiftUserClient : public IOUserClient {
    OSDeclareDefaultStructors(MMIOShiftUserClient)
private:
    MMIOShiftService *fProvider = nullptr;
    task_t fTask = nullptr;

    static const IOExternalMethodDispatch sMethods[kMMIOSelectorCount];
    static IOReturn sMethodRW(OSObject *target, void *reference, IOExternalMethodArguments *args);

public:
    bool initWithTask(task_t owningTask, void *securityToken, UInt32 type, OSDictionary *properties) override;
    bool start(IOService *provider) override;
    void stop(IOService *provider) override;
    IOReturn clientClose() override;
    IOReturn externalMethod(uint32_t selector, IOExternalMethodArguments *args,
                            IOExternalMethodDispatch *dispatch, OSObject *target, void *reference) override;
};

OSDefineMetaClassAndStructors(MMIOShiftService, IOService)
OSDefineMetaClassAndStructors(MMIOShiftUserClient, IOUserClient)

bool MMIOShiftService::start(IOService *provider) {
    if (!IOService::start(provider)) return false;
    registerService();
    IOLog("MMIOShift: service started\n");
    return true;
}

void MMIOShiftService::stop(IOService *provider) {
    IOLog("MMIOShift: service stopped\n");
    IOService::stop(provider);
}

IOReturn MMIOShiftService::handleMMIO(MMIORequest *req) {
    if (!req) return kIOReturnBadArgument;
    if (req->size != 4 && req->size != 8) return kIOReturnBadArgument;
    if ((req->addr & (req->size - 1)) != 0) return kIOReturnNotAligned;
    if (req->addr < MMIO_MCHBAR_MIN || (req->addr + req->size - 1) > MMIO_MCHBAR_MAX) {
        return kIOReturnNotPermitted;
    }

    IOMemoryDescriptor *desc = IOMemoryDescriptor::withPhysicalAddress(
        (IOPhysicalAddress)req->addr, req->size, kIODirectionInOut);
    if (!desc) return kIOReturnNoMemory;

    IOReturn kr = desc->prepare(kIODirectionInOut);
    if (kr != kIOReturnSuccess) {
        desc->release();
        return kr;
    }

    IOMemoryMap *map = desc->map();
    if (!map) {
        desc->complete(kIODirectionInOut);
        desc->release();
        return kIOReturnVMError;
    }

    volatile uint32_t *ptr = (volatile uint32_t *)map->getVirtualAddress();
    if (!ptr) {
        map->release();
        desc->complete(kIODirectionInOut);
        desc->release();
        return kIOReturnVMError;
    }

    if (req->write) {
        if (req->size == 4) {
            ptr[0] = (uint32_t)(req->value & 0xFFFFFFFFULL);
        } else {
            ptr[0] = (uint32_t)(req->value & 0xFFFFFFFFULL);
            ptr[1] = (uint32_t)((req->value >> 32) & 0xFFFFFFFFULL);
        }
    } else {
        if (req->size == 4) {
            req->value = (uint64_t)ptr[0];
        } else {
            uint64_t lo = (uint64_t)ptr[0];
            uint64_t hi = (uint64_t)ptr[1];
            req->value = lo | (hi << 32);
        }
    }

    map->release();
    desc->complete(kIODirectionInOut);
    desc->release();
    return kIOReturnSuccess;
}

const IOExternalMethodDispatch MMIOShiftUserClient::sMethods[kMMIOSelectorCount] = {
    {
        &MMIOShiftUserClient::sMethodRW,
        0, sizeof(MMIORequest),
        0, sizeof(MMIORequest)
    }
};

bool MMIOShiftUserClient::initWithTask(task_t owningTask, void *securityToken, UInt32 type, OSDictionary *properties) {
    if (!IOUserClient::initWithTask(owningTask, securityToken, type, properties)) return false;
    fTask = owningTask;
    return true;
}

bool MMIOShiftUserClient::start(IOService *provider) {
    if (!IOUserClient::start(provider)) return false;
    fProvider = OSDynamicCast(MMIOShiftService, provider);
    if (!fProvider) return false;
    if (clientHasPrivilege(fTask, kIOClientPrivilegeAdministrator) != kIOReturnSuccess) {
        return false;
    }
    return true;
}

void MMIOShiftUserClient::stop(IOService *provider) {
    fProvider = nullptr;
    IOUserClient::stop(provider);
}

IOReturn MMIOShiftUserClient::clientClose() {
    terminate();
    return kIOReturnSuccess;
}

IOReturn MMIOShiftUserClient::externalMethod(uint32_t selector, IOExternalMethodArguments *args,
                                             IOExternalMethodDispatch *dispatch, OSObject *target, void *reference) {
    if (selector >= kMMIOSelectorCount) return kIOReturnUnsupported;
    dispatch = const_cast<IOExternalMethodDispatch *>(&sMethods[selector]);
    target = this;
    return IOUserClient::externalMethod(selector, args, dispatch, target, reference);
}

IOReturn MMIOShiftUserClient::sMethodRW(OSObject *target, void *reference, IOExternalMethodArguments *args) {
    MMIOShiftUserClient *me = OSDynamicCast(MMIOShiftUserClient, target);
    if (!me || !me->fProvider) return kIOReturnNotReady;
    if (!args || !args->structureInput || !args->structureOutput) return kIOReturnBadArgument;
    if (args->structureInputSize != sizeof(MMIORequest) || args->structureOutputSize != sizeof(MMIORequest)) {
        return kIOReturnBadArgument;
    }

    MMIORequest req = *(const MMIORequest *)args->structureInput;
    IOReturn kr = me->fProvider->handleMMIO(&req);
    if (kr == kIOReturnSuccess) {
        *(MMIORequest *)args->structureOutput = req;
    }
    return kr;
}
