#import "ExternalAudio.h"
#import "SGExternalAudioInternal.h"
#import "SGExternalZarzInternal.h"
#import "Core/SGCore.h"
#import "Settings/SGModPage.h"
#import "Settings/SGPageStyle.h"
#import "Settings/SGSourcesPage.h"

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

void SGExternalAudioSetStatus(NSString *status) {
    NSString *value = status.length > 180 ? [status substringToIndex:180] : status;
    if (value.length) [NSUserDefaults.standardUserDefaults setObject:value forKey:SGKeyExternalAudioLastStatus];
}

NSString *SGExternalAudioStatus(void) {
    return [NSUserDefaults.standardUserDefaults stringForKey:SGKeyExternalAudioLastStatus];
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

// One logged line, compressed for reading: the module prefixes come off and the
// longest repeating sentences turn into short forms.
static NSString *SGExternalDiagCompact(NSString *text) {
    NSString *line = text;
    for (NSString *prefix in @[@"external: ", @"zarz: ", @"audio: "])
        if ([line hasPrefix:prefix]) { line = [line substringFromIndex:prefix.length]; break; }
    static NSArray<NSDictionary<NSString *, NSString *> *> *rules;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        rules = @[
            @{@"from": @"^asking for (.*) — (.*)$", @"to": @"fetch: $1 — $2"},
            @{@"from": @"^prefetching (.*) — (.*)$", @"to": @"prefetch: $1"},
            @{@"from": @"^prefetch ready — (.*)$", @"to": @"prefetch ready ($1)"},
            @{@"from": @"^prefetch download answered (\\d+)$", @"to": @"prefetch failed ($1)"},
            @{@"from": @"^ready — (.*) \\((\\d+) bytes\\)$", @"to": @"downloaded $1"},
            @{@"from": @"^the sound moved over at ([0-9.]+) s.*$", @"to": @"takeover at $1s"},
            @{@"from": @"^handover lined up at ([0-9+-]+) ms drift$", @"to": @"sync $1ms"},
            @{@"from": @"^the FLAC decodes at (\\d+) Hz, \\d+-sample blocks, \\d+ samples \\(([0-9.]+) s\\)$",
              @"to": @"flac $1 Hz · $2s"},
            @{@"from": @"^forced seek: drift ([+-]?\\d+) ms, target ([0-9.]+) s",
              @"to": @"correct $1ms → $2s"},
            @{@"from": @"^scrub landing (\\d+): ([+-]?\\d+) ms", @"to": @"landed $2ms"},
            @{@"from": @"^item \\d+: kind audio delivery direct quality (\\S+) codec (\\S+) sealed (\\S+)",
              @"to": @"item: $1 codec $2 sealed $3"},
            @{@"from": @"^(\\S+) answered with (.*) instead$", @"to": @"$1 → $2 instead"},
            @{@"from": @"^zarz: (.*) skipped \\((.*)\\)$", @"to": @"zarz: $1 ($2)"},
            @{@"from": @"^the muxed FLAC came out as a native stream \\((\\d+) bytes\\)$",
              @"to": @"flac rebuilt ($1 B)"},
        ];
    });
    for (NSDictionary *rule in rules) {
        NSString *out = [line stringByReplacingOccurrencesOfString:rule[@"from"]
            withString:rule[@"to"] options:NSRegularExpressionSearch range:NSMakeRange(0, line.length)];
        if (![out isEqualToString:line]) { line = out; break; }
    }
    return line.length > 140 ? [[line substringToIndex:140] stringByAppendingString:@"…"] : line;
}

static uint64_t sgDiagCutoff;

// The diagnostics page: a bounded console — the clear card stays pinned at the top
// (with the cache size on it) and the log scrolls inside its own fixed region.
@interface SGExternalDiagConsolePage : SGPage
@end

@implementation SGExternalDiagConsolePage {
    NSMutableArray<NSDictionary *> *_rows;   // {when: NSDate, text: NSString, color: UIColor}
    NSArray<NSDictionary *> *_rendered;
    UITableView *_console;
    UILabel *_sizeLabel;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    SGPageLoads(self);
    self.title = SGL(@"settings.external.diagnostics.title", @"External audio diagnostics");
    self.refreshSelector = @selector(refreshConsole);
    // the page itself holds still; only the console region scrolls
    self.tableView.scrollEnabled = NO;
    self.tableView.alwaysBounceVertical = NO;

    // the pinned card: clear the cache, with the cache size shown on it
    UIView *card = [UIView new];
    card.backgroundColor = SGCardBackground();
    card.layer.cornerRadius = SGCardRadius;
    card.clipsToBounds = YES;
    card.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:card];

    UIImageView *trash = [[UIImageView alloc] initWithImage:
        [UIImage systemImageNamed:@"trash" withConfiguration:
            [UIImageSymbolConfiguration configurationWithPointSize:17 weight:UIImageSymbolWeightRegular]]];
    trash.tintColor = SGRed();
    trash.translatesAutoresizingMaskIntoConstraints = NO;
    [card addSubview:trash];

    UILabel *title = [UILabel new];
    title.text = SGL(@"settings.external.clearcache", @"Clear the cache");
    title.font = SGTitleFont();
    title.textColor = SGRed();
    title.translatesAutoresizingMaskIntoConstraints = NO;
    [card addSubview:title];

    _sizeLabel = [UILabel new];
    _sizeLabel.font = SGSubtitleFont();
    _sizeLabel.textColor = SGGrey();
    _sizeLabel.textAlignment = NSTextAlignmentRight;
    _sizeLabel.translatesAutoresizingMaskIntoConstraints = NO;
    [card addSubview:_sizeLabel];

    UITapGestureRecognizer *tap = [[UITapGestureRecognizer alloc]
        initWithTarget:self action:@selector(clearTheCache)];
    [card addGestureRecognizer:tap];

    // the console region: a fixed-height inset-grouped table that scrolls inside itself
    _console = [[UITableView alloc] initWithFrame:CGRectZero style:UITableViewStyleInsetGrouped];
    _console.separatorStyle = UITableViewCellSeparatorStyleNone;
    _console.backgroundColor = UIColor.clearColor;
    _console.scrollsToTop = NO;
    _console.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:_console];
    _console.dataSource = self;
    _console.delegate = self;

    [NSLayoutConstraint activateConstraints:@[
        [card.topAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.topAnchor constant:10],
        [card.leadingAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.leadingAnchor constant:12],
        [card.trailingAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.trailingAnchor constant:-12],
        [card.heightAnchor constraintEqualToConstant:58],
        [trash.centerYAnchor constraintEqualToAnchor:card.centerYAnchor],
        [trash.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:18],
        [title.centerYAnchor constraintEqualToAnchor:card.centerYAnchor],
        [title.leadingAnchor constraintEqualToAnchor:trash.trailingAnchor constant:14],
        [_sizeLabel.centerYAnchor constraintEqualToAnchor:card.centerYAnchor],
        [_sizeLabel.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-18],
        [_console.topAnchor constraintEqualToAnchor:card.bottomAnchor constant:10],
        [_console.leadingAnchor constraintEqualToAnchor:card.leadingAnchor],
        [_console.trailingAnchor constraintEqualToAnchor:card.trailingAnchor],
        [_console.bottomAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.bottomAnchor constant:-10],
    ]];

    // the outer table controller's own list stays empty and still
    self.tableView.dataSource = self;
    [self refreshConsole];
}

- (void)clearTheCache {
    SGExternalAudioClearCache();
    [self refreshConsole];
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    SGInsetForBars(self.tableView);
}

// The outcome a line reports, as the row's tint: green when something landed, red when
// a tier or a download failed, the plain gray for the walk of the fetch itself.
static UIColor *SGExternalDiagColor(NSString *text) {
    for (NSString *word in @[@"skipped", @"failed", @"did not land", @"timed out", @"nothing",
                             @"stayed as downloaded", @"superseded", @"did not write"])
        if ([text rangeOfString:word].location != NSNotFound) return SGRed();
    for (NSString *word in @[@"isrc", @"ready", @"sync", @"Cache", @"takeover", @"downloaded",
                             @"flac", @"resolved"])
        if ([text rangeOfString:word].location != NSNotFound) return SGGreen();
    return SGGrey();
}

- (void)refreshConsole {
    NSMutableArray<NSDictionary *> *rows = [NSMutableArray new];
    for (NSDictionary *entry in SGLogRecent(sgDiagCutoff)) {
        NSString *text = [entry[@"text"] isKindOfClass:NSString.class] ? entry[@"text"] : nil;
        if (![text hasPrefix:@"external:"] && ![text hasPrefix:@"zarz:"]
            && ![text hasPrefix:@"audio:"]) continue;
        NSTimeInterval when = [entry[@"t"] isKindOfClass:NSNumber.class]
            ? [entry[@"t"] doubleValue] : 0;
        static NSDateFormatter *clock;
        static dispatch_once_t clockOnce;
        dispatch_once(&clockOnce, ^{
            clock = [NSDateFormatter new];
            clock.dateFormat = @"HH:mm:ss";
        });
        [rows addObject:@{
            @"seq": [entry[@"seq"] isKindOfClass:NSNumber.class] ? entry[@"seq"] : @0,
            @"when": [clock stringFromDate:[NSDate dateWithTimeIntervalSince1970:when]] ?: @"",
            @"text": SGExternalDiagCompact(text) ?: @"",
        }];
        if (rows.count >= 120) break;
    }
    // chronological, like a log: the oldest line at the top, the newest at the bottom
    [rows sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        return [a[@"seq"] compare:b[@"seq"]];
    }];
    if ([rows isEqualToArray:_rendered]) { [self refreshCacheSize]; return; }
    _rendered = [rows copy];
    _rows = rows;
    [_console reloadData];
    [self refreshCacheSize];
    if (_rows.count) {
        NSIndexPath *last = [NSIndexPath indexPathForRow:((NSInteger)_rows.count - 1)
                                               inSection:0];
        [_console scrollToRowAtIndexPath:last
            atScrollPosition:UITableViewScrollPositionBottom animated:NO];
    }
}

// The cache size on the clear card, kept current while the page is open.
- (void)refreshCacheSize {
    NSUInteger count = 0;
    unsigned long long bytes = 0;
    for (NSDictionary *entry in [NSUserDefaults.standardUserDefaults
            arrayForKey:SGKeyExternalAudioCacheIndex] ?: @[]) {
        if (![entry isKindOfClass:NSDictionary.class]) continue;
        count++;
        bytes += [entry[@"bytes"] isKindOfClass:NSNumber.class]
            ? [entry[@"bytes"] unsignedLongLongValue] : 0;
    }
    _sizeLabel.text = count
        ? [NSString stringWithFormat:@"%lu · %.0f MB", (unsigned long)count,
            bytes / 1024.0 / 1024.0] : @"0 MB";
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    return (NSInteger)_rows.count;
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)path {
    UITableViewCell *cell = SGDequeueCell(_console, @"diagLine");
    NSDictionary *entry = _rows[(NSUInteger)path.row];
    NSString *when = [entry[@"when"] isKindOfClass:NSString.class] ? entry[@"when"] : @"";
    NSString *text = [entry[@"text"] isKindOfClass:NSString.class] ? entry[@"text"] : @"";
    NSString *line = [NSString stringWithFormat:@"%@  %@", when, text];
    SGFillCell(cell, line, nil, SGExternalDiagColor(text), nil);
    return cell;
}

@end

UIViewController *SGExternalAudioDiagnosticsPage(void) {
    return [SGExternalDiagConsolePage new];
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
    // The quality rungs are ordered the way the sources are: dragged into the order
    // the chain walks them, and one below the line is never asked.
    SGModRow *quality = SGPageRow(SGL(@"settings.external.rungs", @"Quality"), ^UIViewController *{
        NSArray<SGSource *> *all = @[
            [SGSource sourceWithKey:@"DOLBY_ATMOS" name:@"Dolby Atmos"
                detail:nil],
            [SGSource sourceWithKey:@"DOLBY_ATMOS_EAC3_HIGH" name:@"Dolby EAC3"
                detail:SGL(@"settings.external.rung.eac3", @"The low-bitrate Dolby Atmos")],
            [SGSource sourceWithKey:@"HI_RES_LOSSLESS" name:@"Hi-Res lossless" detail:nil],
            [SGSource sourceWithKey:@"LOSSLESS" name:@"Lossless" detail:nil],
            [SGSource sourceWithKey:@"HIGH" name:@"High 320kbps"
                detail:SGL(@"settings.external.rung.high", @"The 320 kbps tier for AirPods")],
        ];
        return SGSourcesPageMake(SGL(@"settings.external.rungs", @"Quality"), nil,
            all, ^NSArray<NSString *> * { return SGExternalAudioLadderRead(); },
            ^(NSArray<NSString *> *keys) { SGExternalAudioLadderWrite(keys); }, @[]);
    });
    quality.value = ^NSString *{
        NSArray<NSString *> *rungs = SGExternalAudioLadderRead();
        if (!rungs.count) return SGL(@"common.off", @"Off");
        NSString *first = [rungs.firstObject isEqualToString:@"DOLBY_ATMOS_EAC3_HIGH"]
            ? @"Dolby EAC3" : [rungs.firstObject isEqualToString:@"DOLBY_ATMOS"]
            ? @"Dolby Atmos" : [rungs.firstObject isEqualToString:@"HI_RES_LOSSLESS"]
            ? SGL(@"settings.external.quality.hires", @"Hi-Res lossless")
            : [rungs.firstObject isEqualToString:@"LOSSLESS"] ? @"Lossless" : @"High 320kbps";
        return rungs.count == 1 ? first
            : [NSString stringWithFormat:SGL(@"settings.external.sources.summary.format", @"%@ +%lu"),
                first, (unsigned long)rungs.count - 1];
    };
    quality.searchKeywords = @"Dolby Atmos EAC3 Hi-Res Lossless High 320kbps";
    // The sources are ordered the way the lyrics' and artwork's are: dragged into the
    // order they are asked, and one below the line is off.
    SGModRow *sources = SGPageRow(SGL(@"settings.external.sources", @"Sources"), ^UIViewController *{
        NSArray<SGSource *> *all = @[
            [SGSource sourceWithKey:@"geeked" name:@"Geeked"
                detail:SGL(@"settings.external.sources.detail.geeked", @"Your own geeked server")],
            [SGSource sourceWithKey:@"zarz" name:@"Zarz"
                detail:SGL(@"settings.external.sources.detail.zarz", @"Community gateway for Tidal and Qobuz")],
        ];
        return SGSourcesPageMake(SGL(@"settings.external.sources.title", @"Audio sources"),
            nil, all, ^NSArray<NSString *> * { return SGExternalAudioSourcesRead(); },
            ^(NSArray<NSString *> *keys) { SGExternalAudioSourcesWrite(keys); }, @[]);
    });
    sources.value = ^NSString *{
        NSArray<NSString *> *order = SGExternalSourceOrder();
        if (!order.count) return SGL(@"common.off", @"Off");
        NSString *first = [order.firstObject isEqualToString:@"zarz"] ? @"Zarz" : @"Geeked";
        return order.count == 1 ? first
            : [NSString stringWithFormat:SGL(@"settings.external.sources.summary.format", @"%@ +%lu"),
                first, (unsigned long)order.count - 1];
    };
    sources.searchKeywords = @"Geeked Zarz Tidal Qobuz";
    SGModRow *prefetch = SGOptionRow(SGL(@"settings.external.prefetch", @"Prefetch the next track"),
        SGL(@"settings.external.prefetch.subtitle",
            @"While one plays, fetch the next so the switch over is instant."),
        SGKeyExternalAudioPrefetch);
    SGModRow *wifi = SGOptionRow(SGL(@"settings.external.wifi", @"Fetch on Wi-Fi only"),
        SGL(@"settings.external.wifi.subtitle",
            @"Downloads stay off cellular; Spotify's own audio plays until Wi-Fi."),
        SGKeyExternalAudioWiFiOnly);
    SGModRow *cellular = SGOptionRow(SGL(@"settings.external.cellular320",
        @"Cellular holds at 320kbps"),
        SGL(@"settings.external.cellular320.subtitle",
            @"With Wi-Fi-only off, downloads on cellular take the 320 tier instead of lossless."),
        SGKeyExternalAudioCellular320);
    SGModRow *clearCache = SGActionRow(SGL(@"settings.external.clearcache", @"Clear the cache"),
        SGL(@"settings.external.clearcache.subtitle",
            @"Removes every downloaded song. The one playing keeps its file."), ^{
            SGExternalAudioClearCache();
        });
    clearCache.symbol = @"trash";
    SGModRow *status = SGStatRow(SGL(@"settings.external.last_attempt", @"Last attempt"), ^{
        return SGExternalAudioStatus() ?: @"—";
    });
    SGModRow *diagnostics = SGPageRow(SGL(@"settings.external.diagnostics", @"Diagnostics"),
        ^UIViewController *{ return SGExternalAudioDiagnosticsPage(); });
    SGModRow *zarzSession = SGStatRow(SGL(@"settings.external.zarz_session", @"Zarz sessions"), ^{
        return SGZarzSessionStatusLine();
    });
    return [[SGModPage alloc] initWithTitle:SGL(@"settings.external.title", @"External audio") intro:nil sections:@[
        SGSection(nil, @[SGHideRow(SGL(@"settings.external.title", @"External audio"),
            SGL(@"settings.external.subtitle", @"Play the song from your own server over Spotify's stream"),
            SGKeyExternalAudio), sources, quality, status, diagnostics]),
        SGSection(nil, @[prefetch, wifi, cellular, clearCache]),
        SGSection(SGL(@"settings.external.geeked_header", @"Geeked server"), @[server, origin]),
        SGSection(SGL(@"settings.external.zarz_header", @"Zarz (Tidal & Qobuz)"), @[zarzSession]),
    ] footer:SGL(@"settings.external.footer",
        @"While a song plays, Retrine asks your server for the same song by title, artist and ISRC and "
        @"downloads it. Playback moves to the download when it is ready and Spotify's own audio is muted "
        @"until the song changes or you seek. Dolby Atmos plays only when the server offers it for the song.")];
}
