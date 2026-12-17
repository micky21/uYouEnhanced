#import "UYTLog.h"
#import <os/log.h>

static const unsigned long long kUYTLogMaxBytes = 2 * 1024 * 1024;

NSString *UYTLogFilePath(void) {
    NSString *caches = NSSearchPathForDirectoriesInDomains(NSCachesDirectory, NSUserDomainMask, YES).firstObject;
    return [caches stringByAppendingPathComponent:@"uYouEnhanced-downloads.log"];
}

static dispatch_queue_t UYTLogQueue(void) {
    static dispatch_queue_t q; static dispatch_once_t once;
    dispatch_once(&once, ^{ q = dispatch_queue_create("com.uyouenhanced.log", DISPATCH_QUEUE_SERIAL); });
    return q;
}

void UYTLogWrite(NSString *line) {
    if (!line) return;
    os_log(OS_LOG_DEFAULT, "%{public}s", line.UTF8String);
    NSDate *now = [NSDate date];
    dispatch_async(UYTLogQueue(), ^{
        static NSDateFormatter *fmt;
        if (!fmt) {
            fmt = [NSDateFormatter new];
            fmt.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
            fmt.dateFormat = @"yyyy-MM-dd HH:mm:ss.SSS";
        }
        NSString *path = UYTLogFilePath();
        NSFileManager *fm = [NSFileManager defaultManager];
        if (![fm fileExistsAtPath:path]) [fm createFileAtPath:path contents:nil attributes:nil];
        // Keep the newest half once the file passes the cap.
        unsigned long long size = [[fm attributesOfItemAtPath:path error:nil] fileSize];
        if (size > kUYTLogMaxBytes) {
            NSData *all = [NSData dataWithContentsOfFile:path];
            NSData *tail = [all subdataWithRange:NSMakeRange(all.length / 2, all.length - all.length / 2)];
            [tail writeToFile:path atomically:YES];
        }
        NSFileHandle *h = [NSFileHandle fileHandleForWritingAtPath:path];
        if (!h) return;
        @try {
            [h seekToEndOfFile];
            [h writeData:[[NSString stringWithFormat:@"%@ %@\n", [fmt stringFromDate:now], line] dataUsingEncoding:NSUTF8StringEncoding]];
        } @catch (NSException *e) {}
        [h closeFile];
    });
}
