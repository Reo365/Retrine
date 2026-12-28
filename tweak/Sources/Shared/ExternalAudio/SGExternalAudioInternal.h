// Shared inside the module only: the settings readers every part agrees on, and the JWT's expiry.
#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

#define SGExternalAudioAPIToken @"amp_29b2lIr4mze4tK-P8QDOxfMZ9anCgJ9_uGTUks3nIyo"
#define SGExternalAudioDefaultServer @"https://music-api.geeked.wtf"
#define SGExternalAudioDefaultOrigin @"https://monochrome.st"

NSString *SGExternalAudioServerBase(void);   // the server, with a trailing slash removed
NSString *SGExternalAudioOrigin(void);       // the Origin header's value
NSString *SGExternalAudioUserAgent(void);    // the browser the requests speak as
double SGExternalTurnstileJWTExpiry(NSString *jwt);  // exp from the payload, 0 when unreadable

NS_ASSUME_NONNULL_END
