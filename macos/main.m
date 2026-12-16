#import <AppKit/AppKit.h>
#import <WebKit/WebKit.h>
#import <sys/socket.h>
#import <netinet/in.h>
#import <arpa/inet.h>
#import <unistd.h>
#import <signal.h>
#import <stdio.h>

static const int FCSyncPort = 17823;

// 诊断日志：写到固定文件，定位打开延迟卡在哪一步
static void FCDiagLog(NSString *msg) {
    NSDateFormatter *fmt = [[NSDateFormatter alloc] init];
    fmt.dateFormat = @"HH:mm:ss.SSS";
    NSString *line = [NSString stringWithFormat:@"[%@] %@\n", [fmt stringFromDate:[NSDate date]], msg];
    NSString *path = [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Logs/focusclock-diag.log"];
    FILE *f = fopen([path fileSystemRepresentation], "a");
    if (f) { const char *utf8 = [line UTF8String]; fwrite(utf8, 1, strlen(utf8), f); fclose(f); }
}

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

    // lockFocus 后默认坐标系原点在左下、Y 轴向上；这里先平移再翻转 Y，
    // 让坐标系变成"左上角原点、Y 向下"，下面就可以按直觉摆放各部件。
    NSAffineTransform *flip = [NSAffineTransform transform];
    [flip translateXBy:0 yBy:size.height];
    [flip scaleXBy:1.0 yBy:-1.0];
    [flip concat];

    // 果实主体（偏下，占满大部分画布）
    NSColor *red = [NSColor colorWithCalibratedRed:0.94 green:0.42 blue:0.36 alpha:1.0];
    NSBezierPath *body = [NSBezierPath bezierPathWithOvalInRect:NSMakeRect(2, 4.5, 14, 11.5)];
    [red setFill];
    [body fill];

    NSColor *green = [NSColor colorWithCalibratedRed:0.31 green:0.61 blue:0.41 alpha:1.0];
    // 左叶：从顶部中心向左上方展开
    NSBezierPath *leaf = [NSBezierPath bezierPath];
    [leaf moveToPoint:NSMakePoint(9, 5.5)];
    [leaf lineToPoint:NSMakePoint(4.5, 2.5)];
    [leaf lineToPoint:NSMakePoint(9, 4.2)];
    [leaf closePath];
    [green setFill];
    [leaf fill];

    // 右叶：从顶部中心向右上方展开
    NSBezierPath *leaf2 = [NSBezierPath bezierPath];
    [leaf2 moveToPoint:NSMakePoint(9, 5.5)];
    [leaf2 lineToPoint:NSMakePoint(13.5, 2.5)];
    [leaf2 lineToPoint:NSMakePoint(9, 4.2)];
    [leaf2 closePath];
    [green setFill];
    [leaf2 fill];

    // 茎：顶部正中向上
    NSBezierPath *stem = [NSBezierPath bezierPath];
    [stem moveToPoint:NSMakePoint(9, 4.5)];
    [stem lineToPoint:NSMakePoint(9, 2.2)];
    [stem setLineWidth:1.4];
    [stem setLineCapStyle:NSLineCapStyleRound];
    [green setStroke];
    [stem stroke];

    // 高光：果实的左上区域
    NSColor *shine = [NSColor colorWithWhite:1.0 alpha:0.55];
    NSBezierPath *highlight = [NSBezierPath bezierPathWithOvalInRect:NSMakeRect(4.8, 6.5, 3, 2)];
    [shine setFill];
    [highlight fill];

    [image unlockFocus];
    image.template = NO;
    return image;
}

// 自定义容器视图：追踪鼠标进入/离开弹窗内容区，用于实现"鼠标移开后收起"
@interface FocusContainerView : NSView
@end

@implementation FocusContainerView

- (void)updateTrackingAreas {
    [super updateTrackingAreas];
    for (NSTrackingArea *area in [self.trackingAreas copy]) {
        [self removeTrackingArea:area];
    }
    NSTrackingArea *area = [[NSTrackingArea alloc] initWithRect:self.bounds
                                                        options:(NSTrackingMouseEnteredAndExited |
                                                                 NSTrackingActiveAlways |
                                                                 NSTrackingInVisibleRect)
                                                          owner:self
                                                       userInfo:nil];
    [self addTrackingArea:area];
}

- (void)mouseEntered:(NSEvent *)event {
    id appDelegate = [NSApp delegate];
    if ([appDelegate respondsToSelector:@selector(popoverMouseEntered)]) {
        [appDelegate performSelector:@selector(popoverMouseEntered)];
    }
}

- (void)mouseExited:(NSEvent *)event {
    id appDelegate = [NSApp delegate];
    if ([appDelegate respondsToSelector:@selector(popoverMouseExited)]) {
        [appDelegate performSelector:@selector(popoverMouseExited)];
    }
}

@end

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
    NSView *view = [[FocusContainerView alloc] initWithFrame:NSMakeRect(0, 0, 430, 640)];
    view.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;

    self.webView.frame = view.bounds;
    self.webView.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
    [view addSubview:self.webView];

    self.view = view;
}

@end

@interface FocusMenuAppDelegate : NSObject <NSApplicationDelegate, WKScriptMessageHandler, WKNavigationDelegate, NSPopoverDelegate>
@property (nonatomic, strong) NSStatusItem *statusItem;
@property (nonatomic, strong) NSPopover *popover;
@property (nonatomic, strong) WKWebView *webView;
@property (nonatomic, weak) NSWindow *popoverWindow;
@property (nonatomic, assign) NSInteger popoverBaseLevel;
@property (nonatomic, assign) BOOL popoverLevelLowered;
@property (nonatomic, copy) NSString *lastMenuTitle;
@property (nonatomic, copy) NSString *lastMenuPhase;
@property (nonatomic, strong) FCSyncServer *syncServer;
// 弹窗关闭完全由代码控制：点击外部 / 鼠标移开才收起
@property (nonatomic, strong) id globalClickMonitor;
@property (nonatomic, strong) id localClickMonitor;
@property (nonatomic, strong) NSTimer *leaveCloseTimer;
@property (nonatomic, assign) BOOL mouseInsidePopover;
// 右键菜单：不挂在 statusItem.menu 上（那会吞掉左键点击），改由本地监听弹出
@property (nonatomic, strong) NSMenu *statusMenu;
@property (nonatomic, strong) id statusRightClickMonitor;
@end

@implementation FocusMenuAppDelegate

- (void)applicationDidFinishLaunching:(NSNotification *)notification {
    FCDiagLog(@"APP 启动");
    [NSApp setActivationPolicy:NSApplicationActivationPolicyAccessory];
    // 启动本地同步服务：浏览器版与菜单栏版通过它共享同一份数据
    self.syncServer = [[FCSyncServer alloc] init];
    [self.syncServer start];
    FCDiagLog(@"服务已启动");
    [self setupWebView];
    FCDiagLog(@"WebView 已配置，开始 loadFileURL");
    [self setupStatusItem];
    [self setupPopover];
    FCDiagLog(@"setup 全部完成");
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

    // 关键修复：不要把 menu 赋给 statusItem.menu。
    // macOS 上状态栏项一旦挂了 menu，左键点击会优先弹出菜单而吞掉 button.action，
    // 于是 togglePopover 根本不会被调用——表现为"点好几次才弹 / 延迟很久"。
    // 改为：menu 单独保存，左键走 button.action 弹窗，右键由本地监听器弹出菜单。
    self.statusMenu = menu;
    [self installRightClickMenuMonitor];
}

// 只在右键点击状态栏图标区域时弹出菜单；左键完全交给 button.action
- (void)installRightClickMenuMonitor {
    __weak typeof(self) weakSelf = self;
    self.statusRightClickMonitor = [NSEvent addLocalMonitorForEventsMatchingMask:NSEventMaskRightMouseDown
                                                                        handler:^NSEvent *(NSEvent *event) {
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf || !strongSelf.statusMenu) return event;
        NSStatusBarButton *button = strongSelf.statusItem.button;
        if (button && button.window) {
            NSRect buttonFrame = [button.window convertRectToScreen:button.bounds];
            buttonFrame = NSInsetRect(buttonFrame, -6, -6);
            if (NSPointInRect([NSEvent mouseLocation], buttonFrame)) {
                FCDiagLog(@"右键点击状态栏，弹出菜单");
                [strongSelf.statusMenu popUpMenuPositioningItem:nil
                                                     atLocation:[NSEvent mouseLocation]
                                                         inView:nil];
                return nil; // 吞掉这次右键，避免其它监听器重复处理
            }
        }
        return event;
    }];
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
    // 改为代码控制关闭：Transient 会在输入框聚焦/窗口层级变化时误判为失焦而自动收起，
    // 导致点"新建事项/合集"弹窗就没了。关闭时机完全由下面的鼠标监听决定。
    self.popover.behavior = NSPopoverBehaviorApplicationDefined;
    self.popover.delegate = self;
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
    FCDiagLog([NSString stringWithFormat:@"togglePopover 点击，当前 isShown=%d", self.popover.isShown]);
    if (self.popover.isShown) {
        [self closePopoverByCode];
    } else {
        [self showPopover:sender];
    }
}

- (void)showPopover:(id)sender {
    FCDiagLog(@"showPopover 进入");
    if (self.popover.isShown || !self.statusItem.button) {
        FCDiagLog([NSString stringWithFormat:@"showPopover 提前返回 isShown=%d button=%d", self.popover.isShown, !!self.statusItem.button]);
        return;
    }

    // 如果上次关闭动画尚未结束导致状态残留，先同步清理干净再打开
    if (self.mouseInsidePopover || self.leaveCloseTimer || self.localClickMonitor) {
        [self cancelLeaveClose];
        [self removeClickMonitors];
        self.mouseInsidePopover = NO;
    }

    // accessory 常驻程序首次弹窗前系统仍需完成一次激活，主动提前触发，
    // 把这点开销挪到动画开始之前，避免动画卡在半途。
    FCDiagLog(@"即将 activateIgnoringOtherApps");
    [NSApp activateIgnoringOtherApps:YES];
    FCDiagLog(@"activateIgnoringOtherApps 已返回");

    NSStatusBarButton *button = self.statusItem.button;
    FCDiagLog(@"即将 showRelativeToRect");
    [self.popover showRelativeToRect:button.bounds ofView:button preferredEdge:NSRectEdgeMinY];
    FCDiagLog(@"showRelativeToRect 已返回");

    // 记录弹层默认层级，用于输入时临时降低、结束后恢复置顶
    NSWindow *popoverWindow = self.popover.contentViewController.view.window;
    if (popoverWindow) {
        self.popoverWindow = popoverWindow;
        self.popoverBaseLevel = popoverWindow.level;
        popoverWindow.level = self.popoverBaseLevel;
        self.popoverLevelLowered = NO;
    }

    // ApplicationDefined 下系统不会自动关闭，自己监听鼠标：点弹窗外 / 移开弹窗才收起
    self.mouseInsidePopover = NO;
    [self installClickMonitors];
}

#pragma mark - NSPopoverDelegate：任何方式关闭都做统一清理

- (void)popoverWillClose:(NSNotification *)notification {
    FCDiagLog(@"popoverWillClose 触发（弹窗正在关闭）");
    [self cancelLeaveClose];
    [self removeClickMonitors];
    self.mouseInsidePopover = NO;
    [self setPopoverLevel:NO];
}

#pragma mark - 弹窗关闭控制（点击外部 / 鼠标移开）

- (void)installClickMonitors {
    [self removeClickMonitors];
    __weak typeof(self) weakSelf = self;
    // 监听本应用内的点击（菜单栏图标、弹窗内部之外的区域）
    self.localClickMonitor = [NSEvent addLocalMonitorForEventsMatchingMask:(NSEventMaskLeftMouseDown | NSEventMaskRightMouseDown)
                                                                   handler:^NSEvent *(NSEvent *event) {
        [weakSelf handleOutsideClick:event];
        return event;
    }];
    // 监听其他应用的点击（点到浏览器/桌面等）
    self.globalClickMonitor = [NSEvent addGlobalMonitorForEventsMatchingMask:(NSEventMaskLeftMouseDown | NSEventMaskRightMouseDown)
                                                                      handler:^(NSEvent *event) {
        [weakSelf handleOutsideClick:event];
    }];
}

- (void)removeClickMonitors {
    if (self.localClickMonitor) {
        [NSEvent removeMonitor:self.localClickMonitor];
        self.localClickMonitor = nil;
    }
    if (self.globalClickMonitor) {
        [NSEvent removeMonitor:self.globalClickMonitor];
        self.globalClickMonitor = nil;
    }
}

// 实时取弹窗窗口（不依赖可能失效的 weak 缓存）
- (NSWindow *)livePopoverWindow {
    NSWindow *w = self.popover.contentViewController.view.window;
    if (!w) w = self.popoverWindow;
    return w;
}

- (BOOL)mouseInsidePopoverNow {
    NSPoint point = [NSEvent mouseLocation];
    NSWindow *popoverWindow = [self livePopoverWindow];
    if (popoverWindow) {
        NSRect frame = [popoverWindow frame];
        frame = NSInsetRect(frame, -6, -6); // 外扩容差
        if (NSPointInRect(point, frame)) return YES;
    }
    return NO;
}

// 判断点击位置是否在弹窗窗口或状态栏图标内；在则忽略，不在则关闭弹窗
- (BOOL)clickInsidePopoverOrStatusItem:(NSEvent *)event {
    if ([self mouseInsidePopoverNow]) return YES;

    NSStatusBarButton *button = self.statusItem.button;
    if (button && button.window) {
        NSRect buttonFrame = [button.window convertRectToScreen:button.bounds];
        buttonFrame = NSInsetRect(buttonFrame, -6, -6);
        if (NSPointInRect([NSEvent mouseLocation], buttonFrame)) return YES;
    }
    return NO;
}

- (void)handleOutsideClick:(NSEvent *)event {
    if (!self.popover.isShown) return;
    // 输入/模态框期间窗口被临时降级，弹窗可能短暂沉到其它窗口下面，
    // 此时用户点桌面找它会被误判为"外部点击"而收起。输入期间一律不按外部点击处理，
    // 等 inputEnd 恢复层级后再正常响应（想主动收起可直接点菜单栏图标）。
    if (self.popoverLevelLowered) return;
    if ([self clickInsidePopoverOrStatusItem:event]) return;
    FCDiagLog(@"handleOutsideClick 判定为外部点击，准备关闭");
    // 点到弹窗外：取消待执行的移开关闭，收起前再复核一次鼠标确实在弹窗外
    [self cancelLeaveClose];
    if ([self mouseInsidePopoverNow]) { FCDiagLog(@"handleOutsideClick 复核在弹窗内，撤销关闭"); return; }
    [self closePopoverByCode];
}

// 由 FocusContainerView 的 tracking area 调用
- (void)popoverMouseEntered {
    self.mouseInsidePopover = YES;
    [self cancelLeaveClose];
}

- (void)popoverMouseExited {
    // 第一道复核：tracking area 在焦点/窗口层级/模态框变化时会误发 mouseExited，
    // 此时鼠标物理位置往往还在弹窗内（例如点"+事项/+合集"）。用实时坐标复核，
    // 只要还在弹窗内就当作误报，直接忽略，绝不进入"移开关闭"流程。
    if ([self mouseInsidePopoverNow]) {
        self.mouseInsidePopover = YES;
        FCDiagLog(@"popoverMouseExited 误报（鼠标仍在弹窗内），已忽略");
        return;
    }
    self.mouseInsidePopover = NO;
    [self cancelLeaveClose];
    // 关键：正在输入时（点输入框、新建事项/合集弹出模态框）窗口层级被临时降低，
    // 这会令 tracking area 误发 mouseExited。此时绝不能触发"移开关闭"，否则
    // 一点输入框弹窗就收起。等输入结束、层级恢复后再正常判断。
    if (self.popoverLevelLowered) return;
    // 鼠标移开后给一点宽限时间（避免边缘抖动误关），到点时再实时复核坐标
    __weak typeof(self) weakSelf = self;
    self.leaveCloseTimer = [NSTimer scheduledTimerWithTimeInterval:0.5
                                                            repeats:NO
                                                              block:^(NSTimer *timer) {
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf) return;
        if (!strongSelf.popover.isShown) return;
        if (strongSelf.popoverLevelLowered) return; // 输入中，不关
        // 第二道复核：复用 mouseInsidePopoverNow（带 window fallback 与 6pt 容差）。
        // 之前直接取 contentViewController.view.window，在模态框弹出/降级时会变成 nil，
        // 导致把"鼠标其实在弹窗内"误判为窗外而收起——这是点按钮弹窗就没的根因。
        if ([strongSelf mouseInsidePopoverNow]) {
            strongSelf.mouseInsidePopover = YES; // 还在弹窗内，恢复状态
            FCDiagLog(@"移开关闭 timer 复核：鼠标仍在弹窗内，取消关闭");
            return;
        }
        FCDiagLog(@"移开关闭 timer 复核：鼠标确实在窗外，关闭");
        [strongSelf closePopoverByCode];
    }];
}

- (void)cancelLeaveClose {
    if (self.leaveCloseTimer) {
        [self.leaveCloseTimer invalidate];
        self.leaveCloseTimer = nil;
    }
}

// 统一的代码关闭入口：先清理监听与计时器，恢复层级，再关闭
- (void)closePopoverByCode {
    [self cancelLeaveClose];
    [self removeClickMonitors];
    self.mouseInsidePopover = NO;
    [self setPopoverLevel:NO];
    if (self.popover.isShown) {
        [self.popover close];
    }
}

- (void)setPopoverLevel:(BOOL)lowered {
    if (!self.popoverWindow) return;
    if (self.popoverLevelLowered == lowered) return;
    self.popoverLevelLowered = lowered;
    // 用 NSFloatingWindowLevel 而非 NSNormalWindowLevel：前者仍高于所有普通窗口
    // （弹窗不会被桌面/其它 App 窗口盖住），又低于输入法候选框，候选词照样能浮在上面。
    self.popoverWindow.level = lowered ? NSFloatingWindowLevel : (NSWindowLevel)self.popoverBaseLevel;
    FCDiagLog([NSString stringWithFormat:@"窗口层级切换: %@ (level=%ld)", lowered ? @"降级输入" : @"恢复置顶", (long)self.popoverWindow.level]);
}

- (void)webView:(WKWebView *)webView didFinishNavigation:(WKNavigation *)navigation {
    FCDiagLog(@"webView didFinishNavigation（页面加载完成）");
    // 已移除预热窗口：把弹窗 contentView 挪到临时窗口渲染，再挪回去，
    // 会造成首次打开时视图归属/显示状态不一致（要点好几次才弹出来）。
    // 现在 WebView 始终只属于弹窗自己的 contentViewController，状态干净可靠。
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
