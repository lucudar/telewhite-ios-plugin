#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <objc/message.h>

#ifndef TW_VERSION_STRING
#define TW_VERSION_STRING "dev"
#endif

static NSString *const kTWRead = @"tw_ghost_read";
static NSString *const kTWOnline = @"tw_ghost_online";
static NSString *const kTWTyping = @"tw_ghost_typing";
static NSString *const kTWStories = @"tw_ghost_stories";
static NSString *const kTWMedia = @"tw_ghost_media";
static NSString *const kTWHello = @"tw_hello_shown";

static IMP gTWOrigAddRequest = NULL;
static volatile int gTWHidden = 0;
static BOOL gTWHooked = NO;

@protocol TWRequestShape <NSObject>
@property (nonatomic, strong, readonly) NSData *payload;
@property (nonatomic, strong, readonly) id (^responseParser)(NSData *);
@property (nonatomic, copy) void (^completed)(id result, id info, id error);
@end

static BOOL TWOn(NSString *key) {
    return [[NSUserDefaults standardUserDefaults] boolForKey:key];
}

static uint32_t TWU32(NSData *data, NSUInteger offset) {
    uint32_t value = 0;
    if (data.length >= offset + 4) {
        [data getBytes:&value range:NSMakeRange(offset, 4)];
    }
    return value;
}

static NSData *TWInts(const uint32_t *values, NSUInteger count) {
    return [NSData dataWithBytes:values length:count * sizeof(uint32_t)];
}

static dispatch_queue_t TWQueue(void) {
    static dispatch_queue_t queue;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        queue = dispatch_queue_create("telewhite.plugin", DISPATCH_QUEUE_SERIAL);
    });
    return queue;
}

// Ответ, который получит приложение вместо похода на сервер. nil: запрос уходит как обычно.
static NSData *TWFakeResponse(NSData *payload) {
    if (payload.length < 4) {
        return nil;
    }
    static const uint32_t kAffected[3] = {0x84d19185, 0, 0}; // messages.affectedMessages pts:0 pts_count:0
    static const uint32_t kTrue[1] = {0x997275b5};           // boolTrue
    static const uint32_t kEmptyVector[2] = {0x1cb5c415, 0}; // Vector<int>, пусто

    switch (TWU32(payload, 0)) {
        case 0x0e306d3a: // messages.readHistory
            return TWOn(kTWRead) ? TWInts(kAffected, 3) : nil;
        case 0xcc104937: // channels.readHistory
        case 0xf731a9f4: // messages.readDiscussion
        case 0x7f4b690a: // messages.readEncryptedHistory
            return TWOn(kTWRead) ? TWInts(kTrue, 1) : nil;
        case 0x36a73f77: // messages.readMessageContents
            return TWOn(kTWMedia) ? TWInts(kAffected, 3) : nil;
        case 0xeab5dc38: // channels.readMessageContents
            return TWOn(kTWMedia) ? TWInts(kTrue, 1) : nil;
        case 0x6628562c: // account.updateStatus offline:Bool
            // Скрываем только выход в сеть (offline = boolFalse); «не в сети» пропускаем.
            if (TWOn(kTWOnline) && TWU32(payload, 4) == 0xbc799737) {
                return TWInts(kTrue, 1);
            }
            return nil;
        case 0x58943ee2: // messages.setTyping
        case 0x791451ed: // messages.setEncryptedTyping
            return TWOn(kTWTyping) ? TWInts(kTrue, 1) : nil;
        case 0xa556dac8: // stories.readStories
            return TWOn(kTWStories) ? TWInts(kEmptyVector, 2) : nil;
        case 0xb2028afb: // stories.incrementStoryViews
            return TWOn(kTWStories) ? TWInts(kTrue, 1) : nil;
        default:
            return nil;
    }
}

static id TWResponseInfo(void) {
    Class cls = NSClassFromString(@"MTRequestResponseInfo");
    SEL sel = NSSelectorFromString(@"initWithNetworkType:timestamp:duration:");
    if (cls == Nil || ![cls instancesRespondToSelector:sel]) {
        return nil;
    }
    void *raw = ((void *(*)(Class, SEL))objc_msgSend)(cls, sel_registerName("alloc"));
    if (raw == NULL) {
        return nil;
    }
    double now = [[NSDate date] timeIntervalSince1970];
    raw = ((void *(*)(void *, SEL, int32_t, double, double))objc_msgSend)(raw, sel, 0, now, 0.0);
    return (__bridge_transfer id)raw;
}

static void TWAddRequest(id self, SEL _cmd, id request) {
    @try {
        if ([request respondsToSelector:@selector(payload)] &&
            [request respondsToSelector:@selector(responseParser)] &&
            [request respondsToSelector:@selector(completed)]) {
            id<TWRequestShape> shaped = (id<TWRequestShape>)request;
            NSData *payload = shaped.payload;
            NSData *fake = [payload isKindOfClass:[NSData class]] ? TWFakeResponse(payload) : nil;
            if (fake != nil) {
                id (^parser)(NSData *) = shaped.responseParser;
                void (^completed)(id, id, id) = shaped.completed;
                id result = parser != nil ? parser(fake) : nil;
                if (result != nil && completed != nil) {
                    __sync_fetch_and_add(&gTWHidden, 1);
                    dispatch_async(TWQueue(), ^{
                        completed(result, TWResponseInfo(), nil);
                    });
                    return;
                }
            }
        }
    } @catch (NSException *exception) {
        NSLog(@"[Telewhite] addRequest hook failed: %@", exception);
    }
    if (gTWOrigAddRequest != NULL) {
        ((void (*)(id, SEL, id))gTWOrigAddRequest)(self, _cmd, request);
    }
}

static void TWInstallHook(void) {
    if (gTWHooked) {
        return;
    }
    Class cls = objc_getClass("MTRequestMessageService");
    if (cls == Nil) {
        return;
    }
    Method method = class_getInstanceMethod(cls, NSSelectorFromString(@"addRequest:"));
    if (method == NULL) {
        return;
    }
    gTWOrigAddRequest = method_getImplementation(method);
    method_setImplementation(method, (IMP)TWAddRequest);
    gTWHooked = YES;
}

#pragma mark - Меню

static NSArray<NSDictionary *> *TWRows(void) {
    return @[
        @{@"key": kTWRead, @"title": @"Не отправлять прочтение", @"hint": @"Собеседник не видит, что сообщения прочитаны. Чаты могут снова стать непрочитанными."},
        @{@"key": kTWOnline, @"title": @"Не показывать «в сети»", @"hint": @"После отправки сообщения сервер всё равно ненадолго покажет тебя в сети."},
        @{@"key": kTWTyping, @"title": @"Не показывать «печатает»", @"hint": @"Также запись голосового, отправка фото и прочие статусы."},
        @{@"key": kTWStories, @"title": @"Не отмечать просмотр историй", @"hint": @"Автор не увидит тебя в списке просмотревших."},
        @{@"key": kTWMedia, @"title": @"Не отмечать голосовые прослушанными", @"hint": @"Голосовые и кружки остаются с точкой у отправителя."},
    ];
}

@interface TWMenuController : UITableViewController
@end

@implementation TWMenuController {
    NSArray<NSDictionary *> *_rows;
}

- (instancetype)init {
    self = [super initWithStyle:UITableViewStyleInsetGrouped];
    if (self != nil) {
        _rows = TWRows();
        self.title = @"Telewhite";
    }
    return self;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.tableView.rowHeight = UITableViewAutomaticDimension;
    self.tableView.estimatedRowHeight = 64.0;
    self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemDone target:self action:@selector(twClose)];
}

- (void)twClose {
    [self dismissViewControllerAnimated:YES completion:nil];
}

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView {
    return 1;
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    return (NSInteger)_rows.count;
}

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    return @"Невидимка";
}

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section {
    NSString *state = gTWHooked ? @"плагин подключён" : @"плагин НЕ подключился к сети Telegram";
    return [NSString stringWithFormat:@"Telewhite %s, %@. Скрыто запросов с запуска: %d.", TW_VERSION_STRING, state, gTWHidden];
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:nil];
    NSDictionary *row = _rows[(NSUInteger)indexPath.row];
    cell.selectionStyle = UITableViewCellSelectionStyleNone;
    cell.textLabel.text = row[@"title"];
    cell.textLabel.numberOfLines = 0;
    cell.detailTextLabel.text = row[@"hint"];
    cell.detailTextLabel.numberOfLines = 0;
    cell.detailTextLabel.textColor = [UIColor secondaryLabelColor];
    UISwitch *toggle = [[UISwitch alloc] init];
    toggle.on = TWOn(row[@"key"]);
    toggle.tag = indexPath.row;
    [toggle addTarget:self action:@selector(twToggled:) forControlEvents:UIControlEventValueChanged];
    cell.accessoryView = toggle;
    return cell;
}

- (void)twToggled:(UISwitch *)toggle {
    if (toggle.tag < 0 || (NSUInteger)toggle.tag >= _rows.count) {
        return;
    }
    NSDictionary *row = _rows[(NSUInteger)toggle.tag];
    [[NSUserDefaults standardUserDefaults] setBool:toggle.on forKey:row[@"key"]];
}

@end

#pragma mark - Вход в меню

static UIViewController *TWTopController(UIWindow *window) {
    UIViewController *controller = window.rootViewController;
    while (controller.presentedViewController != nil) {
        controller = controller.presentedViewController;
    }
    return controller;
}

static NSArray<UIWindow *> *TWWindows(void) {
    NSMutableArray<UIWindow *> *result = [NSMutableArray array];
    for (UIScene *scene in [UIApplication sharedApplication].connectedScenes) {
        if ([scene isKindOfClass:[UIWindowScene class]]) {
            [result addObjectsFromArray:((UIWindowScene *)scene).windows];
        }
    }
    return result;
}

@interface TWGestureTarget : NSObject <UIGestureRecognizerDelegate>
+ (instancetype)shared;
@end

@implementation TWGestureTarget

+ (instancetype)shared {
    static TWGestureTarget *target;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        target = [[TWGestureTarget alloc] init];
    });
    return target;
}

- (void)twLongPress:(UILongPressGestureRecognizer *)recognizer {
    if (recognizer.state != UIGestureRecognizerStateBegan) {
        return;
    }
    UIWindow *window = [recognizer.view isKindOfClass:[UIWindow class]] ? (UIWindow *)recognizer.view : recognizer.view.window;
    UIViewController *top = TWTopController(window);
    if (top == nil) {
        return;
    }
    if ([top isKindOfClass:[UINavigationController class]] &&
        [((UINavigationController *)top).viewControllers.firstObject isKindOfClass:[TWMenuController class]]) {
        return;
    }
    UINavigationController *navigation = [[UINavigationController alloc] initWithRootViewController:[[TWMenuController alloc] init]];
    [top presentViewController:navigation animated:YES completion:nil];
}

- (BOOL)gestureRecognizer:(UIGestureRecognizer *)gestureRecognizer shouldRecognizeSimultaneouslyWithGestureRecognizer:(UIGestureRecognizer *)otherGestureRecognizer {
    return YES;
}

@end

static char kTWGestureKey;

static void TWAttachGestures(void) {
    for (UIWindow *window in TWWindows()) {
        if (objc_getAssociatedObject(window, &kTWGestureKey) != nil) {
            continue;
        }
        UILongPressGestureRecognizer *recognizer = [[UILongPressGestureRecognizer alloc] initWithTarget:[TWGestureTarget shared] action:@selector(twLongPress:)];
        recognizer.numberOfTouchesRequired = 3;
        recognizer.minimumPressDuration = 0.6;
        recognizer.cancelsTouchesInView = NO;
        recognizer.delegate = [TWGestureTarget shared];
        [window addGestureRecognizer:recognizer];
        objc_setAssociatedObject(window, &kTWGestureKey, recognizer, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
}

static void TWShowHelloOnce(void) {
    NSString *marker = [NSString stringWithFormat:@"%s", TW_VERSION_STRING];
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    if ([[defaults stringForKey:kTWHello] isEqualToString:marker]) {
        return;
    }
    UIWindow *window = nil;
    for (UIWindow *candidate in TWWindows()) {
        if (candidate.isKeyWindow) {
            window = candidate;
            break;
        }
    }
    UIViewController *top = TWTopController(window);
    if (top == nil) {
        return;
    }
    [defaults setObject:marker forKey:kTWHello];
    NSString *text = gTWHooked
        ? @"Плагин подключён. Меню: долгое нажатие тремя пальцами."
        : @"Плагин загрузился, но не нашёл сетевой слой Telegram. Невидимка работать не будет.";
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:[NSString stringWithFormat:@"Telewhite %s", TW_VERSION_STRING] message:text preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"Ок" style:UIAlertActionStyleDefault handler:nil]];
    [top presentViewController:alert animated:YES completion:nil];
}

__attribute__((constructor)) static void TWInit(void) {
    @autoreleasepool {
        // Только само приложение: в расширениях (уведомления, виджеты) плагину делать нечего.
        if (![[NSBundle mainBundle].bundlePath hasSuffix:@".app"]) {
            return;
        }
        TWInstallHook();
        [[NSNotificationCenter defaultCenter] addObserverForName:UIApplicationDidBecomeActiveNotification object:nil queue:[NSOperationQueue mainQueue] usingBlock:^(NSNotification *note) {
            TWInstallHook();
            TWAttachGestures();
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                TWAttachGestures();
                TWShowHelloOnce();
            });
        }];
    }
}
