#include "TB4117USBClient.h"
#include "TB4117USBDriver.h"
#include "../Shared/ProbeProtocol.h"

#include <DriverKit/IOLib.h>

struct TB4117USBClient_IVars {
    uint64_t receipt[TB4117ReceiptCount];
};

bool TB4117USBClient::init() {
    if (!super::init()) {
        return false;
    }
    ivars = IONewZero(TB4117USBClient_IVars, 1);
    return ivars != nullptr;
}

void TB4117USBClient::free() {
    IOSafeDeleteNULL(ivars, TB4117USBClient_IVars, 1);
    super::free();
}

kern_return_t TB4117USBClient::Start_Impl(IOService* provider) {
    auto* driver = OSDynamicCast(TB4117USBDriver, provider);
    if (driver == nullptr) {
        return kIOReturnUnsupported;
    }
    const auto status = Start(provider, SUPERDISPATCH);
    if (status == kIOReturnSuccess) {
        driver->CopyReceipt(ivars->receipt);
    }
    return status;
}

kern_return_t TB4117USBClient::ExternalMethod(uint64_t selector,
                                             IOUserClientMethodArguments* arguments,
                                             const IOUserClientMethodDispatch*,
                                             OSObject*, void*) {
    if (selector != TB4117ProbeReadReceipt || arguments == nullptr) {
        return kIOReturnUnsupported;
    }
    static const IOUserClientMethodDispatch receiptMethod{
        .function = &TB4117USBClient::SendReceipt,
        .checkCompletionExists = false,
        .checkScalarInputCount = 0,
        .checkStructureInputSize = 0,
        .checkScalarOutputCount = TB4117ReceiptCount,
        .checkStructureOutputSize = 0,
    };
    return super::ExternalMethod(selector, arguments, &receiptMethod, this, nullptr);
}

kern_return_t TB4117USBClient::SendReceipt(OSObject* target, void*,
                                          IOUserClientMethodArguments* arguments) {
    auto* client = OSDynamicCast(TB4117USBClient, target);
    if (client == nullptr || arguments->scalarOutput == nullptr) {
        return kIOReturnBadArgument;
    }
    for (unsigned index = 0; index < TB4117ReceiptCount; ++index) {
        arguments->scalarOutput[index] = client->ivars->receipt[index];
    }
    return kIOReturnSuccess;
}
