#pragma once

// HL7 lexer style indices (manual container styling; bytes are ours to assign)
#define SCE_HL7_DEFAULT 0
#define SCE_HL7_SEGMENT_ID 1
#define SCE_HL7_FIELD_SEP 2
#define SCE_HL7_COMPONENT_SEP 3
#define SCE_HL7_REPEAT_SEP 4
#define SCE_HL7_ESCAPE_SEP 5
#define SCE_HL7_SUBCOMP_SEP 6
#define SCE_HL7_ESCAPE_SEQ 7
#define SCE_HL7_FIELD_VALUE 8
#define SCE_HL7_COMMENT 9
#define SCE_HL7_FIELD_VALUE_ALT 10  // alternate field shade (every other field)
// A line that continues the segment above it (a segment split by a paste).
#define SCE_HL7_CONTINUATION 11

#define HL7_PLUGIN_NAME "PipeHat"
// macOS port version (independent of the upstream Windows version; the port
// starts at 1.0.0 per the Nextpad++ fleet convention). Keep in step with the
// CMake project() version.
#define HL7_PLUGIN_VERSION "1.0.0"
#define HL7_PLUGIN_UPSTREAM "2.5.1"   // the Windows release this port tracks
