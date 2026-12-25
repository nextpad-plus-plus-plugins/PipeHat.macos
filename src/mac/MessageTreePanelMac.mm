// macOS message-tree panel: NSOutlineView inside a dockable host panel.
//
// Faithful port of MessageTreeView.cpp with the same node model: every node
// carries a 1-based index into a target table (0 = "no target"), and selecting
// a node navigates the editor to exactly that piece. Selection changes raised
// while the tree is being rebuilt are ignored (m_refreshing guard), single
// click / arrow-key selection navigates without stealing focus, double click
// also navigates (focus stays host-managed on macOS).
#import <Cocoa/Cocoa.h>
#include "MessageTreePanelMac.h"
#include "HL7Lexer.h"
#include "SegmentDB.h"
#include "FieldTree.h"
#include "TriggerEventDB.h"
#include "MessageIndex.h"
#include "NppPluginInterfaceMac.h"
#include <vector>

extern NppData g_nppData;

struct NodeTarget { int line; int startCol; int length; };   // wchar_t units

// ── node model ──────────────────────────────────────────────────────────────
@interface PHTreeNode : NSObject
@property(nonatomic, strong) NSString* label;
@property(nonatomic, strong) NSMutableArray<PHTreeNode*>* children;
@property(nonatomic) NSInteger target;   // 1-based index into the target table, 0 = none
@end
@implementation PHTreeNode
- (instancetype)init {
    if ((self = [super init])) { _children = [NSMutableArray array]; }
    return self;
}
@end

// ── controller ──────────────────────────────────────────────────────────────
@interface PHTreePanelController : NSObject <NSOutlineViewDataSource, NSOutlineViewDelegate>
@property(nonatomic, strong) NSScrollView* scrollView;
@property(nonatomic, strong) NSOutlineView* outline;
@property(nonatomic, strong) NSMutableArray<PHTreeNode*>* roots;
@property(nonatomic) BOOL refreshing;
- (void)navigateToSelection;
@end

@implementation PHTreePanelController {
    std::vector<NodeTarget> _targets;
}

- (instancetype)init {
    if ((self = [super init])) {
        _roots = [NSMutableArray array];

        _outline = [[NSOutlineView alloc] initWithFrame:NSMakeRect(0, 0, 300, 400)];
        NSTableColumn* col = [[NSTableColumn alloc] initWithIdentifier:@"node"];
        col.resizingMask = NSTableColumnAutoresizingMask;
        [_outline addTableColumn:col];
        _outline.outlineTableColumn = col;
        _outline.headerView = nil;
        _outline.autoresizesOutlineColumn = NO;
        _outline.columnAutoresizingStyle = NSTableViewFirstColumnOnlyAutoresizingStyle;
        _outline.usesAutomaticRowHeights = NO;
        _outline.rowHeight = 18.0;
        _outline.dataSource = self;
        _outline.delegate = self;
        _outline.target = self;
        _outline.doubleAction = @selector(onDoubleClick:);
        _outline.allowsEmptySelection = YES;
        _outline.allowsMultipleSelection = NO;

        _scrollView = [[NSScrollView alloc] initWithFrame:NSMakeRect(0, 0, 300, 400)];
        _scrollView.documentView = _outline;
        _scrollView.hasVerticalScroller = YES;
        _scrollView.hasHorizontalScroller = YES;
        _scrollView.autohidesScrollers = YES;
        _scrollView.drawsBackground = YES;
    }
    return self;
}

- (void)clearTargets { _targets.clear(); }
- (NSInteger)makeTargetLine:(int)line col:(int)col len:(int)len {
    _targets.push_back(NodeTarget{line, col, len});
    return (NSInteger)_targets.size();
}

// ── data source ──
- (NSInteger)outlineView:(NSOutlineView*)ov numberOfChildrenOfItem:(id)item {
    return item ? (NSInteger)((PHTreeNode*)item).children.count : (NSInteger)self.roots.count;
}
- (id)outlineView:(NSOutlineView*)ov child:(NSInteger)idx ofItem:(id)item {
    return item ? ((PHTreeNode*)item).children[(NSUInteger)idx] : self.roots[(NSUInteger)idx];
}
- (BOOL)outlineView:(NSOutlineView*)ov isItemExpandable:(id)item {
    return ((PHTreeNode*)item).children.count > 0;
}
- (NSView*)outlineView:(NSOutlineView*)ov viewForTableColumn:(NSTableColumn*)col item:(id)item {
    NSTableCellView* cell = [ov makeViewWithIdentifier:@"phcell" owner:self];
    if (!cell) {
        cell = [[NSTableCellView alloc] initWithFrame:NSMakeRect(0, 0, 200, 18)];
        cell.identifier = @"phcell";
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
    cell.textField.stringValue = ((PHTreeNode*)item).label ?: @"";
    return cell;
}

// ── navigation ──
// Both selection change and double click run the SAME navigation (the Windows
// build learned this the hard way: two implementations drifted apart).
- (void)outlineViewSelectionDidChange:(NSNotification*)note {
    if (self.refreshing) return;
    [self navigateToSelection];
}
- (void)onDoubleClick:(id)sender {
    [self navigateToSelection];
}

- (void)navigateToSelection {
    NSInteger row = self.outline.selectedRow;
    if (row < 0) return;
    PHTreeNode* node = [self.outline itemAtRow:row];
    if (!node) return;
    const size_t idx = (size_t)node.target;
    if (idx == 0 || idx > _targets.size()) return;
    const NodeTarget t = _targets[idx - 1];

    // Navigate the CURRENT editor view (per-tab views here; never trust a
    // cached handle).
    intptr_t which = 0;
    g_nppData._sendMessage(g_nppData._nppHandle, NPPM_GETCURRENTSCINTILLA, 0, (intptr_t)&which);
    NppHandle hSci = (which == 0) ? g_nppData._scintillaMainHandle
                                  : g_nppData._scintillaSecondHandle;

    auto send = [hSci](unsigned int msg, uintptr_t w, intptr_t l) -> intptr_t {
        return g_nppData._sendMessage(hSci, msg, w, l);
    };

    send(SCI_ENSUREVISIBLE, (uintptr_t)t.line, 0);   // unfold the segment if folded
    send(SCI_GOTOLINE, (uintptr_t)t.line, 0);

    if (t.length > 0 || t.startCol > 0) {
        // Scintilla addresses BYTES and the tree measured wchar_t, so re-measure
        // the column and length as UTF-8 against this line's own text.
        SciFnDirect fn = [](sptr_t ptr, unsigned int msg, uptr_t w, sptr_t l) -> sptr_t {
            return (sptr_t)g_nppData._sendMessage((NppHandle)ptr, msg, (uintptr_t)w, (intptr_t)l);
        };
        const std::wstring line = getLineW(fn, (sptr_t)hSci, t.line);
        const int startCol = (t.startCol <= (int)line.size()) ? t.startCol : (int)line.size();
        const int endCol = (startCol + t.length <= (int)line.size())
                           ? startCol + t.length : (int)line.size();

        const intptr_t lineStart = send(SCI_POSITIONFROMLINE, (uintptr_t)t.line, 0);
        const intptr_t from = lineStart + utf8LenRange(line.c_str(), startCol);
        const intptr_t to   = lineStart + utf8LenRange(line.c_str(), endCol);
        send(SCI_SETSEL, (uintptr_t)from, to);
        send(SCI_SCROLLCARET, 0, 0);
    }
}
@end

// ── C++ facade ──────────────────────────────────────────────────────────────

static NSString* wstr(const std::wstring& w) {
    std::string u8 = wToUtf8(w);
    return [NSString stringWithUTF8String:u8.c_str()] ?: @"";
}

// Hang a field's repetition / component / subcomponent nodes. Plain recursion
// (not an ObjC block): a __block block referencing itself under ARC is a
// retain cycle, and this runs once per field.
static void addValueNodesRec(PHTreePanelController* c, PHTreeNode* parent,
                             const std::vector<hl7tree::Node>& nodes,
                             int line, int fieldStart, int& budget) {
    for (const auto& n : nodes) {
        if (budget <= 0) return;
        --budget;
        PHTreeNode* vn = [[PHTreeNode alloc] init];
        vn.label = wstr(n.label);
        vn.target = (n.offset >= 0)
            ? [c makeTargetLine:line col:(fieldStart + n.offset) len:n.length]
            : [c makeTargetLine:line col:0 len:0];
        [parent.children addObject:vn];
        if (!n.children.empty()) addValueNodesRec(c, vn, n.children, line, fieldStart, budget);
    }
}

bool MessageTreePanel::create(int toggleCmdIndex) {
    @autoreleasepool {
        PHTreePanelController* c = [[PHTreePanelController alloc] init];
        m_controller = (__bridge_retained void*)c;

        uintptr_t handle = (uintptr_t)g_nppData._sendMessage(
            g_nppData._nppHandle, NPPM_DMM_REGISTERPANEL,
            (uintptr_t)(__bridge void*)c.scrollView,
            (intptr_t)"PipeHat \xE2\x80\x94 Message Tree");
        if (!handle) return false;
        m_panelHandle = handle;

        // Session-restore metadata. The cmdIndex must be a pure show/toggle
        // command; the tree toggle is exactly that (intent toggle reconciled
        // against "is the buffer HL7").
        static NppPanelInfo info;
        info.moduleName = "PipeHat";
        info.cmdIndex = toggleCmdIndex;
        g_nppData._sendMessage(g_nppData._nppHandle, NPPM_DMM_SETPANELINFO,
                               (uintptr_t)m_panelHandle, (intptr_t)&info);
        return true;
    }
}

void MessageTreePanel::show() {
    if (!m_panelHandle) return;
    g_nppData._sendMessage(g_nppData._nppHandle, NPPM_DMM_SHOWPANEL,
                           (uintptr_t)m_panelHandle, 0);
    m_visible = true;
}

void MessageTreePanel::hide() {
    if (!m_panelHandle) return;
    g_nppData._sendMessage(g_nppData._nppHandle, NPPM_DMM_HIDEPANEL,
                           (uintptr_t)m_panelHandle, 0);
    m_visible = false;
}

void MessageTreePanel::refresh(uintptr_t viewHandle, SciFnDirect fnDirect, sptr_t ptrDirect,
                               HL7Lexer& sharedLexer, SegmentDB& segDB) {
    if (!m_controller || !fnDirect) return;
    @autoreleasepool {
        PHTreePanelController* c = (__bridge PHTreePanelController*)m_controller;
        c.refreshing = YES;

        [c.roots removeAllObjects];
        [c clearTargets];

        int lineCount = (int)fnDirect(ptrDirect, SCI_GETLINECOUNT, 0, 0);
        if (lineCount > 0) {
            hl7::MessageIndex index;
            index.build(lineCount, [fnDirect, ptrDirect](int i) { return getLineW(fnDirect, ptrDirect, i); });
            if (!index.empty()) {
                const bool group = index.count() > 1;
                PHTreeNode* msgParent = nil;    // nil = root
                int curMsg = -1;

                // Budget shared by every value subtree, so a huge log degrades
                // to the flat field list instead of freezing the UI thread.
                int valueNodeBudget = 20000;

                for (int li = 0; li < lineCount; li++) {
                    std::wstring wlStr = getLineW(fnDirect, ptrDirect, li);
                    if (wlStr.size() < 3) continue;
                    const wchar_t* wl = wlStr.c_str();
                    int wlLen = (int)wlStr.size();

                    sharedLexer.setDelimiters(index.delimitersFor(li));

                    std::wstring segId = sharedLexer.extractSegmentID(wl, wlLen);
                    if (segId.empty()) continue;

                    if (group) {
                        int mi = index.indexAt(li);
                        if (mi < 0) {
                            // Envelope/preamble (FHS/BHS/BTS/FTS): hang at root.
                            msgParent = nil;
                            curMsg = -1;
                        } else if (mi != curMsg) {
                            const hl7::MessageSpan* s = index.at((size_t)mi);
                            std::wstring decoded = hl7trig::decodeMSH9(s->type, s->delims.compSep);
                            std::wstring label = std::to_wstring(mi + 1) + L"/" +
                                                 std::to_wstring(index.count()) + L"  " +
                                                 (s->type.empty() ? L"(no MSH-9)" : s->type);
                            if (!s->controlId.empty()) label += L"  [" + s->controlId + L"]";
                            if (!decoded.empty()) label += L"  \x21D2 " + decoded; // ⇒
                            PHTreeNode* mn = [[PHTreeNode alloc] init];
                            mn.label = wstr(label);
                            mn.target = [c makeTargetLine:s->startLine col:0 len:0];
                            [c.roots addObject:mn];
                            msgParent = mn;
                            curMsg = mi;
                        }
                    }

                    const HL7SegmentDef* segDef = segDB.lookup(segId);
                    std::wstring segLabel = segDef ? (segId + L" \x25B6 " + segDef->name)
                                                   : (segId + L" \x25B6 (unknown)");

                    PHTreeNode* segNode = [[PHTreeNode alloc] init];
                    segNode.label = wstr(segLabel);
                    segNode.target = [c makeTargetLine:li col:0 len:(int)wlStr.size()];
                    if (msgParent) [msgParent.children addObject:segNode];
                    else [c.roots addObject:segNode];

                    std::vector<HL7Token> tokens;
                    sharedLexer.tokenize(wl, wlLen, tokens);

                    const HL7Delimiters& dl = sharedLexer.delimiters();
                    hl7tree::Delims treeDelims;
                    treeDelims.comp   = dl.compSep;
                    treeDelims.repeat = dl.repeatSep;
                    treeDelims.sub    = dl.subcompSep;

                    // MSH-1 is the field separator itself; start the counter one
                    // higher for MSH to keep field labels aligned.
                    int fieldIdx = (segId == L"MSH") ? 1 : 0;
                    int valStart = -1;

                    auto emitField = [&](std::wstring raw, int fieldStart) {
                        while (!raw.empty() && (raw.back() == L'\r' || raw.back() == L'\n'))
                            raw.pop_back();
                        if (raw.empty()) return;

                        const HL7FieldDef* fd = segDB.lookupField(segId, fieldIdx);
                        std::wstring flabel;
                        if (fd) flabel = std::to_wstring(fieldIdx) + L": " + fd->name + L"  [" + fd->dataType + L"]";
                        else    flabel = std::to_wstring(fieldIdx) + L": (unnamed)";
                        flabel += L" = " + raw;

                        std::wstring decoded = hl7trig::decodeField(segId, fieldIdx, wlStr,
                                                                    dl.fieldSep, dl.compSep);
                        if (!decoded.empty()) flabel += L"  \x21D2 " + decoded;

                        PHTreeNode* fieldNode = [[PHTreeNode alloc] init];
                        fieldNode.label = wstr(flabel);
                        fieldNode.target = [c makeTargetLine:li col:fieldStart len:(int)raw.size()];
                        [segNode.children addObject:fieldNode];

                        // MSH-2 IS the encoding characters — never split it.
                        if (segId == L"MSH" && fieldIdx == 2) return;

                        const std::wstring dataType = fd ? fd->dataType : std::wstring();
                        addValueNodesRec(c, fieldNode,
                                         hl7tree::buildFieldChildren(raw, treeDelims, dataType),
                                         li, fieldStart, valueNodeBudget);
                    };

                    for (const auto& tok : tokens) {
                        if (tok.type != HL7TokenType::FIELD_SEP) continue;
                        if (fieldIdx >= 1 && valStart >= 0 && tok.startPos > valStart) {
                            std::wstring raw = wlStr.substr((size_t)valStart, (size_t)(tok.startPos - valStart));
                            if (!raw.empty()) emitField(raw, valStart);
                        }
                        valStart = tok.startPos + tok.length;
                        fieldIdx++;
                    }
                    if (fieldIdx >= 1 && valStart >= 0 && valStart < wlLen) {
                        std::wstring raw = wlStr.substr((size_t)valStart);
                        if (!raw.empty()) emitField(raw, valStart);
                    }
                }
            }
        }

        [c.outline reloadData];
        c.refreshing = NO;
        (void)viewHandle;
    }
}
