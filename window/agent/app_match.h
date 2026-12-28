/* SPDX-License-Identifier: GPL-2.0-or-later OR LGPL-3.0-or-later */
/*
 * app_match.h: wrapper/stub & companion application window matching policy.
 *
 * Pure C11 header (freestanding-safe when CORONA_FREESTANDING is defined) shared
 * between the macOS guest agent (winstream.c) and Linux host unit tests.
 *
 * Handles:
 *  - Direct PID / exact owner name / exact bundle identifier matches
 *  - Bundle/executable path matches (e.g. launcher stub -> real .app binary)
 *  - Wrapper token matches (e.g. "Autodesk Fusion" -> owner "Fusion")
 *  - Non-Apple reverse-DNS vendor companion matches (e.g. com.autodesk.* ->
 *    com.autodesk.fusion360 and com.autodesk.AdskIdentityManager, while strictly
 *    excluding com.apple.* so Safari never captures Finder/Mail/TextEdit)
 *  - Shared non-generic brand prefix companion matches
 *  - Newly-spawned frontmost regular GUI app fallback during active launch grace
 *    window, strictly excluding macOS system/shell processes
 */
#ifndef CORONA_APP_MATCH_H
#define CORONA_APP_MATCH_H

#include <stddef.h>

struct corona_app_spec {
	int pid;
	const char *name;
	const char *bundle_id;
	const char *app_path;
};

struct corona_app_cand {
	int pid;
	const char *owner;
	const char *bundle_id;
	const char *bundle_path;
	const char *exec_path;
	int is_regular;
	int is_active;
	int is_new_since_launch;
	int in_launch_grace;
};

enum corona_app_match_kind {
	CORONA_MATCH_NONE = 0,
	CORONA_MATCH_PID = 1,
	CORONA_MATCH_EXACT_NAME = 2,
	CORONA_MATCH_EXACT_BUNDLE = 3,
	CORONA_MATCH_PATH = 4,
	CORONA_MATCH_WRAPPER_TOKEN = 5,
	CORONA_MATCH_VENDOR_COMPANION = 6,
	CORONA_MATCH_BRAND_COMPANION = 7,
	CORONA_MATCH_FRONTMOST_NEW = 8,
};

static inline char corona_am_lower(char c) {
	return (c >= 'A' && c <= 'Z') ? (char)(c + ('a' - 'A')) : c;
}

static inline size_t corona_am_strlen(const char *s) {
	if (!s) return 0;
	size_t n = 0;
	while (s[n]) n++;
	return n;
}

static inline int corona_am_ci_eq_n(const char *a, size_t al, const char *b, size_t bl) {
	if (al != bl) return 0;
	for (size_t i = 0; i < al; i++) {
		if (corona_am_lower(a[i]) != corona_am_lower(b[i])) return 0;
	}
	return 1;
}

static inline int corona_am_ci_eq(const char *a, const char *b) {
	if (!a || !b) return 0;
	return corona_am_ci_eq_n(a, corona_am_strlen(a), b, corona_am_strlen(b));
}

static inline int corona_am_ci_prefix(const char *s, const char *pfx) {
	if (!s || !pfx) return 0;
	size_t pl = corona_am_strlen(pfx);
	if (corona_am_strlen(s) < pl) return 0;
	return corona_am_ci_eq_n(s, pl, pfx, pl);
}

static inline size_t corona_am_strip_app_ext(const char *s) {
	size_t n = corona_am_strlen(s);
	if (n > 4 && corona_am_ci_eq_n(s + n - 4, 4, ".app", 4)) return n - 4;
	return n;
}

static inline int corona_am_is_sep(char c) {
	return c == ' ' || c == '\t' || c == '-' || c == '_' || c == '.' || c == '/';
}

static inline int corona_am_is_generic_word(const char *w, size_t len) {
	static const char *const words[] = {
		"app", "apps", "application", "mac", "macos", "osx", "apple",
		"system", "helper", "agent", "daemon", "service", "services",
		"launcher", "installer", "updater", "scriptapp", "streamer",
		"client", "server", "viewer", "manager", "utility", "utilities",
		"desktop", "window", "pro", "free", "open", "new", "the", "for",
		"and", "with", "com", "org", "net", "edu", "gov", "dls", "web",
		"smart", "quick", "super", "core", "framework", "runtime", "studio"
	};
	if (len < 4) return 1;
	for (size_t i = 0; i < sizeof(words) / sizeof(words[0]); i++) {
		if (corona_am_ci_eq_n(w, len, words[i], corona_am_strlen(words[i]))) return 1;
	}
	return 0;
}

static inline int corona_is_shell_app(const char *owner, const char *bundle_id) {
	static const char *const shell_owners[] = {
		"Finder", "Dock", "WindowServer", "SystemUIServer", "Control Center",
		"Notification Center", "Spotlight", "loginwindow", "WindowManager",
		"Wallpaper", "ScreenSaverEngine", "winstream", "CoreServicesUIAgent",
		"UserNotificationCenter", "UniversalControl", "TextInputMenuAgent",
		"TextInputSwitcher", "AirPlayUIAgent", "Siri", "OSDUIHelper"
	};
	static const char *const shell_bids[] = {
		"com.apple.finder", "com.apple.dock", "com.apple.systemuiserver",
		"com.apple.controlcenter", "com.apple.notificationcenterui",
		"com.apple.Spotlight", "com.apple.loginwindow", "com.apple.WindowManager",
		"com.apple.wallpaper.agent", "com.apple.ScreenSaver.Engine",
		"com.apple.coreservices.uiagent", "com.apple.UserNotificationCenter",
		"com.apple.universalcontrol", "com.apple.Siri"
	};
	if (owner && owner[0]) {
		for (size_t i = 0; i < sizeof(shell_owners) / sizeof(shell_owners[0]); i++) {
			if (corona_am_ci_eq(owner, shell_owners[i])) return 1;
		}
	}
	if (bundle_id && bundle_id[0]) {
		for (size_t i = 0; i < sizeof(shell_bids) / sizeof(shell_bids[0]); i++) {
			if (corona_am_ci_eq(bundle_id, shell_bids[i])) return 1;
		}
	}
	return 0;
}

/* True if needle (length nlen) appears as a whole delimited token sequence inside haystack. */
static inline int corona_am_has_token(const char *hay, const char *needle, size_t nlen) {
	if (!hay || !needle || nlen == 0) return 0;
	size_t hlen = corona_am_strlen(hay);
	if (hlen < nlen) return 0;
	for (size_t i = 0; i + nlen <= hlen; i++) {
		int left_ok = (i == 0) || corona_am_is_sep(hay[i - 1]);
		int right_ok = (i + nlen == hlen) || corona_am_is_sep(hay[i + nlen]);
		if (left_ok && right_ok && corona_am_ci_eq_n(hay + i, nlen, needle, nlen))
			return 1;
	}
	return 0;
}

/* True if path contains "/<name>.app" or ends with "/<name>" (case-insensitive). */
static inline int corona_am_path_has_name(const char *path, const char *name, size_t nlen) {
	if (!path || !name || nlen < 4) return 0;
	size_t plen = corona_am_strlen(path);
	for (size_t i = 0; i < plen; i++) {
		if (i > 0 && path[i - 1] != '/') continue;
		if (i + nlen <= plen && corona_am_ci_eq_n(path + i, nlen, name, nlen)) {
			size_t end = i + nlen;
			if (end == plen || path[end] == '/') return 1;
			if (end + 4 <= plen && corona_am_ci_eq_n(path + end, 4, ".app", 4) &&
			    (end + 4 == plen || path[end + 4] == '/'))
				return 1;
		}
	}
	return 0;
}

/* Extract two-segment reverse-DNS vendor prefix ("com.autodesk") from bundle id. */
static inline int corona_am_vendor_prefix(const char *bid, const char **out_start, size_t *out_len) {
	if (!bid || !bid[0]) return 0;
	const char *dot1 = 0;
	for (const char *p = bid; *p; p++) {
		if (*p == '.') { dot1 = p; break; }
	}
	if (!dot1 || dot1 == bid) return 0;
	const char *vstart = dot1 + 1;
	if (!*vstart) return 0;
	const char *dot2 = vstart;
	while (*dot2 && *dot2 != '.') dot2++;
	size_t vlen = (size_t)(dot2 - vstart);
	if (vlen < 3) return 0;
	/* Never cross-match OS/system bundle namespaces (Safari must never match Finder/Mail/TextEdit). */
	if (corona_am_ci_eq_n(vstart, vlen, "apple", 5) ||
	    corona_am_ci_eq_n(vstart, vlen, "macos", 5) ||
	    corona_am_ci_eq_n(vstart, vlen, "darwin", 6))
		return 0;
	*out_start = bid;
	*out_len = (size_t)(dot2 - bid);
	return 1;
}

/* Extract leading brand word from a multi-word app name (e.g. "Autodesk" from "Autodesk Fusion"). */
static inline int corona_am_first_word(const char *s, size_t slen, const char **out_w, size_t *out_len) {
	if (!s || slen == 0) return 0;
	size_t i = 0;
	while (i < slen && (s[i] == ' ' || s[i] == '\t')) i++;
	size_t start = i;
	while (i < slen && s[i] != ' ' && s[i] != '\t' && s[i] != '-' && s[i] != '_') i++;
	size_t wlen = i - start;
	/* Require at least one more non-separator character after the first word (multi-word name). */
	size_t j = i;
	while (j < slen && (s[j] == ' ' || s[j] == '\t' || s[j] == '-' || s[j] == '_')) j++;
	if (j >= slen) return 0;
	if (corona_am_is_generic_word(s + start, wlen)) return 0;
	*out_w = s + start;
	*out_len = wlen;
	return 1;
}

static inline int corona_app_match(const struct corona_app_spec *spec, const struct corona_app_cand *cand) {
	if (!spec || !cand) return CORONA_MATCH_NONE;

	size_t sname_len = corona_am_strip_app_ext(spec->name);
	size_t cname_len = corona_am_strip_app_ext(cand->owner);

	/* 1. Exact PID match */
	if (spec->pid > 0 && cand->pid > 0 && spec->pid == cand->pid)
		return CORONA_MATCH_PID;

	/* 2. Exact display/owner name match */
	if (sname_len > 0 && cname_len > 0 &&
	    corona_am_ci_eq_n(spec->name, sname_len, cand->owner, cname_len))
		return CORONA_MATCH_EXACT_NAME;

	/* 3. Exact bundle identifier match */
	if (spec->bundle_id && spec->bundle_id[0] && cand->bundle_id && cand->bundle_id[0] &&
	    corona_am_ci_eq(spec->bundle_id, cand->bundle_id))
		return CORONA_MATCH_EXACT_BUNDLE;

	/* Shell/system apps (Finder, Dock, Control Center, etc.) only ever match explicitly above. */
	if (corona_is_shell_app(cand->owner, cand->bundle_id))
		return CORONA_MATCH_NONE;

	/* Two distinct com.apple.* apps must never heuristically cross-match. */
	if (spec->bundle_id && cand->bundle_id &&
	    corona_am_ci_prefix(spec->bundle_id, "com.apple.") &&
	    corona_am_ci_prefix(cand->bundle_id, "com.apple."))
		return CORONA_MATCH_NONE;

	/* 4. Bundle / executable path match */
	if (spec->app_path && spec->app_path[0] && cand->bundle_path && cand->bundle_path[0] &&
	    corona_am_ci_eq(spec->app_path, cand->bundle_path))
		return CORONA_MATCH_PATH;
	if (sname_len >= 4) {
		if (corona_am_path_has_name(cand->bundle_path, spec->name, sname_len) ||
		    corona_am_path_has_name(cand->exec_path, spec->name, sname_len))
			return CORONA_MATCH_PATH;
	}

	/* 5. Wrapper token match (e.g. "Autodesk Fusion" <-> "Fusion", or bundle id token) */
	if (cname_len >= 4 && !corona_am_is_generic_word(cand->owner, cname_len)) {
		if ((sname_len > cname_len && corona_am_has_token(spec->name, cand->owner, cname_len)) ||
		    (spec->bundle_id && corona_am_has_token(spec->bundle_id, cand->owner, cname_len)))
			return CORONA_MATCH_WRAPPER_TOKEN;
	}
	if (sname_len >= 4 && !corona_am_is_generic_word(spec->name, sname_len)) {
		if ((cname_len > sname_len && corona_am_has_token(cand->owner, spec->name, sname_len)) ||
		    (cand->bundle_id && corona_am_has_token(cand->bundle_id, spec->name, sname_len)))
			return CORONA_MATCH_WRAPPER_TOKEN;
	}

	/* 6. Non-Apple vendor-prefix companion match (com.autodesk.* -> fusion360, AdskIdentityManager) */
	{
		const char *sp = 0, *cp = 0;
		size_t sl = 0, cl = 0;
		if (corona_am_vendor_prefix(spec->bundle_id, &sp, &sl) &&
		    corona_am_vendor_prefix(cand->bundle_id, &cp, &cl) &&
		    corona_am_ci_eq_n(sp, sl, cp, cl))
			return CORONA_MATCH_VENDOR_COMPANION;
	}

	/* 7. Shared non-generic brand prefix ("Autodesk Fusion" <-> "Autodesk Identity Manager") */
	{
		const char *sw = 0, *cw = 0;
		size_t sl = 0, cl = 0;
		if (corona_am_first_word(spec->name, sname_len, &sw, &sl) &&
		    corona_am_first_word(cand->owner, cname_len, &cw, &cl) &&
		    corona_am_ci_eq_n(sw, sl, cw, cl))
			return CORONA_MATCH_BRAND_COMPANION;
	}

	/* 8. Newly-spawned frontmost regular GUI app fallback during active launch grace window */
	if (cand->in_launch_grace && cand->is_new_since_launch && cand->is_regular && cand->is_active)
		return CORONA_MATCH_FRONTMOST_NEW;

	return CORONA_MATCH_NONE;
}

#endif /* CORONA_APP_MATCH_H */
