/* SPDX-License-Identifier: GPL-2.0-or-later OR LGPL-3.0-or-later */
/*
 * test_handoff_proto.c: host-runnable C11 unit test suite for handoff-proto.h:
 *   - wire struct sizes, alignments, and disjoint message types
 *   - URL scheme allowlist (http/https/mailto) & control-char rejection
 *   - guest virtiofs shared-mount path translation, boundary & traversal checks
 *   - bounded rich clipboard payload caps, UTF-8 boundary clamping, and wire validation
 */
#include "handoff-proto.h"

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>

static int g_failures = 0;
static int g_tests = 0;

#define EXPECT(cond, msg) do {                                            \
	if (!(cond)) {                                                    \
		fprintf(stderr, "FAIL [%s:%d]: %s\n",                     \
		        __func__, __LINE__, (msg));                       \
		g_failures++;                                             \
		return;                                                   \
	}                                                                 \
} while (0)

#define RUN_TEST(fn) do {                                                 \
	int before = g_failures;                                          \
	g_tests++;                                                        \
	fn();                                                             \
	if (g_failures == before)                                         \
		printf("PASS %s\n", #fn);                                 \
} while (0)

static void test_wire_sizes_and_alignment(void)
{
	EXPECT(sizeof(struct cw_handoff_caps) == 8, "cw_handoff_caps == 8");
	EXPECT(sizeof(struct cw_open_url) == 12, "cw_open_url == 12");
	EXPECT(sizeof(struct cw_open_file) == 16, "cw_open_file == 16");
	EXPECT(sizeof(struct cw_clip_sync) == 20, "cw_clip_sync == 20");
	EXPECT(sizeof(struct cw_app_catalog) == 16, "cw_app_catalog == 16");
	EXPECT(sizeof(struct cw_app_entry) == 12, "cw_app_entry == 12");
	EXPECT(sizeof(struct cw_launch_app) == 16, "cw_launch_app == 16");
	EXPECT(sizeof(struct cw_catalog_req) == 8, "cw_catalog_req == 8");
	EXPECT(sizeof(struct cw_handoff_status) == 16, "cw_handoff_status == 16");

	EXPECT(CW_OPEN_URL == 32 && CW_OPEN_FILE == 33 &&
	       CW_APP_CATALOG == 34 && CW_LAUNCH_STATUS == 35 &&
	       CW_CLIP_SYNC == 36,
	       "guest->host / bidirectional extension message IDs");
	EXPECT(CW_LAUNCH_APP == 132 && CW_CATALOG_REQ == 133 &&
	       CW_HANDOFF_RESULT == 134 && CW_HANDOFF_CAPS == 135,
	       "host->guest extension message IDs");
	EXPECT(strcmp(CW_DEFAULT_SHARED_MOUNT, "/Volumes/CoronaHost") == 0,
	       "default shared mount is /Volumes/CoronaHost");
	EXPECT((int)CW_OPEN_URL > (int)CW_NC_RECT &&
	       (int)CW_LAUNCH_APP > (int)CW_NC_OFF,
	       "extension IDs disjoint from base proto.h");

	struct cw_app_entry e = { 0, 16, 6, 25, 0 };
	size_t ws = cw_app_entry_wire_size(&e);
	EXPECT(ws == 60u && (ws % 4u) == 0u, "cw_app_entry_wire_size rounds up to 4-byte boundary");

	struct cw_app_entry e_exact = { 0, 16, 4, 24, 0 };
	EXPECT(cw_app_entry_wire_size(&e_exact) == 56u, "already 4-byte aligned entry stays exact");
}

static void test_url_scheme_allowlist(void)
{
	const char *good[] = {
		"http://example.com",
		"https://aurora-silicon.org/docs/corona?v=2#top",
		"HTTP://EXAMPLE.ORG/Index",
		"HTTPS://sub.domain.test:8443/a/b",
		"mailto:dev@example.org",
		"MAILTO:user@example.com?subject=Hello"
	};
	for (size_t i = 0; i < sizeof(good) / sizeof(good[0]); i++) {
		EXPECT(cw_url_scheme_allowed(good[i], strlen(good[i])),
		       "allowed scheme should pass");
	}

	const char *bad[] = {
		"",
		"example.com",
		"file:///etc/passwd",
		"FILE:///Volumes/CoronaHost/a.txt",
		"javascript:alert(1)",
		"data:text/html,<h1>x</h1>",
		"ssh://user@host",
		"smb://server/share",
		"applescript://com.apple.scripteditor",
		"ftp://example.com/file",
		"http://",
		"https:///nohost",
		"http:// space.example",
		"http:example.com",
		"mailto:",
		"mailto: leading-space@example.com",
		"https://example.com/bad\nheader",
		"https://example.com/bad\rheader",
		"https://example.com/bad\tchar"
	};
	for (size_t i = 0; i < sizeof(bad) / sizeof(bad[0]); i++) {
		EXPECT(!cw_url_scheme_allowed(bad[i], strlen(bad[i])),
		       "disallowed or malformed URL should be rejected");
	}

	EXPECT(!cw_url_scheme_allowed(NULL, 10), "NULL URL rejected");
	EXPECT(!cw_url_scheme_allowed("https://example.com\0hidden", 26),
	       "embedded NUL byte rejected");

	static char huge_url[CW_HANDOFF_URL_MAX + 32];
	memcpy(huge_url, "https://example.com/", 20);
	memset(huge_url + 20, 'a', CW_HANDOFF_URL_MAX);
	huge_url[CW_HANDOFF_URL_MAX + 20] = '\0';
	EXPECT(cw_url_scheme_allowed(huge_url, CW_HANDOFF_URL_MAX),
	       "exact CW_HANDOFF_URL_MAX accepted");
	EXPECT(!cw_url_scheme_allowed(huge_url, CW_HANDOFF_URL_MAX + 1u),
	       "URL > CW_HANDOFF_URL_MAX rejected");
}

static void test_virtiofs_path_translation(void)
{
	char rel[CW_HANDOFF_PATH_MAX + 1];
	size_t rlen = 0;

	/* Standard translation under default /Volumes/CoronaHost */
	int rc = cw_translate_virtiofs_path("/Volumes/CoronaHost/Downloads/report.pdf",
	                                    CW_DEFAULT_SHARED_MOUNT,
	                                    rel, sizeof(rel), &rlen);
	EXPECT(rc == CW_PATH_OK, "path under default mount translates");
	EXPECT(strcmp(rel, "Downloads/report.pdf") == 0 && rlen == 20u,
	       "relative path strips mount prefix cleanly");

	/* Redundant slashes and dot segments normalized */
	rc = cw_translate_virtiofs_path("/Volumes/CoronaHost///a/./b//./c.txt",
	                                CW_DEFAULT_SHARED_MOUNT,
	                                rel, sizeof(rel), &rlen);
	EXPECT(rc == CW_PATH_OK && strcmp(rel, "a/b/c.txt") == 0,
	       "redundant slashes and '.' collapsed");

	/* Exact mount root normalizes to '.' */
	rc = cw_translate_virtiofs_path("/Volumes/CoronaHost",
	                                CW_DEFAULT_SHARED_MOUNT,
	                                rel, sizeof(rel), &rlen);
	EXPECT(rc == CW_PATH_OK && strcmp(rel, ".") == 0 && rlen == 1u,
	       "exact mount root maps to '.'");
	rc = cw_translate_virtiofs_path("/Volumes/CoronaHost/",
	                                "/Volumes/CoronaHost/",
	                                rel, sizeof(rel), &rlen);
	EXPECT(rc == CW_PATH_OK && strcmp(rel, ".") == 0,
	       "trailing slashes on mount root and guest path map to '.'");

	/* Configurable custom mount root and benign dotted filenames */
	rc = cw_translate_virtiofs_path("/Volumes/SharedWork/proj/.env/..notes/a..b.txt",
	                                "/Volumes/SharedWork/",
	                                rel, sizeof(rel), &rlen);
	EXPECT(rc == CW_PATH_OK && strcmp(rel, "proj/.env/..notes/a..b.txt") == 0,
	       "custom mount root & non-traversal dotted names allowed");

	/* Component-boundary check: prefix collision must NOT match */
	rc = cw_translate_virtiofs_path("/Volumes/CoronaHost2/secret.txt",
	                                CW_DEFAULT_SHARED_MOUNT,
	                                rel, sizeof(rel), &rlen);
	EXPECT(rc == CW_PATH_OUTSIDE_MOUNT, "sibling mount prefix does not match");

	rc = cw_translate_virtiofs_path("/Users/guest/Desktop/note.txt",
	                                CW_DEFAULT_SHARED_MOUNT,
	                                rel, sizeof(rel), &rlen);
	EXPECT(rc == CW_PATH_OUTSIDE_MOUNT, "normal macOS path marked outside mount");
}

static void test_virtiofs_path_traversal_and_bounds(void)
{
	char rel[CW_HANDOFF_PATH_MAX + 1];
	size_t rlen = 0;

	const char *traversals[] = {
		"/Volumes/CoronaHost/../etc/passwd",
		"/Volumes/CoronaHost/sub/../../etc/passwd",
		"/Volumes/CoronaHost/a/../b",
		"/Volumes/CoronaHost/..",
		"/Volumes/CoronaHost/a/b/..",
		"/Users/guest/../secret"
	};
	for (size_t i = 0; i < sizeof(traversals) / sizeof(traversals[0]); i++) {
		int rc = cw_translate_virtiofs_path(traversals[i],
		                                    CW_DEFAULT_SHARED_MOUNT,
		                                    rel, sizeof(rel), &rlen);
		EXPECT(rc == CW_PATH_ERR_TRAVERSAL, "path traversal must be rejected");
	}

	/* Invalid inputs */
	EXPECT(cw_translate_virtiofs_path(NULL, CW_DEFAULT_SHARED_MOUNT, rel, sizeof(rel), NULL) == CW_PATH_ERR_INVALID,
	       "NULL guest_path rejected");
	EXPECT(cw_translate_virtiofs_path("Downloads/a.txt", CW_DEFAULT_SHARED_MOUNT, rel, sizeof(rel), NULL) == CW_PATH_ERR_INVALID,
	       "relative guest_path rejected");
	EXPECT(cw_translate_virtiofs_path("/Volumes/CoronaHost/a", "/", rel, sizeof(rel), NULL) == CW_PATH_ERR_INVALID,
	       "bare '/' mount_root rejected");
	EXPECT(cw_translate_virtiofs_path("/Volumes/CoronaHost/a", "Volumes/CoronaHost", rel, sizeof(rel), NULL) == CW_PATH_ERR_INVALID,
	       "relative mount_root rejected");
	EXPECT(cw_translate_virtiofs_path("/Volumes/CoronaHost/a\\b", CW_DEFAULT_SHARED_MOUNT, rel, sizeof(rel), NULL) == CW_PATH_ERR_INVALID,
	       "backslash rejected");
	EXPECT(cw_translate_virtiofs_path("/Volumes/CoronaHost/a\nb", CW_DEFAULT_SHARED_MOUNT, rel, sizeof(rel), NULL) == CW_PATH_ERR_INVALID,
	       "newline control char rejected");

	/* Output buffer too small */
	char tiny[4];
	EXPECT(cw_translate_virtiofs_path("/Volumes/CoronaHost/abcdef", CW_DEFAULT_SHARED_MOUNT, tiny, sizeof(tiny), NULL) == CW_PATH_ERR_BUF_SMALL,
	       "small output buffer rejected cleanly");
	EXPECT(cw_translate_virtiofs_path("/Volumes/CoronaHost/abc", CW_DEFAULT_SHARED_MOUNT, tiny, sizeof(tiny), NULL) == CW_PATH_OK &&
	       strcmp(tiny, "abc") == 0,
	       "exact output buffer fit succeeds");

	/* Oversized guest path > CW_HANDOFF_PATH_MAX */
	static char huge_path[CW_HANDOFF_PATH_MAX + 64];
	memcpy(huge_path, "/Volumes/CoronaHost/", 20);
	memset(huge_path + 20, 'x', CW_HANDOFF_PATH_MAX);
	huge_path[CW_HANDOFF_PATH_MAX + 20] = '\0';
	EXPECT(cw_translate_virtiofs_path(huge_path, CW_DEFAULT_SHARED_MOUNT, rel, sizeof(rel), NULL) == CW_PATH_ERR_TOO_LONG,
	       "path > CW_HANDOFF_PATH_MAX rejected");
}

static void test_clipboard_caps_and_clamping(void)
{
	EXPECT(cw_clip_max_bytes(CW_CLIP_KIND_TEXT_UTF8) == (1u * 1024u * 1024u), "text cap == 1 MiB");
	EXPECT(cw_clip_max_bytes(CW_CLIP_KIND_IMAGE_PNG) == (8u * 1024u * 1024u), "PNG cap == 8 MiB");
	EXPECT(cw_clip_max_bytes(CW_CLIP_KIND_FILE_URI) == (64u * 1024u), "file URI cap == 64 KiB");
	EXPECT(cw_clip_max_bytes(0) == 0u && cw_clip_max_bytes(99) == 0u, "unknown kinds return 0");

	size_t out_len = 0;
	uint32_t flags = 0;

	/* Text fits exactly */
	EXPECT(cw_clip_check_payload(CW_CLIP_KIND_TEXT_UTF8, CW_CLIP_TEXT_MAX, &out_len, &flags) == CW_CLIP_OK,
	       "exact 1 MiB text fits");
	EXPECT(out_len == CW_CLIP_TEXT_MAX && flags == 0u, "no truncation flag at cap");

	/* Text exceeds cap -> clamped cleanly */
	flags = 0;
	EXPECT(cw_clip_check_payload(CW_CLIP_KIND_TEXT_UTF8, CW_CLIP_TEXT_MAX + 1234u, &out_len, &flags) == CW_CLIP_CLAMPED,
	       "oversized text clamped");
	EXPECT(out_len == CW_CLIP_TEXT_MAX && (flags & CW_CLIP_FLAG_TRUNCATED) != 0u,
	       "clamped text sets TRUNCATED flag");

	/* PNG at 8 MiB exact cap passes; 8 MiB + 1 rejected (never corrupt half-PNG) */
	flags = 0;
	EXPECT(cw_clip_check_payload(CW_CLIP_KIND_IMAGE_PNG, CW_CLIP_IMAGE_MAX, &out_len, &flags) == CW_CLIP_OK &&
	       out_len == CW_CLIP_IMAGE_MAX && flags == 0u,
	       "exact 8 MiB PNG passes");
	EXPECT(cw_clip_check_payload(CW_CLIP_KIND_IMAGE_PNG, CW_CLIP_IMAGE_MAX + 1u, &out_len, &flags) == CW_CLIP_ERR_OVERSIZED &&
	       out_len == 0u && (flags & CW_CLIP_FLAG_TRUNCATED) != 0u,
	       "PNG > 8 MiB rejected with TRUNCATED flag");

	/* File URI cap */
	flags = 0;
	EXPECT(cw_clip_check_payload(CW_CLIP_KIND_FILE_URI, CW_CLIP_FILE_URI_MAX, &out_len, &flags) == CW_CLIP_OK,
	       "exact 64 KiB file URI list passes");
	EXPECT(cw_clip_check_payload(CW_CLIP_KIND_FILE_URI, CW_CLIP_FILE_URI_MAX + 1u, &out_len, &flags) == CW_CLIP_ERR_OVERSIZED &&
	       out_len == 0u,
	       "file URI list > 64 KiB rejected");

	/* Zero-length / invalid kind rejected */
	flags = 0;
	EXPECT(cw_clip_check_payload(CW_CLIP_KIND_TEXT_UTF8, 0, &out_len, &flags) == CW_CLIP_ERR_INVALID,
	       "zero-length payload rejected");
	EXPECT(cw_clip_check_payload(42, 16, &out_len, &flags) == CW_CLIP_ERR_INVALID,
	       "unknown kind rejected");

	/* UTF-8 multi-byte boundary clamping: "ab" + 3-byte check mark (E2 9C 93) + "c" */
	const uint8_t u3[] = { 'a', 'b', 0xE2u, 0x9Cu, 0x93u, 'c' };
	flags = 0;
	EXPECT(cw_clip_clamp_utf8(u3, sizeof(u3), 4u, &out_len, &flags) == CW_CLIP_CLAMPED &&
	       out_len == 2u && (flags & CW_CLIP_FLAG_TRUNCATED) != 0u,
	       "3-byte UTF-8 sequence not split mid-codepoint (cap 4 -> 2)");
	flags = 0;
	EXPECT(cw_clip_clamp_utf8(u3, sizeof(u3), 3u, &out_len, &flags) == CW_CLIP_CLAMPED &&
	       out_len == 2u,
	       "3-byte UTF-8 sequence not split mid-codepoint (cap 3 -> 2)");
	flags = 0;
	EXPECT(cw_clip_clamp_utf8(u3, sizeof(u3), 5u, &out_len, &flags) == CW_CLIP_CLAMPED &&
	       out_len == 5u,
	       "exact boundary after 3-byte UTF-8 keeps full codepoint");

	/* 4-byte UTF-8 emoji (F0 9F 98 80) + "x" */
	const uint8_t u4[] = { 0xF0u, 0x9Fu, 0x98u, 0x80u, 'x' };
	flags = 0;
	EXPECT(cw_clip_clamp_utf8(u4, sizeof(u4), 3u, &out_len, &flags) == CW_CLIP_CLAMPED &&
	       out_len == 0u,
	       "4-byte UTF-8 cut at byte 3 backs up to 0");
	flags = 0;
	EXPECT(cw_clip_clamp_utf8(u4, sizeof(u4), 4u, &out_len, &flags) == CW_CLIP_CLAMPED &&
	       out_len == 4u,
	       "4-byte UTF-8 exact fit at byte 4 keeps full emoji");
}

static void test_clipboard_wire_validation(void)
{
	struct cw_clip_sync ok_text = {
		.seq = 1,
		.kind = CW_CLIP_KIND_TEXT_UTF8,
		.flags = 0,
		.payload_len = 11,
		.meta_len = 24,
		.pad = 0
	};
	EXPECT(cw_clip_validate_msg(&ok_text, sizeof(ok_text) + 24u + 11u),
	       "valid text cw_clip_sync passes");

	struct cw_clip_sync ok_png = {
		.seq = 2,
		.kind = CW_CLIP_KIND_IMAGE_PNG,
		.flags = CW_CLIP_FLAG_FROM_TIFF,
		.payload_len = CW_CLIP_IMAGE_MAX,
		.meta_len = 9,
		.pad = 0
	};
	EXPECT(cw_clip_validate_msg(&ok_png, sizeof(ok_png) + 9u + CW_CLIP_IMAGE_MAX),
	       "valid 8 MiB PNG cw_clip_sync passes");

	struct cw_clip_sync ok_uri = {
		.seq = 3,
		.kind = CW_CLIP_KIND_FILE_URI,
		.flags = CW_CLIP_FLAG_VIRTIOFS_REL,
		.payload_len = 32,
		.meta_len = 13,
		.pad = 0
	};
	EXPECT(cw_clip_validate_msg(&ok_uri, sizeof(ok_uri) + 13u + 32u),
	       "valid file URI cw_clip_sync passes");

	/* Invalid cases */
	struct cw_clip_sync bad = ok_text;
	bad.pad = 1;
	EXPECT(!cw_clip_validate_msg(&bad, sizeof(bad) + 24u + 11u), "non-zero pad rejected");

	bad = ok_text;
	bad.meta_len = CW_CLIP_META_MAX + 1u;
	EXPECT(!cw_clip_validate_msg(&bad, sizeof(bad) + bad.meta_len + bad.payload_len),
	       "meta_len > CW_CLIP_META_MAX rejected");

	bad = ok_png;
	bad.payload_len = CW_CLIP_IMAGE_MAX + 1u;
	EXPECT(!cw_clip_validate_msg(&bad, sizeof(bad) + 9u + bad.payload_len),
	       "PNG payload > 8 MiB rejected");

	bad = ok_text;
	bad.payload_len = 0;
	EXPECT(!cw_clip_validate_msg(&bad, sizeof(bad) + 24u), "zero payload_len rejected");

	bad = ok_text;
	bad.kind = 99;
	EXPECT(!cw_clip_validate_msg(&bad, sizeof(bad) + 24u + 11u), "unknown kind rejected");

	EXPECT(!cw_clip_validate_msg(&ok_text, sizeof(ok_text) + 24u + 10u), "short body rejected");
	EXPECT(!cw_clip_validate_msg(&ok_text, sizeof(ok_text) + 24u + 12u), "trailing bytes rejected");
	EXPECT(!cw_clip_validate_msg(&ok_text, sizeof(ok_text) - 1u), "truncated header rejected");
	EXPECT(!cw_clip_validate_msg(NULL, 64), "NULL header rejected");
}

int main(void)
{
	RUN_TEST(test_wire_sizes_and_alignment);
	RUN_TEST(test_url_scheme_allowlist);
	RUN_TEST(test_virtiofs_path_translation);
	RUN_TEST(test_virtiofs_path_traversal_and_bounds);
	RUN_TEST(test_clipboard_caps_and_clamping);
	RUN_TEST(test_clipboard_wire_validation);

	if (g_failures > 0) {
		fprintf(stderr, "handoff-proto tests: %d failure(s) across %d tests\n",
		        g_failures, g_tests);
		return 1;
	}
	printf("handoff-proto tests: all %d tests passed\n", g_tests);
	return 0;
}
