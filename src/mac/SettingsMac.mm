// macOS Profile Settings / Plug-in Settings windows.
//
// A faithful AppKit rebuild of SettingsDialog.cpp. The semantics it preserves
// deliberately (each one was a hard-won fix upstream):
//  - Browsing the profile dropdown never silently rewrites the file you leave:
//    unsaved edits ask Save / Discard / Cancel first.
//  - Merely DISPLAYING a profile never marks it edited (populating guard), and
//    a profile only gains a [Connection] section once the user actually edits
//    the connection controls (connDirty).
//  - The per-profile allowNonLoopback checkbox is only half the permission;
//    the global half lives in Plug-in Settings and the window SAYS what it is
//    set to, with the bind-address field greyed until both halves are on.
//  - cfg.allowNonLoopback is never overwritten from the profile on save (it
//    carries the GLOBAL permission through this API).
//  - The New Profile wizard writes nothing until its last step.
//  - Delete warns when other profiles inherit from the one being removed.
#import <Cocoa/Cocoa.h>
#include "SettingsMac.h"
#include "ConformanceProfile.h"
#include "EndpointProfile.h"
#include "SegmentDB.h"
#include "SciUtils.h"   // utf8ToW / wToUtf8

#include <dirent.h>
#include <sys/stat.h>
#include <fstream>
#include <iterator>
#include <string>
#include <vector>
#include <cwchar>
#include <cwctype>

namespace {

// One editable conformance rule (mirrors the Windows dialog's model).
struct Rule {
    std::wstring seg;
    int         field = 0;
    bool        hasMax = false;
    int         maxLen = 0;
    bool        hasValues = false;
    std::wstring values;   // raw, comma-joined
    bool        required = false;
};

std::wstring trimW(const std::wstring& s) {
    size_t a = s.find_first_not_of(L" \t\r\n");
    if (a == std::wstring::npos) return std::wstring();
    size_t b = s.find_last_not_of(L" \t\r\n");
    return s.substr(a, b - a + 1);
}

int wtoiW(const std::wstring& s) { return (int)wcstol(s.c_str(), nullptr, 10); }

NSString* ns(const std::wstring& w) {
    std::string u8 = wToUtf8(w);
    return [NSString stringWithUTF8String:u8.c_str()] ?: @"";
}
std::wstring ws(NSString* s) {
    return s ? utf8ToW(std::string([s UTF8String] ?: "")) : std::wstring();
}

const wchar_t* kDefaultDisplay = L"(default)";

bool fileExists(const std::wstring& path) {
    struct stat st{};
    return stat(wToUtf8(path).c_str(), &st) == 0;
}

bool readFileW(const std::wstring& path, std::wstring& out) {
    std::ifstream in(wToUtf8(path).c_str(), std::ios::binary);
    if (!in) return false;
    std::string bytes((std::istreambuf_iterator<char>(in)), std::istreambuf_iterator<char>());
    out = utf8ToW(bytes);
    return true;
}

bool writeFileW(const std::wstring& path, const std::wstring& text) {
    std::string bytes = wToUtf8(text);
    std::ofstream out(wToUtf8(path).c_str(), std::ios::binary | std::ios::trunc);
    if (!out) return false;
    out.write(bytes.data(), (std::streamsize)bytes.size());
    return (bool)out;
}

// ── small AppKit builders ───────────────────────────────────────────────────

NSTextField* makeLabel(NSString* text) {
    NSTextField* l = [NSTextField labelWithString:text];
    l.font = [NSFont systemFontOfSize:[NSFont smallSystemFontSize]];
    return l;
}
NSTextField* makeEdit(CGFloat width) {
    NSTextField* e = [[NSTextField alloc] initWithFrame:NSMakeRect(0, 0, width, 21)];
    [e.widthAnchor constraintGreaterThanOrEqualToConstant:width].active = YES;
    e.font = [NSFont systemFontOfSize:[NSFont smallSystemFontSize]];
    return e;
}
NSButton* makeCheck(NSString* title) {
    NSButton* b = [NSButton checkboxWithTitle:title target:nil action:nil];
    b.font = [NSFont systemFontOfSize:[NSFont smallSystemFontSize]];
    return b;
}
NSButton* makeButton(NSString* title, id target, SEL action) {
    NSButton* b = [NSButton buttonWithTitle:title target:target action:action];
    b.bezelStyle = NSBezelStyleRounded;
    b.controlSize = NSControlSizeSmall;
    b.font = [NSFont systemFontOfSize:[NSFont smallSystemFontSize]];
    return b;
}

} // namespace

// ═════════════════════════════ Rule editor ═════════════════════════════════

@interface PHRuleEditorController : NSObject <NSComboBoxDelegate>
@property(nonatomic, strong) NSWindow* window;
@property(nonatomic, strong) NSComboBox* segBox;
@property(nonatomic, strong) NSComboBox* fieldBox;
@property(nonatomic, strong) NSButton *maxChk, *valChk, *reqChk;
@property(nonatomic, strong) NSTextField *maxEdit, *valEdit;
@property(nonatomic) BOOL saved;
@end

@implementation PHRuleEditorController {
  @public
    const SegmentDB* _segDb;
}

- (instancetype)initWithRule:(const Rule&)r segDb:(const SegmentDB*)segDb {
    if (!(self = [super init])) return nil;
    _segDb = segDb;

    _segBox = [[NSComboBox alloc] initWithFrame:NSMakeRect(0, 0, 120, 23)];
    _segBox.usesDataSource = NO;
    _segBox.completes = YES;
    _segBox.delegate = self;
    if (segDb)
        for (const auto& s : segDb->allSegments())
            [_segBox addItemWithObjectValue:ns(s.id)];
    _segBox.stringValue = ns(r.seg);

    _fieldBox = [[NSComboBox alloc] initWithFrame:NSMakeRect(0, 0, 220, 23)];
    _fieldBox.usesDataSource = NO;
    [self populateFieldsFor:r.seg];
    if (r.field > 0) _fieldBox.stringValue = ns(std::to_wstring(r.field));

    _maxChk = makeCheck(@"Max length");
    _maxChk.state = r.hasMax ? NSControlStateValueOn : NSControlStateValueOff;
    _maxEdit = makeEdit(70);
    if (r.hasMax) _maxEdit.stringValue = ns(std::to_wstring(r.maxLen));
    _maxEdit.enabled = r.hasMax;
    _maxChk.target = self; _maxChk.action = @selector(onToggles:);

    _valChk = makeCheck(@"Allowed values (comma-separated; first component must match)");
    _valChk.state = r.hasValues ? NSControlStateValueOn : NSControlStateValueOff;
    _valEdit = makeEdit(320);
    _valEdit.stringValue = ns(r.values);
    _valEdit.enabled = r.hasValues;
    _valChk.target = self; _valChk.action = @selector(onToggles:);

    _reqChk = makeCheck(@"Required (field must be present and non-empty)");
    _reqChk.state = r.required ? NSControlStateValueOn : NSControlStateValueOff;

    NSGridView* grid = [NSGridView gridViewWithViews:@[
        @[ makeLabel(@"Segment:"), _segBox ],
        @[ makeLabel(@"Field:"), _fieldBox ],
        @[ _maxChk, _maxEdit ],
        @[ _valChk, _valEdit ],
        @[ _reqChk, [NSGridCell emptyContentView] ],
    ]];
    grid.rowSpacing = 8;
    grid.columnSpacing = 10;

    NSButton* ok = makeButton(@"OK", self, @selector(onOK:));
    ok.keyEquivalent = @"\r";
    NSButton* cancel = makeButton(@"Cancel", self, @selector(onCancel:));
    cancel.keyEquivalent = @"\x1b";
    NSStackView* buttons = [NSStackView stackViewWithViews:@[ cancel, ok ]];
    buttons.orientation = NSUserInterfaceLayoutOrientationHorizontal;

    NSStackView* root = [NSStackView stackViewWithViews:@[ grid, buttons ]];
    root.orientation = NSUserInterfaceLayoutOrientationVertical;
    root.alignment = NSLayoutAttributeTrailing;
    root.spacing = 14;
    root.edgeInsets = NSEdgeInsetsMake(16, 16, 16, 16);
    root.translatesAutoresizingMaskIntoConstraints = NO;

    NSWindow* w = [[NSWindow alloc]
        initWithContentRect:NSMakeRect(0, 0, 480, 240)
                  styleMask:(NSWindowStyleMaskTitled | NSWindowStyleMaskClosable)
                    backing:NSBackingStoreBuffered
                      defer:NO];
    w.title = @"Conformance Rule";
    w.releasedWhenClosed = NO;
    [w.contentView addSubview:root];
    [NSLayoutConstraint activateConstraints:@[
        [root.leadingAnchor constraintEqualToAnchor:w.contentView.leadingAnchor],
        [root.trailingAnchor constraintEqualToAnchor:w.contentView.trailingAnchor],
        [root.topAnchor constraintEqualToAnchor:w.contentView.topAnchor],
        [root.bottomAnchor constraintEqualToAnchor:w.contentView.bottomAnchor],
    ]];
    [w setContentSize:root.fittingSize];
    _window = w;
    return self;
}

- (void)populateFieldsFor:(const std::wstring&)seg {
    [_fieldBox removeAllItems];
    if (!_segDb) return;
    const HL7SegmentDef* def = _segDb->lookup(seg);
    if (!def) return;
    for (const auto& f : def->fields)
        [_fieldBox addItemWithObjectValue:ns(std::to_wstring(f.position) + L"  " + f.name)];
}

- (void)comboBoxSelectionDidChange:(NSNotification*)note {
    if (note.object != _segBox) return;
    NSInteger sel = _segBox.indexOfSelectedItem;
    if (sel >= 0) {
        NSString* v = _segBox.objectValues[(NSUInteger)sel];
        [self populateFieldsFor:ws(v)];
    }
}

- (void)onToggles:(id)sender {
    _maxEdit.enabled = (_maxChk.state == NSControlStateValueOn);
    _valEdit.enabled = (_valChk.state == NSControlStateValueOn);
}

- (void)onOK:(id)sender { _saved = YES; [NSApp stopModalWithCode:NSModalResponseOK]; }
- (void)onCancel:(id)sender { [NSApp stopModalWithCode:NSModalResponseCancel]; }
@end

namespace {

// Run the modal rule editor. Returns true + fills `out` on OK.
bool runRuleEditor(const Rule& seed, const SegmentDB* segDb, Rule& out) {
    @autoreleasepool {
        PHRuleEditorController* c = [[PHRuleEditorController alloc] initWithRule:seed segDb:segDb];
        for (;;) {
            [c.window center];
            NSModalResponse resp = [NSApp runModalForWindow:c.window];
            [c.window orderOut:nil];
            if (resp != NSModalResponseOK) return false;

            std::wstring seg = trimW(ws(c.segBox.stringValue));
            for (auto& ch : seg) ch = (wchar_t)towupper(ch);
            // Field: accept "5" or "5  Patient Name" from the dropdown.
            std::wstring fieldText = trimW(ws(c.fieldBox.stringValue));
            int field = wtoiW(fieldText);

            auto complain = [&](NSString* msg) {
                NSAlert* a = [[NSAlert alloc] init];
                a.messageText = @"Conformance Rule";
                a.informativeText = msg;
                a.alertStyle = NSAlertStyleWarning;
                [a runModal];
            };
            if (seg.size() < 2 || seg.size() > 4) {
                complain(@"Enter a segment ID of 2–4 characters (e.g. PID, MSH, ZAL).");
                continue;
            }
            if (field <= 0) {
                complain(@"Enter a field number of 1 or greater.");
                continue;
            }
            Rule r;
            r.seg = seg;
            r.field = field;
            r.hasMax = (c.maxChk.state == NSControlStateValueOn);
            r.maxLen = wtoiW(ws(c.maxEdit.stringValue));
            r.hasValues = (c.valChk.state == NSControlStateValueOn);
            r.values = trimW(ws(c.valEdit.stringValue));
            r.required = (c.reqChk.state == NSControlStateValueOn);
            if (!r.hasMax && !r.hasValues && !r.required) {
                complain(@"Set at least one constraint (max length, allowed values, or required).");
                continue;
            }
            out = r;
            return true;
        }
    }
}

} // namespace

// ═════════════════════════════ Wizard ══════════════════════════════════════

namespace {

struct WizStep {
    NSString* title;
    NSString* help;
    NSString* label;
    bool combo;
    bool optional;
};

const WizStep kWizSteps[] = {
    { @"Name this profile",
      @"A short name used for the file on disk, PipeHat.<name>.profile. Letters, digits, "
      @"dash and underscore only. It is not what you will see in the picker — that is "
      @"built from the next few answers.",
      @"Profile name:", false, false },
    { @"Which clinical system?",
      @"The system the data is about: Meditech, Exa, Epic, Cerner. This is one half of the "
      @"interface and it groups the profile in the picker.",
      @"Application:", false, true },
    { @"Which interface engine?",
      @"The engine this profile talks to: IRIS, BridgeLink, Rhapsody, Mirth. Usually the "
      @"host you actually connect to.",
      @"Engine:", false, true },
    { @"Which message type?",
      @"DFT, ADT, ORU, SIU. Used for grouping and for the profile's display name.",
      @"Message type:", false, true },
    { @"Which environment?",
      @"Local, DEV, QA or PROD. This orders the picker so a promotion path reads top to "
      @"bottom. PROD adds an extra confirmation before sending. It is a label and never "
      @"grants access: binding a real interface still needs both opt-ins.",
      @"Environment:", true, true },
    { @"Inherit conformance rules?",
      @"Pick a parent to share one rule set across environments, so a rule change is edited "
      @"once instead of three times. Rules only — the connection is never inherited, so "
      @"this profile still says for itself where it sends.",
      @"Inherit rules from:", true, true },
    { @"Where does this endpoint live?",
      @"The MLLP host and port this profile sends to. Leave the defaults for a local engine. "
      @"You can change all of it later in Profile Settings.",
      @"Send to host:port (e.g. 10.1.2.3:2575):", false, true },
};
constexpr int kWizStepCount = (int)(sizeof(kWizSteps) / sizeof(kWizSteps[0]));

} // namespace

@interface PHWizardController : NSObject
@property(nonatomic, strong) NSWindow* window;
@property(nonatomic, strong) NSTextField *titleLabel, *helpLabel, *fieldLabel, *stepLabel;
@property(nonatomic, strong) NSTextField* edit;
@property(nonatomic, strong) NSPopUpButton* combo;
@property(nonatomic, strong) NSButton *backBtn, *nextBtn;
@property(nonatomic) int stepIndex;
@end

@implementation PHWizardController {
  @public
    std::wstring _answers[kWizStepCount];
    std::wstring _configDir;
    std::vector<std::wstring> _profiles;   // existing slugs ((default) excluded)
}

- (instancetype)initWithConfigDir:(const std::wstring&)dir
                         profiles:(const std::vector<std::wstring>&)profiles {
    if (!(self = [super init])) return nil;
    _configDir = dir;
    _profiles = profiles;
    _stepIndex = 0;

    _stepLabel = makeLabel(@"");
    _stepLabel.textColor = [NSColor secondaryLabelColor];
    _titleLabel = makeLabel(@"");
    _titleLabel.font = [NSFont boldSystemFontOfSize:13];
    _helpLabel = makeLabel(@"");
    _helpLabel.lineBreakMode = NSLineBreakByWordWrapping;
    _helpLabel.preferredMaxLayoutWidth = 420;
    [_helpLabel setContentCompressionResistancePriority:NSLayoutPriorityDefaultLow
                                          forOrientation:NSLayoutConstraintOrientationHorizontal];
    _fieldLabel = makeLabel(@"");
    _edit = makeEdit(300);
    _combo = [[NSPopUpButton alloc] initWithFrame:NSMakeRect(0, 0, 300, 25) pullsDown:NO];

    _backBtn = makeButton(@"< Back", self, @selector(onBack:));
    _nextBtn = makeButton(@"Next >", self, @selector(onNext:));
    _nextBtn.keyEquivalent = @"\r";
    NSButton* cancel = makeButton(@"Cancel", self, @selector(onCancel:));
    cancel.keyEquivalent = @"\x1b";

    NSStackView* buttons = [NSStackView stackViewWithViews:@[ cancel, _backBtn, _nextBtn ]];
    buttons.orientation = NSUserInterfaceLayoutOrientationHorizontal;

    NSStackView* root = [NSStackView stackViewWithViews:@[
        _stepLabel, _titleLabel, _helpLabel, _fieldLabel, _edit, _combo, buttons ]];
    root.orientation = NSUserInterfaceLayoutOrientationVertical;
    root.alignment = NSLayoutAttributeLeading;
    root.spacing = 10;
    root.edgeInsets = NSEdgeInsetsMake(16, 16, 16, 16);
    root.translatesAutoresizingMaskIntoConstraints = NO;
    [buttons.trailingAnchor constraintEqualToAnchor:root.trailingAnchor constant:-16].active = NO;

    NSWindow* w = [[NSWindow alloc]
        initWithContentRect:NSMakeRect(0, 0, 480, 280)
                  styleMask:(NSWindowStyleMaskTitled | NSWindowStyleMaskClosable)
                    backing:NSBackingStoreBuffered
                      defer:NO];
    w.title = @"New Endpoint Profile";
    w.releasedWhenClosed = NO;
    [w.contentView addSubview:root];
    [NSLayoutConstraint activateConstraints:@[
        [root.leadingAnchor constraintEqualToAnchor:w.contentView.leadingAnchor],
        [root.trailingAnchor constraintEqualToAnchor:w.contentView.trailingAnchor],
        [root.topAnchor constraintEqualToAnchor:w.contentView.topAnchor],
        [root.bottomAnchor constraintEqualToAnchor:w.contentView.bottomAnchor],
        [w.contentView.widthAnchor constraintGreaterThanOrEqualToConstant:470],
    ]];
    _window = w;
    [self showStep];
    return self;
}

- (void)showStep {
    const WizStep& st = kWizSteps[_stepIndex];
    _stepLabel.stringValue = [NSString stringWithFormat:@"Step %d of %d", _stepIndex + 1, kWizStepCount];
    _titleLabel.stringValue = st.title;
    _helpLabel.stringValue = st.help;
    _fieldLabel.stringValue = st.label;

    _edit.hidden = st.combo;
    _combo.hidden = !st.combo;

    if (st.combo) {
        [_combo removeAllItems];
        if (_stepIndex == 4) {
            [_combo addItemsWithTitles:@[ @"(unspecified)", @"Local", @"DEV", @"QA", @"PROD" ]];
        } else {
            [_combo addItemWithTitle:@"(none)"];
            for (const auto& p : _profiles) [_combo addItemWithTitle:ns(p)];
        }
        NSString* want = _answers[_stepIndex].empty()
            ? (_stepIndex == 4 ? @"(unspecified)" : @"(none)")
            : ns(_answers[_stepIndex]);
        if ([_combo itemWithTitle:want]) [_combo selectItemWithTitle:want];
        else [_combo selectItemAtIndex:0];
    } else {
        _edit.stringValue = ns(_answers[_stepIndex]);
    }

    _backBtn.enabled = (_stepIndex > 0);
    _nextBtn.title = (_stepIndex == kWizStepCount - 1) ? @"Create" : @"Next >";
    [_window makeFirstResponder:st.combo ? (NSView*)_combo : (NSView*)_edit];
    [_window setContentSize:((NSView*)_window.contentView).fittingSize];
}

- (BOOL)validName:(const std::wstring&)raw {
    auto complain = [&](NSString* msg, NSAlertStyle style) {
        NSAlert* a = [[NSAlert alloc] init];
        a.messageText = @"New Endpoint Profile";
        a.informativeText = msg;
        a.alertStyle = style;
        [a runModal];
    };
    if (raw.empty()) { complain(@"Enter a name for the profile.", NSAlertStyleInformational); return NO; }
    for (wchar_t ch : raw) {
        if (!(iswalnum(ch) || ch == L'-' || ch == L'_')) {
            complain(@"Use letters, digits, dash or underscore only.\n\n"
                     @"A dot would break the PipeHat.<name>.profile filename.", NSAlertStyleWarning);
            return NO;
        }
    }
    if (raw == kDefaultDisplay) {
        complain(@"That name is reserved for the default profile.", NSAlertStyleWarning);
        return NO;
    }
    if (fileExists(_configDir + L"/PipeHat." + raw + L".profile")) {
        complain(@"A profile with that name already exists.", NSAlertStyleWarning);
        return NO;
    }
    return YES;
}

- (void)onBack:(id)sender {
    if (_stepIndex > 0) { --_stepIndex; [self showStep]; }
}
- (void)onNext:(id)sender {
    const WizStep& st = kWizSteps[_stepIndex];
    std::wstring v = st.combo ? ws(_combo.titleOfSelectedItem) : trimW(ws(_edit.stringValue));
    if (v == L"(none)" || v == L"(unspecified)") v.clear();
    if (_stepIndex == 0 && ![self validName:v]) return;
    _answers[_stepIndex] = v;

    if (_stepIndex < kWizStepCount - 1) { ++_stepIndex; [self showStep]; return; }
    [NSApp stopModalWithCode:NSModalResponseOK];
}
- (void)onCancel:(id)sender { [NSApp stopModalWithCode:NSModalResponseCancel]; }
@end

// ═════════════════════════ Profile Settings ════════════════════════════════

@interface PHProfileSettingsController : NSObject <NSTableViewDataSource, NSTableViewDelegate,
                                                   NSTextFieldDelegate>
@property(nonatomic, strong) NSWindow* window;
@property(nonatomic, strong) NSPopUpButton* profilePopup;
@property(nonatomic, strong) NSTextField *appEdit, *engineEdit, *msgTypeEdit, *displayEdit, *descEdit;
@property(nonatomic, strong) NSPopUpButton *envPopup, *inheritsPopup;
@property(nonatomic, strong) NSTextField* derivedLabel;
@property(nonatomic, strong) NSTextField *hostEdit, *sendPortEdit, *listenPortEdit, *bindEdit;
@property(nonatomic, strong) NSButton* allowNonLoopChk;
@property(nonatomic, strong) NSTextField* globalStateLabel;
@property(nonatomic, strong) NSTableView* rulesTable;
@property(nonatomic) BOOL saved;
- (void)onAddRule:(id)sender;
@end

@implementation PHProfileSettingsController {
  @public
    std::vector<Rule> _rules;
    std::wstring _configDir;
    std::wstring _curDisplay;        // slug currently shown ("(default)" = default)
    std::wstring _path;
    endpoint::Profile _ep;
    MllpConfig* _cfg;                // not owned
    const SegmentDB* _segDb;         // not owned
    std::wstring _seedSeg;
    int _seedField;
    bool _connDirty;
    bool _dirty;
    bool _populating;
}

// ── file plumbing (ports of the Windows helpers) ──

- (std::wstring)pathForDisplay:(const std::wstring&)disp {
    if (disp == kDefaultDisplay || disp.empty())
        return _configDir + L"/PipeHat.profile";
    return _configDir + L"/PipeHat." + disp + L".profile";
}

- (std::vector<std::wstring>)enumerateProfiles {
    std::vector<std::wstring> out;
    out.push_back(kDefaultDisplay);
    DIR* d = opendir(wToUtf8(_configDir).c_str());
    if (!d) return out;
    while (struct dirent* e = readdir(d)) {
        std::string fn = e->d_name;
        // "PipeHat" + [.slug] + ".profile"
        if (fn.size() <= 15) continue;   // longer than "PipeHat.profile"
        if (fn.compare(0, 7, "PipeHat") != 0) continue;
        if (fn.size() < 8 || fn.compare(fn.size() - 8, 8, ".profile") != 0) continue;
        std::string mid = fn.substr(7, fn.size() - 7 - 8);
        if (!mid.empty() && mid[0] == '.') mid.erase(0, 1);
        if (mid.empty()) continue;
        std::wstring w = utf8ToW(mid);
        bool dup = false;
        for (auto& x : out) if (x == w) { dup = true; break; }
        if (!dup) out.push_back(w);
    }
    closedir(d);
    return out;
}

- (bool)readProfileBySlug:(const std::wstring&)slug text:(std::wstring&)outText {
    const std::wstring path = slug.empty() ? _configDir + L"/PipeHat.profile"
                                           : _configDir + L"/PipeHat." + slug + L".profile";
    return readFileW(path, outText);
}

- (Rule*)findRuleSeg:(const std::wstring&)seg field:(int)field {
    for (auto& r : _rules)
        if (r.seg == seg && r.field == field) return &r;
    return nullptr;
}

- (void)loadRules:(const std::wstring&)path {
    _rules.clear();
    _ep = endpoint::Profile();
    _connDirty = false;
    _dirty = false;
    std::wstring all;
    if (!readFileW(path, all)) return;

    _ep = endpoint::parse(all);
    const std::wstring text = _ep.rulesText;

    size_t start = 0;
    while (start <= text.size()) {
        size_t nl = text.find(L'\n', start);
        std::wstring line = trimW(text.substr(start, (nl == std::wstring::npos ? text.size() : nl) - start));
        start = (nl == std::wstring::npos ? text.size() + 1 : nl + 1);
        if (line.empty() || line[0] == L'#') continue;

        size_t dot = line.find(L'.');
        size_t eq  = line.find(L'=');
        if (dot == std::wstring::npos || eq == std::wstring::npos || dot > eq) continue;
        std::wstring key  = trimW(line.substr(0, dot));            // SEG-FIELD
        std::wstring attr = trimW(line.substr(dot + 1, eq - dot - 1));
        std::wstring val  = trimW(line.substr(eq + 1));

        size_t dash = key.rfind(L'-');
        if (dash == std::wstring::npos || dash == 0) continue;
        std::wstring seg = trimW(key.substr(0, dash));
        int field = wtoiW(key.substr(dash + 1));
        if (seg.empty() || field <= 0) continue;

        Rule* r = [self findRuleSeg:seg field:field];
        if (!r) { _rules.push_back(Rule{ seg, field }); r = &_rules.back(); }

        if (attr == L"max") {
            r->hasMax = true; r->maxLen = wtoiW(val);
        } else if (attr == L"values") {
            r->hasValues = true; r->values = val;
        } else if (attr == L"required") {
            r->required = (val == L"true" || val == L"1" || val == L"yes");
        }
    }
}

- (bool)saveRules:(const std::wstring&)path {
    std::wstring rules = ConformanceProfile::defaultFileText();
    rules += L"\r\n";
    for (const auto& r : _rules) {
        std::wstring key = r.seg + L"-" + std::to_wstring(r.field);
        if (r.hasMax)
            rules += key + L".max=" + std::to_wstring(r.maxLen) + L"\r\n";
        if (r.hasValues && !trimW(r.values).empty())
            rules += key + L".values=" + trimW(r.values) + L"\r\n";
        if (r.required)
            rules += key + L".required=true\r\n";
    }

    // Facets and connection are written back WITH the rules; regenerating only
    // the rules would delete the [Profile]/[Connection] of every opened file.
    _ep.rulesText = rules;
    return writeFileW(path, endpoint::serialize(_ep));
}

// ── UI construction ──

- (instancetype)initWithConfigDir:(const std::wstring&)configDir
                    activeProfile:(const std::wstring&)active
                              cfg:(MllpConfig*)cfg
                          seedSeg:(const std::wstring&)seedSeg
                        seedField:(int)seedField
                            segDb:(const SegmentDB*)segDb {
    if (!(self = [super init])) return nil;
    _configDir = configDir;
    _cfg = cfg;
    _segDb = segDb;
    _seedSeg = seedSeg;
    _seedField = seedField;
    _populating = false;
    _dirty = _connDirty = false;

    // profile row
    _profilePopup = [[NSPopUpButton alloc] initWithFrame:NSMakeRect(0, 0, 220, 25) pullsDown:NO];
    _profilePopup.target = self;
    _profilePopup.action = @selector(onProfileChanged:);
    NSButton* newBtn = makeButton(@"New…", self, @selector(onNewProfile:));
    NSButton* delBtn = makeButton(@"Delete", self, @selector(onDeleteProfile:));
    NSStackView* profRow = [NSStackView stackViewWithViews:@[
        makeLabel(@"Profile:"), _profilePopup, newBtn, delBtn ]];
    profRow.orientation = NSUserInterfaceLayoutOrientationHorizontal;

    // endpoint facets
    _appEdit = makeEdit(160);     _appEdit.delegate = self;
    _engineEdit = makeEdit(160);  _engineEdit.delegate = self;
    _msgTypeEdit = makeEdit(160); _msgTypeEdit.delegate = self;
    _displayEdit = makeEdit(220); _displayEdit.delegate = self;
    _descEdit = makeEdit(320);    _descEdit.delegate = self;
    _envPopup = [[NSPopUpButton alloc] initWithFrame:NSMakeRect(0, 0, 140, 25) pullsDown:NO];
    [_envPopup addItemsWithTitles:@[ @"(unspecified)", @"Local", @"DEV", @"QA", @"PROD" ]];
    _envPopup.target = self; _envPopup.action = @selector(onFacetPopup:);
    _inheritsPopup = [[NSPopUpButton alloc] initWithFrame:NSMakeRect(0, 0, 180, 25) pullsDown:NO];
    _inheritsPopup.target = self; _inheritsPopup.action = @selector(onFacetPopup:);
    _derivedLabel = makeLabel(@"");
    _derivedLabel.textColor = [NSColor secondaryLabelColor];

    _appEdit.placeholderString = @"Meditech, Exa, Epic…";
    _engineEdit.placeholderString = @"IRIS, BridgeLink, Mirth…";
    _msgTypeEdit.placeholderString = @"DFT, ADT, ORU…";
    _displayEdit.placeholderString = @"blank = derive from the fields above";

    _appEdit.toolTip = @"The clinical system the data is about. Groups this profile in the picker.";
    _engineEdit.toolTip = @"The interface engine this profile talks to — usually the host you actually connect to.";
    _msgTypeEdit.toolTip = @"Used for grouping and for the display name.";
    _envPopup.toolTip = @"Orders the picker Local, DEV, QA, PROD. PROD adds one extra confirmation "
                        @"before sending. It is a label and never grants access.";
    _displayEdit.toolTip = @"Leave blank to build the name from the fields above. Anything typed here wins.";
    _inheritsPopup.toolTip = @"Share one rule set across environments. Rules only: the connection is "
                             @"NEVER inherited.";

    NSGridView* facets = [NSGridView gridViewWithViews:@[
        @[ makeLabel(@"Application:"), _appEdit, makeLabel(@"Engine:"), _engineEdit ],
        @[ makeLabel(@"Message type:"), _msgTypeEdit, makeLabel(@"Environment:"), _envPopup ],
        @[ makeLabel(@"Display name:"), _displayEdit, makeLabel(@"Inherits rules:"), _inheritsPopup ],
        @[ makeLabel(@"Description:"), _descEdit, makeLabel(@"Shown as:"), _derivedLabel ],
    ]];
    facets.rowSpacing = 6;
    facets.columnSpacing = 8;

    // connection
    _hostEdit = makeEdit(160);       _hostEdit.delegate = self;
    _sendPortEdit = makeEdit(70);    _sendPortEdit.delegate = self;
    _listenPortEdit = makeEdit(70);  _listenPortEdit.delegate = self;
    _bindEdit = makeEdit(140);       _bindEdit.delegate = self;
    _allowNonLoopChk = makeCheck(@"This profile may bind a non-loopback interface");
    _allowNonLoopChk.target = self;
    _allowNonLoopChk.action = @selector(onAllowNonLoop:);
    _globalStateLabel = makeLabel(@"");
    _globalStateLabel.textColor = [NSColor secondaryLabelColor];
    NSButton* pluginBtn = makeButton(@"Plug-in Settings…", self, @selector(onOpenPlugin:));

    _hostEdit.toolTip = @"Where this profile sends. Changing it changes only this profile.";
    _listenPortEdit.toolTip = @"The port this profile listens on. Switching profiles stops a running listener.";
    _allowNonLoopChk.toolTip = @"Only half the permission: Plug-in Settings has to allow non-loopback "
                               @"binds as well, or this stays on loopback.";
    _bindEdit.toolTip = @"The interface the listener binds. Falls back to 127.0.0.1 whenever either "
                        @"half of the opt-in is missing.";

    NSGridView* conn = [NSGridView gridViewWithViews:@[
        @[ makeLabel(@"Send to host:"), _hostEdit, makeLabel(@"Send port:"), _sendPortEdit,
           makeLabel(@"Listen port:"), _listenPortEdit ],
        @[ _allowNonLoopChk, makeLabel(@"Bind address:"), _bindEdit, pluginBtn,
           [NSGridCell emptyContentView], [NSGridCell emptyContentView] ],
    ]];
    conn.rowSpacing = 6;
    conn.columnSpacing = 8;
    [conn mergeCellsInHorizontalRange:NSMakeRange(0, 1) verticalRange:NSMakeRange(1, 1)];

    // rules table
    _rulesTable = [[NSTableView alloc] initWithFrame:NSMakeRect(0, 0, 560, 160)];
    struct { NSString* t; CGFloat w; NSString* ident; } cols[] = {
        { @"Segment", 70, @"seg" }, { @"Field", 50, @"field" }, { @"Max", 50, @"max" },
        { @"Allowed values", 240, @"values" }, { @"Required", 70, @"req" },
    };
    for (auto& cdef : cols) {
        NSTableColumn* tc = [[NSTableColumn alloc] initWithIdentifier:cdef.ident];
        tc.title = cdef.t;
        tc.width = cdef.w;
        [_rulesTable addTableColumn:tc];
    }
    _rulesTable.dataSource = self;
    _rulesTable.delegate = self;
    _rulesTable.usesAlternatingRowBackgroundColors = YES;
    _rulesTable.allowsMultipleSelection = NO;
    _rulesTable.target = self;
    _rulesTable.doubleAction = @selector(onEditRule:);
    _rulesTable.toolTip = @"Conformance rules checked by Check Conformance: max length, allowed "
                          @"values and required, per field. These are what a child profile inherits.";
    NSScrollView* rulesScroll = [[NSScrollView alloc] initWithFrame:NSMakeRect(0, 0, 560, 160)];
    rulesScroll.documentView = _rulesTable;
    rulesScroll.hasVerticalScroller = YES;
    [rulesScroll.heightAnchor constraintGreaterThanOrEqualToConstant:150].active = YES;

    NSButton* addBtn = makeButton(@"Add…", self, @selector(onAddRule:));
    NSButton* editBtn = makeButton(@"Edit…", self, @selector(onEditRule:));
    NSButton* removeBtn = makeButton(@"Remove", self, @selector(onRemoveRule:));
    NSStackView* ruleBtns = [NSStackView stackViewWithViews:@[ addBtn, editBtn, removeBtn ]];
    ruleBtns.orientation = NSUserInterfaceLayoutOrientationHorizontal;

    NSButton* saveBtn = makeButton(@"Save", self, @selector(onSave:));
    saveBtn.keyEquivalent = @"\r";
    NSButton* cancelBtn = makeButton(@"Cancel", self, @selector(onCancel:));
    cancelBtn.keyEquivalent = @"\x1b";
    NSStackView* mainBtns = [NSStackView stackViewWithViews:@[ cancelBtn, saveBtn ]];
    mainBtns.orientation = NSUserInterfaceLayoutOrientationHorizontal;

    NSBox* sep1 = [[NSBox alloc] init]; sep1.boxType = NSBoxSeparator;
    NSBox* sep2 = [[NSBox alloc] init]; sep2.boxType = NSBoxSeparator;

    NSStackView* root = [NSStackView stackViewWithViews:@[
        profRow, facets, sep1, conn, _globalStateLabel, sep2,
        makeLabel(@"Conformance rules (checked by Check Conformance):"),
        rulesScroll, ruleBtns, mainBtns ]];
    root.orientation = NSUserInterfaceLayoutOrientationVertical;
    root.alignment = NSLayoutAttributeLeading;
    root.spacing = 10;
    root.edgeInsets = NSEdgeInsetsMake(16, 16, 16, 16);
    root.translatesAutoresizingMaskIntoConstraints = NO;

    NSWindow* w = [[NSWindow alloc]
        initWithContentRect:NSMakeRect(0, 0, 640, 560)
                  styleMask:(NSWindowStyleMaskTitled | NSWindowStyleMaskClosable |
                             NSWindowStyleMaskResizable)
                    backing:NSBackingStoreBuffered
                      defer:NO];
    w.title = @"PipeHat — Profile Settings";
    w.releasedWhenClosed = NO;
    [w.contentView addSubview:root];
    [NSLayoutConstraint activateConstraints:@[
        [root.leadingAnchor constraintEqualToAnchor:w.contentView.leadingAnchor],
        [root.trailingAnchor constraintEqualToAnchor:w.contentView.trailingAnchor],
        [root.topAnchor constraintEqualToAnchor:w.contentView.topAnchor],
        [root.bottomAnchor constraintEqualToAnchor:w.contentView.bottomAnchor],
        [sep1.widthAnchor constraintEqualToAnchor:root.widthAnchor constant:-32],
        [sep2.widthAnchor constraintEqualToAnchor:root.widthAnchor constant:-32],
        [rulesScroll.widthAnchor constraintEqualToAnchor:root.widthAnchor constant:-32],
        [mainBtns.trailingAnchor constraintEqualToAnchor:root.trailingAnchor constant:-16],
    ]];
    [w setContentSize:root.fittingSize];
    _window = w;

    [self populateProfilePopup];
    std::wstring activeDisp = active.empty() ? kDefaultDisplay : active;
    [self switchToProfile:activeDisp];
    return self;
}

// ── populate / read back ──

- (void)populateProfilePopup {
    [_profilePopup removeAllItems];
    for (const auto& p : [self enumerateProfiles])
        [_profilePopup addItemWithTitle:ns(p)];
}

- (void)populateInheritsForCurrent {
    [_inheritsPopup removeAllItems];
    [_inheritsPopup addItemWithTitle:@"(none)"];
    const std::wstring currentSlug = (_curDisplay == kDefaultDisplay) ? std::wstring() : _curDisplay;
    for (const auto& p : [self enumerateProfiles]) {
        if (p == kDefaultDisplay) continue;      // the default has no slug to name
        if (p == currentSlug) continue;          // no self-inheritance
        [_inheritsPopup addItemWithTitle:ns(p)];
    }
}

- (void)refreshGlobalState {
    const bool global = _cfg && _cfg->allowNonLoopback;
    _globalStateLabel.stringValue = global
        ? @"Plug-in setting “Permit non-loopback binds” is ON."
        : @"Blocked: “Permit non-loopback binds” is OFF for the plug-in.";
    _bindEdit.enabled = (_allowNonLoopChk.state == NSControlStateValueOn) && global;
}

- (void)refreshDerivedName {
    endpoint::Meta m;
    m.application = trimW(ws(_appEdit.stringValue));
    m.engine      = trimW(ws(_engineEdit.stringValue));
    m.messageType = trimW(ws(_msgTypeEdit.stringValue));
    m.displayName = trimW(ws(_displayEdit.stringValue));
    m.environment = endpoint::parseEnvironment(ws(_envPopup.titleOfSelectedItem));

    // Fill blanks from the resolved parent, because the picker labels this
    // profile with endpoint::resolve.
    const std::wstring inh = ws(_inheritsPopup.titleOfSelectedItem);
    if (!inh.empty() && inh != L"(none)") {
        PHProfileSettingsController* selfRef = self;
        endpoint::Profile parent = endpoint::resolve(inh,
            [selfRef](const std::wstring& slug, std::wstring& outText) {
                return (bool)[selfRef readProfileBySlug:slug text:outText];
            });
        if (m.application.empty()) m.application = parent.meta.application;
        if (m.engine.empty())      m.engine      = parent.meta.engine;
        if (m.messageType.empty()) m.messageType = parent.meta.messageType;
        if (m.environment == endpoint::Environment::Unspecified)
            m.environment = parent.meta.environment;
    }

    const std::wstring slug = (_curDisplay == kDefaultDisplay) ? std::wstring() : _curDisplay;
    _derivedLabel.stringValue = ns(endpoint::displayName(m, slug));
}

- (void)populateEndpoint {
    _populating = true;
    _appEdit.stringValue = ns(_ep.meta.application);
    _engineEdit.stringValue = ns(_ep.meta.engine);
    _msgTypeEdit.stringValue = ns(_ep.meta.messageType);
    _displayEdit.stringValue = ns(_ep.meta.displayName);
    _descEdit.stringValue = ns(_ep.meta.description);

    NSString* env = ns(endpoint::environmentName(_ep.meta.environment));
    if (env.length == 0 || ![_envPopup itemWithTitle:env]) env = @"(unspecified)";
    [_envPopup selectItemWithTitle:env];

    [self populateInheritsForCurrent];
    NSString* inh = _ep.meta.inherits.empty() ? @"(none)" : ns(_ep.meta.inherits);
    if ([_inheritsPopup itemWithTitle:inh]) [_inheritsPopup selectItemWithTitle:inh];
    else [_inheritsPopup selectItemAtIndex:0];

    _hostEdit.stringValue = ns(_ep.conn.host);
    _sendPortEdit.stringValue = ns(std::to_wstring(_ep.conn.sendPort));
    _listenPortEdit.stringValue = ns(std::to_wstring(_ep.conn.listenPort));
    _allowNonLoopChk.state = _ep.conn.allowNonLoopback ? NSControlStateValueOn : NSControlStateValueOff;
    _bindEdit.stringValue = ns(_ep.conn.bindAddr);
    [self refreshGlobalState];

    _populating = false;
    [self refreshDerivedName];
}

- (void)readEndpoint {
    _ep.meta.application = trimW(ws(_appEdit.stringValue));
    _ep.meta.engine      = trimW(ws(_engineEdit.stringValue));
    _ep.meta.messageType = trimW(ws(_msgTypeEdit.stringValue));
    _ep.meta.displayName = trimW(ws(_displayEdit.stringValue));
    _ep.meta.description = trimW(ws(_descEdit.stringValue));
    _ep.meta.environment = endpoint::parseEnvironment(ws(_envPopup.titleOfSelectedItem));

    const std::wstring inh = ws(_inheritsPopup.titleOfSelectedItem);
    _ep.meta.inherits = (inh == L"(none)") ? std::wstring() : inh;

    _ep.conn.host = trimW(ws(_hostEdit.stringValue));
    if (_ep.conn.host.empty()) _ep.conn.host = L"127.0.0.1";
    int sp = wtoiW(ws(_sendPortEdit.stringValue));
    if (sp > 0 && sp <= 65535) _ep.conn.sendPort = sp;
    int lp = wtoiW(ws(_listenPortEdit.stringValue));
    if (lp > 0 && lp <= 65535) _ep.conn.listenPort = lp;
    _ep.conn.allowNonLoopback = (_allowNonLoopChk.state == NSControlStateValueOn);
    _ep.conn.bindAddr = trimW(ws(_bindEdit.stringValue));
    if (_ep.conn.bindAddr.empty()) _ep.conn.bindAddr = L"127.0.0.1";

    // A profile owns a connection once it already had one, or once the user
    // actually edited this section. Merely opening the profile is not an edit.
    if (_connDirty) _ep.hasConnection = true;

    // enabled and saveReceived are deliberately NOT read into _ep.conn: they
    // are global, and endpoint::parse refuses them on the way back in.
}

- (void)switchToProfile:(const std::wstring&)disp {
    _curDisplay = disp;
    _path = [self pathForDisplay:disp];
    [self loadRules:_path];
    [_rulesTable reloadData];
    if ([_profilePopup itemWithTitle:ns(disp)])
        [_profilePopup selectItemWithTitle:ns(disp)];
    [self populateEndpoint];
}

// Returns YES when it is safe to leave the current profile (saves, discards,
// or stays put according to the user — Cancel means "stay").
- (BOOL)confirmLeaveProfile {
    if (!_dirty || _path.empty()) return YES;

    const std::wstring name = _curDisplay.empty() ? std::wstring(kDefaultDisplay) : _curDisplay;
    NSAlert* a = [[NSAlert alloc] init];
    a.messageText = @"PipeHat Profile Settings";
    a.informativeText = [NSString stringWithFormat:
        @"Save your changes to profile '%@'?\n\nChoose Don't Save to discard them and "
        @"load the other profile anyway.", ns(name)];
    [a addButtonWithTitle:@"Save"];
    [a addButtonWithTitle:@"Cancel"];
    [a addButtonWithTitle:@"Don't Save"];
    NSModalResponse r = [a runModal];
    if (r == NSAlertSecondButtonReturn) return NO;   // Cancel = stay
    if (r == NSAlertFirstButtonReturn) {
        [self readEndpoint];
        if (![self saveRules:_path]) {
            NSAlert* e = [[NSAlert alloc] init];
            e.messageText = @"PipeHat Profile Settings";
            e.informativeText = @"Could not write the profile file. Your changes are still here.";
            e.alertStyle = NSAlertStyleCritical;
            [e runModal];
            return NO;
        }
    }
    _dirty = NO;
    return YES;
}

// ── actions ──

- (void)onProfileChanged:(id)sender {
    std::wstring picked = ws(_profilePopup.titleOfSelectedItem);
    if (picked == _curDisplay) return;
    if ([self confirmLeaveProfile]) {
        [self switchToProfile:picked];
    } else {
        // Put the popup back on the profile that is actually loaded.
        [_profilePopup selectItemWithTitle:ns(_curDisplay)];
    }
}

- (void)onNewProfile:(id)sender {
    if (![self confirmLeaveProfile]) return;

    std::vector<std::wstring> others;
    for (const auto& p : [self enumerateProfiles])
        if (p != kDefaultDisplay) others.push_back(p);
    PHWizardController* wiz = [[PHWizardController alloc] initWithConfigDir:_configDir
                                                                   profiles:others];
    [wiz.window center];
    NSModalResponse r = [NSApp runModalForWindow:wiz.window];
    [wiz.window orderOut:nil];
    if (r != NSModalResponseOK) return;

    // Turn the answers into a profile file. Only after the last step, so a
    // cancelled wizard leaves nothing on disk.
    std::wstring slug = wiz->_answers[0];
    endpoint::Profile p;
    p.meta.application = wiz->_answers[1];
    p.meta.engine      = wiz->_answers[2];
    p.meta.messageType = wiz->_answers[3];
    p.meta.environment = endpoint::parseEnvironment(wiz->_answers[4]);
    p.meta.inherits    = wiz->_answers[5];

    const std::wstring hp = wiz->_answers[6];
    if (!hp.empty()) {
        p.hasConnection = true;
        const size_t colon = hp.rfind(L':');
        if (colon == std::wstring::npos) {
            p.conn.host = hp;
        } else {
            p.conn.host = hp.substr(0, colon);
            const std::wstring portText = hp.substr(colon + 1);
            bool digits = !portText.empty();
            for (wchar_t ch : portText) if (ch < L'0' || ch > L'9') { digits = false; break; }
            int port = digits ? wtoiW(portText) : 0;
            if (port > 0 && port <= 65535) { p.conn.sendPort = port; p.conn.listenPort = port; }
        }
        if (p.conn.host.empty()) p.conn.host = L"127.0.0.1";
    }

    p.rulesText = ConformanceProfile::defaultFileText();
    if (!writeFileW([self pathForDisplay:slug], endpoint::serialize(p))) {
        NSAlert* e = [[NSAlert alloc] init];
        e.messageText = @"New Endpoint Profile";
        e.informativeText = @"Could not write the new profile file.";
        e.alertStyle = NSAlertStyleCritical;
        [e runModal];
        return;
    }
    [self populateProfilePopup];
    [self switchToProfile:slug];
}

- (void)onDeleteProfile:(id)sender {
    if (_curDisplay.empty() || _curDisplay == kDefaultDisplay) {
        NSAlert* a = [[NSAlert alloc] init];
        a.messageText = @"Delete Profile";
        a.informativeText = @"The default profile cannot be deleted.\n\nIt is the fallback "
                            @"PipeHat loads when no other profile is selected.";
        [a runModal];
        return;
    }

    std::vector<std::wstring> dependents;
    for (const auto& other : [self enumerateProfiles]) {
        if (other == kDefaultDisplay || other == _curDisplay) continue;
        std::wstring text;
        if (![self readProfileBySlug:other text:text]) continue;
        if (endpoint::parse(text).meta.inherits == _curDisplay) dependents.push_back(other);
    }

    std::wstring msg = L"This removes its file and cannot be undone.";
    if (!dependents.empty()) {
        msg += L"\n\nWARNING: these profiles inherit their rules from it and will lose those rules:\n";
        for (const auto& d : dependents) msg += L"    " + d + L"\n";
    }
    NSAlert* a = [[NSAlert alloc] init];
    a.messageText = [NSString stringWithFormat:@"Delete profile '%@'?", ns(_curDisplay)];
    a.informativeText = ns(msg);
    a.alertStyle = NSAlertStyleWarning;
    [a addButtonWithTitle:@"Cancel"];
    [a addButtonWithTitle:@"Delete"];
    if ([a runModal] != NSAlertSecondButtonReturn) return;

    const std::wstring path = [self pathForDisplay:_curDisplay];
    if (::unlink(wToUtf8(path).c_str()) != 0) {
        NSAlert* e = [[NSAlert alloc] init];
        e.messageText = @"Delete Profile";
        e.informativeText = @"Could not delete the profile file.";
        e.alertStyle = NSAlertStyleCritical;
        [e runModal];
        return;
    }

    // Whatever was on screen belonged to the file that is now gone.
    _dirty = NO;
    [self populateProfilePopup];
    [self switchToProfile:kDefaultDisplay];
}

- (void)onAllowNonLoop:(id)sender {
    if (!_populating) { _connDirty = true; _dirty = true; }
    [self refreshGlobalState];
}

- (void)onOpenPlugin:(id)sender {
    // Opened from here so the user does not have to find it, and the state
    // text refreshes the moment they come back.
    if (_cfg) SettingsMac::runPluginSettings(*_cfg);
    [self refreshGlobalState];
}

- (void)onAddRule:(id)sender {
    Rule seed;
    if (!_seedSeg.empty() && _seedField > 0) {
        seed.seg = _seedSeg; seed.field = _seedField;
        _seedSeg.clear(); _seedField = 0;           // consume once
    }
    Rule result;
    if (!runRuleEditor(seed, _segDb, result)) return;
    if (Rule* existing = [self findRuleSeg:result.seg field:result.field]) {
        *existing = result;   // Add onto an existing key updates it in place
    } else {
        _rules.push_back(result);
    }
    [_rulesTable reloadData];
    _dirty = true;
}

- (void)onEditRule:(id)sender {
    NSInteger sel = _rulesTable.selectedRow;
    if (sel < 0 || sel >= (NSInteger)_rules.size()) {
        if (sender != _rulesTable) {    // double-click on empty space is silent
            NSAlert* a = [[NSAlert alloc] init];
            a.messageText = @"PipeHat Settings";
            a.informativeText = @"Select a rule to edit.";
            [a runModal];
        }
        return;
    }
    Rule result;
    if (!runRuleEditor(_rules[(size_t)sel], _segDb, result)) return;

    // If the key changed onto another row, drop the now-duplicate one.
    NSInteger editIndex = sel;
    for (NSInteger i = (NSInteger)_rules.size() - 1; i >= 0; --i) {
        if (i != editIndex && _rules[(size_t)i].seg == result.seg &&
            _rules[(size_t)i].field == result.field) {
            _rules.erase(_rules.begin() + i);
            if (i < editIndex) editIndex--;
        }
    }
    _rules[(size_t)editIndex] = result;
    [_rulesTable reloadData];
    _dirty = true;
}

- (void)onRemoveRule:(id)sender {
    NSInteger sel = _rulesTable.selectedRow;
    if (sel < 0 || sel >= (NSInteger)_rules.size()) {
        NSAlert* a = [[NSAlert alloc] init];
        a.messageText = @"PipeHat Settings";
        a.informativeText = @"Select a rule to remove.";
        [a runModal];
        return;
    }
    _rules.erase(_rules.begin() + sel);
    [_rulesTable reloadData];
    _dirty = true;
}

- (void)onSave:(id)sender {
    [self readEndpoint];
    if (![self saveRules:_path]) {
        NSAlert* e = [[NSAlert alloc] init];
        e.messageText = @"PipeHat Settings";
        e.informativeText = @"Could not write the profile file.";
        e.alertStyle = NSAlertStyleCritical;
        [e runModal];
        return;
    }
    // Hand the selected profile's connection back so the caller sends and
    // listens where this profile says. allowNonLoopback is deliberately NOT
    // copied: cfg's copy is the GLOBAL permission; the caller ANDs it with the
    // profile's own flag.
    if (_cfg) {
        _cfg->host       = _ep.conn.host;
        _cfg->sendPort   = _ep.conn.sendPort;
        _cfg->listenPort = _ep.conn.listenPort;
        _cfg->bindAddr   = _ep.conn.bindAddr;
    }
    _dirty = false;
    _saved = YES;
    [NSApp stopModalWithCode:NSModalResponseOK];
}

- (void)onCancel:(id)sender {
    if (_dirty) {
        NSAlert* a = [[NSAlert alloc] init];
        a.messageText = @"PipeHat Profile Settings";
        a.informativeText = @"Discard your unsaved changes to this profile?";
        a.alertStyle = NSAlertStyleWarning;
        [a addButtonWithTitle:@"Keep Editing"];
        [a addButtonWithTitle:@"Discard"];
        if ([a runModal] != NSAlertSecondButtonReturn) return;
    }
    [NSApp stopModalWithCode:NSModalResponseCancel];
}

// ── dirty tracking ──
- (void)controlTextDidChange:(NSNotification*)note {
    if (_populating) return;
    id obj = note.object;
    if (obj == _hostEdit || obj == _sendPortEdit || obj == _listenPortEdit || obj == _bindEdit) {
        _connDirty = true; _dirty = true;
        return;
    }
    // Any facet edit changes what the profile will be called.
    _dirty = true;
    [self refreshDerivedName];
}
- (void)onFacetPopup:(id)sender {
    if (!_populating) _dirty = true;
    [self refreshDerivedName];
}

// ── rules table ──
- (NSInteger)numberOfRowsInTableView:(NSTableView*)tv {
    return (NSInteger)_rules.size();
}
- (NSView*)tableView:(NSTableView*)tv viewForTableColumn:(NSTableColumn*)col row:(NSInteger)row {
    if (row < 0 || row >= (NSInteger)_rules.size()) return nil;
    const Rule& r = _rules[(size_t)row];
    NSString* text = @"";
    if ([col.identifier isEqualToString:@"seg"]) text = ns(r.seg);
    else if ([col.identifier isEqualToString:@"field"]) text = ns(std::to_wstring(r.field));
    else if ([col.identifier isEqualToString:@"max"]) text = r.hasMax ? ns(std::to_wstring(r.maxLen)) : @"—";
    else if ([col.identifier isEqualToString:@"values"]) text = r.hasValues ? ns(r.values) : @"—";
    else if ([col.identifier isEqualToString:@"req"]) text = r.required ? @"yes" : @"—";

    NSTableCellView* cell = [tv makeViewWithIdentifier:@"rulecell" owner:self];
    if (!cell) {
        cell = [[NSTableCellView alloc] initWithFrame:NSMakeRect(0, 0, 100, 18)];
        cell.identifier = @"rulecell";
        NSTextField* tf = [NSTextField labelWithString:@""];
        tf.translatesAutoresizingMaskIntoConstraints = NO;
        tf.lineBreakMode = NSLineBreakByTruncatingTail;
        tf.font = [NSFont systemFontOfSize:[NSFont smallSystemFontSize]];
        [cell addSubview:tf];
        cell.textField = tf;
        [NSLayoutConstraint activateConstraints:@[
            [tf.leadingAnchor constraintEqualToAnchor:cell.leadingAnchor constant:2],
            [tf.trailingAnchor constraintLessThanOrEqualToAnchor:cell.trailingAnchor],
            [tf.centerYAnchor constraintEqualToAnchor:cell.centerYAnchor],
        ]];
    }
    cell.textField.stringValue = text;
    return cell;
}
@end

// ═════════════════════════ Plug-in Settings ════════════════════════════════

@interface PHPluginSettingsController : NSObject
@property(nonatomic, strong) NSWindow* window;
@property(nonatomic, strong) NSButton *enableChk, *saveRecvChk, *allowGlobalChk;
@end

@implementation PHPluginSettingsController
- (instancetype)initWithCfg:(const MllpConfig&)cfg {
    if (!(self = [super init])) return nil;

    _enableChk = makeCheck(@"Enable MLLP networking (send / listen / replay)");
    _enableChk.state = cfg.enabled ? NSControlStateValueOn : NSControlStateValueOff;
    _saveRecvChk = makeCheck(@"Save received messages to disk (cleartext PHI — see README)");
    _saveRecvChk.state = cfg.saveReceived ? NSControlStateValueOn : NSControlStateValueOff;
    _allowGlobalChk = makeCheck(@"Permit non-loopback binds (the profile must also opt in)");
    _allowGlobalChk.state = cfg.allowNonLoopback ? NSControlStateValueOn : NSControlStateValueOff;

    NSTextField* note = makeLabel(@"These switches do NOT follow a profile: a dropped-in "
                                  @"profile file must never be able to flip them.");
    note.textColor = [NSColor secondaryLabelColor];
    note.lineBreakMode = NSLineBreakByWordWrapping;
    note.preferredMaxLayoutWidth = 380;

    NSButton* ok = makeButton(@"Save", self, @selector(onOK:));
    ok.keyEquivalent = @"\r";
    NSButton* cancel = makeButton(@"Cancel", self, @selector(onCancel:));
    cancel.keyEquivalent = @"\x1b";
    NSStackView* buttons = [NSStackView stackViewWithViews:@[ cancel, ok ]];
    buttons.orientation = NSUserInterfaceLayoutOrientationHorizontal;

    NSStackView* root = [NSStackView stackViewWithViews:@[
        _enableChk, _saveRecvChk, _allowGlobalChk, note, buttons ]];
    root.orientation = NSUserInterfaceLayoutOrientationVertical;
    root.alignment = NSLayoutAttributeLeading;
    root.spacing = 10;
    root.edgeInsets = NSEdgeInsetsMake(16, 16, 16, 16);
    root.translatesAutoresizingMaskIntoConstraints = NO;

    NSWindow* w = [[NSWindow alloc]
        initWithContentRect:NSMakeRect(0, 0, 420, 200)
                  styleMask:(NSWindowStyleMaskTitled | NSWindowStyleMaskClosable)
                    backing:NSBackingStoreBuffered
                      defer:NO];
    w.title = @"PipeHat — Plug-in Settings";
    w.releasedWhenClosed = NO;
    [w.contentView addSubview:root];
    [NSLayoutConstraint activateConstraints:@[
        [root.leadingAnchor constraintEqualToAnchor:w.contentView.leadingAnchor],
        [root.trailingAnchor constraintEqualToAnchor:w.contentView.trailingAnchor],
        [root.topAnchor constraintEqualToAnchor:w.contentView.topAnchor],
        [root.bottomAnchor constraintEqualToAnchor:w.contentView.bottomAnchor],
        [buttons.trailingAnchor constraintEqualToAnchor:root.trailingAnchor constant:-16],
    ]];
    [w setContentSize:root.fittingSize];
    _window = w;
    return self;
}
- (void)onOK:(id)sender { [NSApp stopModalWithCode:NSModalResponseOK]; }
- (void)onCancel:(id)sender { [NSApp stopModalWithCode:NSModalResponseCancel]; }
@end

// ═════════════════════════════ entry points ════════════════════════════════

namespace SettingsMac {

bool runProfileSettings(const std::wstring& configDir, std::wstring& activeProfile,
                        MllpConfig& cfg,
                        const std::wstring& seedSeg, int seedField,
                        const SegmentDB* segDb) {
    @autoreleasepool {
        PHProfileSettingsController* c =
            [[PHProfileSettingsController alloc] initWithConfigDir:configDir
                                                     activeProfile:activeProfile
                                                               cfg:&cfg
                                                           seedSeg:seedSeg
                                                         seedField:seedField
                                                             segDb:segDb];
        if (!c) return false;
        [c.window center];

        // "Add rule from current field": jump straight into the rule editor
        // once the window is up.
        if (!seedSeg.empty() && seedField > 0) {
            dispatch_async(dispatch_get_main_queue(), ^{
                [c onAddRule:nil];
            });
        }

        NSModalResponse r = [NSApp runModalForWindow:c.window];
        [c.window orderOut:nil];
        if (r == NSModalResponseOK && c.saved) {
            activeProfile = (c->_curDisplay == kDefaultDisplay) ? std::wstring() : c->_curDisplay;
            return true;
        }
        return false;
    }
}

bool runPluginSettings(MllpConfig& cfg) {
    @autoreleasepool {
        PHPluginSettingsController* c = [[PHPluginSettingsController alloc] initWithCfg:cfg];
        if (!c) return false;
        [c.window center];
        NSModalResponse r = [NSApp runModalForWindow:c.window];
        [c.window orderOut:nil];
        if (r != NSModalResponseOK) return false;
        cfg.enabled = (c.enableChk.state == NSControlStateValueOn);
        cfg.saveReceived = (c.saveRecvChk.state == NSControlStateValueOn);
        cfg.allowNonLoopback = (c.allowGlobalChk.state == NSControlStateValueOn);
        return true;
    }
}

} // namespace SettingsMac
