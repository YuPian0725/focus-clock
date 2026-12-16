#import <AppKit/AppKit.h>
#import <WebKit/WebKit.h>
#import <sys/socket.h>
#import <netinet/in.h>
#import <arpa/inet.h>
#import <unistd.h>
#import <signal.h>

static const int FCSyncPort = 17823;

// 本地同步服务：作为浏览器版与菜单栏版的唯一数据源。
// 只监听 127.0.0.1，数据落在 Application Support，不写工作区，保持文件夹干净。
@interface FCSyncServer : NSObject
@property (nonatomic, strong) NSDictionary *snapshot;
@property (nonatomic, copy) NSString *dataPath;
- (void)start;
@end

@implementation FCSyncServer

- (instancetype)init {
    self = [super init];
    if (self) {
        NSString *dir = [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Application Support/专注钟"];
        [[NSFileManager defaultManager] createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
        self.dataPath = [dir stringByAppendingPathComponent:@"shared-data.json"];
        [self loadSnapshot];
    }
    return self;
}

- (NSDictionary *)emptyData {
    return @{ @"settings": @{@"focus": @25, @"short": @5, @"long": @15},
              @"collections": @[@{@"id": @"default", @"name": @"默认合集"}],
              @"tasks": @[], @"activeTaskId": @"", @"sessions": @[] };
}

- (void)loadSnapshot {
    NSData *d = [NSData dataWithContentsOfFile:self.dataPath];
    if (d) {
        id s = [NSJSONSerialization JSONObjectWithData:d options:0 error:nil];
        if ([s isKindOfClass:[NSDictionary class]] && [s[@"data"] isKindOfClass:[NSDictionary class]]) {
            self.snapshot = s;
            return;
        }
    }
    self.snapshot = @{ @"rev": @0, @"data": [self emptyData] };
}

- (void)saveSnapshot {
    NSData *d = [NSJSONSerialization dataWithJSONObject:self.snapshot options:0 error:nil];
    [d writeToFile:self.dataPath atomically:YES];
}

// 按 key 合并两个对象数组：incoming 覆盖同 key 项；若给了时间字段，则保留时间较新者。
- (NSArray *)mergeArrayByKey:(NSString *)key from:(NSArray *)base with:(NSArray *)incoming timeKey:(NSString *)timeKey {
    NSMutableDictionary *map = [NSMutableDictionary dictionary];
    for (id o in base) {
        if ([o isKindOfClass:[NSDictionary class]] && o[key]) map[o[key]] = [o mutableCopy];
    }
    for (id o in incoming) {
        if (![o isKindOfClass:[NSDictionary class]] || !o[key]) continue;
        id k = o[key];
        NSMutableDictionary *exist = map[k];
        if (timeKey && exist) {
            double et = [exist[timeKey] doubleValue];
            double nt = [o[timeKey] doubleValue];
            if (nt <= et) continue;
        }
        map[k] = [o mutableCopy];
    }
    return [map allValues];
}

// 把某端提交的数据并入服务端快照：集合按 id 合并（不丢记录），设置/当前事项以后提交者为准。
- (NSDictionary *)mergeIncoming:(NSDictionary *)incoming {
    NSDictionary *base = self.snapshot[@"data"];
    if (![base isKindOfClass:[NSDictionary class]]) base = [self emptyData];
    if (![incoming isKindOfClass:[NSDictionary class]]) incoming = @{};

    NSMutableDictionary *out = [NSMutableDictionary dictionary];
    NSDictionary *settings = incoming[@"settings"];
    out[@"settings"] = [settings isKindOfClass:[NSDictionary class]] ? settings : (base[@"settings"] ?: [self emptyData][@"settings"]);
    out[@"activeTaskId"] = incoming[@"activeTaskId"] ?: base[@"activeTaskId"] ?: @"";
    out[@"collections"] = [self mergeArrayByKey:@"id" from:base[@"collections"] with:incoming[@"collections"] timeKey:nil];
    out[@"tasks"] = [self mergeArrayByKey:@"id" from:base[@"tasks"] with:incoming[@"tasks"] timeKey:nil];
    out[@"sessions"] = [self mergeArrayByKey:@"id" from:base[@"sessions"] with:incoming[@"sessions"] timeKey:@"endedAt"];
    return out;
}

- (NSInteger)revFromPath:(NSString *)path {
    NSRange q = [path rangeOfString:@"rev="];
    if (q.location == NSNotFound) return -1;
    NSString *tail = [path substringFromIndex:q.location + 4];
    NSRange amp = [tail rangeOfString:@"&"];
    if (amp.location != NSNotFound) tail = [tail substringToIndex:amp.location];
    return [tail integerValue];
}

- (NSData *)jsonData:(NSDictionary *)obj {
    return [NSJSONSerialization dataWithJSONObject:obj options:0 error:nil] ?: [@"{}" dataUsingEncoding:NSUTF8StringEncoding];
}

- (void)writeResponse:(int)fd status:(int)status body:(NSData *)body origin:(NSString *)origin {
    NSString *reason = status == 200 ? @"OK" : (status == 204 ? @"No Content" : @"Not Found");
    NSString *allow = origin.length ? origin : @"*";
    NSString *head = [NSString stringWithFormat:@"HTTP/1.1 %d %@\r\nContent-Type: application/json; charset=utf-8\r\nAccess-Control-Allow-Origin: %@\r\nAccess-Control-Allow-Methods: GET, POST, OPTIONS\r\nAccess-Control-Allow-Headers: Content-Type\r\nCache-Control: no-store\r\nContent-Length: %lu\r\nConnection: close\r\n\r\n",
                      status, reason, allow, (unsigned long)body.length];
    NSMutableData *resp = [NSMutableData data];
    [resp appendData:[head dataUsingEncoding:NSUTF8StringEncoding]];
    [resp appendData:body];
    send(fd, resp.bytes, (size_t)resp.length, 0);
}

- (NSDictionary *)handleGetPath:(NSString *)path {
    @synchronized (self) {
        NSInteger clientRev = [self revFromPath:path];
        NSInteger rev = [self.snapshot[@"rev"] integerValue];
        if (clientRev == rev) return @{ @"rev": @(rev), @"data": [NSNull null] };
        return @{ @"rev": @(rev), @"data": self.snapshot[@"data"] };
    }
}

- (NSDictionary *)handlePostBody:(NSData *)body replace:(BOOL)replace {
    id obj = [NSJSONSerialization JSONObjectWithData:body options:0 error:nil];
    if (![obj isKindOfClass:[NSDictionary class]]) return nil;
    NSDictionary *incoming = obj[@"data"];
    if (![incoming isKindOfClass:[NSDictionary class]]) incoming = obj;
    @synchronized (self) {
        NSDictionary *result = replace ? incoming : [self mergeIncoming:incoming];
        NSInteger rev = [self.snapshot[@"rev"] integerValue] + 1;
        self.snapshot = @{ @"rev": @(rev), @"data": result };
        [self saveSnapshot];
        return @{ @"rev": @(rev), @"data": result };
    }
}

- (void)handleClient:(int)fd {
    NSMutableData *buf = [NSMutableData data];
    char chunk[4096];
    NSRange headerEnd = NSMakeRange(NSNotFound, 0);
    while (YES) {
        ssize_t n = recv(fd, chunk, sizeof(chunk), 0);
        if (n <= 0) { close(fd); return; }
        [buf appendBytes:chunk length:n];
        NSString *head = [[NSString alloc] initWithData:buf encoding:NSUTF8StringEncoding];
        if (!head) { close(fd); return; }
        NSRange r = [head rangeOfString:@"\r\n\r\n"];
        if (r.location != NSNotFound) { headerEnd = NSMakeRange(r.location, r.length); break; }
        if (buf.length > 2 * 1024 * 1024) { close(fd); return; }
    }
    NSString *head = [[NSString alloc] initWithData:[buf subdataWithRange:NSMakeRange(0, headerEnd.location + headerEnd.length)] encoding:NSUTF8StringEncoding];
    NSArray *lines = [head componentsSeparatedByString:@"\r\n"];
    NSString *first = lines.firstObject ?: @"";
    NSArray *parts = [first componentsSeparatedByString:@" "];
    NSString *method = parts.firstObject ?: @"";
    NSString *path = parts.count > 1 ? parts[1] : @"/";
    NSString *origin = @"";
    NSUInteger contentLength = 0;
    for (NSString *line in lines) {
        NSRange c = [line rangeOfString:@":"];
        if (c.location == NSNotFound) continue;
        NSString *k = [[line substringToIndex:c.location] lowercaseString];
        NSString *v = [[line substringFromIndex:c.location + 1] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if ([k isEqualToString:@"origin"]) origin = v;
        if ([k isEqualToString:@"content-length"]) contentLength = [v integerValue];
    }

    if ([method isEqualToString:@"OPTIONS"]) {
        [self writeResponse:fd status:204 body:[NSData data] origin:origin];
        close(fd);
        return;
    }

    NSMutableData *body = [NSMutableData data];
    NSUInteger hs = headerEnd.location + headerEnd.length;
    if (buf.length > hs) [body appendData:[buf subdataWithRange:NSMakeRange(hs, buf.length - hs)]];
    while (body.length < contentLength) {
        ssize_t n = recv(fd, chunk, sizeof(chunk), 0);
        if (n <= 0) break;
        [body appendBytes:chunk length:n];
    }

    if ([method isEqualToString:@"GET"] && [path hasPrefix:@"/data"]) {
        NSDictionary *res = [self handleGetPath:path];
        [self writeResponse:fd status:200 body:[self jsonData:res] origin:origin];
    } else if ([method isEqualToString:@"POST"] && [path hasPrefix:@"/data"]) {
        BOOL replace = [path rangeOfString:@"replace=1"].location != NSNotFound;
        NSDictionary *res = [self handlePostBody:body replace:replace];
        if (res) {
            [self writeResponse:fd status:200 body:[self jsonData:res] origin:origin];
        } else {
            [self writeResponse:fd status:400 body:[@"{}" dataUsingEncoding:NSUTF8StringEncoding] origin:origin];
        }
    } else {
        [self writeResponse:fd status:404 body:[@"{}" dataUsingEncoding:NSUTF8StringEncoding] origin:origin];
    }
    close(fd);
}

- (void)start {
    signal(SIGPIPE, SIG_IGN);
    int fd = socket(AF_INET, SOCK_STREAM, 0);
    if (fd < 0) return;
    int yes = 1;
    setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, sizeof(yes));
    struct sockaddr_in addr;
    memset(&addr, 0, sizeof(addr));
    addr.sin_family = AF_INET;
    addr.sin_port = htons(FCSyncPort);
    addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    // 绑定失败说明已有实例在服务，本实例只需作为客户端使用即可
    if (bind(fd, (struct sockaddr *)&addr, sizeof(addr)) != 0) { close(fd); return; }
    listen(fd, 16);
    dispatch_queue_t q = dispatch_queue_create("com.zhouyu.focusclock.sync", DISPATCH_QUEUE_CONCURRENT);
    dispatch_async(q, ^{
        while (YES) {
            struct sockaddr_in cli;
            socklen_t clen = sizeof(cli);
            int cfd = accept(fd, (struct sockaddr *)&cli, &clen);
            if (cfd < 0) break;
            int client = cfd;
            dispatch_async(q, ^{ [self handleClient:client]; });
        }
    });
}

@end

static NSImage *FocusTomatoImage(void) {
    NSSize size = NSMakeSize(18, 18);
    NSImage *image = [[NSImage alloc] initWithSize:size];

    [image lockFocus];

    NSColor *red = [NSColor colorWithCalibratedRed:0.94 green:0.42 blue:0.36 alpha:1.0];
    NSBezierPath *body = [NSBezierPath bezierPathWithOvalInRect:NSMakeRect(2, 3, 14, 13)];
    [red setFill];
    [body fill];

    NSColor *green = [NSColor colorWithCalibratedRed:0.31 green:0.61 blue:0.41 alpha:1.0];
    NSBezierPath *leaf = [NSBezierPath bezierPath];
    [leaf moveToPoint:NSMakePoint(9, 7)];
    [leaf lineToPoint:NSMakePoint(5, 4)];
    [leaf lineToPoint:NSMakePoint(9, 5.5)];
    [leaf closePath];
    [green setFill];
    [leaf fill];

    NSBezierPath *leaf2 = [NSBezierPath bezierPath];
    [leaf2 moveToPoint:NSMakePoint(9, 7)];
    [leaf2 lineToPoint:NSMakePoint(13, 4)];
    [leaf2 lineToPoint:NSMakePoint(9, 5.5)];
    [leaf2 closePath];
    [green setFill];
    [leaf2 fill];

    NSBezierPath *stem = [NSBezierPath bezierPath];
    [stem moveToPoint:NSMakePoint(9, 6.5)];
    [stem lineToPoint:NSMakePoint(9, 3.5)];
    [stem setLineWidth:1.4];
    [stem setLineCapStyle:NSLineCapStyleRound];
    [green setStroke];
    [stem stroke];

    NSColor *shine = [NSColor colorWithWhite:1.0 alpha:0.55];
    NSBezierPath *highlight = [NSBezierPath bezierPathWithOvalInRect:NSMakeRect(5, 9, 3, 2)];
    [shine setFill];
    [highlight fill];

    [image unlockFocus];
    image.template = NO;
    return image;
}

@interface FocusPopoverViewController : NSViewController
@property (nonatomic, strong) WKWebView *webView;
- (instancetype)initWithWebView:(WKWebView *)webView;
@end

@implementation FocusPopoverViewController

- (instancetype)initWithWebView:(WKWebView *)webView {
    self = [super initWithNibName:nil bundle:nil];
    if (self) {
        self.webView = webView;
    }
    return self;
}

- (void)loadView {
    NSView *view = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, 430, 640)];
    view.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;

    self.webView.frame = view.bounds;
    self.webView.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
    [view addSubview:self.webView];

    self.view = view;
}

@end

@interface FocusMenuAppDelegate : NSObject <NSApplicationDelegate, WKScriptMessageHandler, WKNavigationDelegate>
@property (nonatomic, strong) NSStatusItem *statusItem;
@property (nonatomic, strong) NSPopover *popover;
@property (nonatomic, strong) WKWebView *webView;
@property (nonatomic, weak) NSWindow *popoverWindow;
@property (nonatomic, assign) NSInteger popoverBaseLevel;
@property (nonatomic, assign) BOOL popoverLevelLowered;
@property (nonatomic, copy) NSString *lastMenuTitle;
@property (nonatomic, copy) NSString *lastMenuPhase;
@property (nonatomic, strong) NSWindow *preheatWindow;
@property (nonatomic, strong) FCSyncServer *syncServer;
@end

@implementation FocusMenuAppDelegate

- (void)applicationDidFinishLaunching:(NSNotification *)notification {
    [NSApp setActivationPolicy:NSApplicationActivationPolicyAccessory];
    // 启动本地同步服务：浏览器版与菜单栏版通过它共享同一份数据
    self.syncServer = [[FCSyncServer alloc] init];
    [self.syncServer start];
    [self setupWebView];
    [self setupStatusItem];
    [self setupPopover];
}

- (void)setupStatusItem {
    self.statusItem = [[NSStatusBar systemStatusBar] statusItemWithLength:NSVariableStatusItemLength];

    NSStatusBarButton *button = self.statusItem.button;
    button.image = FocusTomatoImage();
    button.imagePosition = NSImageLeft;
    button.target = self;
    button.action = @selector(togglePopover:);
    button.toolTip = @"专注钟";
    [self setMenuTitle:@"25:00" phase:@"focus"];

    NSMenu *menu = [[NSMenu alloc] init];

    NSMenuItem *openItem = [[NSMenuItem alloc] initWithTitle:@"打开专注钟"
                                                      action:@selector(showPopover:)
                                               keyEquivalent:@""];
    openItem.target = self;
    [menu addItem:openItem];

    [menu addItem:[NSMenuItem separatorItem]];

    NSMenuItem *quitItem = [[NSMenuItem alloc] initWithTitle:@"退出"
                                                      action:@selector(quitApp:)
                                               keyEquivalent:@"q"];
    quitItem.target = self;
    [menu addItem:quitItem];

    self.statusItem.menu = menu;
}

- (void)setupWebView {
    WKWebViewConfiguration *configuration = [[WKWebViewConfiguration alloc] init];
    configuration.websiteDataStore = [WKWebsiteDataStore defaultDataStore];
    configuration.preferences.javaScriptEnabled = YES;

    @try {
        [configuration.preferences setValue:@YES forKey:@"allowFileAccessFromFileURLs"];
        [configuration setValue:@YES forKey:@"allowUniversalAccessFromFileURLs"];
    } @catch (NSException *exception) {
    }

    [configuration.userContentController addScriptMessageHandler:self name:@"focusClock"];

    self.webView = [[WKWebView alloc] initWithFrame:NSMakeRect(0, 0, 430, 640)
                                      configuration:configuration];
    self.webView.navigationDelegate = self;
    self.webView.allowsMagnification = NO;

    NSString *home = NSHomeDirectory();
    NSString *externalPath = [home stringByAppendingPathComponent:@"Documents/专注钟/专注钟.html"];
    NSURL *htmlURL = nil;
    if ([[NSFileManager defaultManager] fileExistsAtPath:externalPath]) {
        htmlURL = [NSURL fileURLWithPath:externalPath];
    }
    if (!htmlURL) {
        htmlURL = [[NSBundle mainBundle] URLForResource:@"专注钟" withExtension:@"html"];
    }
    if (htmlURL) {
        [self.webView loadFileURL:htmlURL allowingReadAccessToURL:[htmlURL URLByDeletingLastPathComponent]];
    }
}

- (void)setupPopover {
    self.popover = [[NSPopover alloc] init];
    self.popover.behavior = NSPopoverBehaviorTransient;
    self.popover.appearance = [NSAppearance appearanceNamed:NSAppearanceNameVibrantLight];
    self.popover.animates = YES;
    self.popover.contentViewController = [[FocusPopoverViewController alloc] initWithWebView:self.webView];

    NSRect visible = NSScreen.mainScreen.visibleFrame;
    CGFloat width = MIN(430, visible.size.width - 40);
    CGFloat height = MIN(640, visible.size.height - 120);
    if (width < 320) width = 320;
    if (height < 420) height = 420;
    self.popover.contentSize = NSMakeSize(width, height);
}

- (void)setMenuTitle:(NSString *)title phase:(NSString *)phase {
    if (!title.length) title = @"--:--";

    // 倒计时每秒才变一次，相同内容直接跳过，避免反复构造富文本导致菜单栏抖动
    if ([title isEqualToString:self.lastMenuTitle] &&
        [phase isEqualToString:self.lastMenuPhase]) {
        return;
    }
    self.lastMenuTitle = title;
    self.lastMenuPhase = phase;

    NSColor *color = [NSColor labelColor];
    if ([phase isEqualToString:@"short"]) {
        color = [NSColor colorWithCalibratedRed:0.25 green:0.60 blue:0.88 alpha:1.0];
    } else if ([phase isEqualToString:@"long"]) {
        color = [NSColor colorWithCalibratedRed:0.54 green:0.43 blue:0.89 alpha:1.0];
    }

    NSDictionary *attributes = @{
        NSFontAttributeName: [NSFont monospacedDigitSystemFontOfSize:13 weight:NSFontWeightMedium],
        NSForegroundColorAttributeName: color
    };
    NSAttributedString *attributed = [[NSAttributedString alloc] initWithString:title attributes:attributes];
    self.statusItem.button.attributedTitle = attributed;
    self.statusItem.length = NSVariableStatusItemLength;
}

- (void)togglePopover:(id)sender {
    if (self.popover.isShown) {
        [self.popover performClose:sender];
    } else {
        [self showPopover:sender];
    }
}

- (void)showPopover:(id)sender {
    if (self.popover.isShown || !self.statusItem.button) return;

    // 若预热窗口尚在，先把视图交还弹窗再显示，避免同一视图被两个窗口持有
    if (self.preheatWindow) {
        NSView *host = self.popover.contentViewController.view;
        NSWindow *pw = self.preheatWindow;
        if (host.superview == pw.contentView) {
            [host removeFromSuperview];
        }
        [pw orderOut:nil];
        self.preheatWindow = nil;
    }

    // accessory 常驻程序首次弹窗前系统仍需完成一次激活，主动提前触发，
    // 把这点开销挪到动画开始之前，避免动画卡在半途。
    [NSApp activateIgnoringOtherApps:YES];

    NSStatusBarButton *button = self.statusItem.button;
    [self.popover showRelativeToRect:button.bounds ofView:button preferredEdge:NSRectEdgeMinY];

    // 记录弹层默认层级，用于输入时临时降低、结束后恢复置顶
    NSWindow *popoverWindow = self.popover.contentViewController.view.window;
    if (popoverWindow) {
        self.popoverWindow = popoverWindow;
        self.popoverBaseLevel = popoverWindow.level;
        popoverWindow.level = self.popoverBaseLevel;
        self.popoverLevelLowered = NO;
    }
}

- (void)setPopoverLevel:(BOOL)lowered {
    if (!self.popoverWindow) return;
    if (self.popoverLevelLowered == lowered) return;
    self.popoverLevelLowered = lowered;
    self.popoverWindow.level = lowered ? NSNormalWindowLevel : (NSWindowLevel)self.popoverBaseLevel;
}

- (void)webView:(WKWebView *)webView didFinishNavigation:(WKNavigation *)navigation {
    // WebView 首次上屏需要完成布局与合成，放进一个几乎透明的窗口预热一次，
    // 这样用户第一次点开弹窗时内容是现成的，不会白屏等待。
    if (self.preheatWindow) return;
    NSWindow *window = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, 430, 640)
                                                   styleMask:NSWindowStyleMaskBorderless
                                                     backing:NSBackingStoreBuffered
                                                        defer:NO];
    [window setAlphaValue:0.01];
    [window setLevel:NSNormalWindowLevel];
    // 放在屏幕内的角落，窗口在屏幕外不会合成，起不到预热作用
    NSRect screen = NSScreen.mainScreen.visibleFrame;
    [window setFrameOrigin:NSMakePoint(NSMinX(screen) + 8, NSMinY(screen) + 8)];
    NSView *host = self.popover.contentViewController.view;
    [window.contentView addSubview:host];
    [window makeKeyAndOrderFront:nil];
    self.preheatWindow = window;

    // 显示一小会儿让 WebView 完成首帧渲染，再隐藏窗口；视图仍留在窗口里，
    // 这样渲染成果会被保留。用户第一次点开弹窗时 showPopover: 会把已渲染的
    // 视图无缝接管过去，无需再走一次首次布局，消除"点下去顿一下"的感觉。
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.4 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf) return;
        NSWindow *pw = strongSelf.preheatWindow;
        if (pw == window) [pw orderOut:nil];
    });
}

- (void)quitApp:(id)sender {
    [[NSApplication sharedApplication] terminate:nil];
}

- (void)userContentController:(WKUserContentController *)userContentController
      didReceiveScriptMessage:(WKScriptMessage *)message {
    if (![message.name isEqualToString:@"focusClock"]) return;
    if (![message.body isKindOfClass:[NSDictionary class]]) return;

    NSDictionary *info = (NSDictionary *)message.body;
    NSString *action = info[@"action"];

    if ([action isEqualToString:@"export"]) {
        NSString *text = info[@"text"] ?: @"";
        NSString *filename = info[@"filename"] ?: @"专注钟数据.json";
        dispatch_async(dispatch_get_main_queue(), ^{
            [self exportDataFile:text filename:filename];
        });
        return;
    }

    if ([action isEqualToString:@"import"]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [self importDataFile];
        });
        return;
    }

    if ([action isEqualToString:@"inputStart"]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [self setPopoverLevel:YES];
        });
        return;
    }

    if ([action isEqualToString:@"inputEnd"]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [self setPopoverLevel:NO];
        });
        return;
    }

    NSString *time = info[@"time"];
    NSString *phase = info[@"phase"];
    NSNumber *tomatoes = info[@"tomatoes"];

    dispatch_async(dispatch_get_main_queue(), ^{
        [self setMenuTitle:time phase:phase];
        self.statusItem.button.toolTip = [NSString stringWithFormat:@"专注钟 · 小番茄 %@ 个", tomatoes ?: @0];
    });
}

- (void)exportDataFile:(NSString *)text filename:(NSString *)filename {
    NSSavePanel *panel = [NSSavePanel savePanel];
    panel.title = @"导出专注钟数据";
    panel.nameFieldStringValue = filename;
    panel.allowedFileTypes = @[@"json"];
    [NSApp activateIgnoringOtherApps:YES];

    [panel beginWithCompletionHandler:^(NSModalResponse result) {
        if (result != NSModalResponseOK || !panel.URL) return;
        NSError *error = nil;
        [text writeToURL:panel.URL atomically:YES encoding:NSUTF8StringEncoding error:&error];
        if (error) NSLog(@"专注钟导出失败: %@", error);
    }];
}

- (void)importDataFile {
    NSOpenPanel *panel = [NSOpenPanel openPanel];
    panel.title = @"导入专注钟数据";
    panel.canChooseFiles = YES;
    panel.canChooseDirectories = NO;
    panel.allowsMultipleSelection = NO;
    panel.allowedFileTypes = @[@"json"];
    [NSApp activateIgnoringOtherApps:YES];

    [panel beginWithCompletionHandler:^(NSModalResponse result) {
        if (result != NSModalResponseOK || !panel.URL) return;
        NSString *content = [NSString stringWithContentsOfURL:panel.URL
                                                     encoding:NSUTF8StringEncoding
                                                        error:nil];
        if (!content) return;

        NSError *jsonError = nil;
        NSData *wrapped = [NSJSONSerialization dataWithJSONObject:@[content]
                                                          options:0
                                                            error:&jsonError];
        if (jsonError || !wrapped) return;
        NSString *wrappedString = [[NSString alloc] initWithData:wrapped encoding:NSUTF8StringEncoding];
        if (wrappedString.length < 2) return;
        NSString *jsLiteral = [wrappedString substringWithRange:NSMakeRange(1, wrappedString.length - 2)];
        NSString *script = [NSString stringWithFormat:@"window.__focusClockImport(%@)", jsLiteral];

        [self.webView evaluateJavaScript:script completionHandler:^(id value, NSError *error) {
            if (error) NSLog(@"专注钟导入失败: %@", error);
        }];
    }];
}

- (BOOL)applicationShouldTerminateAfterLastWindowClosed:(NSApplication *)sender {
    return NO;
}

@end

static FocusMenuAppDelegate *focusMenuDelegate = nil;

int main(int argc, const char * argv[]) {
    @autoreleasepool {
        focusMenuDelegate = [[FocusMenuAppDelegate alloc] init];
        NSApplication *app = [NSApplication sharedApplication];
        app.delegate = focusMenuDelegate;
        [app run];
    }
    return 0;
}
