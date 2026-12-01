// The application: menus, the Settings window, opening repositories in windows and tabs, and the
// repositories reopened at launch.

#import "MacUI.h"

static MGAppDelegate* g_app;  // NSApplication keeps its delegate weakly

MGAppDelegate* App() { return g_app; }

int main(int argc, const char* argv[]) {
    (void)argc;
    (void)argv;
    @autoreleasepool {
        NSApplication* app = [NSApplication sharedApplication];
        g_app = [[MGAppDelegate alloc] init];
        app.delegate = g_app;
        [app setActivationPolicy:NSApplicationActivationPolicyRegular];
        [app run];
    }
    return 0;
}

// ---------------------------------------------------------------- menus

static NSMenuItem* Item(NSMenu* m, NSString* title, SEL action, NSString* key,
                        NSEventModifierFlags mods = NSEventModifierFlagCommand) {
    NSMenuItem* i = [m addItemWithTitle:title action:action keyEquivalent:key ? key : @""];
    if (key) i.keyEquivalentModifierMask = mods;
    return i;
}

static NSMenu* Submenu(NSMenu* parent, NSString* title) {
    NSMenu* m = [[NSMenu alloc] initWithTitle:title];
    [parent addItemWithTitle:title action:nil keyEquivalent:@""].submenu = m;
    return m;
}

static constexpr NSEventModifierFlags kCmd = NSEventModifierFlagCommand, kShift = NSEventModifierFlagShift,
                                      kOpt = NSEventModifierFlagOption, kCtrl = NSEventModifierFlagControl;

// ---------------------------------------------------------------- the application

@implementation MGAppDelegate {
    NSMutableArray<MGRepoWindowController*>* _windows;
    NSMutableArray<MGRepoWindowController*>* _closing;  // closed a moment ago (see windowClosed:)
    NSMenu* _recent;
}

- (instancetype)init {
    if ((self = [super init])) {
        _windows = [NSMutableArray array];
        _closing = [NSMutableArray array];
    }
    return self;
}

- (void)applicationWillFinishLaunching:(NSNotification*)note {
    InstallMainDispatcher();
    AppSettings().Load();
    ApplyAppearance();
    NSApp.mainMenu = [self mainMenu];
}

- (void)applicationDidFinishLaunching:(NSNotification*)note {
    std::thread([] { GitVersion(); }).detach();  // the first git call is the slow one
    [self restoreTabs];
    if (!EnvVar("MANGROVE_SNAPSHOT").empty()) [self snapshotStep:0 tries:0];
    if (!EnvVar("MANGROVE_TABTEST").empty())
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            [self tabTestStep:0];
        });
}

- (BOOL)applicationShouldTerminateAfterLastWindowClosed:(NSApplication*)app {
    return NO;
}

// The Dock icon with no window open: the repositories of the last window closed come back, as at launch.
- (BOOL)applicationShouldHandleReopen:(NSApplication*)app hasVisibleWindows:(BOOL)visible {
    [self settleClosedWindows];
    if (!visible && _windows.count == 0) [self restoreTabs];
    return YES;
}

- (BOOL)applicationSupportsSecureRestorableState:(NSApplication*)app {
    return YES;
}

- (void)applicationWillTerminate:(NSNotification*)note {
    [self settleClosedWindows];
    [self saveSettings];
}

- (void)application:(NSApplication*)app openURLs:(NSArray<NSURL*>*)urls {
    MGRepoWindowController* origin = [self keyController];
    for (NSURL* u in urls) {
        NSNumber* dir = nil;
        [u getResourceValue:&dir forKey:NSURLIsDirectoryKey error:nil];
        if (dir.boolValue) [self openRepository:u.path from:origin];
    }
}

// The repositories open when Mangrove quit, as tabs of one window.
- (void)restoreTabs {
    // A copy: a window that becomes key saves the settings, which rewrites the list.
    const std::vector<std::wstring> tabs = AppSettings().restoreTabs ? AppSettings().tabs : std::vector<std::wstring>();
    const int activeTab = AppSettings().activeTab;
    MGRepoWindowController* opened = _windows.lastObject;  // a folder opened at launch
    NSWindow* anchor = opened.window;
    MGRepoWindowController* active = nil;
    for (size_t i = 0; i < tabs.size(); ++i) {
        NSString* path = NS(tabs[i]);
        if (!DirExists(tabs[i]) || [self controllerFor:path]) continue;
        MGRepoWindowController* c = [self newController:path];
        if (anchor) [anchor.tabGroup addWindow:c.window];
        else {
            [c showWindow:nil];
            anchor = c.window;
        }
        if ((int)i == activeTab) active = c;
    }
    if (!anchor) {
        MGRepoWindowController* c = [self newController:nil];
        [c showWindow:nil];
        active = c;
    }
    MGRepoWindowController* front = opened ? opened : active;
    if (front) [front.window makeKeyAndOrderFront:nil];
}

- (MGRepoWindowController*)newController:(NSString*)path {
    MGRepoWindowController* c = [[MGRepoWindowController alloc] initWithPath:path];
    [_windows addObject:c];
    return c;
}

- (MGRepoWindowController*)keyController {
    id c = NSApp.keyWindow.windowController;
    if (![c isKindOfClass:MGRepoWindowController.class]) c = NSApp.mainWindow.windowController;
    return [c isKindOfClass:MGRepoWindowController.class] ? c : nil;
}

- (MGRepoWindowController*)controllerFor:(NSString*)path {
    const std::wstring p = NormalizePath(WS(path.stringByStandardizingPath));
    for (MGRepoWindowController* c in _windows) {
        if ([_closing containsObject:c]) continue;
        const RepoSession* s = c.session;
        if (s && (s->path == p || (s->data && s->data->root == p))) return c;
    }
    return nil;
}

- (void)openRepository:(NSString*)path from:(MGRepoWindowController*)origin {
    path = path.stringByStandardizingPath;
    if (MGRepoWindowController* open = [self controllerFor:path]) {
        [open.window makeKeyAndOrderFront:nil];
        return;
    }
    if (origin && !origin.session) {  // the start page becomes the repository
        [origin openRepository:path];
        [origin.window makeKeyAndOrderFront:nil];
        return;
    }
    MGRepoWindowController* c = [self newController:path];
    if (origin.window.visible) [origin.window addTabbedWindow:c.window ordered:NSWindowAbove];
    [c.window makeKeyAndOrderFront:nil];
}

- (void)closeRepository:(NSString*)path {
    if (MGRepoWindowController* c = [self controllerFor:path]) [c.window close];
}

// The close button closes a window with all its tabs, one after the other. Once they all did, the closed ones are
// forgotten while other windows stay open; when none is left, the tabs to reopen stay as they were: closing the last
// window keeps the session, as quitting does (and as closing the window does on Windows and Linux).
- (void)windowClosed:(MGRepoWindowController*)controller {
    [_closing addObject:controller];
    if (_closing.count > 1) return;  // already on its way
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.3 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        [self settleClosedWindows];
    });
}

- (void)settleClosedWindows {
    if (!_closing.count) return;
    [_windows removeObjectsInArray:_closing];
    [_closing removeAllObjects];
    [self saveSettings];
}

- (void)saveSettings {
    Settings& s = AppSettings();
    if (_closing.count || !_windows.count) {  // windows closing, or none left: the tabs to reopen stay
        s.Save();
        return;
    }
    s.tabs.clear();
    s.activeTab = 0;
    NSWindow* key = NSApp.keyWindow ? NSApp.keyWindow : NSApp.mainWindow;
    NSMutableSet<NSWindow*>* seen = [NSMutableSet set];
    auto add = [&](NSWindow* w) {
        if ([seen containsObject:w]) return;
        [seen addObject:w];
        MGRepoWindowController* c = [w.windowController isKindOfClass:MGRepoWindowController.class] ? w.windowController : nil;
        if (!c || ![_windows containsObject:c] || !c.session) return;
        if (w == key) s.activeTab = (int)s.tabs.size();
        s.tabs.push_back(c.session->path);
    };
    for (NSWindow* w in NSApp.orderedWindows) {  // front to back, each with its tabs in order
        NSArray<NSWindow*>* tabs = w.tabbedWindows;
        if (tabs) for (NSWindow* t in tabs) add(t);
        else add(w);
    }
    for (MGRepoWindowController* c in _windows) add(c.window);  // minimized windows
    s.Save();
}

// ---- the tabs of the previous session (test)

// MANGROVE_TABTEST: the repositories saved as tabs reopen in one window. The close button closes the tab on screen
// (AppKit closes only that one): with another tab open it is forgotten, the last one stays saved, and the Dock icon
// reopens it; quitting keeps every tab. Each step is logged ("tabtest: ..."), then the app quits, and
// tools/uitest/mac-tabs.sh checks the log and the settings file.
- (int)openRepositories {
    int n = 0;
    for (MGRepoWindowController* c in _windows) n += c.session && ![_closing containsObject:c];
    return n;
}

- (void)tabTestClose {
    for (MGRepoWindowController* c in _windows) {
        if ([_closing containsObject:c]) continue;
        NSWindow* shown = c.window.tabGroup.selectedWindow ? c.window.tabGroup.selectedWindow : c.window;
        [[shown standardWindowButton:NSWindowCloseButton] performClick:nil];
        return;
    }
}

- (void)tabTestStep:(int)step {
    static std::vector<std::wstring> saved;  // the tabs at launch
    void (^after)(int) = ^(int next) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            [self tabTestStep:next];
        });
    };
    const int open = [self openRepositories], kept = (int)AppSettings().tabs.size();
    switch (step) {
    case 0: {
        saved = AppSettings().tabs;
        NSWindow* w = _windows.firstObject.window;
        NSLog(@"tabtest: restored %d repositories in %lu tabs", open, (unsigned long)std::max<NSUInteger>(1, w.tabbedWindows.count));
        [self tabTestClose];
        after(1);
        return;
    }
    case 1:
        NSLog(@"tabtest: after closing a tab %d repositories are open, %d saved", open, kept);
        [self tabTestClose];
        after(2);
        return;
    case 2:
        NSLog(@"tabtest: after closing the last one %d repositories are open, %d saved", open, kept);
        [self applicationShouldHandleReopen:NSApp hasVisibleWindows:NO];  // the Dock icon
        after(3);
        return;
    case 3:
        NSLog(@"tabtest: the Dock icon reopened %d repositories", open);
        for (const std::wstring& p : saved) [self openRepository:NS(p) from:[self keyController]];
        after(4);
        return;
    default:
        NSLog(@"tabtest: quitting with %d repositories open", open);
        [NSApp terminate:nil];
    }
}

// ---- UI snapshots

// MANGROVE_SNAPSHOT=<folder>: pictures of the first window at a few steps (the uncommitted changes, a
// commit, a diff unified and side by side) as PNG files, then quit. The CI smoke test of the interface.
static BOOL SaveViewImage(NSView* v, NSString* path) {
    if (!v || NSIsEmptyRect(v.bounds)) return NO;
    NSBitmapImageRep* rep = [v bitmapImageRepForCachingDisplayInRect:v.bounds];
    if (!rep) return NO;
    [v cacheDisplayInRect:v.bounds toBitmapImageRep:rep];
    return [[rep representationUsingType:NSBitmapImageFileTypePNG properties:@{}] writeToFile:path atomically:YES];
}

static void MarkReady(NSWindow* w, NSString* base) {
    [[NSString stringWithFormat:@"%ld", (long)w.windowNumber] writeToFile:[base stringByAppendingPathExtension:@"ready"]
                                                                atomically:YES
                                                                  encoding:NSUTF8StringEncoding
                                                                     error:nil];
}

// The tables of a view and how many rows they show, for the log.
static void CountRows(NSView* v, NSMutableArray<NSString*>* out) {
    if ([v isKindOfClass:NSTableView.class]) [out addObject:[NSString stringWithFormat:@"%@ %ld rows", v.className, (long)((NSTableView*)v).numberOfRows]];
    for (NSView* sub in v.subviews) CountRows(sub, out);
}

// The whole window as the views draw it, then each pane by itself: the system draws the glass of the sidebar
// and of the inspector (macOS 26) outside the views, so the whole-window picture leaves them empty. A
// "<name>.ready" file, holding the window's number, tells the test script to take real screenshots now (of the
// screen, and of that window).
- (void)snapshot:(NSString*)name {
    NSWindow* w = _windows.firstObject.window;
    NSString* dir = NS(EnvVar("MANGROVE_SNAPSHOT"));
    NSString* base = [dir stringByAppendingPathComponent:name.stringByDeletingPathExtension];
    const BOOL ok = SaveViewImage(w.contentView.superview ? w.contentView.superview : w.contentView, [base stringByAppendingPathExtension:@"png"]);
    NSMutableArray<NSString*>* rows = [NSMutableArray array];
    if ([w.contentViewController isKindOfClass:NSSplitViewController.class]) {
        NSArray<NSString*>* names = @[ @"sidebar", @"center", @"details" ];
        NSArray<NSSplitViewItem*>* items = ((NSSplitViewController*)w.contentViewController).splitViewItems;
        for (NSUInteger k = 0; k < items.count && k < names.count; ++k) {
            NSView* pane = items[k].viewController.view;
            SaveViewImage(pane, [NSString stringWithFormat:@"%@-%@.png", base, names[k]]);
            CountRows(pane, rows);
        }
    }
    MarkReady(w, base);
    NSLog(@"snapshot %@: %@; %@", name, ok ? @"saved" : @"FAILED", [rows componentsJoinedByString:@", "]);
}

- (void)snapshotWindow:(NSWindow*)w name:(NSString*)name {
    NSString* base = [NS(EnvVar("MANGROVE_SNAPSHOT")) stringByAppendingPathComponent:name.stringByDeletingPathExtension];
    const BOOL ok = SaveViewImage(w.contentView.superview ? w.contentView.superview : w.contentView, [base stringByAppendingPathExtension:@"png"]);
    MarkReady(w, base);
    NSLog(@"snapshot %@: %@", name, ok ? @"saved" : @"FAILED");
}

- (void)snapshotStep:(int)step tries:(int)tries {
    MGRepoWindowController* c = _windows.firstObject;
    RepoSession* s = c.session;
    void (^after)(double, int, int) = ^(double seconds, int nextStep, int nextTries) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(seconds * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            [self snapshotStep:nextStep tries:nextTries];
        });
    };
    if (!s || !s->data || s->loading || s->opBusy) {  // still loading
        if (tries >= 80) {
            NSLog(@"snapshots: the repository did not load: %@", s ? NS(s->error) : @"no repository window");
            [NSApp terminate:nil];
            return;
        }
        after(0.5, step, tries + 1);
        return;
    }
    // Each state is set, given time to load, pictured, then left on screen for the script's screenshot.
    switch (step) {
    case 0: {  // a big window in front, with the uncommitted changes selected
        NSWindow* w = c.window;
        [NSApp activateIgnoringOtherApps:YES];
        [w makeKeyAndOrderFront:nil];
        const NSRect vf = w.screen ? w.screen.visibleFrame : NSMakeRect(0, 0, 1440, 900);
        [w setFrame:NSMakeRect(vf.origin.x, vf.origin.y, std::min<CGFloat>(1440, vf.size.width), std::min<CGFloat>(900, vf.size.height))
            display:YES];
        after(1.5, 1, 0);
        return;
    }
    case 1:
        [self snapshot:@"1-changes.png"];
        after(3.0, 2, 0);
        return;
    case 2:  // a commit with its files
        [c selectCommit:s->data->headCommit];
        after(1.5, 3, 0);
        return;
    case 3:
        if (!s->details && tries < 20) {
            after(0.5, 3, tries + 1);
            return;
        }
        [self snapshot:@"2-commit.png"];
        after(3.0, 4, 0);
        return;
    case 4: {  // the diff of a modified file
        if (!s->status || s->status->unstaged.empty()) {
            after(0.1, 9, 0);
            return;
        }
        const FileChange* pick = &s->status->unstaged[0];
        for (const FileChange& f : s->status->unstaged)
            if (f.status == L'M') {
                pick = &f;
                break;
            }
        [c openDiff:1 path:pick->path];
        after(1.5, 5, 0);
        return;
    }
    case 5:
        if (!s->diff.diff && tries < 20) {
            after(0.5, 5, tries + 1);
            return;
        }
        [self snapshot:@"3-diff.png"];
        after(3.0, 6, 0);
        return;
    case 6:  // the other layout
        AppSettings().diffSplit = !AppSettings().diffSplit;
        [NSNotificationCenter.defaultCenter postNotificationName:MGSettingsChangedNotification object:nil];
        after(1.0, 7, 0);
        return;
    case 7:
        [self snapshot:@"4-diff-split.png"];
        after(3.0, 8, 0);
        return;
    case 8:
        AppSettings().diffSplit = !AppSettings().diffSplit;
        after(0.1, 10, 0);
        return;
    case 10: case 12: case 14: case 16: {  // the settings, pane by pane
        NSArray<NSString*>* panes = @[ @"general", @"appearance", @"git", @"integrations" ];
        [[MGPreferencesController shared] showPane:panes[(NSUInteger)(step - 10) / 2]];
        after(1.0, step + 1, 0);
        return;
    }
    case 11: case 13: case 15: case 17: {
        NSArray<NSString*>* names = @[ @"5-settings-general.png", @"6-settings-appearance.png", @"7-settings-git.png", @"8-settings-integrations.png" ];
        [self snapshotWindow:[MGPreferencesController shared].window name:names[(NSUInteger)(step - 11) / 2]];
        after(2.5, step + 1, 0);
        return;
    }
    case 18:  // the sheet that connects an account
        [[MGPreferencesController shared] openAddAccount];
        after(1.5, 19, 0);
        return;
    case 19: {
        NSWindow* sheet = [MGPreferencesController shared].sheetWindow;
        [self snapshotWindow:sheet ? sheet : [MGPreferencesController shared].window name:@"9-add-account.png"];
        after(2.5, 20, 0);
        return;
    }
    case 20:  // signing in with the browser: the code to enter on GitHub
        [[MGPreferencesController shared] showSignInSample];
        after(1.0, 21, 0);
        return;
    case 21: {
        NSWindow* sheet = [MGPreferencesController shared].sheetWindow;
        [self snapshotWindow:sheet ? sheet : [MGPreferencesController shared].window name:@"10-sign-in.png"];
        after(2.5, 22, 0);
        return;
    }
    case 22:
        [[MGPreferencesController shared] closeSheets];
        [[MGPreferencesController shared].window orderOut:nil];
        after(0.5, 23, 0);
        return;
    case 23:  // the clone sheet; the account has no token in the keychain: its list says so
        [c.window makeKeyAndOrderFront:nil];
        [c cloneRepository:nil];
        after(2.5, 24, 0);
        return;
    case 24: {
        NSWindow* sheet = c.window.attachedSheet;
        [self snapshotWindow:sheet ? sheet : c.window name:@"11-clone.png"];
        after(2.5, 25, 0);
        return;
    }
    case 25:
        if (NSWindow* sheet = c.window.attachedSheet) [c.window endSheet:sheet];
        after(0.5, 99, 0);
        return;
    default:
        NSLog(@"snapshots: done");
        [NSApp terminate:nil];
    }
}

// ---- commands

- (IBAction)newWindow:(id)sender {
    [[self newController:nil] showWindow:nil];
}

- (IBAction)newWindowForTab:(id)sender {
    MGRepoWindowController* c = [self newController:nil];
    NSWindow* key = [self keyController].window;
    if (key.visible) [key addTabbedWindow:c.window ordered:NSWindowAbove];
    [c.window makeKeyAndOrderFront:nil];
}

- (IBAction)openDocument:(id)sender {
    NSOpenPanel* panel = [NSOpenPanel openPanel];
    panel.canChooseDirectories = YES;
    panel.canChooseFiles = NO;
    panel.allowsMultipleSelection = YES;
    panel.prompt = @"Open";
    panel.message = @"Choose the folder of a Git repository.";
    MGRepoWindowController* origin = [self keyController];
    __weak NSOpenPanel* weakPanel = panel;
    void (^done)(NSModalResponse) = ^(NSModalResponse r) {
        if (r != NSModalResponseOK) return;
        for (NSURL* url in weakPanel.URLs) [self openRepository:url.path from:origin];
    };
    if (origin.window.visible) [panel beginSheetModalForWindow:origin.window completionHandler:done];
    else [panel beginWithCompletionHandler:done];
}

// Only with no window open: a window's controller answers first.
- (IBAction)cloneRepository:(id)sender {
    MGRepoWindowController* c = [self newController:nil];
    [c showWindow:nil];
    [c cloneRepository:sender];
}

- (void)openRecent:(NSMenuItem*)item {
    [self openRepository:item.representedObject from:[self keyController]];
}

- (void)clearRecent:(id)sender {
    AppSettings().recent.clear();
    AppSettings().Save();
}

- (IBAction)showSettings:(id)sender {
    [[MGPreferencesController shared] showWindow:nil];
}

- (IBAction)setPullMode:(NSMenuItem*)sender {
    AppSettings().pullMode = (int)sender.tag;
    AppSettings().Save();
    [NSNotificationCenter.defaultCenter postNotificationName:MGSettingsChangedNotification object:nil];
}

- (BOOL)validateMenuItem:(NSMenuItem*)item {
    if (item.action == @selector(setPullMode:)) item.state = item.tag == AppSettings().pullMode ? NSControlStateValueOn : NSControlStateValueOff;
    return YES;
}

// Open Recent, filled when it opens.
- (void)menuNeedsUpdate:(NSMenu*)menu {
    if (menu != _recent) return;
    [menu removeAllItems];
    const std::vector<std::wstring>& recent = AppSettings().recent;
    for (size_t i = 0; i < recent.size() && i < 15; ++i) {
        NSString* path = NS(recent[i]);
        NSMenuItem* it = [menu addItemWithTitle:path.lastPathComponent action:@selector(openRecent:) keyEquivalent:@""];
        it.target = self;
        it.representedObject = path;
        it.toolTip = path.stringByAbbreviatingWithTildeInPath;
        it.image = [NSWorkspace.sharedWorkspace iconForFile:path];
        it.image.size = NSMakeSize(16, 16);
    }
    if (menu.numberOfItems) [menu addItem:NSMenuItem.separatorItem];
    NSMenuItem* clear = [menu addItemWithTitle:@"Clear Menu" action:@selector(clearRecent:) keyEquivalent:@""];
    clear.target = self;
    clear.enabled = !recent.empty();
}

- (NSMenu*)mainMenu {
    NSMenu* bar = [[NSMenu alloc] initWithTitle:@"Main Menu"];

    NSMenu* app = Submenu(bar, @"Mangrove");
    Item(app, @"About Mangrove", @selector(orderFrontStandardAboutPanel:), nil);
    [app addItem:NSMenuItem.separatorItem];
    Item(app, @"Settings…", @selector(showSettings:), @",");
    [app addItem:NSMenuItem.separatorItem];
    NSMenu* services = Submenu(app, @"Services");
    NSApp.servicesMenu = services;
    [app addItem:NSMenuItem.separatorItem];
    Item(app, @"Hide Mangrove", @selector(hide:), @"h");
    Item(app, @"Hide Others", @selector(hideOtherApplications:), @"h", kCmd | kOpt);
    Item(app, @"Show All", @selector(unhideAllApplications:), nil);
    [app addItem:NSMenuItem.separatorItem];
    Item(app, @"Quit Mangrove", @selector(terminate:), @"q");

    NSMenu* file = Submenu(bar, @"File");
    Item(file, @"New Window", @selector(newWindow:), @"n");
    Item(file, @"New Tab", @selector(newWindowForTab:), @"t");
    Item(file, @"Open…", @selector(openDocument:), @"o");
    Item(file, @"Clone Repository…", @selector(cloneRepository:), @"o", kCmd | kShift);
    _recent = Submenu(file, @"Open Recent");
    _recent.delegate = self;
    [file addItem:NSMenuItem.separatorItem];
    Item(file, @"Close", @selector(performClose:), @"w");

    NSMenu* edit = Submenu(bar, @"Edit");
    Item(edit, @"Undo", @selector(undo:), @"z");
    Item(edit, @"Redo", @selector(redo:), @"z", kCmd | kShift);
    [edit addItem:NSMenuItem.separatorItem];
    Item(edit, @"Cut", @selector(cut:), @"x");
    Item(edit, @"Copy", @selector(copy:), @"c");
    Item(edit, @"Paste", @selector(paste:), @"v");
    Item(edit, @"Select All", @selector(selectAll:), @"a");
    [edit addItem:NSMenuItem.separatorItem];
    NSMenu* find = Submenu(edit, @"Find");
    Item(find, @"Find Commits…", @selector(focusSearch:), @"f");
    Item(find, @"Find Next", @selector(findNextMatch:), @"g");
    Item(find, @"Find Previous", @selector(findPreviousMatch:), @"g", kCmd | kShift);

    NSMenu* view = Submenu(bar, @"View");
    Item(view, @"Show Sidebar", @selector(toggleSidebar:), @"s", kCmd | kCtrl);
    Item(view, @"Hide Details", @selector(toggleDetails:), @"i", kCmd | kOpt);
    Item(view, @"Hide Toolbar", @selector(toggleToolbarShown:), @"t", kCmd | kOpt);
    Item(view, @"Customize Toolbar…", @selector(runToolbarCustomizationPalette:), nil);
    [view addItem:NSMenuItem.separatorItem];
    Item(view, @"History", @selector(showHistoryPage:), @"1");
    Item(view, @"Uncommitted Changes", @selector(showChangesPage:), @"2");
    Item(view, @"Current Branch Only", @selector(toggleHeadOnly:), @"b", kCmd | kOpt);
    [view addItem:NSMenuItem.separatorItem];
    Item(view, @"Unified Diff", @selector(setDiffLayout:), nil).tag = 0;
    Item(view, @"Side-by-Side Diff", @selector(setDiffLayout:), nil).tag = 1;
    [view addItem:NSMenuItem.separatorItem];
    Item(view, @"Enter Full Screen", @selector(toggleFullScreen:), @"f", kCmd | kCtrl);

    NSMenu* repo = Submenu(bar, @"Repository");
    Item(repo, @"Fetch", @selector(fetch:), @"f", kCmd | kShift);
    Item(repo, @"Pull", @selector(pull:), @"p", kCmd | kShift);
    Item(repo, @"Push", @selector(push:), @"p");
    [repo addItem:NSMenuItem.separatorItem];
    Item(repo, @"New Branch…", @selector(newBranch:), @"n", kCmd | kShift);
    Item(repo, @"Stash Changes", @selector(stash:), @"s", kCmd | kOpt);
    Item(repo, @"Pop Stash", @selector(popStash:), @"s", kCmd | kOpt | kShift);
    [repo addItem:NSMenuItem.separatorItem];
    Item(repo, @"Undo", @selector(undoGit:), @"z", kCmd | kOpt);
    Item(repo, @"Redo", @selector(redoGit:), @"z", kCmd | kOpt | kShift);
    [repo addItem:NSMenuItem.separatorItem];
    NSMenu* pull = Submenu(repo, @"Pull Mode");
    Item(pull, @"Merge (Fast-Forward If Possible)", @selector(setPullMode:), nil).tag = 0;
    Item(pull, @"Fast-Forward Only", @selector(setPullMode:), nil).tag = 1;
    Item(pull, @"Rebase", @selector(setPullMode:), nil).tag = 2;
    [repo addItem:NSMenuItem.separatorItem];
    Item(repo, @"Refresh", @selector(refresh:), @"r");
    Item(repo, @"Open in Terminal", @selector(openTerminal:), nil);
    Item(repo, @"Show in Finder", @selector(revealRepository:), nil);
    Item(repo, @"Copy Repository Path", @selector(copyRepositoryPath:), nil);

    NSMenu* window = Submenu(bar, @"Window");
    Item(window, @"Minimize", @selector(performMiniaturize:), @"m");
    Item(window, @"Zoom", @selector(performZoom:), nil);
    [window addItem:NSMenuItem.separatorItem];
    Item(window, @"Bring All to Front", @selector(arrangeInFront:), nil);
    NSApp.windowsMenu = window;

    NSApp.helpMenu = Submenu(bar, @"Help");  // the system puts its menu search here
    return bar;
}

@end
