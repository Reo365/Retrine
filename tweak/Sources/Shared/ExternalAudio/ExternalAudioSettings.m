#import "ExternalAudio.h"
#import "SGExternalAudioInternal.h"
#import "Core/SGCore.h"
#import "Settings/SGModPage.h"
#import "Settings/SGPageStyle.h"

// The page under Audio & playback. The server, the Origin and the quality are the whole configuration;
// the coordinator reads the same defaults.

NSString *SGExternalAudioUserAgent(void) {
    return @"Mozilla/5.0 (iPhone; CPU iPhone OS 18_5 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) "
            @"Version/18.5 Mobile/15E148 Safari/604.1";
}

static NSString *SGExternalAudioTrim(NSString *s) {
    NSString *out = [s stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    return out.length ? out : nil;
}

static BOOL SGExternalAudioValidBase(NSString *s) {
    NSURL *url = [NSURL URLWithString:s];
    return url && url.scheme && (url.host.length > 0) && url.path.length <= 1;
}

NSString *SGExternalAudioServerBase(void) {
    NSString *server = SGExternalAudioTrim([NSUserDefaults.standardUserDefaults stringForKey:SGKeyExternalAudioServer]);
    return server.length && SGExternalAudioValidBase(server) ? server : SGExternalAudioDefaultServer;
}

NSString *SGExternalAudioOrigin(void) {
    NSString *origin = SGExternalAudioTrim([NSUserDefaults.standardUserDefaults stringForKey:SGKeyExternalAudioOrigin]);
    return origin.length && SGExternalAudioValidBase(origin) ? origin : SGExternalAudioDefaultOrigin;
}

static void SGExternalAudioEdit(NSString *key, NSString *title, NSString *note,
                                NSString *placeholder, NSString *(*read)(void)) {
    UIViewController *owner = SGTopController();
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:title message:note
        preferredStyle:UIAlertControllerStyleAlert];
    SGPresentDark(alert);
    [alert addTextFieldWithConfigurationHandler:^(UITextField *field) {
        field.keyboardType = UIKeyboardTypeURL;
        field.autocapitalizationType = UITextAutocapitalizationTypeNone;
        field.autocorrectionType = UITextAutocorrectionTypeNo;
        field.placeholder = placeholder;
        field.text = read();
    }];
    UITextField *field = alert.textFields.firstObject;
    [alert addAction:[UIAlertAction actionWithTitle:SGL(@"common.cancel", @"Cancel")
        style:UIAlertActionStyleCancel handler:nil]];
    UIAlertAction *save = [UIAlertAction actionWithTitle:SGL(@"common.save", @"Save")
        style:UIAlertActionStyleDefault         handler:^(UIAlertAction *action) {
            NSString *text = SGExternalAudioTrim(field.text);
            if (!text.length) [NSUserDefaults.standardUserDefaults removeObjectForKey:key];
            else if (SGExternalAudioValidBase(text)) [NSUserDefaults.standardUserDefaults setObject:text forKey:key];
            if ([owner isKindOfClass:SGModPage.class]) [((SGModPage *)owner).tableView reloadData];
        }];
    [alert addAction:save];
    __weak UIAlertAction *weakSave = save;
    [field addAction:[UIAction actionWithHandler:^(UIAction *action) {
        NSString *input = ((UITextField *)action.sender).text;
        weakSave.enabled = !input.length || SGExternalAudioValidBase(input);
    }] forControlEvents:UIControlEventEditingChanged];
    [owner presentViewController:alert animated:YES completion:nil];
}

static NSString *SGExternalAudioValue(NSString *(*read)(void), NSString *fallbackNotice) {
    NSString *value = read();
    return [value isEqual:SGExternalAudioDefaultServer] || [value isEqual:SGExternalAudioDefaultOrigin]
        ? [NSString stringWithFormat:@"%@ %@", value, fallbackNotice] : value;
}

UIViewController *SGExternalAudioSettingsPage(void) {
    SGModRow *server = SGActionRow(SGL(@"settings.external.server", @"Server"),
        SGL(@"settings.external.server_note", @"An HTTPS address without a path. Blank uses the built-in one."), ^{
            SGExternalAudioEdit(SGKeyExternalAudioServer,
                SGL(@"settings.external.server", @"Server"),
                SGL(@"settings.external.server_note", @"An HTTPS address without a path. Blank uses the built-in one."),
                SGExternalAudioDefaultServer, SGExternalAudioServerBase);
        });
    server.value = ^NSString *{
        return SGExternalAudioValue(SGExternalAudioServerBase, SGL(@"settings.external.default", @"(built-in)"));
    };
    SGModRow *origin = SGActionRow(SGL(@"settings.external.origin", @"Origin header"),
        SGL(@"settings.external.origin_note", @"Sent as Origin on requests to the server. Blank uses monochrome.st."), ^{
            SGExternalAudioEdit(SGKeyExternalAudioOrigin,
                SGL(@"settings.external.origin", @"Origin header"),
                SGL(@"settings.external.origin_note", @"Sent as Origin on requests to the server. Blank uses monochrome.st."),
                SGExternalAudioDefaultOrigin, SGExternalAudioOrigin);
        });
    origin.value = ^NSString *{
        return SGExternalAudioValue(SGExternalAudioOrigin, SGL(@"settings.external.default", @"(built-in)"));
    };
    SGModRow *quality = SGChoiceRow(SGL(@"settings.external.quality", @"Preferred quality"), nil,
        SGKeyExternalAudioQuality, @[
            SGL(@"settings.external.quality.atmos", @"Dolby Atmos first"),
            SGL(@"settings.external.quality.hires", @"Hi-Res lossless"),
            SGL(@"settings.external.quality.lossless", @"Lossless"),
        ], 0);
    return [[SGModPage alloc] initWithTitle:SGL(@"settings.external.title", @"External audio") intro:nil sections:@[
        SGSection(nil, @[SGHideRow(SGL(@"settings.external.title", @"External audio"),
            SGL(@"settings.external.subtitle", @"Play the song from your own server over Spotify's stream"),
            SGKeyExternalAudio), server, origin, quality]),
    ] footer:SGL(@"settings.external.footer",
        @"While a song plays, Retrine asks your server for the same song by title, artist and ISRC and "
        @"downloads it. Playback moves to the download when it is ready and Spotify's own audio is muted "
        @"until the song changes or you seek. Dolby Atmos plays only when the server offers it for the song.")];
}
