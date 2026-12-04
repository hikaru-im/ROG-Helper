// Read-only registry/catalogue inspection. Does not load drivers or open user clients.
#import <Foundation/Foundation.h>
#import <IOKit/IOKitLib.h>
#import <IOKit/IOKitServer.h>
#import <IOKit/IOCFUnserialize.h>
#import <mach/mach.h>

int main(void) {
    @autoreleasepool {
        io_iterator_t iterator = 0;
        kern_return_t status = IOServiceGetMatchingServices(kIOMainPortDefault,
            IOServiceMatching("IOACPIPlatformDevice"), &iterator);
        if (status != KERN_SUCCESS) return 1;
        io_service_t device;
        while ((device = IOIteratorNext(iterator))) {
            io_name_t name = {};
            IORegistryEntryGetNameInPlane(device, "IOACPIPlane", name);
            if (strcmp(name, "ATKD") != 0) { IOObjectRelease(device); continue; }
            io_string_t path = {};
            IORegistryEntryGetPath(device, "IOACPIPlane", path);
            printf("ATKD path: %s\n", path);
            io_registry_entry_t parent = 0;
            if (IORegistryEntryGetParentEntry(device, "IOACPIPlane", &parent) == KERN_SUCCESS) {
                io_name_t parentName = {};
                IORegistryEntryGetNameInPlane(parent, "IOACPIPlane", parentName);
                printf("ACPI parent: %s\n", parentName);
                IOObjectRelease(parent);
            }
            for (NSString *candidate in @[@"ATKD", @"PNP0C14", @"PNP0c14"]) {
                NSDictionary *match = @{@"IOProviderClass": @"IOACPIPlatformDevice", @"IONameMatch": candidate};
                boolean_t matches = false;
                status = IOServiceMatchPropertyTable(device, (__bridge CFDictionaryRef)match, &matches);
                printf("IONameMatch=%s status=0x%x matches=%d\n", candidate.UTF8String, status, matches);
            }
            io_iterator_t children = 0;
            if (IORegistryEntryGetChildIterator(device, kIOServicePlane, &children) == KERN_SUCCESS) {
                io_registry_entry_t child;
                unsigned count = 0;
                while ((child = IOIteratorNext(children))) {
                    io_name_t childName = {};
                    IORegistryEntryGetName(child, childName);
                    printf("ATKD child: %s\n", childName);
                    IOObjectRelease(child); ++count;
                }
                printf("ATKD service children: %u\n", count);
                IOObjectRelease(children);
            }
            IOObjectRelease(device);
        }
        IOObjectRelease(iterator);
        mach_port_t port = MACH_PORT_NULL;
        status = IOMainPort(MACH_PORT_NULL, &port);
        char *data = NULL; uint32_t size = 0;
        if (status == KERN_SUCCESS) status = IOCatalogueGetData(port, kIOCatalogGetContents, &data, &size);
        printf("Catalogue read: 0x%x (%u bytes)\n", status, size);
        if (status == KERN_SUCCESS && data && size) {
            CFStringRef error = NULL;
            CFTypeRef obj = IOCFUnserializeWithSize(data, size, kCFAllocatorDefault, 0, &error);
            if (obj && CFGetTypeID(obj) == CFArrayGetTypeID()) {
                for (NSDictionary *item in (__bridge NSArray *)obj) {
                    if ([item[@"IOClass"] isEqual:@"ROGACPIBridge"])
                        printf("Loaded personality: %s\n", item.description.UTF8String);
                }
            } else printf("Catalogue decode failed\n");
            if (obj) CFRelease(obj);
            if (error) CFRelease(error);
            vm_deallocate(mach_task_self(), (vm_address_t)data, size);
        }
        if (port) mach_port_deallocate(mach_task_self(), port);
    }
    return 0;
}
