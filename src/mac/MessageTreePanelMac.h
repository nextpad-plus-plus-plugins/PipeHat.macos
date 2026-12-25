#pragma once
// macOS port of MessageTreeView: the dockable segment -> field -> value tree.
// Win32 TreeView dialog -> NSOutlineView registered through the host's
// NPPM_DMM_REGISTERPANEL surface (hidden on registration, fleet standard:
// no dock-side hint).
#include <string>
#include <cstdint>
#include "SciUtils.h"

class HL7Lexer;
class SegmentDB;

class MessageTreePanel {
public:
    // Build the NSOutlineView and register the panel. cmdIndex is the FuncItem
    // index of the pure toggle command, handed to NPPM_DMM_SETPANELINFO so the
    // host can restore the panel across relaunches.
    bool create(int toggleCmdIndex);
    void show();
    void hide();
    bool visible() const { return m_visible; }

    // Rebuild the tree from the given editor view (runs on the main thread).
    void refresh(uintptr_t viewHandle, SciFnDirect fnDirect, sptr_t ptrDirect,
                 HL7Lexer& sharedLexer, SegmentDB& segDB);

private:
    void* m_controller = nullptr;   // PHTreePanelController*, retained
    uintptr_t m_panelHandle = 0;    // NPPM_DMM_REGISTERPANEL handle
    bool m_visible = false;
};
