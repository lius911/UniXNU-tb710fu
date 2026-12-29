#include <CoreFoundation/CoreFoundation.h>
#include <IOKit/IOKitLib.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

static int wait_for_windowserver(int max_sec) {
    for (int i = 0; i < max_sec; i++) {
        if (system("/usr/bin/pgrep -x WindowServer >/dev/null 2>&1") == 0) return 1;
        sleep(1);
    }
    return 0;
}

int main(int argc, char **argv) {
    int now = (argc > 1 && strcmp(argv[1], "--now") == 0);
    if (!now) {
        if (!wait_for_windowserver(120)) {
            fprintf(stderr, "tb710fu-mark-boot-ok: WindowServer not up after 120s; skipping\n");
            return 1;
        }
        sleep(15);
    }
    io_service_t blk = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("NativeUfsBlock"));
    if (blk == IO_OBJECT_NULL) {
        fprintf(stderr, "tb710fu-mark-boot-ok: NativeUfsBlock not found\n");
        return 2;
    }
    io_registry_entry_t parent = IO_OBJECT_NULL;
    kern_return_t kr = IORegistryEntryGetParentEntry(blk, kIOServicePlane, &parent);
    IOObjectRelease(blk);
    if (kr != KERN_SUCCESS || parent == IO_OBJECT_NULL) {
        fprintf(stderr, "tb710fu-mark-boot-ok: NativeUfs parent not found (kr=0x%x)\n", kr);
        return 3;
    }
    kr = IORegistryEntrySetCFProperty(parent, CFSTR("MarkBootSuccessful"), kCFBooleanTrue);
    IOObjectRelease(parent);
    if (kr != KERN_SUCCESS) {
        fprintf(stderr, "tb710fu-mark-boot-ok: NativeUfs MarkBootSuccessful failed (kr=0x%x)\n", kr);
        return 4;
    }
    printf("tb710fu-mark-boot-ok: NativeUfs marked LUN4 boot_b successful (0x7F)\n");
    return 0;
}
