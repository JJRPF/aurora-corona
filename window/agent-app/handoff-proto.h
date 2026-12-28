/* SPDX-License-Identifier: GPL-2.0-or-later OR LGPL-3.0-or-later */
/*
 * handoff-proto.h: wire protocol extensions for CoronaAgent.app.
 *
 * Extends window/proto.h (struct cw_hdr { len, type } framing, little endian,
 * natural 4-byte alignment, 64-bit fields 8-aligned) for persistent multi-app
 * sessions, guest-to-host URL/file handoff, bounded rich clipboard sync
 * (UTF-8 text, PNG images, shared-path file URIs), and host-driven app catalog
 * and launch orchestration.
 *
 * Message type ranges (disjoint from window/proto.h):
 *   Guest -> Host / bidirectional extensions: 32..63
 *   Host  -> Guest extensions:               132..163
 */
#ifndef CORONA_HANDOFF_PROTO_H
#define CORONA_HANDOFF_PROTO_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#ifndef CORONA_FREESTANDING
#include <string.h>
#endif
#include "../proto.h"

#define CW_HANDOFF_PROTO_VERSION 2u

/* Default guest virtiofs mount point for the Linux user's shared folder. */
#define CW_DEFAULT_SHARED_MOUNT "/Volumes/CoronaHost"

/* Extension message types */
enum {
	/* Guest -> Host (CW_CLIP_SYNC is bidirectional) */
	CW_OPEN_URL      = 32, /* ask host to open an http/https/mailto URL */
	CW_OPEN_FILE     = 33, /* ask host to open a shared/virtiofs file */
	CW_APP_CATALOG   = 34, /* discovered macOS/guest application catalog */
	CW_LAUNCH_STATUS = 35, /* result for a host CW_LAUNCH_APP request */
	CW_CLIP_SYNC     = 36, /* bidirectional bounded rich clipboard sync */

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
	CW_CAP_NON_OVERLAP   = (1u << 4), /* non-overlapping plane packer active */
	CW_CAP_RICH_CLIP     = (1u << 5)  /* CW_CLIP_SYNC text/PNG/file-URI clipboard */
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

/* Rich clipboard payload kinds for CW_CLIP_SYNC */
enum {
	CW_CLIP_KIND_TEXT_UTF8 = 1, /* UTF-8 plain text */
	CW_CLIP_KIND_IMAGE_PNG = 2, /* PNG image bytes (TIFF converted to PNG on macOS) */
	CW_CLIP_KIND_FILE_URI  = 3  /* shared-path file URI(s) / virtiofs relative path(s) */
};

/* Flags for CW_CLIP_SYNC */
enum {
	CW_CLIP_FLAG_TRUNCATED    = (1u << 0), /* payload exceeded cap (clamped or rejected) */
	CW_CLIP_FLAG_VIRTIOFS_REL = (1u << 1), /* FILE_URI payload uses virtiofs-relative paths */
	CW_CLIP_FLAG_FROM_TIFF    = (1u << 2), /* guest transcoded NSPasteboardTypeTIFF -> PNG */
	CW_CLIP_FLAG_CONCEALED    = (1u << 3)  /* concealed/transient pasteboard item hint */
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

/* Rich clipboard bounds */
#define CW_CLIP_TEXT_MAX       (1u * 1024u * 1024u) /* 1 MiB UTF-8 text */
#define CW_CLIP_IMAGE_MAX      (8u * 1024u * 1024u) /* 8 MiB PNG image */
#define CW_CLIP_FILE_URI_MAX   (64u * 1024u)        /* 64 KiB file URI list */
#define CW_CLIP_META_MAX       256u                 /* MIME hint metadata cap */
#define CW_CLIP_SYNC_MAX       CW_CLIP_IMAGE_MAX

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
 * CW_CLIP_SYNC (bidirectional rich clipboard):
 * Payload immediately after struct:
 *   [meta_len bytes UTF-8 MIME hint, e.g. "text/plain;charset=utf-8",
 *    "image/png", or "text/uri-list"; may be 0]
 *   [payload_len bytes raw clipboard payload matching `kind`]
 * Strings and payloads are not NUL-terminated.
 */
struct cw_clip_sync {
	uint32_t seq;         /* monotonic clipboard generation / changeCount */
	uint32_t kind;        /* CW_CLIP_KIND_* */
	uint32_t flags;       /* CW_CLIP_FLAG_* */
	uint32_t payload_len; /* <= cw_clip_max_bytes(kind) */
	uint16_t meta_len;    /* <= CW_CLIP_META_MAX, may be 0 */
	uint16_t pad;         /* must be 0 */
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

/* ------------------------------------------------------------------------- */
/* Pure C11 validation, path-translation, and clipboard-clamping helpers     */
/* ------------------------------------------------------------------------- */

/* Return codes for cw_translate_virtiofs_path() */
enum {
	CW_PATH_OK            =  1, /* under mount_root; normalized rel written */
	CW_PATH_OUTSIDE_MOUNT =  0, /* valid absolute path outside mount_root */
	CW_PATH_ERR_INVALID   = -1, /* NULL/empty/relative/control/backslash/bad root */
	CW_PATH_ERR_TRAVERSAL = -2, /* path contains a ".." traversal component */
	CW_PATH_ERR_TOO_LONG  = -3, /* exceeds CW_HANDOFF_PATH_MAX */
	CW_PATH_ERR_BUF_SMALL = -4  /* caller output buffer too small */
};

/* Return codes for cw_clip_check_payload() */
enum {
	CW_CLIP_OK            =  0, /* payload fits within kind cap */
	CW_CLIP_CLAMPED       =  1, /* text payload clamped to cap (FLAG_TRUNCATED) */
	CW_CLIP_ERR_INVALID   = -1, /* unknown kind, zero length, or NULL out ptr */
	CW_CLIP_ERR_OVERSIZED = -2  /* binary/URI payload exceeds cap (rejected) */
};

static inline char cw_ascii_lower(char c)
{
	return (c >= 'A' && c <= 'Z') ? (char)(c + ('a' - 'A')) : c;
}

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

/*
 * Strict URL scheme allowlist for guest -> host CW_OPEN_URL handoff.
 * Allows only http://, https://, and mailto: (case-insensitive) within
 * CW_HANDOFF_URL_MAX bytes and without ASCII control characters.
 */
static inline bool cw_url_scheme_allowed(const char *url, size_t url_len)
{
	if (!url || url_len == 0 || url_len > CW_HANDOFF_URL_MAX)
		return false;

	size_t colon = url_len;
	for (size_t i = 0; i < url_len; i++) {
		unsigned char ch = (unsigned char)url[i];
		if (ch < 0x20u || ch == 0x7fu)
			return false;
		if (colon == url_len && ch == ':')
			colon = i;
	}
	if (colon == 0 || colon >= url_len || colon > 16u)
		return false;

	char scheme[17];
	for (size_t i = 0; i < colon; i++)
		scheme[i] = cw_ascii_lower(url[i]);
	scheme[colon] = '\0';

	if (strcmp(scheme, "http") == 0 || strcmp(scheme, "https") == 0) {
		if (url_len <= colon + 3u)
			return false;
		if (url[colon + 1u] != '/' || url[colon + 2u] != '/')
			return false;
		char host0 = url[colon + 3u];
		if (host0 == '/' || host0 == ' ')
			return false;
		return true;
	}
	if (strcmp(scheme, "mailto") == 0) {
		if (url_len <= colon + 1u)
			return false;
		if (url[colon + 1u] == ' ')
			return false;
		return true;
	}
	return false;
}

/*
 * Check whether an absolute path contains control chars, backslashes, or
 * any ".." traversal component.
 */
static inline int cw_path_scan_safety(const char *path, size_t *out_len)
{
	if (!path || path[0] != '/')
		return CW_PATH_ERR_INVALID;

	size_t len = 0;
	while (path[len] != '\0') {
		unsigned char ch = (unsigned char)path[len];
		if (ch < 0x20u || ch == 0x7fu || ch == '\\')
			return CW_PATH_ERR_INVALID;
		len++;
		if (len > CW_HANDOFF_PATH_MAX)
			return CW_PATH_ERR_TOO_LONG;
	}

	size_t i = 0;
	while (i < len) {
		while (i < len && path[i] == '/')
			i++;
		size_t seg_start = i;
		while (i < len && path[i] != '/')
			i++;
		size_t seg_len = i - seg_start;
		if (seg_len == 2u && path[seg_start] == '.' && path[seg_start + 1u] == '.')
			return CW_PATH_ERR_TRAVERSAL;
	}

	if (out_len)
		*out_len = len;
	return CW_PATH_OK;
}

/*
 * Translate a guest path under `mount_root` (e.g. "/Volumes/CoronaHost") into a
 * normalized virtiofs-relative path with no leading slash, collapsed redundant
 * slashes/".", and strict rejection of any ".." traversal or oversized path.
 */
static inline int cw_translate_virtiofs_path(const char *guest_path,
                                             const char *mount_root,
                                             char *out_rel,
                                             size_t out_cap,
                                             size_t *out_len)
{
	size_t root_len = 0;
	int root_rc = cw_path_scan_safety(mount_root, &root_len);
	if (root_rc != CW_PATH_OK)
		return CW_PATH_ERR_INVALID;

	while (root_len > 1u && mount_root[root_len - 1u] == '/')
		root_len--;
	/* Never allow bare "/" as a shared virtiofs mount root. */
	if (root_len <= 1u)
		return CW_PATH_ERR_INVALID;

	size_t path_len = 0;
	int path_rc = cw_path_scan_safety(guest_path, &path_len);
	if (path_rc != CW_PATH_OK)
		return path_rc;

	/* Must match mount_root on a path-component boundary. */
	if (path_len < root_len || memcmp(guest_path, mount_root, root_len) != 0)
		return CW_PATH_OUTSIDE_MOUNT;
	if (path_len > root_len && guest_path[root_len] != '/')
		return CW_PATH_OUTSIDE_MOUNT;

	if (!out_rel || out_cap == 0)
		return CW_PATH_ERR_BUF_SMALL;

	size_t pos = root_len;
	size_t wpos = 0;
	while (pos < path_len) {
		while (pos < path_len && guest_path[pos] == '/')
			pos++;
		size_t seg_start = pos;
		while (pos < path_len && guest_path[pos] != '/')
			pos++;
		size_t seg_len = pos - seg_start;
		if (seg_len == 0)
			continue;
		if (seg_len == 1u && guest_path[seg_start] == '.')
			continue;
		if (seg_len == 2u && guest_path[seg_start] == '.' &&
		    guest_path[seg_start + 1u] == '.')
			return CW_PATH_ERR_TRAVERSAL;

		size_t need = (wpos > 0 ? 1u : 0u) + seg_len;
		if (wpos + need > CW_HANDOFF_PATH_MAX)
			return CW_PATH_ERR_TOO_LONG;
		if (wpos + need + 1u > out_cap)
			return CW_PATH_ERR_BUF_SMALL;

		if (wpos > 0)
			out_rel[wpos++] = '/';
		memcpy(out_rel + wpos, guest_path + seg_start, seg_len);
		wpos += seg_len;
	}

	if (wpos == 0) {
		if (out_cap < 2u)
			return CW_PATH_ERR_BUF_SMALL;
		out_rel[0] = '.';
		wpos = 1u;
	}
	out_rel[wpos] = '\0';
	if (out_len)
		*out_len = wpos;
	return CW_PATH_OK;
}

/* Maximum allowed payload bytes for a CW_CLIP_SYNC kind (0 if unknown). */
static inline size_t cw_clip_max_bytes(uint32_t kind)
{
	switch (kind) {
	case CW_CLIP_KIND_TEXT_UTF8: return CW_CLIP_TEXT_MAX;
	case CW_CLIP_KIND_IMAGE_PNG: return CW_CLIP_IMAGE_MAX;
	case CW_CLIP_KIND_FILE_URI:  return CW_CLIP_FILE_URI_MAX;
	default:                     return 0u;
	}
}

/*
 * Clamp a UTF-8 buffer to <= max_len without splitting a multi-byte UTF-8
 * sequence. Sets CW_CLIP_FLAG_TRUNCATED in *out_flags when truncated.
 */
static inline int cw_clip_clamp_utf8(const uint8_t *data,
                                     size_t len,
                                     size_t max_len,
                                     size_t *out_len,
                                     uint32_t *out_flags)
{
	if (!out_len || !out_flags || len == 0 || max_len == 0)
		return CW_CLIP_ERR_INVALID;

	if (len <= max_len) {
		*out_len = len;
		return CW_CLIP_OK;
	}

	size_t cut = max_len;
	if (data && (data[cut] & 0xC0u) == 0x80u) {
		size_t p = cut;
		while (p > 0 && (cut - p) < 4u && (data[p] & 0xC0u) == 0x80u)
			p--;
		if ((data[p] & 0xC0u) == 0xC0u)
			cut = p;
	}

	*out_len = cut;
	*out_flags |= CW_CLIP_FLAG_TRUNCATED;
	return CW_CLIP_CLAMPED;
}

/*
 * Check or clamp a CW_CLIP_SYNC payload size according to its kind cap.
 * Text payloads above CW_CLIP_TEXT_MAX are clamped; binary PNG images above
 * CW_CLIP_IMAGE_MAX and file URI lists above CW_CLIP_FILE_URI_MAX are rejected
 * cleanly so receivers never observe corrupt half-images or truncated paths.
 */
static inline int cw_clip_check_payload(uint32_t kind,
                                        size_t raw_len,
                                        size_t *out_len,
                                        uint32_t *out_flags)
{
	if (!out_len || !out_flags || raw_len == 0)
		return CW_CLIP_ERR_INVALID;

	size_t cap = cw_clip_max_bytes(kind);
	if (cap == 0)
		return CW_CLIP_ERR_INVALID;

	if (raw_len <= cap) {
		*out_len = raw_len;
		return CW_CLIP_OK;
	}

	*out_flags |= CW_CLIP_FLAG_TRUNCATED;
	if (kind == CW_CLIP_KIND_TEXT_UTF8) {
		*out_len = cap;
		return CW_CLIP_CLAMPED;
	}

	*out_len = 0;
	return CW_CLIP_ERR_OVERSIZED;
}

/* Validate an incoming CW_CLIP_SYNC header against its wire body length. */
static inline bool cw_clip_validate_msg(const struct cw_clip_sync *msg,
                                        size_t wire_body_len)
{
	if (!msg || wire_body_len < sizeof(*msg))
		return false;
	if (msg->pad != 0)
		return false;
	if (msg->meta_len > CW_CLIP_META_MAX)
		return false;

	size_t cap = cw_clip_max_bytes(msg->kind);
	if (cap == 0)
		return false;
	if (msg->payload_len == 0 || (size_t)msg->payload_len > cap)
		return false;

	size_t rem = wire_body_len - sizeof(*msg);
	if ((size_t)msg->meta_len > rem)
		return false;
	return (rem - (size_t)msg->meta_len) == (size_t)msg->payload_len;
}

#if defined(__STDC_VERSION__) && __STDC_VERSION__ >= 201112L
_Static_assert(sizeof(struct cw_handoff_caps) == 8, "cw_handoff_caps wire size");
_Static_assert(_Alignof(struct cw_handoff_caps) == 4, "cw_handoff_caps alignment");
_Static_assert(sizeof(struct cw_open_url) == 12, "cw_open_url wire size");
_Static_assert(_Alignof(struct cw_open_url) == 4, "cw_open_url alignment");
_Static_assert(sizeof(struct cw_open_file) == 16, "cw_open_file wire size");
_Static_assert(_Alignof(struct cw_open_file) == 4, "cw_open_file alignment");
_Static_assert(sizeof(struct cw_clip_sync) == 20, "cw_clip_sync wire size");
_Static_assert(_Alignof(struct cw_clip_sync) == 4, "cw_clip_sync alignment");
_Static_assert(offsetof(struct cw_clip_sync, seq) == 0, "cw_clip_sync.seq offset");
_Static_assert(offsetof(struct cw_clip_sync, kind) == 4, "cw_clip_sync.kind offset");
_Static_assert(offsetof(struct cw_clip_sync, flags) == 8, "cw_clip_sync.flags offset");
_Static_assert(offsetof(struct cw_clip_sync, payload_len) == 12, "cw_clip_sync.payload_len offset");
_Static_assert(offsetof(struct cw_clip_sync, meta_len) == 16, "cw_clip_sync.meta_len offset");
_Static_assert(offsetof(struct cw_clip_sync, pad) == 18, "cw_clip_sync.pad offset");
_Static_assert(sizeof(struct cw_app_catalog) == 16, "cw_app_catalog wire size");
_Static_assert(_Alignof(struct cw_app_catalog) == 4, "cw_app_catalog alignment");
_Static_assert(sizeof(struct cw_app_entry) == 12, "cw_app_entry wire size");
_Static_assert(_Alignof(struct cw_app_entry) == 4, "cw_app_entry alignment");
_Static_assert(sizeof(struct cw_launch_app) == 16, "cw_launch_app wire size");
_Static_assert(_Alignof(struct cw_launch_app) == 4, "cw_launch_app alignment");
_Static_assert(sizeof(struct cw_catalog_req) == 8, "cw_catalog_req wire size");
_Static_assert(_Alignof(struct cw_catalog_req) == 4, "cw_catalog_req alignment");
_Static_assert(sizeof(struct cw_handoff_status) == 16, "cw_handoff_status wire size");
_Static_assert(_Alignof(struct cw_handoff_status) == 4, "cw_handoff_status alignment");
#endif

#endif /* CORONA_HANDOFF_PROTO_H */
