#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

// The server's Cloudflare Turnstile gate: a hidden widget solves itself once an hour, the token is
// exchanged for a JWT, and the JWT rides along on every data request. The widget and the exchange use
// the same URLSession as the server client, whose requests the JWT is bound to.
// Any thread. `done` runs on the main queue; nil jwt with *error when the widget or exchange failed.
void SGExternalTurnstileJWT(BOOL forceRefresh, void (^done)(NSString *_Nullable jwt, NSString *_Nullable error));
// What is cached right now, nil when absent or spent. Any thread.
NSString *SGExternalTurnstileCachedJWT(void);

NS_ASSUME_NONNULL_END
