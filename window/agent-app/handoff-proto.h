/* SPDX-License-Identifier: GPL-2.0-or-later OR LGPL-3.0-or-later */
/*
 * handoff-proto.h: wire protocol extensions for CoronaAgent.app.
 *
 * Extends window/proto.h (struct cw_hdr { len, type } framing, little endian,
 * natural 4-byte alignment, 64-bit fields 8-aligned) for persistent multi-app
 * sessions, guest-to-host URL/file handoff, and host-driven app catalog and
 * launch orchestration.
 *
 * Message type ranges (disjoint from window/proto.h):
 *   Guest -> Host extensions: 32..63
 *   Host  -> Guest extensions: 132..163
 */
#ifndef CORONA_HANDOFF_PROTO_H
#define CORONA_HANDOFF_PROTO_H

#include <stddef.h>
#include <stdint.h>
#include "../proto.h"

#define CW_HANDOFF_PROTO_VERSION 1u

/* Extension message types */
enum {
	/* Guest -> Host */
	CW_OPEN_URL      = 32, /* ask host to open an http/https/mailto URL */
	CW_OPEN_FILE     = 33, /* ask host to open a shared/virtiofs file */
	CW_APP_CATALOG   = 34, /* discovered macOS/guest application catalog */
	CW_LAUNCH_STATUS = 35, /* result for a host CW_LAUNCH_APP request */

	/* Host -> Guest */
	CW_LAUNCH_APP     = 132, /* launch/activate an app in the persistent session */
	CW_CATALOG_REQ    = 133, /* request a fresh CW_APP_CATALOG scan */
	CW_HANDOFF_RESULT = 134, /* host acknowledgement for CW_OPEN_URL / CW_OPEN_FILE */
	CW_HANDOFF_CAPS   = 135  /* bidirectional handoff capability advertisement (disjoint from proto.h CW_CAPS) */
};

/* Capability flags advertised via CW_HANDOFF_CAPS */
enum {
	CW_CAP_MULTI_APP     = (1u << 0), /* single persistent CoronaAgent.app session */
	CW_CAP_URL_HANDOFF   = (1u << 1), /* CW_OPEN_URL guest -> host */
	CW_CAP_FILE_HANDOFF  = (1u << 2), /* CW_OPEN_FILE guest -> host */
	CW_CAP_APP_CATALOG   = (1u << 3), /* CW_APP_CATALOG / CW_CATALOG_REQ */
	CW_CAP_NON_OVERLAP   = (1u << 4)  /* non-overlapping plane packer active */
};

/* Flags for CW_OPEN_URL */
enum {
	CW_OPEN_URL_BACKGROUND = (1u << 0) /* open without stealing Linux focus */
};

/* Flags for CW_OPEN_FILE */
enum {
	CW_OPEN_FILE_GUEST_PATH   = (0u << 0), /* raw macOS path (host translates) */
	CW_OPEN_FILE_VIRTIOFS_REL = (1u << 0), /* path relative to shared virtiofs root */
	CW_OPEN_FILE_REVEAL       = (1u << 1), /* reveal in host file manager */
	CW_OPEN_FILE_READ_ONLY    = (1u << 2)
};

/* Flags for CW_APP_CATALOG / CW_CATALOG_REQ */
enum {
	CW_CAT_FLAG_FULL          = (1u << 0), /* full snapshot replacing prior catalog */
	CW_CAT_FLAG_INCLUDE_LINUX = (1u << 1), /* include Linux apps mount stubs */
	CW_CAT_FLAG_INCLUDE_ICONS = (1u << 2)  /* include icon path or PNG hint */
};

/* Flags per cw_app_entry */
enum {
	CW_APP_ENTRY_SYSTEM     = (1u << 0), /* under /System/Applications */
	CW_APP_ENTRY_LINUX_STUB = (1u << 1), /* under optional Linux apps mount dir */
	CW_APP_ENTRY_HIDDEN     = (1u << 2)  /* LSUIElement / LSBackgroundOnly */
};

/* Flags for CW_LAUNCH_APP */
enum {
	CW_LAUNCH_ACTIVATE     = (1u << 0), /* bring app window to front */
	CW_LAUNCH_NEW_INSTANCE = (1u << 1), /* open a fresh window/instance */
	CW_LAUNCH_BACKGROUND   = (1u << 2), /* launch without activating */
	CW_LAUNCH_WITH_FILE    = (1u << 3), /* target bytes contain a file path */
	CW_LAUNCH_WITH_URL     = (1u << 4)  /* target bytes contain a URL */
};

/* Status codes for CW_HANDOFF_RESULT and CW_LAUNCH_STATUS */
enum {
	CW_STATUS_OK          = 0,
	CW_STATUS_DENIED      = 1, /* policy or scheme allowlist rejected request */
	CW_STATUS_NOT_FOUND   = 2, /* bundle ID, file, or host handler missing */
	CW_STATUS_UNSUPPORTED = 3, /* feature disabled or unsupported */
	CW_STATUS_FAILED      = 4  /* runtime execution failure */
};

/* Payload bounds to prevent oversized allocations */
#define CW_HANDOFF_URL_MAX     8192u
#define CW_HANDOFF_PATH_MAX    4096u
#define CW_HANDOFF_BUNDLE_MAX   256u
#define CW_HANDOFF_CATALOG_MAX (4u * 1024u * 1024u)

/*
 * CW_HANDOFF_CAPS (bidirectional): handoff extension feature negotiation after CW_HELLO.
 */
struct cw_handoff_caps {
	uint32_t ext_version; /* CW_HANDOFF_PROTO_VERSION */
	uint32_t features;    /* bitmask of CW_CAP_* */
};

/*
 * CW_OPEN_URL (guest -> host):
 * Payload immediately after struct:
 *   [url_len bytes UTF-8 URL] [src_bundle_len bytes UTF-8 bundle ID]
 * Strings are not NUL-terminated.
 */
struct cw_open_url {
	uint32_t req_id;
	uint32_t flags;          /* CW_OPEN_URL_* */
	uint16_t url_len;        /* <= CW_HANDOFF_URL_MAX */
	uint16_t src_bundle_len; /* <= CW_HANDOFF_BUNDLE_MAX, may be 0 */
};

/*
 * CW_OPEN_FILE (guest -> host):
 * Payload immediately after struct:
 *   [path_len bytes UTF-8 path]
 *   [mime_len bytes UTF-8 MIME or UTI hint]
 *   [src_bundle_len bytes UTF-8 bundle ID]
 */
struct cw_open_file {
	uint32_t req_id;
	uint32_t flags;          /* CW_OPEN_FILE_* */
	uint16_t path_len;       /* <= CW_HANDOFF_PATH_MAX */
	uint16_t mime_len;       /* may be 0 */
	uint16_t src_bundle_len; /* <= CW_HANDOFF_BUNDLE_MAX, may be 0 */
	uint16_t pad;
};

/*
 * CW_APP_CATALOG (guest -> host):
 * Followed by `count` records, each starting with `struct cw_app_entry`
 * followed immediately by:
 *   [bundle_id_len UTF-8 bytes]
 *   [name_len UTF-8 bytes]
 *   [path_len UTF-8 bytes]
 *   [icon_path_len UTF-8 bytes]
 *   [0..3 zero pad bytes so the next cw_app_entry starts on a 4-byte boundary]
 */
struct cw_app_catalog {
	uint32_t seq;         /* echoed from CW_CATALOG_REQ, or 0 if unsolicited */
	uint32_t count;       /* number of cw_app_entry records following */
	uint32_t total_bytes; /* byte length of all serialized entry records */
	uint32_t flags;       /* CW_CAT_FLAG_* */
};

struct cw_app_entry {
	uint32_t entry_flags;   /* CW_APP_ENTRY_* */
	uint16_t bundle_id_len; /* e.g. "com.apple.Safari" */
	uint16_t name_len;      /* e.g. "Safari" */
	uint16_t path_len;      /* e.g. "/Applications/Safari.app" */
	uint16_t icon_path_len; /* optional path to .icns/.png, may be 0 */
};

/*
 * CW_LAUNCH_APP (host -> guest):
 * Launches or activates a macOS application within the persistent
 * CoronaAgent.app session without restarting the guest agent.
 * Payload immediately after struct:
 *   [bundle_id_len bytes UTF-8 bundle ID or app name]
 *   [target_len bytes UTF-8 file path or URL (per flags), may be 0]
 *   [arg_len bytes UTF-8 NUL-separated extra argv strings, may be 0]
 */
struct cw_launch_app {
	uint32_t req_id;
	uint32_t flags;         /* CW_LAUNCH_* */
	uint16_t bundle_id_len; /* <= CW_HANDOFF_BUNDLE_MAX */
	uint16_t target_len;    /* <= CW_HANDOFF_URL_MAX */
	uint16_t arg_len;
	uint16_t pad;
};

/*
 * CW_CATALOG_REQ (host -> guest): trigger a scan of /Applications (+ optional
 * Linux apps mount directory).
 */
struct cw_catalog_req {
	uint32_t seq;
	uint32_t flags; /* CW_CAT_FLAG_* */
};

/*
 * CW_LAUNCH_STATUS (guest -> host) and CW_HANDOFF_RESULT (host -> guest):
 * Uniform completion reply carrying status and optional UTF-8 detail string.
 */
struct cw_handoff_status {
	uint32_t req_id;
	uint32_t status;     /* CW_STATUS_* */
	int32_t  pid;        /* launched guest PID for CW_LAUNCH_STATUS, else 0 */
	uint16_t detail_len; /* optional UTF-8 diagnostic following struct */
	uint16_t pad;
};

/* Helper: aligned byte size of one serialized cw_app_entry + its strings. */
static inline size_t cw_app_entry_wire_size(const struct cw_app_entry *e)
{
	size_t raw = sizeof(*e) +
	             (size_t)e->bundle_id_len +
	             (size_t)e->name_len +
	             (size_t)e->path_len +
	             (size_t)e->icon_path_len;
	return (raw + 3u) & ~(size_t)3u;
}

#if defined(__STDC_VERSION__) && __STDC_VERSION__ >= 201112L
_Static_assert(sizeof(struct cw_handoff_caps) == 8, "cw_handoff_caps wire size");
_Static_assert(sizeof(struct cw_open_url) == 12, "cw_open_url wire size");
_Static_assert(sizeof(struct cw_open_file) == 16, "cw_open_file wire size");
_Static_assert(sizeof(struct cw_app_catalog) == 16, "cw_app_catalog wire size");
_Static_assert(sizeof(struct cw_app_entry) == 12, "cw_app_entry wire size");
_Static_assert(sizeof(struct cw_launch_app) == 16, "cw_launch_app wire size");
_Static_assert(sizeof(struct cw_catalog_req) == 8, "cw_catalog_req wire size");
_Static_assert(sizeof(struct cw_handoff_status) == 16, "cw_handoff_status wire size");
#endif

#endif /* CORONA_HANDOFF_PROTO_H */
