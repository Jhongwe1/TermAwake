/*
 * tamenu — TermAwake 的選單列圖示（安裝後是 ~/Applications/TermAwake.app）
 * https://github.com/Jhongwe1/TermAwake
 *
 * 只負責「顯示」和「轉達」，不需要任何權限，也不會自己改睡眠設定：
 *   ・讀：監視程式寫的狀態檔（state）、暫停檔（paused）、標記檔（engaged）、監視程式的鎖（watcher.lock）
 *   ・按開關 → termawake pause／resume；按「結束 TermAwake」→ termawake stop
 * 只有監視程式會改睡眠設定。這個圖示當掉或被結束，防睡眠和所有安全網照常運作。
 *
 * 完全靠事件，平常不佔 CPU：
 *   ・kqueue 監看狀態資料夾：監視程式每次更新狀態（寫暫存檔再改名）都會觸發
 *   ・監視程式的程序結束通知：被 kill -9 也立刻知道
 *   ・打開選單的那一刻再讀一次（「已經醒著多久」只在這時候算）
 * 不輪詢，也沒有週期性的計時器。唯一的計時器是啟動後 10 秒再檢查一次（kStartGrace），只跑一次。
 *
 * ── 圖示 ──────────────────────────────────────────────────────────────────────
 *   實心 >_      現在合上蓋子不會睡（防睡眠中）
 *   空心 >_      Mac 會正常睡（Terminal 沒開，或安全網讓它恢復睡眠）
 *   空心加斜線   暫停中（開關被關掉）
 *   三角形 !     出問題了（監視程式沒在跑、改不了設定、感測小幫手失效）
 *
 * ── 用法 ──────────────────────────────────────────────────────────────────────
 *   TermAwake --agent   由 launchd 啟動，顯示選單列圖示（登入時自動啟動）
 *   TermAwake           從 Finder／Spotlight 打開 → 執行 termawake start（請 launchd 啟動 TermAwake）就結束
 *   TermAwake --dump    印出現在的圖示和選單內容就結束（自動測試用，不會顯示任何東西）
 *
 * 編譯（install.sh 會自動做）：
 *   xcrun cc -O2 -Wall -Wextra -fobjc-arc -framework AppKit -o TermAwake src/tamenu.m
 */
#import <AppKit/AppKit.h>
#include <errno.h>
#include <fcntl.h>
#include <spawn.h>
#include <stdio.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/sysctl.h>
#include <sys/wait.h>
#include <unistd.h>

extern char **environ;

static NSString *gDir;   // ~/Library/Application Support/TermAwake
static NSString *gLog;   // ~/Library/Logs/TermAwake/termawake.log
static NSString *gCLI;   // gDir/termawake（指令本體）
static BOOL gTrace;      // TERMAWAKE_MENU_TRACE=1：每次更新都印時間（量測反應時間用）
static const double kStartGrace = 10;   // 剛啟動的 10 秒內，監視程式還沒起來不算「出問題」（登入時兩個一起啟動）

// ─── 讀狀態 ───────────────────────────────────────────────────────────────────

@interface TAState : NSObject
@property BOOL alive;                                        // 監視程式在執行（有人拿著 watcher.lock）
@property pid_t pid;
@property (copy) NSString *word;                             // 判斷結果（state 第一行）；還沒有是 nil
@property (copy) NSDictionary<NSString *, NSString *> *s;    // 感測資料（第二行）
@property (copy) NSDictionary<NSString *, NSString *> *cfg;  // 相關設定（第三行；設定檔只由監視程式解析）
@property BOOL paused;                                       // 這一次開機的暫停檔存在
@property time_t since;                                      // 標記檔的修改時間 = 開始防睡眠的時間；沒有是 0
@property BOOL early;                                        // 圖示剛啟動（kStartGrace 內）
@end
@implementation TAState
@end

static NSDictionary<NSString *, NSString *> *parse_kv(NSString *line) {
    NSMutableDictionary *d = [NSMutableDictionary dictionary];
    for (NSString *kv in [line componentsSeparatedByString:@" "]) {
        NSRange r = [kv rangeOfString:@"="];
        if (r.location != NSNotFound && r.location > 0) d[[kv substringToIndex:r.location]] = [kv substringFromIndex:r.location + 1];
    }
    return d;
}

static NSString *read_file(NSString *name) {
    return [NSString stringWithContentsOfFile:[gDir stringByAppendingPathComponent:name] encoding:NSUTF8StringEncoding error:NULL];
}

// 監視程式拿著 watcher.lock 的寫入鎖（zsh 的 zsystem flock 用的是 fcntl 鎖）。
// 用 F_GETLK「問」是誰拿著，自己不去拿：不會和正在啟動的監視程式搶鎖，還順便知道它的 PID。
static pid_t watcher_pid(void) {
    int fd = open([gDir stringByAppendingPathComponent:@"watcher.lock"].fileSystemRepresentation, O_RDONLY | O_CLOEXEC);
    if (fd < 0) return 0;
    struct flock fl = {.l_type = F_WRLCK, .l_whence = SEEK_SET};
    int rc = fcntl(fd, F_GETLK, &fl);
    close(fd);
    return (rc == 0 && fl.l_type != F_UNLCK) ? fl.l_pid : 0;
}

// 這一次開機的識別碼（和監視程式一樣用 kern.boottime 的秒數）
static long boot_sec(void) {
    struct timeval tv;
    size_t len = sizeof tv;
    return sysctlbyname("kern.boottime", &tv, &len, NULL, 0) == 0 ? (long)tv.tv_sec : -1;
}

static TAState *read_state(void) {
    TAState *st = [TAState new];
    st.pid = watcher_pid();
    st.alive = st.pid > 0;
    st.s = @{};
    st.cfg = @{};
    if (st.alive) {   // 監視程式不在時，狀態檔可能是被 kill -9 留下的舊資料 → 不採用
        NSArray<NSString *> *l = [read_file(@"state") componentsSeparatedByString:@"\n"];
        if (l.count > 0 && l[0].length) st.word = l[0];
        if (l.count > 1) st.s = parse_kv(l[1]);
        if (l.count > 2) st.cfg = parse_kv(l[2]);
    }
    NSString *p = [read_file(@"paused") stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    st.paused = [p isEqualToString:[NSString stringWithFormat:@"boot=%ld", boot_sec()]];
    struct stat sb;
    if (stat([gDir stringByAppendingPathComponent:@"engaged"].fileSystemRepresentation, &sb) == 0) st.since = sb.st_mtimespec.tv_sec;
    return st;
}

// ─── 狀態 → 圖示、文字（這一段是純函式，--dump 和自動測試直接用）─────────────

typedef NS_ENUM(NSInteger, Icon) { IconNormal, IconAwake, IconPaused, IconAlert };
static const char *kIconNames[] = {"normal", "awake", "paused", "alert"};
static NSString *const kIconTips[] = {@"TermAwake：Mac 會正常睡眠", @"TermAwake：防睡眠中", @"TermAwake：暫停中",
                                      @"TermAwake：需要注意"};

static BOOL is(NSString *w, NSArray<NSString *> *list) { return w && [list containsObject:w]; }
static BOOL sd_on(TAState *st) { return [st.s[@"sd"] isEqualToString:@"1"]; }

static Icon icon_for(TAState *st) {
    if (!st.alive) return st.early ? IconNormal : IconAlert;
    if (is(st.word, @[@"sensor-error", @"error-engage", @"error-release"])) return IconAlert;
    // 圖示回答的是「現在合上蓋子會不會睡」：看核心真正的 SleepDisabled，不只看 TermAwake 自己
    if (sd_on(st) || is(st.word, @[@"engaged", @"foreign"])) return IconAwake;
    if (st.paused || [st.word isEqualToString:@"paused"]) return IconPaused;
    return IconNormal;
}

static NSString *apps_text(TAState *st) {
    NSString *a = st.cfg[@"apps"];
    return a.length ? [a stringByReplacingOccurrencesOfString:@"," withString:@"、"] : @"Terminal";
}

static NSString *duration_text(time_t since) {
    long secs = (long)(time(NULL) - since);
    if (since <= 0 || secs < 60) return @"剛剛開始";
    if (secs < 3600) return [NSString stringWithFormat:@"已 %ld 分鐘", secs / 60];
    return [NSString stringWithFormat:@"已 %ld 小時 %ld 分", secs / 3600, secs / 60 % 60];
}

// 選單最上面的一行說明。bin/termawake 的每一種狀態（state_headline）這裡都要有，自動測試會比對。
static NSString *status_text(TAState *st) {
    NSString *w = st.word, *apps = apps_text(st);
    if (!st.alive) return st.early ? @"等待監視程式啟動…" : @"監視程式沒有在執行：TermAwake 目前沒有作用";
    if (!w || [w isEqualToString:@"starting"]) return @"監視程式剛啟動，正在讀取狀態…";
    if ([w isEqualToString:@"engaged"])
        return [NSString stringWithFormat:@"防睡眠中：合上蓋子也會繼續跑（%@）", duration_text(st.since)];
    if ([w isEqualToString:@"foreign"]) return @"SleepDisabled 原本就是 1（不是 TermAwake 設的）：Mac 不會睡";
    NSDictionary<NSString *, NSString *> *problems = @{
        @"sensor-error" : @"感測小幫手失效：已恢復正常睡眠（請做健康檢查）",
        @"error-engage" : @"無法防止睡眠（免密碼規則可能壞了）：請做健康檢查",
        @"error-release" : @"無法恢復睡眠設定，Mac 目前不會睡！請做健康檢查",
    };
    if (problems[w]) return problems[w];
    if (sd_on(st)) return @"SleepDisabled = 1（不是 TermAwake 設的）：Mac 不會睡";
    NSDictionary<NSString *, NSString *> *normal = @{
        @"app-not-running" : [NSString stringWithFormat:@"%@ 沒開：Mac 正常睡眠（打開就會自動防睡眠）", apps],
        @"no-work" : @"沒有程式在工作：Mac 正常睡眠（開始工作就會自動防睡眠）",
        @"paused" : [NSString stringWithFormat:@"暫停中：Mac 正常睡眠（%@ 結束後自動恢復）", apps],
        @"low-battery" : [NSString stringWithFormat:@"電量低於 %@%%：已恢復正常睡眠（接上電源後自動恢復）", st.cfg[@"battmin"] ?: @"20"],
        @"thermal" : @"過熱保護：已恢復正常睡眠（降溫後自動恢復）",
        @"low-power" : @"低耗電模式：已恢復正常睡眠（接上電源或關掉後自動恢復）",
        @"idle" : [NSString stringWithFormat:@"合蓋閒置 %@ 分鐘：已讓 Mac 睡（打開蓋子後自動恢復）", st.cfg[@"idle"] ?: @"?"],
    };
    return normal[w] ?: [NSString stringWithFormat:@"狀態：%@", w];
}

// 開關：開著 = 沒有暫停。Terminal 沒開時暫停沒有意義（監視程式會立刻解除），所以變灰
static BOOL switch_on(TAState *st) { return !(st.paused || [st.word isEqualToString:@"paused"]); }
static BOOL switch_enabled(TAState *st) {
    return st.alive && st.word && !is(st.word, @[@"app-not-running", @"no-work", @"starting"]);
}

// 狀態明細，每一列是「名稱、內容」
static NSArray<NSArray<NSString *> *> *rows(TAState *st) {
    if (!st.alive || !st.word) return @[];
    NSDictionary<NSString *, NSString *> *s = st.s;
    NSMutableArray *r = [NSMutableArray array];
    NSString *app = s[@"app"], *pct = s[@"pct"], *th = s[@"therm"], *lid = s[@"lid"];
    if ([st.cfg[@"mode"] isEqualToString:@"work"]) {
        NSString *wk = s[@"work"];
        [r addObject:@[ @"工作", [wk isEqualToString:@"-1"] ? @"判斷不出來（當成在工作）"
                                                          : [NSString stringWithFormat:@"%@ 個保持清醒的請求", wk ?: @"?"] ]];
    } else if (app) {
        BOOL off = [app isEqualToString:@"-"];
        [r addObject:@[ off ? apps_text(st) : app, off ? @"沒開" : @"開著" ]];
    }
    if (pct) {
        NSString *v = [pct isEqualToString:@"-1"] ? @"接電源"
                      : [s[@"batt"] isEqualToString:@"1"]
                          ? [NSString stringWithFormat:@"電池 %@%%・使用電池（低於 %@%% 自動恢復睡眠）", pct, st.cfg[@"battmin"] ?: @"20"]
                          : [NSString stringWithFormat:@"電池 %@%%・接著電源", pct];
        if ([s[@"lpm"] isEqualToString:@"1"]) v = [v stringByAppendingString:@"・低耗電模式"];
        [r addObject:@[ @"電源", v ]];
    }
    if (th) {
        NSArray<NSString *> *names = @[ @"正常", @"中度", @"重度", @"嚴重", @"緊急" ];
        int lv = th.intValue;
        [r addObject:@[ @"溫度", (lv >= 0 && lv <= 4 && ![th isEqualToString:@"-1"]) ? names[lv] : @"讀不到" ]];
    }
    if ([lid isEqualToString:@"0"] || [lid isEqualToString:@"1"]) {
        NSString *v = [lid isEqualToString:@"1"] ? @"合上" : @"打開";
        if (s[@"ext"].intValue > 0) v = [v stringByAppendingFormat:@"・外接螢幕 %@ 台", s[@"ext"]];
        [r addObject:@[ @"蓋子", v ]];
    }
    return r;
}

static void dump(TAState *st) {
    printf("icon=%s\n", kIconNames[icon_for(st)]);
    printf("switch=%s enabled=%d\n", switch_on(st) ? "on" : "off", switch_enabled(st) ? 1 : 0);
    printf("status=%s\n", status_text(st).UTF8String);
    for (NSArray<NSString *> *r in rows(st)) printf("row=%s|%s\n", r[0].UTF8String, r[1].UTF8String);
}

// ─── 執行 termawake 指令（posix_spawn，不經過 shell 字串）────────────────────

// 子程序放進自己的 process group：launchd 結束圖示時（termawake stop 的最後一步）不會連帶砍掉它
static pid_t spawn_cli(NSArray<NSString *> *args, int outfd) {
    NSMutableArray<NSString *> *all = [NSMutableArray arrayWithObjects:@"/bin/zsh", @"-f", gCLI, nil];
    [all addObjectsFromArray:args];
    char **argv = calloc(all.count + 1, sizeof(char *));
    if (!argv) return -1;
    for (NSUInteger i = 0; i < all.count; i++) argv[i] = (char *)all[i].UTF8String;
    posix_spawn_file_actions_t fa;
    posix_spawnattr_t attr;
    posix_spawn_file_actions_init(&fa);
    posix_spawn_file_actions_addopen(&fa, 0, "/dev/null", O_RDONLY, 0);
    posix_spawn_file_actions_adddup2(&fa, outfd, 1);
    posix_spawn_file_actions_adddup2(&fa, outfd, 2);
    posix_spawnattr_init(&attr);
    posix_spawnattr_setflags(&attr, POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT);
    posix_spawnattr_setpgroup(&attr, 0);
    pid_t pid = -1;
    if (posix_spawn(&pid, "/bin/zsh", &fa, &attr, argv, environ) != 0) pid = -1;
    posix_spawn_file_actions_destroy(&fa);
    posix_spawnattr_destroy(&attr);
    free(argv);
    return pid;
}

static int wait_exit(pid_t pid) {
    int st = 0;
    while (waitpid(pid, &st, 0) < 0) {
        if (errno != EINTR) return -1;
    }
    return WIFEXITED(st) ? WEXITSTATUS(st) : 128 + WTERMSIG(st);
}

// 在背景執行，結束後在主執行緒回報結束碼和輸出
static void run_cli(NSArray<NSString *> *args, void (^done)(int code, NSString *out)) {
    int fds[2];
    if (pipe(fds) != 0) { done(-1, @"無法建立 pipe"); return; }
    pid_t pid = spawn_cli(args, fds[1]);
    close(fds[1]);
    if (pid < 0) { close(fds[0]); done(-1, [NSString stringWithFormat:@"無法執行 %@", gCLI]); return; }
    int rfd = fds[0];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSMutableData *d = [NSMutableData data];
        char buf[4096];
        ssize_t n;
        while ((n = read(rfd, buf, sizeof buf)) != 0) {
            if (n > 0) [d appendBytes:buf length:(NSUInteger)n];
            else if (errno != EINTR) break;
        }
        close(rfd);
        int code = wait_exit(pid);
        NSString *out = [[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding] ?: @"";
        dispatch_async(dispatch_get_main_queue(), ^{ done(code, out); });
    });
}

// ─── 圖示（自己畫的向量圖：比 SF Symbols 省約 1 MB 記憶體，實測）────────────

static void knock_out(NSBezierPath *p) {   // 用透明「挖掉」：實心圖示裡的 >_、斜線周圍的空隙
    NSGraphicsContext *g = NSGraphicsContext.currentContext;
    g.compositingOperation = NSCompositingOperationDestinationOut;
    [p stroke];
    g.compositingOperation = NSCompositingOperationSourceOver;
}

static NSImage *make_icon(Icon kind) {
    NSImage *img = [NSImage imageWithSize:NSMakeSize(20, 16) flipped:NO drawingHandler:^BOOL(NSRect rect) {
        (void)rect;
        [NSColor.blackColor set];
        if (kind == IconAlert) {
            NSBezierPath *t = [NSBezierPath bezierPath];
            [t moveToPoint:NSMakePoint(10, 14.8)];
            [t lineToPoint:NSMakePoint(18.4, 1.2)];
            [t lineToPoint:NSMakePoint(1.6, 1.2)];
            [t closePath];
            t.lineWidth = 1.5;
            t.lineJoinStyle = NSLineJoinStyleRound;
            [t stroke];
            NSBezierPath *bar = [NSBezierPath bezierPath];
            bar.lineWidth = 1.6;
            bar.lineCapStyle = NSLineCapStyleRound;
            [bar moveToPoint:NSMakePoint(10, 10.2)];
            [bar lineToPoint:NSMakePoint(10, 6.6)];
            [bar stroke];
            [[NSBezierPath bezierPathWithOvalInRect:NSMakeRect(9.1, 3.3, 1.8, 1.8)] fill];
            return YES;
        }
        NSBezierPath *frame = [NSBezierPath bezierPathWithRoundedRect:NSMakeRect(1.75, 1.75, 16.5, 12.5) xRadius:3 yRadius:3];
        NSBezierPath *glyph = [NSBezierPath bezierPath];   // >_
        glyph.lineWidth = 1.5;
        glyph.lineCapStyle = NSLineCapStyleRound;
        glyph.lineJoinStyle = NSLineJoinStyleRound;
        [glyph moveToPoint:NSMakePoint(5.3, 10.6)];
        [glyph lineToPoint:NSMakePoint(8.1, 8)];
        [glyph lineToPoint:NSMakePoint(5.3, 5.4)];
        [glyph moveToPoint:NSMakePoint(9.8, 5.2)];
        [glyph lineToPoint:NSMakePoint(14.3, 5.2)];
        if (kind == IconAwake) {
            [frame fill];
            knock_out(glyph);
        } else {
            frame.lineWidth = 1.5;
            [frame stroke];
            [glyph stroke];
        }
        if (kind == IconPaused) {
            NSBezierPath *slash = [NSBezierPath bezierPath];
            slash.lineCapStyle = NSLineCapStyleRound;
            [slash moveToPoint:NSMakePoint(2.2, 15.2)];
            [slash lineToPoint:NSMakePoint(17.8, 0.8)];
            slash.lineWidth = 4;
            knock_out(slash);
            slash.lineWidth = 1.5;
            [slash stroke];
        }
        return YES;
    }];
    img.template = YES;   // 由系統依照選單列的深淺色自動上色
    img.accessibilityDescription = kIconTips[kind];
    return img;
}

// ─── 選單列 App ───────────────────────────────────────────────────────────────

@interface TAMenu : NSObject <NSApplicationDelegate, NSMenuDelegate>
@end

@implementation TAMenu {
    NSStatusItem *_item;
    NSMenu *_menu;
    NSView *_head;
    NSTextField *_status;
    NSSwitch *_switch;
    NSMutableArray<NSMenuItem *> *_rowItems;
    NSImage *_icons[4];
    Icon _shown;
    TAState *_st;
    BOOL _open, _busy, _busyOn, _reloadPending;
    double _startedAt;
    dispatch_source_t _dirSrc, _pidSrc;
    pid_t _watchedPid;
}

- (void)applicationDidFinishLaunching:(NSNotification *)note {
    (void)note;
    _startedAt = NSDate.timeIntervalSinceReferenceDate;
    for (int k = 0; k < 4; k++) _icons[k] = make_icon((Icon)k);
    _shown = (Icon)-1;
    _item = [NSStatusBar.systemStatusBar statusItemWithLength:NSSquareStatusItemLength];
    _item.autosaveName = @"TermAwake";   // 記住你用 ⌘ 拖曳排好的位置
    // 選單的內容等第一次點開才建立（menuNeedsUpdate）：開關（NSSwitch）一建立，macOS 就會載入 SwiftUI，
    // 實測多 2～3 MB。從來沒點開過的話，這些記憶體就省下來了
    _menu = [NSMenu new];
    _menu.delegate = self;
    _menu.autoenablesItems = NO;
    _item.menu = _menu;                  // 左鍵、右鍵都打開同一個選單
    [self watchDir];
    [self reload];
    // 啟動後的寬限期結束時再看一次（登入時監視程式可能比圖示晚一點啟動）
    __weak TAMenu *ws = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(kStartGrace * NSEC_PER_SEC)), dispatch_get_main_queue(),
                   ^{ [ws reload]; });
}

// 從 Finder／Spotlight 再打開一次（TermAwake 已經在跑）→ 打開選單，讓你看到它在哪裡
- (BOOL)applicationShouldHandleReopen:(NSApplication *)app hasVisibleWindows:(BOOL)visible {
    (void)app;
    (void)visible;
    [_item.button performClick:nil];
    return NO;
}

- (NSMenuItem *)addItem:(NSString *)title action:(SEL)action key:(NSString *)key {
    NSMenuItem *it = [[NSMenuItem alloc] initWithTitle:title action:action keyEquivalent:key];
    it.target = self;
    [_menu addItem:it];
    return it;
}

- (void)buildMenu {
    // 最上面：TermAwake ＋ 開關，下面一行是目前狀態
    _head = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, 320, 48)];
    _head.autoresizingMask = NSViewWidthSizable;
    NSTextField *title = [NSTextField labelWithString:@"TermAwake"];
    title.font = [NSFont boldSystemFontOfSize:NSFont.systemFontSize];
    title.frame = NSMakeRect(14, 25, 200, 17);
    _status = [NSTextField labelWithString:@""];
    _status.font = [NSFont systemFontOfSize:NSFont.smallSystemFontSize];
    _status.textColor = NSColor.secondaryLabelColor;
    _status.lineBreakMode = NSLineBreakByTruncatingTail;
    _status.frame = NSMakeRect(14, 7, 292, 15);
    _status.autoresizingMask = NSViewWidthSizable;
    _switch = [NSSwitch new];
    _switch.controlSize = NSControlSizeSmall;
    [_switch sizeToFit];
    NSSize sw = _switch.frame.size;
    _switch.frame = NSMakeRect(320 - 14 - sw.width, 22 + (20 - sw.height) / 2, sw.width, sw.height);
    _switch.autoresizingMask = NSViewMinXMargin;
    _switch.target = self;
    _switch.action = @selector(toggle:);
    _switch.accessibilityLabel = @"防睡眠開關（關掉 = 暫停）";
    [_head addSubview:title];
    [_head addSubview:_status];
    [_head addSubview:_switch];
    NSMenuItem *head = [NSMenuItem new];
    head.view = _head;
    [_menu addItem:head];
    [_menu addItem:NSMenuItem.separatorItem];

    // 狀態明細（最多 4 列；用不到的藏起來）
    _rowItems = [NSMutableArray array];
    for (int i = 0; i < 4; i++) {
        NSMenuItem *it = [NSMenuItem new];
        it.enabled = NO;
        [_rowItems addObject:it];
        [_menu addItem:it];
    }
    [_menu addItem:NSMenuItem.separatorItem];
    [self addItem:@"查看紀錄…" action:@selector(openLog:) key:@""];
    [self addItem:@"健康檢查…" action:@selector(doctor:) key:@""];
    [self addItem:@"打開設定檔…" action:@selector(openConfig:) key:@""];
    [_menu addItem:NSMenuItem.separatorItem];
    [self addItem:@"結束 TermAwake" action:@selector(quit:) key:@"q"];
}

// ── 事件 ──

- (void)watchDir {
    int fd = open(gDir.fileSystemRepresentation, O_EVTONLY | O_CLOEXEC);
    if (fd < 0) return;   // 還沒安裝好：圖示會顯示「需要注意」
    dispatch_source_t src = dispatch_source_create(DISPATCH_SOURCE_TYPE_VNODE, (uintptr_t)fd,
                                                   DISPATCH_VNODE_WRITE | DISPATCH_VNODE_DELETE |
                                                       DISPATCH_VNODE_RENAME | DISPATCH_VNODE_REVOKE,
                                                   dispatch_get_main_queue());
    if (!src) { close(fd); return; }
    __weak TAMenu *ws = self;
    dispatch_source_set_cancel_handler(src, ^{ close(fd); });
    dispatch_source_set_event_handler(src, ^{
        if (dispatch_source_get_data(src) & (DISPATCH_VNODE_DELETE | DISPATCH_VNODE_RENAME | DISPATCH_VNODE_REVOKE)) {
            [NSApp terminate:nil];   // 資料夾被刪掉 = TermAwake 被移除了
            return;
        }
        [ws scheduleReload];
    });
    _dirSrc = src;
    dispatch_resume(src);
}

// 監視程式結束（包括 kill -9，那時候不會有任何檔案變動）→ 立刻更新
- (void)watchPid:(pid_t)pid {
    if (pid == _watchedPid) return;
    if (_pidSrc) { dispatch_source_cancel(_pidSrc); _pidSrc = nil; }
    _watchedPid = pid;
    if (pid <= 0) return;
    _pidSrc = dispatch_source_create(DISPATCH_SOURCE_TYPE_PROC, (uintptr_t)pid, DISPATCH_PROC_EXIT, dispatch_get_main_queue());
    if (!_pidSrc) return;
    __weak TAMenu *ws = self;
    dispatch_source_set_event_handler(_pidSrc, ^{ [ws scheduleReload]; });
    dispatch_resume(_pidSrc);
}

// 監視程式寫一次狀態會觸發好幾個資料夾事件（暫存檔、改名）→ 合併成一次
- (void)scheduleReload {
    if (_reloadPending) return;
    _reloadPending = YES;
    __weak TAMenu *ws = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 20 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
        TAMenu *me = ws;
        if (!me) return;
        me->_reloadPending = NO;
        [me reload];
    });
}

- (void)reload {
    @autoreleasepool {
        TAState *st = read_state();
        st.early = NSDate.timeIntervalSinceReferenceDate - _startedAt < kStartGrace;
        [self watchPid:st.pid];
        _st = st;
        Icon ic = icon_for(st);
        if (ic != _shown) {
            _shown = ic;
            _item.button.image = _icons[ic];
            _item.button.toolTip = kIconTips[ic];
        }
        if (gTrace) fprintf(stderr, "%.3f icon=%s state=%s\n", NSDate.date.timeIntervalSince1970, kIconNames[ic], st.word.UTF8String ?: "-");
        if (_open && _head) [self fill];
    }
}

// ── 選單內容（打開時才填；打開期間有變化也會即時更新）──

- (void)menuNeedsUpdate:(NSMenu *)menu {
    (void)menu;
    if (!_head) [self buildMenu];
    [self reload];
    [self sizeHead];
    [self fill];
}
- (void)menuWillOpen:(NSMenu *)menu { (void)menu; _open = YES; }
- (void)menuDidClose:(NSMenu *)menu { (void)menu; _open = NO; }

// 選單打開「之前」決定最上面那一列的寬度，打開期間不再改：不然狀態文字一變，
// 靠右的開關就會跟著左右跳（實機回報「開關會瞬移」）。寬度要放得下現在的說明，
// 也要放得下按了開關之後的說明（暫停 ↔ 防睡眠）
- (void)sizeHead {
    TAState *alt = [TAState new];
    alt.alive = _st.alive;
    alt.s = _st.s;
    alt.cfg = _st.cfg;
    alt.word = switch_on(_st) ? @"paused" : @"engaged";
    NSDictionary *font = @{NSFontAttributeName : _status.font};
    CGFloat w = MAX([status_text(_st) sizeWithAttributes:font].width, [status_text(alt) sizeWithAttributes:font].width);
    _head.frame = NSMakeRect(0, 0, MAX(320, ceil(w) + 28), 48);
}

// 只改有變的地方：選單開著時每改一次，系統就要重新排版、重畫整個選單
- (void)fill {
    NSString *text = status_text(_st);
    if (![_status.stringValue isEqualToString:text]) _status.stringValue = text;
    if (!_busy) {   // 開關的指令還沒跑完時，不要用還沒更新的狀態把開關撥回去
        NSControlStateValue want = switch_on(_st) ? NSControlStateValueOn : NSControlStateValueOff;
        if (_switch.state != want) _switch.state = want;
    }
    BOOL enabled = switch_enabled(_st);
    if (_switch.enabled != enabled) _switch.enabled = enabled;

    NSArray<NSArray<NSString *> *> *r = rows(_st);
    NSMutableParagraphStyle *ps = [NSMutableParagraphStyle new];
    ps.tabStops = @[ [[NSTextTab alloc] initWithTextAlignment:NSTextAlignmentLeft location:84 options:@{}] ];
    for (NSUInteger i = 0; i < _rowItems.count; i++) {
        NSMenuItem *it = _rowItems[i];
        BOOL hide = i >= r.count;
        if (it.hidden != hide) it.hidden = hide;
        if (hide) continue;
        NSAttributedString *t = [[NSAttributedString alloc]
            initWithString:[NSString stringWithFormat:@"%@\t%@", r[i][0], r[i][1]]
                attributes:@{NSParagraphStyleAttributeName : ps, NSFontAttributeName : [NSFont menuFontOfSize:0]}];
        if (![it.attributedTitle isEqualToAttributedString:t]) it.attributedTitle = t;
    }
}

// ── 動作 ──

- (void)showAlert:(NSString *)title text:(NSString *)text {
    [NSApp activate];
    NSAlert *a = [NSAlert new];
    a.messageText = title;
    NSScrollView *sv = [NSTextView scrollableTextView];
    sv.frame = NSMakeRect(0, 0, 580, 320);
    NSTextView *tv = sv.documentView;
    tv.editable = NO;
    tv.font = [NSFont monospacedSystemFontOfSize:11 weight:NSFontWeightRegular];
    tv.string = text;
    a.accessoryView = sv;
    [a runModal];
}

- (void)toggle:(NSSwitch *)sender {
    // 上一個指令還沒跑完（通常不到 0.3 秒）：這一下不算，開關維持在上一下要去的位置。
    // 不把開關變灰：變灰會打斷滑動動畫，外觀也會閃一下
    if (_busy) {
        sender.state = _busyOn ? NSControlStateValueOn : NSControlStateValueOff;
        return;
    }
    BOOL on = sender.state == NSControlStateValueOn;
    _busy = YES;
    _busyOn = on;
    __weak TAMenu *ws = self;
    run_cli(@[ on ? @"resume" : @"pause" ], ^(int code, NSString *out) {
        TAMenu *me = ws;
        if (!me) return;
        me->_busy = NO;
        [me reload];
        if (me->_open) [me fill];
        if (code != 0) [me showAlert:on ? @"無法恢復防睡眠" : @"無法暫停" text:out];
    });
}

- (void)openLog:(id)sender {
    (void)sender;
    NSString *path = [NSFileManager.defaultManager fileExistsAtPath:gLog] ? gLog : gLog.stringByDeletingLastPathComponent;
    [NSWorkspace.sharedWorkspace openURL:[NSURL fileURLWithPath:path]];   // .log 預設用「終端機紀錄」（Console）打開
}

- (void)openConfig:(id)sender {
    (void)sender;
    NSURL *edit = [NSWorkspace.sharedWorkspace URLForApplicationWithBundleIdentifier:@"com.apple.TextEdit"];
    NSURL *cfg = [NSURL fileURLWithPath:[gDir stringByAppendingPathComponent:@"config"]];
    if (edit) {
        [NSWorkspace.sharedWorkspace openURLs:@[ cfg ] withApplicationAtURL:edit configuration:[NSWorkspaceOpenConfiguration configuration]
                            completionHandler:nil];
    } else {
        [NSWorkspace.sharedWorkspace openURL:cfg];
    }
}

- (void)doctor:(id)sender {
    (void)sender;
    __weak TAMenu *ws = self;
    run_cli(@[ @"doctor" ], ^(int code, NSString *out) {
        NSString *t = code == 0 ? @"健康檢查：全部正常" : code == 1 ? @"健康檢查：沒有問題，有警告" : @"健康檢查：有問題";
        [ws showAlert:t text:out];
    });
}

// 結束 TermAwake：termawake stop 會先停監視程式（它結束前把睡眠設定改回來），最後才結束這個圖示
- (void)quit:(id)sender {
    (void)sender;
    _busy = YES;
    __weak TAMenu *ws = self;
    run_cli(@[ @"stop" ], ^(int code, NSString *out) {
        TAMenu *me = ws;
        if (code == 0) {
            [NSApp terminate:nil];
            return;
        }
        if (!me) return;
        me->_busy = NO;
        [me showAlert:@"TermAwake 沒有完全結束" text:out];   // 監視程式還在跑 → 圖示留著，才看得到狀態
    });
}

@end

// ─── 進入點 ───────────────────────────────────────────────────────────────────

// 從 Finder／Spotlight 打開：請 launchd 啟動 TermAwake（監視程式＋這個圖示）就結束。
// 真正顯示圖示的是 launchd 啟動的那一個（當掉會自動重新啟動）。
static int launcher(void) {
    if (access(gCLI.fileSystemRepresentation, X_OK) != 0) {
        NSApplication *app = NSApplication.sharedApplication;
        app.activationPolicy = NSApplicationActivationPolicyAccessory;
        [NSApp activate];
        NSAlert *a = [NSAlert new];
        a.messageText = @"TermAwake 沒有安裝好";
        a.informativeText = @"請到 TermAwake 資料夾執行 ./install.sh";
        [a runModal];
        return 1;
    }
    int devnull = open("/dev/null", O_WRONLY);
    pid_t pid = spawn_cli(@[ @"start" ], devnull < 0 ? 1 : devnull);
    if (devnull >= 0) close(devnull);
    return pid > 0 && wait_exit(pid) == 0 ? 0 : 1;
}

int main(int argc, char **argv) {
    @autoreleasepool {
        NSString *home = NSHomeDirectory();
        const char *sd = getenv("TERMAWAKE_STATE_DIR"), *ld = getenv("TERMAWAKE_LOG_DIR");
        gDir = sd ? @(sd) : [home stringByAppendingPathComponent:@"Library/Application Support/TermAwake"];
        gLog = [ld ? @(ld) : [home stringByAppendingPathComponent:@"Library/Logs/TermAwake"] stringByAppendingPathComponent:@"termawake.log"];
        gCLI = [gDir stringByAppendingPathComponent:@"termawake"];
        gTrace = getenv("TERMAWAKE_MENU_TRACE") != NULL;
        BOOL agent = NO;
        for (int i = 1; i < argc; i++) {
            if (!strcmp(argv[i], "--dump")) { dump(read_state()); return 0; }
            if (!strcmp(argv[i], "--agent")) agent = YES;
        }
        if (!agent) return launcher();

        // 同時只會有一個圖示（和監視程式一樣用 fcntl 鎖；程式結束時作業系統自動釋放）
        int lockfd = open([gDir stringByAppendingPathComponent:@"menu.lock"].fileSystemRepresentation, O_RDWR | O_CREAT | O_CLOEXEC, 0644);
        struct flock fl = {.l_type = F_WRLCK, .l_whence = SEEK_SET};
        if (lockfd >= 0 && fcntl(lockfd, F_SETLK, &fl) != 0) return 0;   // 已經有一個了（正常結束，launchd 不會重開）

        NSApplication *app = NSApplication.sharedApplication;
        app.activationPolicy = NSApplicationActivationPolicyAccessory;   // 不出現在 Dock
        TAMenu *delegate = [TAMenu new];
        app.delegate = delegate;
        [app run];
    }
    return 0;
}
