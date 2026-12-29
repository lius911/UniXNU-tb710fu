// SPDX-License-Identifier: BSD-2-Clause-Patent
// No daemon, privileged operation, UI automation or system configuration.
#import <Foundation/Foundation.h>
#import <mach-o/dyld.h>
#include <assert.h>
#include <limits.h>
#include <stdio.h>
#include <string.h>

static NSDictionary *object(NSData *bytes) {
    if (!bytes || bytes.length > 65536) return nil;
    id root = [NSJSONSerialization JSONObjectWithData:bytes options:0 error:NULL];
    return [root isKindOfClass:NSDictionary.class] ? root : nil;
}

static NSDictionary *readJSON(NSString *name) {
    if (!name.length) return nil;
    NSNumber *n = [NSFileManager.defaultManager attributesOfItemAtPath:name error:NULL][NSFileSize];
    if (!n || n.unsignedLongLongValue > 65536 || ![[NSFileManager.defaultManager attributesOfItemAtPath:name error:NULL][NSFileType] isEqual:NSFileTypeRegular]) return nil;
    return object([NSData dataWithContentsOfFile:name]);
}

static NSData *execute(NSString *dir, NSString *name) {
    NSTask *task = [NSTask new];
    task.executableURL = [NSURL fileURLWithPath:[dir stringByAppendingPathComponent:name]];
    NSPipe *pipe = [NSPipe pipe];
    task.standardOutput = pipe;
    if (![task launchAndReturnError:NULL]) return nil;
    NSData *out = [pipe.fileHandleForReading readDataToEndOfFile];
    [task waitUntilExit];
    if (task.terminationStatus != 0 || out.length > 65536) return nil;
    return out;
}

static NSString *checkedUUID(id value) {
    if (![value isKindOfClass:NSString.class]) return nil;
    NSUUID *u = [[NSUUID alloc] initWithUUIDString:value];
    if ([u.UUIDString isEqual:@"00000000-0000-0000-0000-000000000000"]) return nil;
    return u.UUIDString;
}

static NSNumber *counter(NSDictionary *d, NSString *path) {
    id node = d;
    for (NSString *key in [path componentsSeparatedByString:@"."]) {
        if (![node isKindOfClass:NSDictionary.class]) return nil;
        node = node[key];
    }
    if (![node isKindOfClass:NSNumber.class] ||
        CFGetTypeID((__bridge CFTypeRef)node) == CFBooleanGetTypeID() ||
        [node doubleValue] < 0 || [node doubleValue] > UINT32_MAX ||
        [node doubleValue] != [node unsignedIntValue]) return nil;
    return node;
}

// Compare allowlisted, monotonically increasing counters within ONE boot.
// Never compute a delta across a new display generation or stale counter.
static NSDictionary *delta(NSDictionary *a, NSDictionary *b) {
    NSString *kernel = checkedUUID(a[@"kernel"]), *boot = checkedUUID(a[@"boot"]);
    if (![counter(a, @"schema") isEqual:@1] || ![counter(b, @"schema") isEqual:@1] ||
        a[@"boardEvidence"] != (__bridge id)kCFBooleanTrue || b[@"boardEvidence"] != (__bridge id)kCFBooleanTrue ||
        ![kernel isEqual:checkedUUID(b[@"kernel"])] || ![boot isEqual:checkedUUID(b[@"boot"])]) return nil;
    NSISO8601DateFormatter *fmt = [NSISO8601DateFormatter new];
    if (![a[@"timestamp"] isKindOfClass:NSString.class] || ![b[@"timestamp"] isKindOfClass:NSString.class]) return nil;
    NSDate *start = [fmt dateFromString:a[@"timestamp"]], *end = [fmt dateFromString:b[@"timestamp"]];
    if (!start || !end || [end compare:start] != NSOrderedDescending) return nil;
    NSDictionary *allow = @{
        @"touch":@"frames contacts delivered cancelled hid_failures pad_failures pad_releases toggles pointer_reports pointer_failures",
        @"stylus":@"samples frames mode_frames metadata invalid tails hid_errors touch_errors tip_down tip_up light_down "
                   @"raw_64 raw_128 raw_256 raw_512 raw_8191 raw_over first_64 first_128 first_256 first_512 first_8191 first_over peak_64 peak_128 peak_256 peak_512 peak_8191 peak_over zero_active zero_buttons pointer_down pointer_up",
        @"camera.stats":@"rear_frames front_frames rear_resumes front_resumes stop_errors focus_errors",
        @"camera.uvcErrors":@"open grab short worker close",
        @"dp":@"frames done",
        @"awdl":@"tx_data rx_data tx_psf rx_psf tx_mif rx_mif rx_dropped tx_direct tx_linearized tx_refused tx_down ctrl_ok starts rx_delivered rx_refused action_drops",
        @"panel":@"direct ubwc linear rotated partial scaled cpu8 cpu16 gpu8 gpu16 handoffs format_refused mapfail retired missed8 inset_requests",
        @"h4":@"opens rx_dropped paced restored faults",
    };
    NSMutableDictionary *values = [NSMutableDictionary dictionary];
    for (NSString *section in allow) {
        NSMutableDictionary *fields = [NSMutableDictionary dictionary];
        BOOL changed = [section isEqual:@"dp"] && ![counter(a, @"dp.gen") isEqual:counter(b, @"dp.gen")];
        BOOL newH4 = [section isEqual:@"h4"] && (![counter(a, @"h4.opens") isEqual:counter(b, @"h4.opens")] ||
            ![counter(a, @"h4.open") isEqual:@1] || ![counter(b, @"h4.open") isEqual:@1] ||
            ![counter(a, @"h4.boot") isEqual:@0] || ![counter(b, @"h4.boot") isEqual:@0]);
        for (NSString *key in [allow[section] componentsSeparatedByString:@" "]) {
            NSString *path = [section stringByAppendingFormat:@".%@", key];
            NSNumber *x = counter(a, path), *y = counter(b, path);
            BOOL switched = [section isEqual:@"dp"] && [key isEqual:@"done"] &&
                (![counter(a, @"dp.route") isEqual:counter(b, @"dp.route")] ||
                 ![counter(a, @"dp.ctrl") isEqual:@1] || ![counter(b, @"dp.ctrl") isEqual:@1]);
            BOOL reset = newH4 && ![key isEqual:@"opens"] && ![key isEqual:@"rx_dropped"];
            if (!changed && !switched && !reset && x && y && y.unsignedIntValue >= x.unsignedIntValue)
                fields[key] = @(y.unsignedIntValue - x.unsignedIntValue);
            else fields[key] = NSNull.null;
        }
        values[section] = fields;
    }
    return @{@"schema":@1, @"kernel":kernel, @"seconds":@([end timeIntervalSinceDate:start]),
             @"delta":values, @"type":@"same-boot-counters"};
}

static NSArray *names(void) {
    return @[@"nv12_padded", @"nv12_tile", @"nv12_p010", @"p010_nv12", @"nv12_p010_pad",
             @"p010_nv12_pad", @"nv12_p010_hd", @"p010_nv12_hd",
             @"nv12_p010_pitch866", @"p010_nv12_pitch866", @"nv12_p010_mix",
             @"p010_nv12_mix", @"nv12_p010_odd", @"p010_nv12_odd"];
}

static NSDictionary *row(uint64_t before, uint64_t after) {
    return @{@"baseline_ns":@(before), @"current_ns":@(after),
             @"time_saved_percent":@((1.0 - (double)after/before) * 100.0)};
}

static BOOL ingest(NSData *bytes, BOOL camera, NSString *variant, NSMutableDictionary *pairs) {
    if (!bytes) return NO;
    NSString *text = [[NSString alloc] initWithData:bytes encoding:NSUTF8StringEncoding];
    NSString *pattern = camera ? @"^(front|rear) source=(?:2080x1170|2104x1560) baseline_ns=([1-9][0-9]{0,12}) new_ns=([1-9][0-9]{0,12})$" :
        @"^([a-z0-9_]+) ([1-9][0-9]{0,12}) ns check ([a-f0-9]{1,16})$";
    NSRegularExpression *regex = [NSRegularExpression regularExpressionWithPattern:pattern options:0 error:NULL];
    NSMutableSet *seen = [NSMutableSet set];
    for (NSString *line in [text componentsSeparatedByString:@"\n"]) {
        if (!line.length) continue;
        NSTextCheckingResult *m = [regex firstMatchInString:line options:0 range:NSMakeRange(0, line.length)];
        if (!m) return NO;
        NSString *key = [line substringWithRange:[m rangeAtIndex:1]];
        if ([seen containsObject:key] || (!camera && ![names() containsObject:key])) return NO;
        [seen addObject:key];
        long long ns = [[line substringWithRange:[m rangeAtIndex:2]] longLongValue];
        NSString *token = [line substringWithRange:[m rangeAtIndex:3]];
        if (camera) {
            if (([key isEqual:@"front"] && ![line containsString:@"source=2104x1560 "]) ||
                ([key isEqual:@"rear"] && ![line containsString:@"source=2080x1170 "])) return NO;
            pairs[key] = row(ns, token.longLongValue);
        } else {
            if (!pairs[key]) pairs[key] = @{@"before":[NSMutableArray array], @"after":[NSMutableArray array], @"check":token};
            if (![pairs[key][@"check"] isEqual:token]) return NO;
            [pairs[key][variant] addObject:@(ns)];
        }
    }
    return seen.count == (camera ? 2 : names().count);
}

static NSDictionary *bench(void) {
    char exe[PATH_MAX];
    uint32_t len = sizeof(exe);
    if (_NSGetExecutablePath(exe, &len) != 0) return nil;
    NSString *dir = [NSString stringWithUTF8String:exe].stringByResolvingSymlinksInPath.stringByDeletingLastPathComponent;
    if (!dir.length) return nil;
    NSDictionary *a = object(execute(dir, @"tb710fu-check"));
    fprintf(stderr, "Verifying RAW10 and Iris conversion results...\n");
    if (!a || !execute(dir, @"libexec/camera-check") || !execute(dir, @"libexec/iris-check")) return nil;
    NSMutableDictionary *camera = [NSMutableDictionary dictionary], *pairs = [NSMutableDictionary dictionary];
    if (!ingest(execute(dir, @"libexec/camera"), YES, nil, camera)) return nil;
    for (unsigned i = 0; i < 5; ++i) {
        fprintf(stderr, "Iris paired round %u of 5\n", i+1);
        for (unsigned j = 0; j < 2; j++) {
            NSString *v = (i+j) & 1 ? @"after" : @"before";
            if (!ingest(execute(dir, [@"libexec/iris-" stringByAppendingString:v]), NO, v, pairs)) return nil;
        }
    }
    NSMutableDictionary *iris = [NSMutableDictionary dictionary];
    for (NSString *key in names()) {
        NSDictionary *sample = pairs[key];
        NSArray *x = sample[@"before"], *y = sample[@"after"];
        if (x.count != 5 || y.count != 5) return nil;
        NSNumber *base = [x sortedArrayUsingSelector:@selector(compare:)][2];
        NSNumber *candidate = [y sortedArrayUsingSelector:@selector(compare:)][2];
        NSMutableDictionary *result = row(base.unsignedLongLongValue, candidate.unsignedLongLongValue).mutableCopy;
        result[@"rounds"] = sample;
        iris[key] = result;
    }
    NSDictionary *b = object(execute(dir, @"tb710fu-check"));
    if (!b) return nil;
    BOOL board = (delta(a,b) != nil);
    return @{@"schema":@1, @"type":@"synthetic-media-conversion", @"boardEvidence":@(board),
        @"kernel":a[@"kernel"] ?: NSNull.null, @"system":a[@"system"] ?: NSNull.null,
        @"start":a[@"timestamp"] ?: NSNull.null, @"end":b[@"timestamp"] ?: NSNull.null,
        @"perfBefore":a[@"perf"] ?: NSNull.null, @"perfAfter":b[@"perf"] ?: NSNull.null,
        @"camera":camera, @"iris":iris};
}

static void selfTest(void) {
    NSDictionary *a = @{@"schema":@1, @"boardEvidence":@YES, @"boot":NSUUID.UUID.UUIDString,
        @"kernel":NSUUID.UUID.UUIDString, @"timestamp":@"2026-01-01T00:00:00Z",
        @"touch":@{@"frames":@4, @"contacts":@1, @"cancelled":@UINT32_MAX},
        @"stylus":@{@"first_64":@4, @"raw_64":@42, @"zero_buttons":@2},
        @"panel":@{@"direct":@77, @"rotated":@4},
        @"awdl":@{@"ctrl_ok":@1, @"starts":@2},
        @"dp":@{@"gen":@1, @"frames":@2, @"route":@1, @"ctrl":@1, @"done":@3},
        @"h4":@{@"boot":@0, @"open":@1, @"opens":@3, @"paced":@2}};
    NSMutableDictionary *b = object([NSJSONSerialization dataWithJSONObject:a options:0 error:NULL]).mutableCopy;
    assert(!delta(a,b));
    b[@"timestamp"] = @"2026-01-01T00:00:05Z";
    b[@"touch"] = @{@"frames":@8, @"contacts":@YES, @"cancelled":@1};
    b[@"stylus"] = @{@"first_64":@5, @"raw_64":@48, @"zero_buttons":@0};
    b[@"h4"] = @{@"boot":@0, @"open":@1, @"opens":@4, @"paced":@8};
    b[@"panel"] = @{@"direct":@101, @"rotated":@9, @"partial":@2};
    b[@"awdl"] = @{@"ctrl_ok":@3, @"starts":@2};
    NSDictionary *d = delta(a,b)[@"delta"];
    assert([d[@"panel"][@"direct"] isEqual:@24] && [d[@"panel"][@"rotated"] isEqual:@5]);
    assert(d[@"panel"][@"partial"] == NSNull.null);
    assert([d[@"awdl"][@"ctrl_ok"] isEqual:@2] && [d[@"awdl"][@"starts"] isEqual:@0]);
    assert(!delta(b,a));
    assert([d[@"touch"][@"frames"] isEqual:@4]);
    assert(d[@"touch"][@"contacts"] == NSNull.null && d[@"touch"][@"cancelled"] == NSNull.null);
    assert([d[@"dp"][@"frames"] isEqual:@0] && [d[@"dp"][@"done"] isEqual:@0]);
    assert([d[@"h4"][@"opens"] isEqual:@1] && d[@"h4"][@"paced"] == NSNull.null);
    assert(d[@"stylus"][@"frames"] == NSNull.null);
    assert([d[@"stylus"][@"first_64"] isEqual:@1] && [d[@"stylus"][@"raw_64"] isEqual:@6]);
    assert(d[@"stylus"][@"zero_buttons"] == NSNull.null);
    b[@"dp"] = @{@"gen":@2, @"frames":@4, @"done":@8};
    assert(delta(a,b)[@"delta"][@"dp"][@"frames"] == NSNull.null);
    b[@"dp"] = @{@"gen":@1, @"frames":@4, @"route":@0, @"ctrl":@1, @"done":@8};
    assert(delta(a,b)[@"delta"][@"dp"][@"done"] == NSNull.null);
    for (NSString *key in @[@"boot", @"kernel", @"schema", @"boardEvidence", @"timestamp"]) {
        id orig = b[key];
        b[key] = NSNull.null;
        assert(!delta(a,b));
        b[key] = NSUUID.UUID.UUIDString;
        assert(!delta(a,b));
        b[key] = orig;
    }
    b[@"boardEvidence"] = @1;
    assert(!delta(a,b));
    assert(!counter(@{@"x":@(-1)}, @"x") && !counter(@{@"x":@1.1}, @"x"));
    assert(!counter(@{@"x":@4294967296LL}, @"x"));
    NSMutableDictionary *pairs = [NSMutableDictionary dictionary];
    NSString *img = @"front source=2104x1560 baseline_ns=9000 new_ns=3000\nrear source=2080x1170 baseline_ns=8000 new_ns=2000\n";
    assert(ingest([img dataUsingEncoding:NSUTF8StringEncoding], YES, nil, pairs));
    assert([pairs[@"rear"][@"time_saved_percent"] isEqual:@75]);
    NSString *duplicate = [img stringByAppendingString:img];
    assert(!ingest([duplicate dataUsingEncoding:NSUTF8StringEncoding], YES, nil, pairs));
    assert(!ingest([@"junk" dataUsingEncoding:NSUTF8StringEncoding], YES, nil, pairs));
    NSMutableString *m = [NSMutableString string];
    for (NSString *name in names()) [m appendFormat:@"%@ 123 ns check abcd\n", name];
    NSString *incomplete = [m substringFromIndex:NSMaxRange([m rangeOfString:@"\n"])];
    assert(!ingest([incomplete dataUsingEncoding:NSUTF8StringEncoding], NO, @"before", [NSMutableDictionary dictionary]));
    assert(ingest([m dataUsingEncoding:NSUTF8StringEncoding], NO, @"before", pairs));
    NSString *bad = [m stringByReplacingOccurrencesOfString:@"abcd" withString:@"abcd0"];
    assert(!ingest([bad dataUsingEncoding:NSUTF8StringEncoding], NO, @"after", pairs));
    puts("PASS timestamps, identity, missing data, resets, result groups, checksums");
}

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        if (argc == 2 && !strcmp(argv[1], "--self-test")) { selfTest(); return 0; }
        NSDictionary *out = nil;
        if (argc == 2 && !strcmp(argv[1], "--bench")) {
            out = bench();
            if (!out) fprintf(stderr, "Check the helper binaries, validation results and paired checksums.\n");
        } else if (argc == 4 && !strcmp(argv[1], "--delta")) {
            out = delta(readJSON([NSString stringWithUTF8String:argv[2]]),
                        readJSON([NSString stringWithUTF8String:argv[3]]));
            if (!out) fprintf(stderr, "Expected two ordered captures of the same TB710FU boot and kernel.\n");
        } else {
            fprintf(stderr, "Usage: tb710fu-compare --bench | --delta BEFORE AFTER | --self-test\n");
            return 2;
        }
        if (!out) return 1;
        NSData *bytes = [NSJSONSerialization dataWithJSONObject:out
            options:NSJSONWritingPrettyPrinted | NSJSONWritingSortedKeys error:NULL];
        if (!bytes || fwrite(bytes.bytes, 1, bytes.length, stdout) != bytes.length || putchar('\n') == EOF) return 1;
        return 0;
    }
}
