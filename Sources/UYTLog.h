#import <Foundation/Foundation.h>

// Download-pipeline logging. Each line goes to the unified log as a PUBLIC
// string (NSLog's %@ arguments show up as <private> in Console.app) and is
// appended to a rolling file that Settings > "Export download logs" shares,
// so a bug report no longer needs a Mac with Console.app.

#ifdef __cplusplus
extern "C" {
#endif

void UYTLogWrite(NSString *line);
NSString *UYTLogFilePath(void);

#ifdef __cplusplus
}
#endif

#define UYTLog(fmt, ...) UYTLogWrite([NSString stringWithFormat:(fmt), ##__VA_ARGS__])
