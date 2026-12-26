/*
 * SPDX-License-Identifier: LicenseRef-MITNC-1.0
 * Rights-Reserved: TDM reserved under EU 2019/790 Art. 4(3), subject to LICENSE
 *
 * LidKeepAwake — Native macOS Menu Bar Control Center & WidgetKit Host App
 *
 * Pure Cocoa / AppKit (Objective-C ARC) companion UI for ac-clamshell-keepawake.
 * Handles lidkeepawake:// URL actions triggered by the official macOS WidgetKit
 * Desktop Widget and triggers WidgetCenter.shared.reloadAllTimelines() on state changes.
 */

#import <Cocoa/Cocoa.h>
#import <IOKit/IOKitLib.h>
#import <IOKit/ps/IOPSKeys.h>
#import <IOKit/ps/IOPowerSources.h>
#import <QuartzCore/QuartzCore.h>

extern void ReloadAllWidgets(void);

static NSString *const kBundleId = @"local.ac-clamshell-keepawake.ui";
static NSString *const kAgentLabel = @"local.ac-clamshell-keepawake.ui";
static NSString *const kConfigDir = @"/Library/Application Support/ac-clamshell-keepawake";
static NSString *const kConfigPath = @"/Library/Application Support/ac-clamshell-keepawake/config.conf";
static NSString *const kLogPath = @"/var/log/ac-clamshell-keepawake.log";
static NSString *const kInstalledAppPath = @"/Applications/LidKeepAwake.app";
static NSString *const kInstallCommand =
    @"git clone https://github.com/huixionghexiyi/LidKeepAwake.git && cd LidKeepAwake && sudo ./install.sh";

static CFStringRef const kNotifyConfigChanged = CFSTR("local.ac-clamshell-keepawake.config-changed");
static CFStringRef const kNotifyStateChanged = CFSTR("local.ac-clamshell-keepawake.state-changed");

typedef NS_ENUM(NSInteger, ControlMode) {
    ControlModeAuto = 0,
    ControlModeAlwaysOn = 1,
    ControlModeAlwaysOff = 2,
};

typedef NS_ENUM(NSInteger, PowerSource) {
    PowerSourceUnknown = -1,
    PowerSourceBattery = 0,
    PowerSourceAC = 1,
};

static NSString *ModeKey(ControlMode mode) {
    switch (mode) {
        case ControlModeAuto:      return @"auto";
        case ControlModeAlwaysOn:  return @"always_on";
        case ControlModeAlwaysOff: return @"always_off";
    }
    return @"auto";
}

static ControlMode ModeFromKey(NSString *key) {
    if ([key isEqualToString:@"always_on"]) return ControlModeAlwaysOn;
    if ([key isEqualToString:@"always_off"]) return ControlModeAlwaysOff;
    return ControlModeAuto;
}

static NSString *ModeShortTitle(ControlMode mode) {
    switch (mode) {
        case ControlModeAuto:      return @"自动";
        case ControlModeAlwaysOn:  return @"常亮";
        case ControlModeAlwaysOff: return @"休眠";
    }
    return @"自动";
}

static NSString *ModeSubtitle(ControlMode mode) {
    switch (mode) {
        case ControlModeAuto:      return @"插电醒 · 电池睡";
        case ControlModeAlwaysOn:  return @"始终不休眠";
        case ControlModeAlwaysOff: return @"恢复默认休眠";
    }
    return @"";
}

static NSString *ModeDescription(ControlMode mode) {
    switch (mode) {
        case ControlModeAuto:
            return @"插电时合盖不休眠、不断网；拔电后恢复正常合盖休眠。";
        case ControlModeAlwaysOn:
            return @"无论插电还是电池，合盖都保持运行不休眠（装包前记得切回自动或休眠）。";
        case ControlModeAlwaysOff:
            return @"已暂停合盖防休眠，插电和电池下合盖均按系统默认进入休眠。";
    }
    return @"";
}

static NSString *ModeSymbol(ControlMode mode) {
    switch (mode) {
        case ControlModeAuto:      return @"bolt.badge.automatic";
        case ControlModeAlwaysOn:  return @"cup.and.saucer.fill";
        case ControlModeAlwaysOff: return @"moon.zzz.fill";
    }
    return @"bolt.badge.automatic";
}

static NSColor *ModeAccentColor(ControlMode mode) {
    switch (mode) {
        case ControlModeAuto:      return [NSColor controlAccentColor];
        case ControlModeAlwaysOn:  return [NSColor systemGreenColor];
        case ControlModeAlwaysOff: return [NSColor systemIndigoColor];
    }
    return [NSColor controlAccentColor];
}

static NSImage *SymbolImage(NSString *name, CGFloat pt, NSFontWeight weight, NSColor *color) {
    NSImageSymbolConfiguration *cfg = [NSImageSymbolConfiguration configurationWithPointSize:pt weight:weight];
    if (color) {
        cfg = [cfg configurationByApplyingConfiguration:
                       [NSImageSymbolConfiguration configurationWithPaletteColors:@[ color ]]];
    }
    NSImage *img = [NSImage imageWithSystemSymbolName:name accessibilityDescription:nil];
    if (!img && [name isEqualToString:@"bolt.badge.automatic"]) {
        img = [NSImage imageWithSystemSymbolName:@"bolt.circle.fill" accessibilityDescription:nil];
    }
    return img ? [img imageWithSymbolConfiguration:cfg] : nil;
}

static NSTextField *MakeLabel(NSString *text, CGFloat size, NSFontWeight weight, NSColor *color) {
    NSTextField *lbl = [NSTextField labelWithString:text ?: @""];
    lbl.font = [NSFont systemFontOfSize:size weight:weight];
    lbl.textColor = color ?: [NSColor labelColor];
    lbl.lineBreakMode = NSLineBreakByTruncatingTail;
    return lbl;
}

static NSString *RunReadOnlyCmd(NSString *path, NSArray<NSString *> *args) {
    NSTask *task = [[NSTask alloc] init];
    task.executableURL = [NSURL fileURLWithPath:path];
    task.arguments = args;
    NSPipe *pipe = [NSPipe pipe];
    task.standardOutput = pipe;
    task.standardError = [NSFileHandle fileHandleWithNullDevice];
    NSError *err = nil;
    if (![task launchAndReturnError:&err]) {
        return @"";
    }
    NSData *data = [[pipe fileHandleForReading] readDataToEndOfFile];
    [task waitUntilExit];
    return [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] ?: @"";
}

// MARK: - Styled Card & Mode Button Views

@interface StyledBoxView : NSView
@property(nonatomic, strong) NSColor *fillColor;
@property(nonatomic, strong) NSColor *strokeColor;
@property(nonatomic, assign) CGFloat cornerRadius;
@property(nonatomic, assign) CGFloat strokeWidth;
@end

@implementation StyledBoxView

- (instancetype)initWithFrame:(NSRect)frameRect {
    if ((self = [super initWithFrame:frameRect])) {
        self.wantsLayer = YES;
        _cornerRadius = 11.0;
        _strokeWidth = 1.0;
    }
    return self;
}

- (BOOL)wantsUpdateLayer { return YES; }

- (void)updateLayer {
    [self.effectiveAppearance performAsCurrentDrawingAppearance:^{
        self.layer.cornerRadius = self.cornerRadius;
        self.layer.masksToBounds = YES;
        self.layer.backgroundColor = self.fillColor ? self.fillColor.CGColor : NSColor.clearColor.CGColor;
        self.layer.borderWidth = self.strokeColor ? self.strokeWidth : 0.0;
        self.layer.borderColor = self.strokeColor ? self.strokeColor.CGColor : nil;
    }];
}

- (void)setFillColor:(NSColor *)fillColor {
    _fillColor = fillColor;
    self.needsDisplay = YES;
}

- (void)setStrokeColor:(NSColor *)strokeColor {
    _strokeColor = strokeColor;
    self.needsDisplay = YES;
}

@end

@interface ModeTileButton : NSControl
@property(nonatomic, assign) ControlMode mode;
@property(nonatomic, assign) BOOL selectedState;
@property(nonatomic, strong) NSImageView *iconView;
@property(nonatomic, strong) NSTextField *titleLabel;
@property(nonatomic, strong) NSTextField *subLabel;
@end

@implementation ModeTileButton

- (instancetype)initWithMode:(ControlMode)mode target:(id)target action:(SEL)action {
    if ((self = [super initWithFrame:NSZeroRect])) {
        _mode = mode;
        self.target = target;
        self.action = action;
        self.wantsLayer = YES;
        self.translatesAutoresizingMaskIntoConstraints = NO;

        _iconView = [[NSImageView alloc] init];
        _iconView.translatesAutoresizingMaskIntoConstraints = NO;
        _iconView.imageScaling = NSImageScaleProportionallyDown;

        _titleLabel = MakeLabel(ModeShortTitle(mode), 12.5, NSFontWeightSemibold, NSColor.labelColor);
        _titleLabel.alignment = NSTextAlignmentCenter;

        _subLabel = MakeLabel(ModeSubtitle(mode), 9.5, NSFontWeightRegular, NSColor.secondaryLabelColor);
        _subLabel.alignment = NSTextAlignmentCenter;

        NSStackView *col = [NSStackView stackViewWithViews:@[ _iconView, _titleLabel, _subLabel ]];
        col.orientation = NSUserInterfaceLayoutOrientationVertical;
        col.alignment = NSLayoutAttributeCenterX;
        col.spacing = 3.0;
        col.translatesAutoresizingMaskIntoConstraints = NO;
        [self addSubview:col];
        [NSLayoutConstraint activateConstraints:@[
            [col.centerXAnchor constraintEqualToAnchor:self.centerXAnchor],
            [col.centerYAnchor constraintEqualToAnchor:self.centerYAnchor],
            [col.leadingAnchor constraintGreaterThanOrEqualToAnchor:self.leadingAnchor constant:4],
            [col.trailingAnchor constraintLessThanOrEqualToAnchor:self.trailingAnchor constant:-4],
            [self.heightAnchor constraintEqualToConstant:62.0],
        ]];

        [self refreshAppearance];
    }
    return self;
}

- (BOOL)wantsUpdateLayer { return YES; }

- (void)updateLayer { [self refreshAppearance]; }

- (void)setSelectedState:(BOOL)selectedState {
    _selectedState = selectedState;
    self.needsDisplay = YES;
    [self refreshAppearance];
}

- (void)refreshAppearance {
    [self.effectiveAppearance performAsCurrentDrawingAppearance:^{
        NSColor *accent = ModeAccentColor(self.mode);
        self.layer.cornerRadius = 10.0;
        self.layer.masksToBounds = YES;
        if (self.selectedState) {
            self.layer.backgroundColor = accent.CGColor;
            self.layer.borderWidth = 0.0;
            self.titleLabel.textColor = NSColor.whiteColor;
            self.subLabel.textColor = [NSColor.whiteColor colorWithAlphaComponent:0.86];
            self.iconView.image = SymbolImage(ModeSymbol(self.mode), 15.0, NSFontWeightSemibold, NSColor.whiteColor);
        } else {
            self.layer.backgroundColor = [NSColor.labelColor colorWithAlphaComponent:0.06].CGColor;
            self.layer.borderWidth = 1.0;
            self.layer.borderColor = [NSColor.labelColor colorWithAlphaComponent:0.08].CGColor;
            self.titleLabel.textColor = NSColor.labelColor;
            self.subLabel.textColor = NSColor.secondaryLabelColor;
            self.iconView.image = SymbolImage(ModeSymbol(self.mode), 15.0, NSFontWeightMedium, NSColor.labelColor);
        }
    }];
}

- (void)mouseDown:(NSEvent *)event {
    (void)event;
    self.alphaValue = 0.78;
}

- (void)mouseUp:(NSEvent *)event {
    self.alphaValue = 1.0;
    NSPoint loc = [self convertPoint:event.locationInWindow fromView:nil];
    if (NSPointInRect(loc, self.bounds) && self.target && self.action) {
        [NSApp sendAction:self.action to:self.target from:self];
    }
}

- (void)resetCursorRects {
    [self addCursorRect:self.bounds cursor:[NSCursor pointingHandCursor]];
}

@end

// MARK: - Application Controller

@interface AppController : NSObject <NSApplicationDelegate>

@property(nonatomic, assign) ControlMode mode;
@property(nonatomic, assign) BOOL sleepOnUnplug;
@property(nonatomic, assign) NSInteger debounceSeconds;
@property(nonatomic, assign) PowerSource powerSource;
@property(nonatomic, assign) NSInteger batteryPercent;
@property(nonatomic, assign) NSInteger sleepDisabled;
@property(nonatomic, assign) NSInteger daemonPid;
@property(nonatomic, assign) BOOL configWritable;
@property(nonatomic, strong) NSArray<NSString *> *recentLogs;
@property(nonatomic, copy) NSString *bannerMessage;
@property(nonatomic, assign) BOOL launchAtLogin;
@property(nonatomic, assign) BOOL logsExpanded;

@property(nonatomic, assign) CFRunLoopSourceRef powerRunLoopSource;
@property(nonatomic, strong) NSTimer *pollTimer;
@property(nonatomic, strong) NSTimer *bannerTimer;

@property(nonatomic, strong) NSStatusItem *statusItem;
@property(nonatomic, strong) NSPopover *popover;
@property(nonatomic, strong) NSViewController *popoverVC;

@property(nonatomic, strong) StyledBoxView *headerIconCircle;
@property(nonatomic, strong) NSImageView *headerIconView;
@property(nonatomic, strong) NSTextField *headerTitleLabel;
@property(nonatomic, strong) StyledBoxView *headerDot;
@property(nonatomic, strong) NSTextField *headerSubLabel;
@property(nonatomic, strong) NSImageView *powerPillIcon;
@property(nonatomic, strong) NSTextField *powerPillLabel;
@property(nonatomic, strong) StyledBoxView *daemonDot;
@property(nonatomic, strong) NSTextField *daemonStatusLabel;

@property(nonatomic, strong) StyledBoxView *warningBox;
@property(nonatomic, strong) NSTextField *warningTitleLabel;
@property(nonatomic, strong) StyledBoxView *bannerBox;
@property(nonatomic, strong) NSTextField *bannerLabel;

@property(nonatomic, strong) NSArray<ModeTileButton *> *popoverModeButtons;
@property(nonatomic, strong) NSTextField *modeDescLabel;

@property(nonatomic, strong) NSSwitch *unplugSleepSwitch;
@property(nonatomic, strong) NSSegmentedControl *debounceSegment;
@property(nonatomic, strong) NSSwitch *loginStartSwitch;

@property(nonatomic, strong) NSButton *logsToggleBtn;
@property(nonatomic, strong) NSTextField *logsTextView;

- (void)refreshAllAndReloadWidgets:(BOOL)reloadWidgets;

@end

static void PowerSourceCallback(void *ctx) {
    AppController *ctrl = (__bridge AppController *)ctx;
    dispatch_async(dispatch_get_main_queue(), ^{
        [ctrl refreshAllAndReloadWidgets:YES];
    });
}

static void DarwinStateChangedCallback(CFNotificationCenterRef center,
                                       void *observer,
                                       CFNotificationName name,
                                       const void *object,
                                       CFDictionaryRef userInfo) {
    (void)center; (void)name; (void)object; (void)userInfo;
    AppController *ctrl = (__bridge AppController *)observer;
    dispatch_async(dispatch_get_main_queue(), ^{
        [ctrl refreshAllAndReloadWidgets:YES];
    });
}

@implementation AppController

- (void)applicationDidFinishLaunching:(NSNotification *)notification {
    (void)notification;

    NSArray<NSRunningApplication *> *running =
        [NSRunningApplication runningApplicationsWithBundleIdentifier:kBundleId];
    if (running.count > 1) {
        [NSApp terminate:nil];
        return;
    }

    [NSApp setActivationPolicy:NSApplicationActivationPolicyAccessory];

    _mode = ControlModeAuto;
    _sleepOnUnplug = YES;
    _debounceSeconds = 3;
    _powerSource = PowerSourceUnknown;
    _batteryPercent = -1;
    _sleepDisabled = -1;
    _daemonPid = -1;
    _recentLogs = @[];
    _logsExpanded = NO;
    _launchAtLogin = [self isLoginAgentInstalled];

    [self setupStatusItem];
    [self setupPopover];
    [self startObservers];
    [self refreshAllAndReloadWidgets:YES];
}

- (void)application:(NSApplication *)application openURLs:(NSArray<NSURL *> *)urls {
    (void)application;
    for (NSURL *url in urls) {
        if (![url.scheme.lowercaseString isEqualToString:@"lidkeepawake"]) {
            continue;
        }
        NSString *host = url.host.lowercaseString ?: @"";
        if ([host isEqualToString:@"set-mode"]) {
            NSURLComponents *comps = [NSURLComponents componentsWithURL:url resolvingAgainstBaseURL:NO];
            for (NSURLQueryItem *item in comps.queryItems) {
                if ([item.name isEqualToString:@"mode"] && item.value.length > 0) {
                    self.mode = ModeFromKey(item.value);
                    [self updateAllUI];
                    [self saveConfigAndNotify];
                    break;
                }
            }
        } else if ([host isEqualToString:@"open-panel"]) {
            [self openPopover];
        } else if ([host isEqualToString:@"refresh"]) {
            [self refreshAllAndReloadWidgets:YES];
        }
    }
}

- (void)applicationWillTerminate:(NSNotification *)notification {
    (void)notification;
    [self.pollTimer invalidate];
    [self.bannerTimer invalidate];
    if (self.powerRunLoopSource) {
        CFRunLoopRemoveSource(CFRunLoopGetMain(), self.powerRunLoopSource, kCFRunLoopDefaultMode);
        CFRelease(self.powerRunLoopSource);
        self.powerRunLoopSource = NULL;
    }
    CFNotificationCenterRemoveObserver(CFNotificationCenterGetDarwinNotifyCenter(),
                                       (__bridge const void *)self, NULL, NULL);
}

// MARK: - Observers & State Loading

- (void)startObservers {
    self.powerRunLoopSource = IOPSNotificationCreateRunLoopSource(PowerSourceCallback, (__bridge void *)self);
    if (self.powerRunLoopSource) {
        CFRunLoopAddSource(CFRunLoopGetMain(), self.powerRunLoopSource, kCFRunLoopDefaultMode);
    }

    CFNotificationCenterAddObserver(
        CFNotificationCenterGetDarwinNotifyCenter(),
        (__bridge const void *)self,
        DarwinStateChangedCallback,
        kNotifyStateChanged,
        NULL,
        CFNotificationSuspensionBehaviorDeliverImmediately);

    self.pollTimer = [NSTimer scheduledTimerWithTimeInterval:20.0
                                                     repeats:YES
                                                       block:^(NSTimer *t) {
        (void)t;
        [self refreshAllAndReloadWidgets:NO];
    }];
}

- (void)refreshAllAndReloadWidgets:(BOOL)reloadWidgets {
    NSInteger prevSleep = self.sleepDisabled;
    PowerSource prevPower = self.powerSource;
    ControlMode prevMode = self.mode;

    [self loadPowerInfo];
    [self loadConfigFile];
    [self checkConfigWritable];
    [self loadPmsetAndDaemonStatus];
    [self loadRecentLogs];
    self.launchAtLogin = [self isLoginAgentInstalled];
    [self updateAllUI];

    if (reloadWidgets || prevSleep != self.sleepDisabled ||
        prevPower != self.powerSource || prevMode != self.mode) {
        ReloadAllWidgets();
    }
}

- (void)loadPowerInfo {
    CFTypeRef info = IOPSCopyPowerSourcesInfo();
    if (!info) {
        self.powerSource = PowerSourceUnknown;
        self.batteryPercent = -1;
        return;
    }

    CFStringRef type = IOPSGetProvidingPowerSourceType(info);
    if (type) {
        if (CFEqual(type, CFSTR(kIOPSACPowerValue))) {
            self.powerSource = PowerSourceAC;
        } else if (CFEqual(type, CFSTR(kIOPSBatteryPowerValue))) {
            self.powerSource = PowerSourceBattery;
        } else {
            self.powerSource = PowerSourceUnknown;
        }
    }

    NSInteger pct = -1;
    CFArrayRef list = IOPSCopyPowerSourcesList(info);
    if (list) {
        CFIndex count = CFArrayGetCount(list);
        for (CFIndex i = 0; i < count; i++) {
            CFTypeRef ps = CFArrayGetValueAtIndex(list, i);
            CFDictionaryRef desc = IOPSGetPowerSourceDescription(info, ps);
            if (desc) {
                NSDictionary *dict = (__bridge NSDictionary *)desc;
                NSNumber *cur = dict[@kIOPSCurrentCapacityKey];
                NSNumber *maxCap = dict[@kIOPSMaxCapacityKey];
                if (cur && maxCap && maxCap.integerValue > 0) {
                    pct = (NSInteger)llround((double)cur.integerValue / (double)maxCap.integerValue * 100.0);
                    break;
                }
            }
        }
        CFRelease(list);
    }
    self.batteryPercent = pct;
    CFRelease(info);
}

- (void)loadConfigFile {
    NSString *content = [NSString stringWithContentsOfFile:kConfigPath encoding:NSUTF8StringEncoding error:nil];
    if (!content) return;

    NSArray<NSString *> *lines = [content componentsSeparatedByCharactersInSet:[NSCharacterSet newlineCharacterSet]];
    for (NSString *raw in lines) {
        NSString *line = [raw stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
        if (line.length == 0 || [line hasPrefix:@"#"]) continue;
        NSRange eq = [line rangeOfString:@"="];
        if (eq.location == NSNotFound) continue;
        NSString *key = [[line substringToIndex:eq.location]
            stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
        NSString *val = [[line substringFromIndex:eq.location + 1]
            stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];

        if ([key isEqualToString:@"mode"]) {
            self.mode = ModeFromKey(val);
        } else if ([key isEqualToString:@"sleep_on_unplug"]) {
            self.sleepOnUnplug = ([val isEqualToString:@"1"] || [val isEqualToString:@"true"]);
        } else if ([key isEqualToString:@"debounce"]) {
            NSInteger d = (NSInteger)llround(val.doubleValue);
            if (d < 0) d = 0;
            if (d > 60) d = 60;
            self.debounceSeconds = d;
        }
    }
}

- (void)checkConfigWritable {
    NSFileManager *fm = [NSFileManager defaultManager];
    if ([fm fileExistsAtPath:kConfigPath]) {
        self.configWritable = [fm isWritableFileAtPath:kConfigPath];
    } else {
        self.configWritable = [fm isWritableFileAtPath:kConfigDir];
    }
}

- (void)loadPmsetAndDaemonStatus {
    NSString *pmsetOut = RunReadOnlyCmd(@"/usr/bin/pmset", @[ @"-g" ]);
    if (pmsetOut.length > 0) {
        NSInteger found = -1;
        for (NSString *raw in [pmsetOut componentsSeparatedByCharactersInSet:[NSCharacterSet newlineCharacterSet]]) {
            NSString *line = [raw stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
            if ([line hasPrefix:@"SleepDisabled"]) {
                NSArray<NSString *> *parts = [line componentsSeparatedByCharactersInSet:
                                                       [NSCharacterSet whitespaceCharacterSet]];
                for (NSUInteger i = 1; i < parts.count; i++) {
                    if (parts[i].length > 0) {
                        found = (parts[i].integerValue != 0) ? 1 : 0;
                        break;
                    }
                }
                break;
            }
        }
        self.sleepDisabled = (found >= 0) ? found : 0;
    }

    NSString *pgrepOut = RunReadOnlyCmd(@"/usr/bin/pgrep", @[ @"-u", @"root", @"-x", @"ac-clamshell-keepawake" ]);
    NSString *firstLine = [[pgrepOut componentsSeparatedByCharactersInSet:[NSCharacterSet newlineCharacterSet]]
        firstObject];
    NSInteger pid = [firstLine stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]].integerValue;
    self.daemonPid = (pid > 0) ? pid : -1;
}

- (void)loadRecentLogs {
    NSString *content = [NSString stringWithContentsOfFile:kLogPath encoding:NSUTF8StringEncoding error:nil];
    if (!content) {
        self.recentLogs = @[];
        return;
    }
    NSMutableArray<NSString *> *nonEmpty = [NSMutableArray array];
    for (NSString *raw in [content componentsSeparatedByCharactersInSet:[NSCharacterSet newlineCharacterSet]]) {
        if (raw.length > 0) [nonEmpty addObject:raw];
    }
    NSInteger count = MIN((NSInteger)nonEmpty.count, 4);
    NSMutableArray<NSString *> *tail = [NSMutableArray arrayWithCapacity:(NSUInteger)count];
    for (NSInteger i = (NSInteger)nonEmpty.count - 1; i >= (NSInteger)nonEmpty.count - count; i--) {
        [tail addObject:nonEmpty[(NSUInteger)i]];
    }
    self.recentLogs = tail;
}

- (void)saveConfigAndNotify {
    NSString *content = [NSString stringWithFormat:
        @"# Managed by LidKeepAwake\nmode=%@\nsleep_on_unplug=%d\ndebounce=%ld\n",
        ModeKey(self.mode),
        self.sleepOnUnplug ? 1 : 0,
        (long)self.debounceSeconds];

    NSError *err = nil;
    if ([content writeToFile:kConfigPath atomically:YES encoding:NSUTF8StringEncoding error:&err]) {
        self.configWritable = YES;
        CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
                                             kNotifyConfigChanged, NULL, NULL, true);
        // Immediate optimistic widget refresh + follow-up confirmation
        ReloadAllWidgets();
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.25 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            [self refreshAllAndReloadWidgets:YES];
        });
    } else {
        self.configWritable = NO;
        [self showBanner:@"配置无写入权限，请先在终端运行一次升级安装脚本"];
        [self updateAllUI];
    }
}

- (void)showBanner:(NSString *)msg {
    self.bannerMessage = msg;
    [self.bannerTimer invalidate];
    self.bannerTimer = [NSTimer scheduledTimerWithTimeInterval:3.2
                                                       repeats:NO
                                                         block:^(NSTimer *t) {
        (void)t;
        self.bannerMessage = nil;
        [self updateAllUI];
    }];
    [self updateAllUI];
}

// MARK: - Login Auto-Start Agent

- (NSString *)loginAgentPath {
    return [NSHomeDirectory() stringByAppendingPathComponent:
            [NSString stringWithFormat:@"Library/LaunchAgents/%@.plist", kAgentLabel]];
}

- (BOOL)isLoginAgentInstalled {
    return [[NSFileManager defaultManager] fileExistsAtPath:[self loginAgentPath]];
}

- (NSString *)currentExecPath {
    NSString *installedExec = [kInstalledAppPath stringByAppendingPathComponent:@"Contents/MacOS/LidKeepAwake"];
    if ([[NSFileManager defaultManager] isExecutableFileAtPath:installedExec]) {
        return installedExec;
    }
    return [NSBundle mainBundle].executablePath ?: [NSProcessInfo processInfo].arguments.firstObject;
}

// MARK: - Display Helpers

- (BOOL)isKeepAwakeActive { return self.sleepDisabled == 1; }

- (NSString *)powerBadgeText {
    NSString *prefix = (self.powerSource == PowerSourceAC) ? @"插电" :
                       (self.powerSource == PowerSourceBattery) ? @"电池" : @"电源";
    if (self.batteryPercent >= 0) {
        return [NSString stringWithFormat:@"%@ %ld%%", prefix, (long)self.batteryPercent];
    }
    return (self.powerSource == PowerSourceAC) ? @"插电中" :
           (self.powerSource == PowerSourceBattery) ? @"电池供电" : @"未知电源";
}

- (NSString *)activeStatusTitle {
    if (self.sleepDisabled < 0) return @"状态读取中";
    return (self.sleepDisabled == 1) ? @"合盖不休眠" : @"合盖将休眠";
}

- (NSString *)activeStatusDetail {
    switch (self.mode) {
        case ControlModeAuto:
            return (self.powerSource == PowerSourceAC) ? @"自动模式 · 插电保持在线" : @"自动模式 · 电池正常休眠";
        case ControlModeAlwaysOn:
            return @"强制常亮 · 始终保持在线";
        case ControlModeAlwaysOff:
            return @"休眠模式 · 已暂停防休眠";
    }
    return @"";
}

// MARK: - Status Bar Setup

- (void)setupStatusItem {
    self.statusItem = [[NSStatusBar systemStatusBar] statusItemWithLength:NSVariableStatusItemLength];
    NSStatusBarButton *btn = self.statusItem.button;
    btn.target = self;
    btn.action = @selector(statusItemClicked:);
    [btn sendActionOn:(NSEventMaskLeftMouseUp | NSEventMaskRightMouseUp)];
}

- (void)statusItemClicked:(id)sender {
    (void)sender;
    NSEvent *ev = [NSApp currentEvent];
    if (ev && ev.type == NSEventTypeRightMouseUp) {
        [self showContextMenuOnStatusItem];
    } else {
        [self togglePopover];
    }
}

- (void)togglePopover {
    if (self.popover.isShown) {
        [self.popover performClose:nil];
    } else {
        [self openPopover];
    }
}

- (void)openPopover {
    [self refreshAllAndReloadWidgets:NO];
    NSStatusBarButton *btn = self.statusItem.button;
    if (!btn) return;
    if (!self.popover.isShown) {
        [NSApp activateIgnoringOtherApps:YES];
        [self.popover showRelativeToRect:btn.bounds ofView:btn preferredEdge:NSRectEdgeMinY];
        [self.popover.contentViewController.view.window makeKeyWindow];
    }
}

- (void)showContextMenuOnStatusItem {
    NSMenu *menu = [[NSMenu alloc] init];
    ControlMode modes[] = { ControlModeAuto, ControlModeAlwaysOn, ControlModeAlwaysOff };
    for (int i = 0; i < 3; i++) {
        ControlMode m = modes[i];
        NSString *title = [NSString stringWithFormat:@"%@（%@）", ModeShortTitle(m), ModeSubtitle(m)];
        NSMenuItem *item = [[NSMenuItem alloc] initWithTitle:title
                                                      action:@selector(menuSelectMode:)
                                               keyEquivalent:@""];
        item.target = self;
        item.tag = m;
        item.state = (self.mode == m) ? NSControlStateValueOn : NSControlStateValueOff;
        [menu addItem:item];
    }
    [menu addItem:[NSMenuItem separatorItem]];
    NSMenuItem *reloadWidget = [[NSMenuItem alloc] initWithTitle:@"刷新官方桌面小组件"
                                                          action:@selector(refreshAction:)
                                                   keyEquivalent:@""];
    reloadWidget.target = self;
    [menu addItem:reloadWidget];

    [menu addItem:[NSMenuItem separatorItem]];
    NSMenuItem *quitItem = [[NSMenuItem alloc] initWithTitle:@"退出菜单栏图标（后台继续生效）"
                                                      action:@selector(quitAction:)
                                               keyEquivalent:@"q"];
    quitItem.target = self;
    [menu addItem:quitItem];

    self.statusItem.menu = menu;
    [self.statusItem.button performClick:nil];
    self.statusItem.menu = nil;
}

// MARK: - Popover Control Center UI

- (void)setupPopover {
    self.popoverVC = [[NSViewController alloc] init];
    NSView *root = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, 348, 440)];
    root.translatesAutoresizingMaskIntoConstraints = NO;

    NSStackView *mainStack = [[NSStackView alloc] init];
    mainStack.orientation = NSUserInterfaceLayoutOrientationVertical;
    mainStack.alignment = NSLayoutAttributeLeading;
    mainStack.spacing = 11.0;
    mainStack.translatesAutoresizingMaskIntoConstraints = NO;
    [root addSubview:mainStack];

    [NSLayoutConstraint activateConstraints:@[
        [mainStack.topAnchor constraintEqualToAnchor:root.topAnchor constant:14],
        [mainStack.bottomAnchor constraintEqualToAnchor:root.bottomAnchor constant:-14],
        [mainStack.leadingAnchor constraintEqualToAnchor:root.leadingAnchor constant:14],
        [mainStack.trailingAnchor constraintEqualToAnchor:root.trailingAnchor constant:-14],
        [root.widthAnchor constraintEqualToConstant:348],
    ]];

    // 1. Header Card
    StyledBoxView *headerCard = [[StyledBoxView alloc] init];
    headerCard.cornerRadius = 12.0;
    headerCard.fillColor = [NSColor.labelColor colorWithAlphaComponent:0.045];
    headerCard.strokeColor = [NSColor.labelColor colorWithAlphaComponent:0.07];
    headerCard.translatesAutoresizingMaskIntoConstraints = NO;

    self.headerIconCircle = [[StyledBoxView alloc] init];
    self.headerIconCircle.cornerRadius = 21.0;
    self.headerIconCircle.translatesAutoresizingMaskIntoConstraints = NO;
    self.headerIconView = [[NSImageView alloc] init];
    self.headerIconView.translatesAutoresizingMaskIntoConstraints = NO;
    [self.headerIconCircle addSubview:self.headerIconView];
    [NSLayoutConstraint activateConstraints:@[
        [self.headerIconCircle.widthAnchor constraintEqualToConstant:42],
        [self.headerIconCircle.heightAnchor constraintEqualToConstant:42],
        [self.headerIconView.centerXAnchor constraintEqualToAnchor:self.headerIconCircle.centerXAnchor],
        [self.headerIconView.centerYAnchor constraintEqualToAnchor:self.headerIconCircle.centerYAnchor],
    ]];

    self.headerTitleLabel = MakeLabel(@"合盖不休眠", 15.0, NSFontWeightSemibold, NSColor.labelColor);
    self.headerDot = [[StyledBoxView alloc] init];
    self.headerDot.cornerRadius = 3.5;
    self.headerDot.translatesAutoresizingMaskIntoConstraints = NO;
    [NSLayoutConstraint activateConstraints:@[
        [self.headerDot.widthAnchor constraintEqualToConstant:7],
        [self.headerDot.heightAnchor constraintEqualToConstant:7],
    ]];

    NSStackView *titleRow = [NSStackView stackViewWithViews:@[ self.headerTitleLabel, self.headerDot ]];
    titleRow.orientation = NSUserInterfaceLayoutOrientationHorizontal;
    titleRow.alignment = NSLayoutAttributeCenterY;
    titleRow.spacing = 6.0;

    self.headerSubLabel = MakeLabel(@"自动模式", 11.0, NSFontWeightRegular, NSColor.secondaryLabelColor);
    NSStackView *headerTextCol = [NSStackView stackViewWithViews:@[ titleRow, self.headerSubLabel ]];
    headerTextCol.orientation = NSUserInterfaceLayoutOrientationVertical;
    headerTextCol.alignment = NSLayoutAttributeLeading;
    headerTextCol.spacing = 3.0;

    StyledBoxView *powerPill = [[StyledBoxView alloc] init];
    powerPill.cornerRadius = 10.0;
    powerPill.fillColor = [NSColor.labelColor colorWithAlphaComponent:0.065];
    powerPill.translatesAutoresizingMaskIntoConstraints = NO;

    self.powerPillIcon = [[NSImageView alloc] init];
    self.powerPillIcon.translatesAutoresizingMaskIntoConstraints = NO;
    self.powerPillLabel = MakeLabel(@"插电", 10.5, NSFontWeightMedium, NSColor.labelColor);
    NSStackView *pillRow = [NSStackView stackViewWithViews:@[ self.powerPillIcon, self.powerPillLabel ]];
    pillRow.orientation = NSUserInterfaceLayoutOrientationHorizontal;
    pillRow.alignment = NSLayoutAttributeCenterY;
    pillRow.spacing = 4.0;
    pillRow.translatesAutoresizingMaskIntoConstraints = NO;
    [powerPill addSubview:pillRow];
    [NSLayoutConstraint activateConstraints:@[
        [pillRow.topAnchor constraintEqualToAnchor:powerPill.topAnchor constant:3],
        [pillRow.bottomAnchor constraintEqualToAnchor:powerPill.bottomAnchor constant:-3],
        [pillRow.leadingAnchor constraintEqualToAnchor:powerPill.leadingAnchor constant:8],
        [pillRow.trailingAnchor constraintEqualToAnchor:powerPill.trailingAnchor constant:-8],
    ]];

    self.daemonDot = [[StyledBoxView alloc] init];
    self.daemonDot.cornerRadius = 3.0;
    self.daemonDot.translatesAutoresizingMaskIntoConstraints = NO;
    [NSLayoutConstraint activateConstraints:@[
        [self.daemonDot.widthAnchor constraintEqualToConstant:6],
        [self.daemonDot.heightAnchor constraintEqualToConstant:6],
    ]];
    self.daemonStatusLabel = MakeLabel(@"后台运行中", 10.0, NSFontWeightRegular, NSColor.secondaryLabelColor);
    NSStackView *daemonRow = [NSStackView stackViewWithViews:@[ self.daemonDot, self.daemonStatusLabel ]];
    daemonRow.orientation = NSUserInterfaceLayoutOrientationHorizontal;
    daemonRow.alignment = NSLayoutAttributeCenterY;
    daemonRow.spacing = 4.0;

    NSStackView *rightCol = [NSStackView stackViewWithViews:@[ powerPill, daemonRow ]];
    rightCol.orientation = NSUserInterfaceLayoutOrientationVertical;
    rightCol.alignment = NSLayoutAttributeTrailing;
    rightCol.spacing = 5.0;

    NSView *hSpacer = [[NSView alloc] init];
    [hSpacer setContentHuggingPriority:1 forOrientation:NSLayoutConstraintOrientationHorizontal];

    NSStackView *headerRow = [NSStackView stackViewWithViews:@[ self.headerIconCircle, headerTextCol, hSpacer, rightCol ]];
    headerRow.orientation = NSUserInterfaceLayoutOrientationHorizontal;
    headerRow.alignment = NSLayoutAttributeCenterY;
    headerRow.spacing = 10.0;
    headerRow.translatesAutoresizingMaskIntoConstraints = NO;
    [headerCard addSubview:headerRow];
    [NSLayoutConstraint activateConstraints:@[
        [headerRow.topAnchor constraintEqualToAnchor:headerCard.topAnchor constant:11],
        [headerRow.bottomAnchor constraintEqualToAnchor:headerCard.bottomAnchor constant:-11],
        [headerRow.leadingAnchor constraintEqualToAnchor:headerCard.leadingAnchor constant:11],
        [headerRow.trailingAnchor constraintEqualToAnchor:headerCard.trailingAnchor constant:-11],
    ]];
    [mainStack addArrangedSubview:headerCard];
    [headerCard.widthAnchor constraintEqualToAnchor:mainStack.widthAnchor].active = YES;

    // 2. Setup Warning Card
    self.warningBox = [[StyledBoxView alloc] init];
    self.warningBox.cornerRadius = 10.0;
    self.warningBox.fillColor = [NSColor.systemOrangeColor colorWithAlphaComponent:0.12];
    self.warningBox.strokeColor = [NSColor.systemOrangeColor colorWithAlphaComponent:0.32];
    self.warningBox.translatesAutoresizingMaskIntoConstraints = NO;

    NSImageView *warnIcon = [[NSImageView alloc] init];
    warnIcon.image = SymbolImage(@"exclamationmark.triangle.fill", 12, NSFontWeightSemibold, NSColor.systemOrangeColor);
    self.warningTitleLabel = MakeLabel(@"需要运行一次升级脚本以支持界面控制", 11.5, NSFontWeightSemibold, NSColor.labelColor);
    NSStackView *warnTop = [NSStackView stackViewWithViews:@[ warnIcon, self.warningTitleLabel ]];
    warnTop.orientation = NSUserInterfaceLayoutOrientationHorizontal;
    warnTop.spacing = 5.0;

    NSTextField *warnSub = MakeLabel(@"在终端执行安装命令后即可免密码实时切换：", 10.5, NSFontWeightRegular, NSColor.secondaryLabelColor);
    NSButton *copyBtn = [NSButton buttonWithTitle:@"复制安装命令" target:self action:@selector(copyInstallCmdAction:)];
    copyBtn.controlSize = NSControlSizeSmall;
    copyBtn.bezelStyle = NSBezelStyleRounded;

    NSTextField *cmdPreview = MakeLabel(@"sudo .../install.sh", 10.5, NSFontWeightRegular, NSColor.secondaryLabelColor);
    cmdPreview.font = [NSFont monospacedSystemFontOfSize:10.5 weight:NSFontWeightRegular];
    NSView *wSpacer = [[NSView alloc] init];
    [wSpacer setContentHuggingPriority:1 forOrientation:NSLayoutConstraintOrientationHorizontal];
    NSStackView *warnBottom = [NSStackView stackViewWithViews:@[ cmdPreview, wSpacer, copyBtn ]];
    warnBottom.orientation = NSUserInterfaceLayoutOrientationHorizontal;
    warnBottom.alignment = NSLayoutAttributeCenterY;

    NSStackView *warnStack = [NSStackView stackViewWithViews:@[ warnTop, warnSub, warnBottom ]];
    warnStack.orientation = NSUserInterfaceLayoutOrientationVertical;
    warnStack.alignment = NSLayoutAttributeLeading;
    warnStack.spacing = 5.0;
    warnStack.translatesAutoresizingMaskIntoConstraints = NO;
    [self.warningBox addSubview:warnStack];
    [NSLayoutConstraint activateConstraints:@[
        [warnStack.topAnchor constraintEqualToAnchor:self.warningBox.topAnchor constant:9],
        [warnStack.bottomAnchor constraintEqualToAnchor:self.warningBox.bottomAnchor constant:-9],
        [warnStack.leadingAnchor constraintEqualToAnchor:self.warningBox.leadingAnchor constant:10],
        [warnStack.trailingAnchor constraintEqualToAnchor:self.warningBox.trailingAnchor constant:-10],
        [warnBottom.widthAnchor constraintEqualToAnchor:warnStack.widthAnchor],
    ]];
    [mainStack addArrangedSubview:self.warningBox];
    [self.warningBox.widthAnchor constraintEqualToAnchor:mainStack.widthAnchor].active = YES;

    // 3. Feedback Banner
    self.bannerBox = [[StyledBoxView alloc] init];
    self.bannerBox.cornerRadius = 8.0;
    self.bannerBox.fillColor = [NSColor.systemBlueColor colorWithAlphaComponent:0.12];
    self.bannerBox.translatesAutoresizingMaskIntoConstraints = NO;
    self.bannerLabel = MakeLabel(@"", 11.0, NSFontWeightMedium, NSColor.labelColor);
    self.bannerLabel.lineBreakMode = NSLineBreakByWordWrapping;
    self.bannerLabel.maximumNumberOfLines = 2;
    self.bannerLabel.translatesAutoresizingMaskIntoConstraints = NO;
    [self.bannerBox addSubview:self.bannerLabel];
    [NSLayoutConstraint activateConstraints:@[
        [self.bannerLabel.topAnchor constraintEqualToAnchor:self.bannerBox.topAnchor constant:6],
        [self.bannerLabel.bottomAnchor constraintEqualToAnchor:self.bannerBox.bottomAnchor constant:-6],
        [self.bannerLabel.leadingAnchor constraintEqualToAnchor:self.bannerBox.leadingAnchor constant:10],
        [self.bannerLabel.trailingAnchor constraintEqualToAnchor:self.bannerBox.trailingAnchor constant:-10],
    ]];
    [mainStack addArrangedSubview:self.bannerBox];
    [self.bannerBox.widthAnchor constraintEqualToAnchor:mainStack.widthAnchor].active = YES;

    // 4. Mode Selector
    NSTextField *modeHeader = MakeLabel(@"运行模式", 11.5, NSFontWeightSemibold, NSColor.secondaryLabelColor);
    [mainStack addArrangedSubview:modeHeader];

    ModeTileButton *bAuto = [[ModeTileButton alloc] initWithMode:ControlModeAuto target:self action:@selector(modeTileClicked:)];
    ModeTileButton *bOn = [[ModeTileButton alloc] initWithMode:ControlModeAlwaysOn target:self action:@selector(modeTileClicked:)];
    ModeTileButton *bOff = [[ModeTileButton alloc] initWithMode:ControlModeAlwaysOff target:self action:@selector(modeTileClicked:)];
    self.popoverModeButtons = @[ bAuto, bOn, bOff ];

    NSStackView *modeRow = [NSStackView stackViewWithViews:self.popoverModeButtons];
    modeRow.orientation = NSUserInterfaceLayoutOrientationHorizontal;
    modeRow.distribution = NSStackViewDistributionFillEqually;
    modeRow.spacing = 8.0;
    [mainStack addArrangedSubview:modeRow];
    [modeRow.widthAnchor constraintEqualToAnchor:mainStack.widthAnchor].active = YES;

    self.modeDescLabel = MakeLabel(ModeDescription(ControlModeAuto), 11.0, NSFontWeightRegular, NSColor.secondaryLabelColor);
    self.modeDescLabel.lineBreakMode = NSLineBreakByWordWrapping;
    self.modeDescLabel.maximumNumberOfLines = 2;
    self.modeDescLabel.preferredMaxLayoutWidth = 320;
    [mainStack addArrangedSubview:self.modeDescLabel];

    // 5. Behavior Settings Card
    StyledBoxView *behaviorCard = [[StyledBoxView alloc] init];
    behaviorCard.cornerRadius = 10.0;
    behaviorCard.fillColor = [NSColor.labelColor colorWithAlphaComponent:0.04];
    behaviorCard.translatesAutoresizingMaskIntoConstraints = NO;

    self.unplugSleepSwitch = [[NSSwitch alloc] init];
    self.unplugSleepSwitch.controlSize = NSControlSizeSmall;
    self.unplugSleepSwitch.target = self;
    self.unplugSleepSwitch.action = @selector(unplugSleepChanged:);
    NSView *unplugRow = [self makeToggleRowWithTitle:@"合盖拔电时立即休眠"
                                            subtitle:@"合盖拔电后自动进入休眠，装包不发热"
                                       controlWidget:self.unplugSleepSwitch];

    self.debounceSegment = [NSSegmentedControl segmentedControlWithLabels:@[ @"0秒", @"3秒", @"5秒", @"10秒" ]
                                                             trackingMode:NSSegmentSwitchTrackingSelectOne
                                                                   target:self
                                                                   action:@selector(debounceChanged:)];
    self.debounceSegment.controlSize = NSControlSizeSmall;
    self.debounceSegment.segmentStyle = NSSegmentStyleAutomatic;
    NSView *debounceRow = [self makeToggleRowWithTitle:@"拔电防抖延迟"
                                              subtitle:@"防 PD 充电器握手闪断误休眠"
                                         controlWidget:self.debounceSegment];

    NSStackView *behaviorStack = [NSStackView stackViewWithViews:@[ unplugRow, debounceRow ]];
    behaviorStack.orientation = NSUserInterfaceLayoutOrientationVertical;
    behaviorStack.spacing = 10.0;
    behaviorStack.translatesAutoresizingMaskIntoConstraints = NO;
    [behaviorCard addSubview:behaviorStack];
    [NSLayoutConstraint activateConstraints:@[
        [behaviorStack.topAnchor constraintEqualToAnchor:behaviorCard.topAnchor constant:10],
        [behaviorStack.bottomAnchor constraintEqualToAnchor:behaviorCard.bottomAnchor constant:-10],
        [behaviorStack.leadingAnchor constraintEqualToAnchor:behaviorCard.leadingAnchor constant:11],
        [behaviorStack.trailingAnchor constraintEqualToAnchor:behaviorCard.trailingAnchor constant:-11],
        [unplugRow.widthAnchor constraintEqualToAnchor:behaviorStack.widthAnchor],
        [debounceRow.widthAnchor constraintEqualToAnchor:behaviorStack.widthAnchor],
    ]];
    [mainStack addArrangedSubview:behaviorCard];
    [behaviorCard.widthAnchor constraintEqualToAnchor:mainStack.widthAnchor].active = YES;

    // 6. Official WidgetKit Guide & Login Auto-Start Card
    StyledBoxView *uiCard = [[StyledBoxView alloc] init];
    uiCard.cornerRadius = 10.0;
    uiCard.fillColor = [NSColor.labelColor colorWithAlphaComponent:0.04];
    uiCard.translatesAutoresizingMaskIntoConstraints = NO;

    NSImageView *wkIcon = [[NSImageView alloc] init];
    wkIcon.image = SymbolImage(@"square.grid.2x2.fill", 13.0, NSFontWeightMedium, NSColor.controlAccentColor);
    NSTextField *wkTitle = MakeLabel(@"macOS 官方桌面小组件（小号 / 中号）", 12.0, NSFontWeightMedium, NSColor.labelColor);
    NSStackView *wkHead = [NSStackView stackViewWithViews:@[ wkIcon, wkTitle ]];
    wkHead.orientation = NSUserInterfaceLayoutOrientationHorizontal;
    wkHead.alignment = NSLayoutAttributeCenterY;
    wkHead.spacing = 6.0;

    NSTextField *wkDesc = MakeLabel(@"右键桌面空白处 →「编辑小组件…」→ 搜索「合盖防休眠」，即可自由拖放到桌面任意位置或通知中心。",
                                    10.5, NSFontWeightRegular, NSColor.secondaryLabelColor);
    wkDesc.lineBreakMode = NSLineBreakByWordWrapping;
    wkDesc.maximumNumberOfLines = 3;
    wkDesc.preferredMaxLayoutWidth = 298;

    NSBox *sep = [[NSBox alloc] init];
    sep.boxType = NSBoxSeparator;

    self.loginStartSwitch = [[NSSwitch alloc] init];
    self.loginStartSwitch.controlSize = NSControlSizeSmall;
    self.loginStartSwitch.target = self;
    self.loginStartSwitch.action = @selector(loginStartChanged:);
    NSView *loginRow = [self makeToggleRowWithTitle:@"登录时自动启动菜单栏图标"
                                           subtitle:@"保证小组件点击与插拔电实时同步刷新"
                                      controlWidget:self.loginStartSwitch];

    NSStackView *uiStack = [NSStackView stackViewWithViews:@[ wkHead, wkDesc, sep, loginRow ]];
    uiStack.orientation = NSUserInterfaceLayoutOrientationVertical;
    uiStack.alignment = NSLayoutAttributeLeading;
    uiStack.spacing = 8.0;
    uiStack.translatesAutoresizingMaskIntoConstraints = NO;
    [uiCard addSubview:uiStack];
    [NSLayoutConstraint activateConstraints:@[
        [uiStack.topAnchor constraintEqualToAnchor:uiCard.topAnchor constant:10],
        [uiStack.bottomAnchor constraintEqualToAnchor:uiCard.bottomAnchor constant:-10],
        [uiStack.leadingAnchor constraintEqualToAnchor:uiCard.leadingAnchor constant:11],
        [uiStack.trailingAnchor constraintEqualToAnchor:uiCard.trailingAnchor constant:-11],
        [sep.widthAnchor constraintEqualToAnchor:uiStack.widthAnchor],
        [loginRow.widthAnchor constraintEqualToAnchor:uiStack.widthAnchor],
    ]];
    [mainStack addArrangedSubview:uiCard];
    [uiCard.widthAnchor constraintEqualToAnchor:mainStack.widthAnchor].active = YES;

    // 7. Recent Logs
    self.logsToggleBtn = [NSButton buttonWithTitle:@"▸ 最近状态日志" target:self action:@selector(toggleLogsAction:)];
    self.logsToggleBtn.bordered = NO;
    self.logsToggleBtn.font = [NSFont systemFontOfSize:11.5 weight:NSFontWeightMedium];
    self.logsToggleBtn.contentTintColor = NSColor.secondaryLabelColor;
    [mainStack addArrangedSubview:self.logsToggleBtn];

    self.logsTextView = MakeLabel(@"", 9.5, NSFontWeightRegular, NSColor.secondaryLabelColor);
    self.logsTextView.font = [NSFont monospacedSystemFontOfSize:9.5 weight:NSFontWeightRegular];
    self.logsTextView.lineBreakMode = NSLineBreakByCharWrapping;
    self.logsTextView.maximumNumberOfLines = 10;
    self.logsTextView.preferredMaxLayoutWidth = 318;
    self.logsTextView.selectable = YES;
    self.logsTextView.hidden = YES;
    [mainStack addArrangedSubview:self.logsTextView];

    // 8. Footer Bar
    NSButton *openLogBtn = [NSButton buttonWithTitle:@"完整日志" target:self action:@selector(openLogAction:)];
    openLogBtn.bordered = NO;
    openLogBtn.font = [NSFont systemFontOfSize:11.5 weight:NSFontWeightRegular];
    openLogBtn.image = SymbolImage(@"doc.text", 11.0, NSFontWeightRegular, nil);
    openLogBtn.imagePosition = NSImageLeft;

    NSButton *refreshBtn = [NSButton buttonWithTitle:@"刷新小组件" target:self action:@selector(refreshAction:)];
    refreshBtn.bordered = NO;
    refreshBtn.font = [NSFont systemFontOfSize:11.5 weight:NSFontWeightRegular];
    refreshBtn.image = SymbolImage(@"arrow.clockwise", 11.0, NSFontWeightRegular, nil);
    refreshBtn.imagePosition = NSImageLeft;

    NSView *fSpacer = [[NSView alloc] init];
    [fSpacer setContentHuggingPriority:1 forOrientation:NSLayoutConstraintOrientationHorizontal];

    NSButton *quitBtn = [NSButton buttonWithTitle:@"退出菜单栏" target:self action:@selector(quitAction:)];
    quitBtn.bordered = NO;
    quitBtn.font = [NSFont systemFontOfSize:11.5 weight:NSFontWeightRegular];
    quitBtn.contentTintColor = NSColor.secondaryLabelColor;
    quitBtn.toolTip = @"退出菜单栏图标，后台自动切换服务仍会持续生效";

    NSStackView *footer = [NSStackView stackViewWithViews:@[ openLogBtn, refreshBtn, fSpacer, quitBtn ]];
    footer.orientation = NSUserInterfaceLayoutOrientationHorizontal;
    footer.alignment = NSLayoutAttributeCenterY;
    footer.spacing = 12.0;
    [mainStack addArrangedSubview:footer];
    [footer.widthAnchor constraintEqualToAnchor:mainStack.widthAnchor].active = YES;

    self.popoverVC.view = root;

    self.popover = [[NSPopover alloc] init];
    self.popover.behavior = NSPopoverBehaviorTransient;
    self.popover.animates = YES;
    self.popover.contentViewController = self.popoverVC;
}

- (NSView *)makeToggleRowWithTitle:(NSString *)title subtitle:(NSString *)subtitle controlWidget:(NSView *)widget {
    NSTextField *tLabel = MakeLabel(title, 12.5, NSFontWeightMedium, NSColor.labelColor);
    NSView *leftView = tLabel;
    if (subtitle.length > 0) {
        NSTextField *sLabel = MakeLabel(subtitle, 10.0, NSFontWeightRegular, NSColor.secondaryLabelColor);
        NSStackView *col = [NSStackView stackViewWithViews:@[ tLabel, sLabel ]];
        col.orientation = NSUserInterfaceLayoutOrientationVertical;
        col.alignment = NSLayoutAttributeLeading;
        col.spacing = 1.5;
        leftView = col;
    }

    NSView *spacer = [[NSView alloc] init];
    [spacer setContentHuggingPriority:1 forOrientation:NSLayoutConstraintOrientationHorizontal];

    NSStackView *row = [NSStackView stackViewWithViews:@[ leftView, spacer, widget ]];
    row.orientation = NSUserInterfaceLayoutOrientationHorizontal;
    row.alignment = NSLayoutAttributeCenterY;
    row.spacing = 8.0;
    return row;
}

// MARK: - Update UI

- (void)updateAllUI {
    BOOL awake = [self isKeepAwakeActive];
    NSColor *accent = awake ? NSColor.systemGreenColor : NSColor.systemIndigoColor;
    NSString *statusSym = awake ? @"cup.and.saucer.fill" : @"moon.zzz.fill";
    NSString *powerSym = (self.powerSource == PowerSourceAC) ? @"bolt.fill" : @"battery.75";
    NSColor *powerColor = (self.powerSource == PowerSourceAC) ? NSColor.systemGreenColor : NSColor.systemOrangeColor;

    NSStatusBarButton *statusBtn = self.statusItem.button;
    if (statusBtn) {
        NSImage *img = SymbolImage(awake ? @"cup.and.saucer.fill" : @"moon.zzz", 14.0, NSFontWeightMedium, nil);
        img.template = YES;
        statusBtn.image = img;
        statusBtn.toolTip = [NSString stringWithFormat:@"%@（%@ · %@）",
                             [self activeStatusTitle], ModeShortTitle(self.mode), [self powerBadgeText]];
    }

    self.headerIconCircle.fillColor = [accent colorWithAlphaComponent:0.16];
    self.headerIconView.image = SymbolImage(statusSym, 18.0, NSFontWeightSemibold, accent);
    self.headerTitleLabel.stringValue = [self activeStatusTitle];
    self.headerDot.fillColor = accent;
    self.headerSubLabel.stringValue = [self activeStatusDetail];

    self.powerPillIcon.image = SymbolImage(powerSym, 10.5, NSFontWeightSemibold, powerColor);
    self.powerPillLabel.stringValue = [self powerBadgeText];

    BOOL daemonOK = (self.daemonPid > 0);
    self.daemonDot.fillColor = daemonOK ? NSColor.systemGreenColor : NSColor.systemRedColor;
    self.daemonStatusLabel.stringValue = daemonOK ? @"后台运行中" : @"后台未启动";

    BOOL needSetup = (!daemonOK || !self.configWritable);
    self.warningBox.hidden = !needSetup;
    if (needSetup) {
        self.warningTitleLabel.stringValue = daemonOK
            ? @"需要升级后台服务以支持免密界面控制"
            : @"后台守护进程尚未启动";
    }

    self.bannerBox.hidden = (self.bannerMessage.length == 0);
    self.bannerLabel.stringValue = self.bannerMessage ?: @"";

    for (ModeTileButton *btn in self.popoverModeButtons) {
        btn.selectedState = (btn.mode == self.mode);
    }
    self.modeDescLabel.stringValue = ModeDescription(self.mode);

    self.unplugSleepSwitch.state = self.sleepOnUnplug ? NSControlStateValueOn : NSControlStateValueOff;
    NSInteger segIdx = 1;
    if (self.debounceSeconds == 0) segIdx = 0;
    else if (self.debounceSeconds <= 3) segIdx = 1;
    else if (self.debounceSeconds <= 5) segIdx = 2;
    else segIdx = 3;
    self.debounceSegment.selectedSegment = segIdx;
    self.loginStartSwitch.state = self.launchAtLogin ? NSControlStateValueOn : NSControlStateValueOff;

    self.logsToggleBtn.title = self.logsExpanded ? @"▾ 最近状态日志" : @"▸ 最近状态日志";
    self.logsTextView.hidden = !self.logsExpanded;
    self.logsTextView.stringValue = (self.recentLogs.count == 0)
        ? @"暂无日志记录"
        : [self.recentLogs componentsJoinedByString:@"\n"];
}

// MARK: - Actions

- (void)modeTileClicked:(ModeTileButton *)sender {
    self.mode = sender.mode;
    [self updateAllUI];
    [self saveConfigAndNotify];
}

- (void)menuSelectMode:(NSMenuItem *)sender {
    self.mode = (ControlMode)sender.tag;
    [self updateAllUI];
    [self saveConfigAndNotify];
}

- (void)unplugSleepChanged:(NSSwitch *)sender {
    self.sleepOnUnplug = (sender.state == NSControlStateValueOn);
    [self saveConfigAndNotify];
}

- (void)debounceChanged:(NSSegmentedControl *)sender {
    NSInteger map[] = { 0, 3, 5, 10 };
    NSInteger idx = sender.selectedSegment;
    if (idx >= 0 && idx < 4) {
        self.debounceSeconds = map[idx];
        [self saveConfigAndNotify];
    }
}

- (void)loginStartChanged:(NSSwitch *)sender {
    BOOL enable = (sender.state == NSControlStateValueOn);
    NSString *agentPath = [self loginAgentPath];
    NSFileManager *fm = [NSFileManager defaultManager];

    if (enable) {
        NSString *dir = [agentPath stringByDeletingLastPathComponent];
        [fm createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
        NSDictionary *plist = @{
            @"Label": kAgentLabel,
            @"ProgramArguments": @[ [self currentExecPath] ],
            @"RunAtLoad": @YES,
            @"KeepAlive": @NO,
            @"ProcessType": @"Interactive",
        };
        if ([plist writeToFile:agentPath atomically:YES]) {
            self.launchAtLogin = YES;
            [self showBanner:@"已开启登录后自动启动菜单栏图标"];
        } else {
            self.launchAtLogin = NO;
            [self showBanner:@"设置开机自启失败"];
        }
    } else {
        [fm removeItemAtPath:agentPath error:nil];
        self.launchAtLogin = NO;
        [self showBanner:@"已关闭开机自动启动"];
    }
}

- (void)toggleLogsAction:(id)sender {
    (void)sender;
    self.logsExpanded = !self.logsExpanded;
    if (self.logsExpanded) {
        [self loadRecentLogs];
    }
    [self updateAllUI];
}

- (void)copyInstallCmdAction:(id)sender {
    (void)sender;
    NSPasteboard *pb = [NSPasteboard generalPasteboard];
    [pb clearContents];
    [pb setString:kInstallCommand forType:NSPasteboardTypeString];
    [self showBanner:@"已复制安装/升级命令，请粘贴到终端执行"];
}

- (void)openLogAction:(id)sender {
    (void)sender;
    if ([[NSFileManager defaultManager] fileExistsAtPath:kLogPath]) {
        [[NSWorkspace sharedWorkspace] openURL:[NSURL fileURLWithPath:kLogPath]];
    } else {
        [self showBanner:@"日志文件尚未生成"];
    }
}

- (void)refreshAction:(id)sender {
    (void)sender;
    [self refreshAllAndReloadWidgets:YES];
    [self showBanner:@"已刷新状态与桌面小组件"];
}

- (void)quitAction:(id)sender {
    (void)sender;
    [NSApp terminate:nil];
}

@end

int main(int argc, const char *argv[]) {
    (void)argc; (void)argv;
    @autoreleasepool {
        NSApplication *app = [NSApplication sharedApplication];
        AppController *controller = [[AppController alloc] init];
        app.delegate = controller;
        [app run];
    }
    return 0;
}
