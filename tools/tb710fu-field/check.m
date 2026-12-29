// SPDX-License-Identifier: BSD-2-Clause-Patent
// Read-only board counters. Only project documented numeric fields and fixed labels.
#import <Foundation/Foundation.h>
#import <IOKit/IOKitLib.h>
#import <IOKit/ps/IOPowerSources.h>
#import <IOKit/ps/IOPSKeys.h>
#include <sys/sysctl.h>
#include <assert.h>
#include <limits.h>
#include <stdlib.h>
#include <string.h>

// Keep missing evidence distinct from a legitimate zero reading.
static id value(id obj) { return obj ?: NSNull.null; }

static NSString *sysString(const char *name) {
    char text[16384] = {};
    size_t n = sizeof(text) - 1;
    if (sysctlbyname(name, text, &n, NULL, 0) || !n || n >= sizeof(text)) return nil;
    text[n] = 0;
    return [NSString stringWithUTF8String:text];
}

static NSNumber *sysInt(const char *name) {
    int number = 0;
    size_t n = sizeof(number);
    if (sysctlbyname(name, &number, &n, NULL, 0) || n != sizeof(number)) return nil;
    return @(number);
}

static NSString *validUUID(id text) {
    if (![text isKindOfClass:NSString.class]) return nil;
    NSUUID *uuid = [[NSUUID alloc] initWithUUIDString:text];
    if ([uuid.UUIDString isEqualToString:@"00000000-0000-0000-0000-000000000000"]) return nil;
    return uuid.UUIDString;
}

typedef struct {
    BOOL plugged, source, sink, connectedPD, requestValid, pps;
    BOOL batteryValid, usbValid, usbBelowBattery, charging;
    int32_t batteryMv, batteryMa, inputMv, inputMa, maxMa, requestedMv, requestedMa;
    int64_t batteryMw, inputMw, requestedMw;
} TbPowerSample;

static inline int32_t tbPositiveReading(NSNumber *n) {
    // Older kernels exported a missing reading as unsigned -1.
    int64_t v = n.longLongValue;
    return v > 0 && v <= INT32_MAX ? (int32_t)v : 0;
}

static inline TbPowerSample tbPowerSample(NSDictionary *d) {
    TbPowerSample p = {};
    p.plugged = [d[@"ExternalConnected"] boolValue];
    p.batteryMv = tbPositiveReading(d[@"Voltage"]);
    NSNumber *battery = d[@"InstantAmperage"] ?: d[@"Amperage"];
    p.batteryMa = (int32_t)battery.unsignedIntValue;
    p.batteryValid = battery && p.batteryMv && [d[@"Tb710fuBatteryPowerValid"] boolValue];
    if (p.batteryValid) p.batteryMw = (int64_t)p.batteryMv * p.batteryMa / 1000;

    uint32_t word = [d[@"Tb710fuUcsiStatus"] unsignedIntValue];
    BOOL valid = d[@"Tb710fuUcsiStatus"] && [d[@"Tb710fuUcsiStatusValid"] boolValue];
    BOOL connected = valid && (word & (1u << 19));
    p.source = connected && (word & (1u << 20));
    p.sink = connected && !p.source;
    p.connectedPD = p.sink && ((word >> 16) & 7u) == 3;
    // An explicit source/disconnect takes precedence over the old reading.
    if (valid && !p.sink) p.plugged = NO;
    p.charging = p.plugged && p.batteryValid && p.batteryMa > 0 && [d[@"IsCharging"] boolValue];
    if (!p.plugged) return p;
    p.inputMv = tbPositiveReading(d[@"Tb710fuUsbInputVoltageMv"]);
    p.inputMa = tbPositiveReading(d[@"Tb710fuUsbInputCurrentMa"]);
    p.maxMa = tbPositiveReading(d[@"Tb710fuUsbCurrentMaxUa"]) / 1000;
    NSNumber *status = d[@"Tb710fuUsbInputStatus"];
    if (p.inputMv && p.inputMa && (!status || status.intValue == 6) &&
        [d[@"Tb710fuUsbInputPowerValid"] boolValue]) {
        // USB and battery measurements can arrive on different cycles.
        int64_t mw = (int64_t)p.inputMv * p.inputMa / 1000;
        p.usbBelowBattery = p.batteryValid && p.batteryMw > mw;
        p.usbValid = mw > 0 && !p.usbBelowBattery;
        if (p.usbValid) p.inputMw = mw;
    }

    // Require the raw pair as well as the decoded fields. A stale RDO
    // alone cannot identify the supply or its negotiated current.
    uint32_t rdo = [d[@"Tb710fuUcsiRDO"] unsignedIntValue], pos = rdo >> 28;
    uint32_t pdo = [d[@"Tb710fuUcsiSourcePDO"] unsignedIntValue];
    NSNumber *pps = d[@"Tb710fuUsbPdPps"];
    if (!p.connectedPD || [d[@"Tb710fuUcsiPdoQuarantined"] boolValue] ||
        pos < 1 || pos > 7 || !pdo || !pps) return p;
    int32_t mv, ma;
    if (pps.boolValue && (pdo >> 28) == 12 && !(rdo & ((7u << 20) | (3u << 7)))) {
        mv = ((rdo >> 9) & 0x7ff) * 20;
        ma = (rdo & 0x7f) * 50;
        int32_t minMv = ((pdo >> 8) & 0xff) * 100;
        if (!minMv || mv < minMv || mv > (int32_t)((pdo >> 17) & 0xff) * 100 ||
            ma > (int32_t)(pdo & 0x7f) * 50) return p;
    } else if (!pps.boolValue && !(pdo >> 30)) {
        mv = ((pdo >> 10) & 0x3ff) * 50;
        ma = ((rdo >> 10) & 0x3ff) * 10;
        if (ma > (int32_t)(pdo & 0x3ff) * 10) return p;
    } else return p;

    int64_t mw = (int64_t)mv * ma / 1000;
    if (mv && ma && mw && mv == [d[@"Tb710fuUsbPdRequestMv"] longLongValue] &&
        ma == [d[@"Tb710fuUsbPdRequestMa"] longLongValue] &&
        mw == [d[@"Tb710fuUsbPdRequestMw"] longLongValue]) {
        p.requestValid = YES;
        p.pps = pps.boolValue;
        p.requestedMv = mv;
        p.requestedMa = ma;
        p.requestedMw = mw;
    }
    return p;
}

static id prop(io_service_t service, NSString *key) {
    return CFBridgingRelease(IORegistryEntryCreateCFProperty(service,
                       (__bridge CFStringRef)key, kCFAllocatorDefault, 0));
}

// Preserve signed IOKit values. The USB data role is the only allowed string.
static id field(NSString *key, id n) {
    if ([key isEqual:@"Tb710fuOtgRole"])
        return ([n isKindOfClass:NSString.class] && [@[@"host", @"device", @"blocked"] containsObject:n]) ? n : nil;
    if (![n isKindOfClass:NSNumber.class]) return nil;
    if ([key isEqual:@"Amperage"] || [key isEqual:@"InstantAmperage"] || [key isEqual:@"Tb710fuOtgStage"] ||
        [key isEqual:@"Tb710fuNotifySendResult"]) return @([n intValue]);
    if ([key isEqual:@"Tb710fuUcsiStatus"] || [key isEqual:@"Tb710fuOtgUcsiStatus"] ||
        [key isEqual:@"Tb710fuUcsiRDO"] || [key isEqual:@"Tb710fuUcsiSourcePDO"]) return @([n unsignedIntValue]);
    return n;
}

static NSString *direction(NSNumber *valid, NSNumber *word) {
    if (!valid.boolValue || !word) return nil;
    if (!(word.unsignedIntValue & (1u << 19))) return @"disconnected";
    return (word.unsignedIntValue & (1u << 20)) ? @"source" : @"sink";
}

static void describePort(NSMutableDictionary *row) {
    BOOL otg = row[@"Tb710fuOtgUcsiValid"] != nil;
    NSNumber *valid = row[otg ? @"Tb710fuOtgUcsiValid" : @"Tb710fuUcsiStatusValid"];
    NSNumber *status = row[otg ? @"Tb710fuOtgUcsiStatus" : @"Tb710fuUcsiStatus"];
    if (!valid && !status && !row[@"Tb710fuBatteryPowerValid"] && !row[@"Tb710fuPowerCycle"]) return;
    row[@"powerRole"] = value(direction(valid, status));
    if (otg) return;
    // A local enqueue, a firmware reply and a delivered event are separate
    // observations. Preserve missing counters on older kernels.
    NSNumber *attempts = row[@"Tb710fuNotifyAttempts"];
    NSNumber *result = row[@"Tb710fuNotifySendResult"];
    NSNumber *reply = row[@"Tb710fuNotifyReplyType"];
    row[@"notifyQueued"] = attempts.unsignedIntValue && result ? @(result.intValue == 0) : NSNull.null;
    row[@"notifyReplied"] = reply ? @(reply.intValue == 1 || reply.intValue == 2) : NSNull.null;
    const TbPowerSample p = tbPowerSample(row);
    row[@"pdSink"] = value(valid.boolValue && status ? @(p.connectedPD) : nil);
    row[@"pdRequest"] = p.requestValid ? (p.pps ? @"pps" : @"fixed") : NSNull.null;
    row[@"pdRequestMw"] = p.requestValid ? @(p.requestedMw) : NSNull.null;
    row[@"usbInputMw"] = p.usbValid ? @(p.inputMw) : NSNull.null;
    row[@"usbBelowBattery"] = @(p.usbBelowBattery);
    row[@"currentMaxMa"] = p.maxMa ? @(p.maxMa) : NSNull.null;
    row[@"batteryNetMw"] = p.batteryValid ? @(p.batteryMw) : NSNull.null;
    row[@"requestDeltaMv"] = p.inputMv && p.requestValid ? @(abs(p.requestedMv - p.inputMv)) : NSNull.null;
}

static NSArray *services(const char *cls, NSArray<NSString *> *keys) {
    io_iterator_t iterator = IO_OBJECT_NULL;
    CFMutableDictionaryRef match = IOServiceMatching(cls);
    if (!match || IOServiceGetMatchingServices(kIOMainPortDefault, match, &iterator) != KERN_SUCCESS)
        return nil;
    NSMutableArray *rows = [NSMutableArray array];
    io_service_t obj;
    while ((obj = IOIteratorNext(iterator))) {
        NSMutableDictionary *row = [NSMutableDictionary dictionary];
        // Fetch the full battery row once to avoid mixing two notification
        // cycles across dozens of separate registry calls. Export only keys.
        NSDictionary *battery = nil;
        if (!strcmp(cls, "Tb710fuBattery")) {
            CFMutableDictionaryRef all = NULL;
            if (IORegistryEntryCreateCFProperties(obj, &all, kCFAllocatorDefault, 0) != KERN_SUCCESS || !all) {
                IOObjectRelease(obj);
                IOObjectRelease(iterator);
                return nil;
            }
            battery = CFBridgingRelease(all);
        }
        for (NSString *key in keys) {
            id n = field(key, battery ? battery[key] : prop(obj, key));
            if (n) row[key] = n;
        }
        describePort(row);
        [rows addObject:row];
        IOObjectRelease(obj);
    }
    BOOL valid = IOIteratorIsValid(iterator);
    IOObjectRelease(iterator);
    return valid ? rows : nil;
}

static id found(NSArray *rows, NSString *v, NSString *p, int vid, int pid) {
    if (!rows) return NSNull.null;
    BOOL known = YES;
    for (NSDictionary *r in rows) {
        if (!r[v] || !r[p]) { known = NO; continue; }
        if ([r[v] intValue] == vid && [r[p] intValue] == pid) return @YES;
    }
    return known ? @NO : NSNull.null;
}

static NSDictionary *hid(void) {
    NSArray *devices = services("IOHIDDevice", @[@"VendorID", @"ProductID"]);
    return @{@"direct":found(devices, @"VendorID", @"ProductID", 0x17ef, 1),
             @"stylus":found(devices, @"VendorID", @"ProductID", 0x17ef, 7),
             @"pogoKeyboard":found(devices, @"VendorID", @"ProductID", 0x17ef, 4),
             @"virtualKeyboard":found(devices, @"VendorID", @"ProductID", 0x17ef, 8),
             @"absolutePointer":found(devices, @"VendorID", @"ProductID", 0x17ef, 3),
             @"trackpad":found(devices, @"VendorID", @"ProductID", 0x27c6, 0x9968),
             @"control":found(devices, @"VendorID", @"ProductID", 0x27c6, 0x9969)};
}

static id capture(NSString *s, NSString *expression) {
    if (!s) return NSNull.null;
    NSRegularExpression *re = [NSRegularExpression regularExpressionWithPattern:expression options:0 error:NULL];
    NSTextCheckingResult *m = [re firstMatchInString:s options:0 range:NSMakeRange(0, s.length)];
    return m && m.numberOfRanges > 1 ? [s substringWithRange:[m rangeAtIndex:1]] : NSNull.null;
}

static NSDictionary *numeric(NSString *s, NSString *keys) {
    if (!s) return nil;
    NSMutableDictionary *d = [NSMutableDictionary dictionary];
    for (NSString *key in [keys componentsSeparatedByString:@" "]) {
        id v = capture(s, [NSString stringWithFormat:@"(?:^|[ (])%@=(-?\\d+)(?![\\w.])", key]);
        if (v != NSNull.null) d[key] = @([v longLongValue]);
    }
    return d;
}

static NSString *group(NSString *s, NSString *pattern) {
    id r = capture(s, pattern);
    return r == NSNull.null ? nil : r;
}

static NSDictionary *displayPort(NSString *s) {
    if (!s) return nil;
    // EDID names may contain spaces, parentheses and key=value text. Only
    // accept telemetry before the name or in the complete terminal groups.
    NSString *prefix = group(s, @"^(stage=[^\\r\\n]*?) name=");
    NSString *tail = group(s, @" (bist=\\d+ scanout=\\([^()]*\\) audio=\\([^()]*\\))$");
    NSMutableDictionary *d = [NSMutableDictionary dictionary];
    if (prefix) [d addEntriesFromDictionary:numeric(prefix, @"stage err orient mux pin hpd irqcnt sink_lpcm48")];
    if (tail) {
        [d addEntriesFromDictionary:numeric(tail, @"bist active frames lm gen ext")];
        NSString *audio = group(tail, @"audio=\\(([^()]*)\\)$");
        if (audio) [d addEntriesFromDictionary:numeric(audio, @"ctrl route done")];
    }
    return d;
}

static NSDictionary *stylus(NSString *s) {
    if (!s) return nil;
    NSMutableDictionary *d = [numeric(s, @"enabled ack rc pending attempts touch_ready fw hid_ready samples frames in_range tip buttons battery age_ms mode_event mode_frames metadata invalid tails hid_errors touch_errors tip_down tip_up light_down hall_mask hall_age_ms "
        @"raw_64 raw_128 raw_256 raw_512 raw_8191 raw_over first_64 first_128 first_256 first_512 first_8191 first_over peak_64 peak_128 peak_256 peak_512 peak_8191 peak_over zero_active zero_buttons "
        @"pointer_requested pointer_active pointer_down pointer_up") mutableCopy];
    d[@"battery"] = value(d[@"battery"]);
    d[@"battery_source"] = capture(s, @"\\bbattery_source=(nvt|unknown)\\b");
    d[@"charging"] = capture(s, @"\\bcharging=(unknown)\\b");
    return d;
}

static NSDictionary *camera(NSString *s, NSArray *usb) {
    NSString *stream = group(s, @"(?m)^stream: ([^\\r\\n]*)");
    NSString *cap = group(s, @"(?m)^capture: ([^\\r\\n]*)");
    NSString *uvc = group(s, @"(?m)^uvc: ([^\\r\\n]*)");
    NSString *errors = group(uvc, @"\\berr=\\(([^()]*)\\)");
    NSMutableDictionary *stats = [NSMutableDictionary dictionary];
    if (stream) [stats addEntriesFromDictionary:numeric(stream, @"active cam seq ok wr_fail timeouts starting stopping stop_rc stop_errors focus_applied focus_errors")];
    if (uvc) [stats addEntriesFromDictionary:numeric(uvc, @"rear_frames front_frames rear_resumes front_resumes")];
    NSString *stage = group(uvc, @"^stage=(\\d+)\\b");
    NSString *ready = group(uvc, @"\\bready=(0x[0-3]/0x[0-3])\\b");
    id front = found(usb, @"idVendor", @"idProduct", 0x17ef, 0x7100);
    id rear = found(usb, @"idVendor", @"idProduct", 0x17ef, 0x7101);
    NSNumber *both = nil;
    if (ready && stage && front != NSNull.null && rear != NSNull.null)
        both = @([ready isEqual:@"0x3/0x3"] && stage.intValue == 10 && [front boolValue] && [rear boolValue]);
    return @{@"frontUsb":front, @"rearUsb":rear, @"bothEnumerated":value(both),
             @"uvcReady":value(ready), @"uvcStage":value(stage),
             @"readyMask":value(ready ? @([ready characterAtIndex:2] - '0') : nil),
             @"expectedMask":value(ready ? @([ready characterAtIndex:6] - '0') : nil),
             @"stats":value(stats.count ? stats : nil),
             @"capture":value(numeric(cap, @"rc sens wr_fail sof eof bd pkts")),
             @"uvcErrors":value(numeric(errors, @"open grab short worker close"))};
}

static NSNumber *batteryPercent(NSDictionary *d) {
    if (![d[@kIOPSTypeKey] isEqual:@kIOPSInternalBatteryType] ||
        ![d[@kIOPSIsPresentKey] isEqual:@YES]) return nil;
    NSNumber *cur = d[@kIOPSCurrentCapacityKey], *max = d[@kIOPSMaxCapacityKey];
    if (![cur isKindOfClass:NSNumber.class] || ![max isKindOfClass:NSNumber.class] ||
        CFGetTypeID((__bridge CFTypeRef)cur) == CFBooleanGetTypeID() ||
        CFGetTypeID((__bridge CFTypeRef)max) == CFBooleanGetTypeID()) return nil;
    const double a = cur.doubleValue, b = max.doubleValue;
    if (!(0 <= a && a <= b && b > 0 && b <= INT_MAX)) return nil;
    return @((int)(a * 100.0 / b + 0.5));
}
static NSNumber *systemBatteryPercent(void) {
    CFTypeRef info = IOPSCopyPowerSourcesInfo();
    if (!info) return nil;
    NSArray *sources = CFBridgingRelease(IOPSCopyPowerSourcesList(info));
    NSNumber *percent = nil;
    for (id src in sources) {
        NSDictionary *d = (__bridge NSDictionary *)IOPSGetPowerSourceDescription(info, (__bridge CFTypeRef)src);
        NSNumber *candidate = batteryPercent(d);
        if (!candidate) continue;
        if (percent) { percent = nil; break; }
        percent = candidate;
    }
    CFRelease(info);
    return percent;
}

static NSArray *powerRows(void) {
    NSArray *rows = services("Tb710fuBattery", @[
        @"Tb710fuPowerCycle", @"Tb710fuPowerCycleIntervalMs", @"Tb710fuNotifyAttempts",
        @"Tb710fuNotifySendResult", @"Tb710fuNotifyReplyType", @"Tb710fuNotifyCount",
        @"Tb710fuNotifyUsbCount", @"Tb710fuNotifyLastCode", @"Tb710fuNotifyIntervalMs",
        @"Tb710fuUcsiStatusReads", @"Tb710fuUcsiPdoSupported",
        @"Tb710fuUcsiPowerRole", @"Tb710fuUsbInputStatus", @"Tb710fuUsbCurrentMaxUa",
        @"Tb710fuUsbVoltageMaxUv", @"Tb710fuUsbPdVoltageDeltaMv", @"ChargeControlLimit",
        @"InstantAmperage", @"Tb710fuUcsiState", @"Tb710fuUcsiStatusValid", @"Tb710fuUcsiStatus", @"Tb710fuUcsiPdoQuarantined",
        @"Tb710fuUcsiRDO", @"Tb710fuUcsiSourcePDO", @"Tb710fuUsbPdSourceMinMv",
        @"Tb710fuUsbPdSourceMaxMv", @"Tb710fuUsbPdSourceMaxMa",
        @"Tb710fuUsbPdPps", @"Tb710fuUsbPdRequestMa", @"Tb710fuUsbPdRequestMv",
        @"Tb710fuUsbPdRequestMw", @"Tb710fuUsbInputPowerValid", @"Tb710fuUsbInputVoltageMv",
        @"Tb710fuBatteryChargeType", @"Tb710fuUcsiVersion", @"Tb710fuUsbInputSuspended",
        @"Tb710fuUsbInputCurrentMa", @"Tb710fuUsbAdapterType", @"Tb710fuUsbRealType",
        @"Tb710fuUsbInputLimitUa", @"Tb710fuBatteryPowerValid", @"ExternalConnected",
        @"AppleRawExternalConnected", @"AppleRawCurrentCapacity", @"AppleRawMaxCapacity",
        @"IsCharging", @"FullyCharged", @"TimeRemaining", @"CurrentCapacity", @"MaxCapacity",
        @"Voltage", @"Amperage", @"Temperature"]);
    if (rows.count != 1) return rows;
    NSMutableDictionary *row = [rows[0] mutableCopy];
    row[@"systemPercent"] = value(systemBatteryPercent());
    return @[row];
}

static NSDictionary *snapshot(void) {
    NSString *dp = sysString("kern.tb710fu_dp_status");
    NSString *cam = sysString("kern.tb710fu_cam_status");
    NSString *als = sysString("kern.tb710fu_als_status");
    NSString *perf = sysString("kern.tb710fu_perf_status");
    NSString *pen = sysString("kern.tb710fu_pen_status");
    NSArray *power = powerRows();
    NSArray *otg = services("Tb710fuOtgStatus", @[
        @"Tb710fuOtgRole", @"Tb710fuOtgStage", @"Tb710fuOtgUcsiValid", @"Tb710fuOtgUcsiStatus", @"Tb710fuOtgPdSinkHost",
        @"Tb710fuOtgDevices", @"Tb710fuOtgUsb3PhyReady", @"Tb710fuOtgUsb3Reverse", @"Tb710fuOtgUsb3ReservedForDp",
        @"Tb710fuOtgUsbAudioStreamingInterfaces", @"Tb710fuOtgUsbAudioStreamingBound"]);
    NSArray *usb = services("IOUSBHostDevice", @[@"idVendor", @"idProduct"]);
    NSDictionary *h = hid();
    BOOL board = (power.count || otg.count || (pen && [h[@"stylus"] isEqual:@YES]));
    return @{@"schema":@1, @"boardEvidence":@(board),
        @"timestamp":[[NSISO8601DateFormatter new] stringFromDate:NSDate.date],
        @"system":@{@"version":capture(sysString("kern.osproductversion"), @"^([0-9.]+)$"),
                    @"build":capture(sysString("kern.osversion"), @"^([0-9A-Za-z]+)$")},
        @"kernel":value(validUUID(sysString("kern.uuid"))),
        @"boot":value(validUUID(sysString("kern.bootsessionuuid"))),
        @"h4":value(numeric(sysString("kern.tb710fu_bt_status"),
                       @"boot open baud opens rx_pending tx_pending rx_dropped paced restored faults")),
        @"awdl":value(numeric(sysString("kern.tb710fu_awdl_status"),
                       @"power enabled sync ch6 peers announced pending drops tx_psf rx_psf tx_mif rx_mif tx_data rx_data rx_dropped "
                       @"tx_direct tx_linearized tx_refused tx_down ctrl_ok starts rx_delivered rx_refused actions action_drops")),
        @"hid":h, @"power":value(power), @"otg":value(otg),
        @"panel":value(numeric(sysString("hw.tb710fu_panel_status"),
                       @"mode flags sw sh dw dh direct ubwc linear rotated partial scaled cpu8 cpu16 gpu8 gpu16 handoffs format_refused mapfail retired missed8 fit inset_requests inset_x inset_y")),
        @"torchMa":value(sysInt("kern.tb710fu_torch")),
        @"torch":value(numeric(sysString("kern.tb710fu_torch_status"),
                       @"mapped worker_ready suspended stopped retry_off known request_ma target_ma")),
        @"preferDpAudio":value(sysInt("kern.tb710fu_dp_audio")),
        @"orientation":value(sysInt("kern.tb710fu_orientation")),
        @"imu":value(numeric(als, @"started st addon ch sns ind")),
        @"perf":value(numeric(perf, @"v mode age_ms d0 d1 d2 d3 b0 b1 b2 b3 l3 governor_dc taper_pm gpu_valid gpu_mhz gpu_pct gpu_dc")),
        @"touch":value(numeric(sysString("kern.tb710fu_touch_status"),
                       @"mode seq frames contacts delivered direct_peak key_peak cancelled hid_failures pad_failures pad_releases toggles last_toggle_us pointer_reports pointer_failures")),
        @"stylus":value(stylus(pen)),
        @"dp":value(displayPort(dp)),
        @"camera":camera(cam, usb)};
}

static void selfTest(void) {
    assert([numeric(@"st=0 gen=12 err=-42 name=a", @"st gen err") isEqual:
            (@{@"st":@0, @"gen":@12, @"err":@(-42)})]);
    assert([found(nil, @"v", @"p", 1, 2) isEqual:NSNull.null]);
    assert([found(@[], @"v", @"p", 1, 2) isEqual:@NO]);
    assert([field(@"Tb710fuOtgRole", @"host") isEqual:@"host"]);
    assert(!field(@"Tb710fuOtgRole", @"other") && !field(@"other", @"host"));
    assert([field(@"Tb710fuOtgStage", @0xffffffe1u) isEqual:@(-31)]);
    assert(!direction(@NO, @0x402b0000) && !direction(@YES, nil));
    assert([direction(@YES, @0) isEqual:@"disconnected"]);
    assert([direction(@YES, @0x402b0000) isEqual:@"sink"]);
    assert([direction(@YES, @0x403b0000) isEqual:@"source"]);
    assert([direction(@YES, @0x202b0000) isEqual:@"sink"]);
    NSMutableDictionary *pd = [@{@"Tb710fuUcsiStatusValid":@YES, @"Tb710fuUcsiStatus":@0x402b0000,
        @"Tb710fuUcsiSourcePDO":@0xc0dc213c, @"Tb710fuUcsiRDO":@0x1003843c,
        @"Tb710fuUsbPdPps":@YES, @"Tb710fuUcsiPdoQuarantined":@NO, @"ExternalConnected":@YES,
        @"Tb710fuUsbPdRequestMv":@9000, @"Tb710fuUsbPdRequestMa":@3000, @"Tb710fuUsbPdRequestMw":@27000} mutableCopy];
    describePort(pd);
    assert([pd[@"pdRequest"] isEqual:@"pps"]);
    pd[@"Tb710fuUsbPdPps"] = @NO;
    pd[@"Tb710fuUcsiSourcePDO"] = @0x2d12c;
    pd[@"Tb710fuUcsiRDO"] = @0x1004b12c;
    describePort(pd);
    assert([pd[@"pdRequest"] isEqual:@"fixed"]);
    pd[@"Tb710fuUcsiPdoQuarantined"] = @YES;
    describePort(pd);
    assert(pd[@"pdRequest"] == NSNull.null);
    assert(pd[@"pdRequestMw"] == NSNull.null);
    NSMutableDictionary *old = [@{@"ExternalConnected":@YES, @"Tb710fuPowerCycle":@57,
        @"Tb710fuUcsiStatusValid":@YES, @"Tb710fuUcsiStatus":@0x400b0800, @"Tb710fuUcsiRDO":@0x6301f43c,
        @"Tb710fuUsbCurrentMaxUa":@3000000, @"Tb710fuUsbInputLimitUa":@200000,
        @"Tb710fuUsbInputVoltageMv":@7873, @"Tb710fuUsbInputCurrentMa":@0, @"Tb710fuUsbInputPowerValid":@NO,
        @"Tb710fuBatteryPowerValid":@YES, @"Voltage":@3795, @"Amperage":@3905} mutableCopy];
    describePort(old);
    assert([old[@"currentMaxMa"] isEqual:@3000] && [old[@"batteryNetMw"] isEqual:@14819]);
    assert([old[@"pdSink"] isEqual:@YES] && old[@"pdRequest"] == NSNull.null && old[@"usbInputMw"] == NSNull.null);
    assert(old[@"notifyQueued"] == NSNull.null && old[@"notifyReplied"] == NSNull.null);
    NSMutableDictionary *taper = [old mutableCopy];
    [taper addEntriesFromDictionary:@{@"Voltage":@4427, @"InstantAmperage":@2403,
        @"Tb710fuUsbInputPowerValid":@YES, @"Tb710fuUsbInputStatus":@6,
        @"Tb710fuUsbInputVoltageMv":@9276, @"Tb710fuUsbInputCurrentMa":@444}];
    describePort(taper);
    assert([taper[@"batteryNetMw"] isEqual:@10638] && [taper[@"usbBelowBattery"] isEqual:@YES]);
    assert(taper[@"usbInputMw"] == NSNull.null && [taper[@"Tb710fuUsbInputCurrentMa"] isEqual:@444]);
    taper[@"InstantAmperage"] = @0;
    describePort(taper);
    assert([taper[@"usbInputMw"] isEqual:@4118] && [taper[@"usbBelowBattery"] isEqual:@NO]);
    old[@"Tb710fuNotifyAttempts"] = @1;
    old[@"Tb710fuNotifySendResult"] = field(@"Tb710fuNotifySendResult", @(0xfffffffbU));
    old[@"Tb710fuNotifyReplyType"] = @0;
    describePort(old);
    assert([old[@"Tb710fuNotifySendResult"] intValue] == -5 && [old[@"notifyQueued"] isEqual:@NO]);
    old[@"Tb710fuNotifyAttempts"] = @2;
    old[@"Tb710fuNotifySendResult"] = @0;
    describePort(old);
    assert([old[@"notifyQueued"] isEqual:@YES] && [old[@"notifyReplied"] isEqual:@NO]);
    old[@"Tb710fuNotifyReplyType"] = @2;
    old[@"Tb710fuNotifyCount"] = @0;
    describePort(old);
    assert([old[@"notifyReplied"] isEqual:@YES] && [old[@"Tb710fuNotifyCount"] isEqual:@0]);
    NSDictionary *disp = displayPort(@"stage=4 err=0 edid=(ok=1 cta=1 sink_lpcm48=1 name=TV route=2 mode=1920x1080@60 pclk=148500kHz) link=(2x2700Mbps sw=0 pre=0) bist=0 scanout=(en=1 active=1 frames=15 fb=1920x1080 lm=1 gen=12 ext=1) audio=(en=0 ctrl=0 route=0 done=7)");
    assert([disp[@"route"] isEqual:@0] && [disp[@"done"] isEqual:@7] && [disp[@"ext"] isEqual:@1]);
    assert([disp[@"sink_lpcm48"] isEqual:@1] && [disp[@"frames"] isEqual:@15]);
    assert(!displayPort(@"stage=2 err=-1 name=TV active=1 route=2")[@"route"]);
    NSArray *pair = @[@{@"idVendor":@0x17ef, @"idProduct":@0x7100},
                      @{@"idVendor":@0x17ef, @"idProduct":@0x7101}];
    NSDictionary *cam = camera(@"stream: active=0 wr_fail=0\ncapture: rc=-5 wr_fail=3 pa=0xaa\nuvc: stage=10 open=6 close=4 err=(open=1 grab=4 short=2 worker=0 close=3) ready=0x1/0x1 rear_frames=10 front_frames=0\n", pair);
    assert([cam[@"bothEnumerated"] isEqual:@NO] && [cam[@"stats"][@"wr_fail"] isEqual:@0]);
    assert([cam[@"capture"][@"wr_fail"] isEqual:@3] && !cam[@"capture"][@"pa"]);
    assert([cam[@"uvcErrors"][@"close"] isEqual:@3] && [cam[@"uvcErrors"][@"open"] isEqual:@1]);
    assert([camera(@"uvc: stage=10 ready=0x3/0x3", pair)[@"bothEnumerated"] isEqual:@YES]);
    assert(camera(nil, nil)[@"bothEnumerated"] == NSNull.null);
    assert(stylus(@"battery=unknown battery_source=unknown charging=unknown")[@"battery"] == NSNull.null);
    assert([stylus(@"battery=76 battery_source=nvt charging=unknown")[@"battery"] isEqual:@76]);
    NSDictionary *hist = stylus(@"first_64=3 raw_64=7 raw_over=9 zero_active=12 zero_buttons=1 raw_x=43 pointer_requested=0 pointer_active=1 pointer_down=8 pointer_up=7");
    assert([hist[@"pointer_requested"] isEqual:@0] && [hist[@"pointer_active"] isEqual:@1]);
    assert([hist[@"pointer_down"] isEqual:@8] && [hist[@"pointer_up"] isEqual:@7]);
    assert([hist[@"first_64"] isEqual:@3] && [hist[@"raw_64"] isEqual:@7] && [hist[@"raw_over"] isEqual:@9]);
    assert([hist[@"zero_active"] isEqual:@12] && [hist[@"zero_buttons"] isEqual:@1] && !hist[@"raw_x"]);
    assert([numeric(@"retry_off=1 target_ma=-1", @"retry_off target_ma")[@"target_ma"] isEqual:@(-1)]);
    NSMutableDictionary *cell = [@{@kIOPSTypeKey:@kIOPSInternalBatteryType, @kIOPSIsPresentKey:@YES,
        @kIOPSCurrentCapacityKey:@5404, @kIOPSMaxCapacityKey:@8860} mutableCopy];
    assert([batteryPercent(cell) isEqual:@61]);
    cell[@kIOPSCurrentCapacityKey] = @0;
    assert([batteryPercent(cell) isEqual:@0]);
    cell[@kIOPSCurrentCapacityKey] = @NO;
    assert(!batteryPercent(cell));
    cell[@kIOPSCurrentCapacityKey] = @8861;
    assert(!batteryPercent(cell));
    cell[@kIOPSCurrentCapacityKey] = @47;
    cell[@kIOPSTypeKey] = @"UPS";
    assert(!batteryPercent(cell));
    puts("PASS power readings, notification stages, panel, pen and camera counters");
}

static int powerLog(unsigned seconds) {
    NSString *kernel = validUUID(sysString("kern.uuid"));
    NSString *boot = validUUID(sysString("kern.bootsessionuuid"));
    NSISO8601DateFormatter *clock = [NSISO8601DateFormatter new];
    clock.formatOptions = NSISO8601DateFormatWithInternetDateTime | NSISO8601DateFormatWithFractionalSeconds;
    NSArray *last = nil;
    NSTimeInterval start = NSProcessInfo.processInfo.systemUptime;
    for (;;) {
        @autoreleasepool {
            NSArray *rows = powerRows();
            NSTimeInterval elapsed = NSProcessInfo.processInfo.systemUptime - start;
            if (![last isEqual:rows] || !rows) {
                NSDictionary *frame = @{@"schema":@1, @"boardEvidence":rows.count ? @YES : @NO,
                    @"timestamp":[clock stringFromDate:NSDate.date], @"elapsedMs":@((int64_t)(elapsed * 1000)),
                    @"kernel":value(kernel), @"boot":value(boot), @"power":value(rows)};
                NSData *json = [NSJSONSerialization dataWithJSONObject:frame options:NSJSONWritingSortedKeys error:NULL];
                if (!json || fwrite(json.bytes, 1, json.length, stdout) != json.length ||
                    putchar('\n') == EOF || fflush(stdout)) return 1;
                if (!rows.count) return 3;
                last = rows;
            }
            if (elapsed >= seconds) return 0;
            [NSThread sleepForTimeInterval:MIN(1.0, seconds - elapsed)];
        }
    }
}

static int usage(void) {
    fprintf(stderr, "Usage: tb710fu-check [--power | --power-watch SECONDS | --self-test]\n");
    return 2;
}

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        if (argc == 2 && !strcmp(argv[1], "--self-test")) { selfTest(); return 0; }
        if (argc == 2 && !strcmp(argv[1], "--power")) return powerLog(0);
        if (argc == 3 && !strcmp(argv[1], "--power-watch")) {
            size_t n = strlen(argv[2]);
            if (!n || n > 4 || strspn(argv[2], "0123456789") != n) return usage();
            unsigned seconds = (unsigned)strtoul(argv[2], NULL, 10);
            return seconds && seconds <= 3600 ? powerLog(seconds) : usage();
        }
        if (argc != 1) return usage();
        NSData *json = [NSJSONSerialization dataWithJSONObject:snapshot()
            options:NSJSONWritingSortedKeys error:NULL];
        return !json || fwrite(json.bytes, 1, json.length, stdout) != json.length || putchar('\n') == EOF;
    }
}
