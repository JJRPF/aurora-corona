/* SPDX-License-Identifier: GPL-2.0-or-later OR LGPL-3.0-or-later */
/* axmenu.inc: read an app's menus and press menu items through macOS's public Accessibility C API, without opening the menu on macOS.
 * Included by winstream.c. Runs on its own worker thread so AX IPC never stalls capture or input; replies go back to the main loop to send. */

#define AXM_BUDGET_NS 300000000ull
#define AXM_MSG_TIMEOUT 0.15f
#define AXM_ACT_TIMEOUT 0.25f
#define AXM_MAX_Q 256
#define AXM_ACT_RING 8
#define AXM_ATTR_COUNT 11

static int host_menus = 1, menu_dbg;

static int (*AXUIElementSetMessagingTimeout)(AXRef, float);
static int (*AXUIElementCopyMultipleAttributeValues)(AXRef, CFTypeRef, uint32_t, CFTypeRef *);
static unsigned long (*AXUIElementGetTypeID)(void);
static unsigned long (*CFGetTypeID)(CFTypeRef);
static unsigned long (*CFStringGetTypeID)(void);
static unsigned long (*CFBooleanGetTypeID)(void);
static unsigned long (*CFNumberGetTypeID)(void);
static unsigned long (*CFArrayGetTypeID)(void);
static Boolean (*CFBooleanGetValue)(CFTypeRef);
static Boolean (*CFEqual)(CFTypeRef, CFTypeRef);
static CFTypeRef (*CFArrayCreate)(const void *, const void **, CFIndex, const void *);
static CFIndex (*CFStringGetLength)(CFTypeRef);
struct axm_cfrange { CFIndex loc, len; };
static CFIndex (*CFStringGetBytes)(CFTypeRef, struct axm_cfrange, uint32_t, uint8_t, Boolean, uint8_t *, CFIndex, CFIndex *);

static unsigned long axm_tid_str, axm_tid_bool, axm_tid_num, axm_tid_arr, axm_tid_ax;
static CFTypeRef kAXMenuBar, kAXChildren, kAXRole, kAXSubrole, kAXTitle, kAXEnabled;
static CFTypeRef kAXMarkChar, kAXCmdChar, kAXCmdMods, kAXCmdGlyph, kAXCmdVK, kAXPrimaryEl;
static CFTypeRef kAXPress, kAXFrontmost, kAXRaise, kAXItemAttrs;

static void *axm_sem;
static volatile int axm_lock;
static int axm_syms_ok, axm_started;

struct axm_get_job {
	int pending;
	uint32_t win_id, menu_index, seq;
	int pid;
};
struct axm_act_job {
	uint32_t win_id, menu_index, depth;
	uint32_t path[CW_MENU_MAX_DEPTH];
	int pid;
	AXRef win_ax;
	uint16_t title_len;
	char title[1025];
};
struct axm_reply {
	int ready;
	struct cw_menu_tree hdr;
	struct cw_menu_item items[CW_MENU_MAX_ITEMS];
	char strings[CW_MENU_MAX_STR];
};

static struct axm_get_job axm_get_slot;
static struct axm_act_job axm_act_ring[AXM_ACT_RING];
static int axm_act_head, axm_act_count;
static struct axm_reply axm_reply_slot;
/* Worker-owned scratch buffer for building a reply outside axm_lock. */
static struct axm_reply axm_work_reply;

static void axm_spin_lock(void) { while (__atomic_exchange_n(&axm_lock, 1, __ATOMIC_ACQUIRE)) { } }
static void axm_spin_unlock(void) { __atomic_store_n(&axm_lock, 0, __ATOMIC_RELEASE); }

static int axm_cfstr_copy(CFTypeRef s, char *out, int cap) {
	if (!out || cap <= 0) return 0;
	out[0] = 0;
	if (!s || !axm_tid_str || !CFGetTypeID || CFGetTypeID(s) != axm_tid_str) return 0;
	if (CFStringGetCString(s, out, (CFIndex)cap, 0x08000100)) return (int)strlen(out);
	if (CFStringGetLength && CFStringGetBytes) {
		CFIndex n = CFStringGetLength(s), used = 0;
		if (n > 0) {
			CFStringGetBytes(s, (struct axm_cfrange){ 0, n }, 0x08000100, 0, 0, (uint8_t *)out, (CFIndex)(cap - 1), &used);
			if (used < 0) used = 0;
			if (used >= cap) used = cap - 1;
			out[used] = 0;
			return (int)used;
		}
	}
	out[0] = 0;
	return 0;
}

static int axm_get_str(AXRef el, CFTypeRef attr, char *out, int cap) {
	out[0] = 0;
	CFTypeRef v = 0;
	if (AXUIElementCopyAttributeValue(el, attr, &v) != 0 || !v) return 0;
	int n = axm_cfstr_copy(v, out, cap);
	CFRelease(v);
	return n;
}

static int axm_val_bool(CFTypeRef v, int *out) {
	if (!v) return 0;
	if (axm_tid_bool && CFGetTypeID) {
		if (CFGetTypeID(v) != axm_tid_bool) return 0;
		*out = CFBooleanGetValue ? (CFBooleanGetValue(v) ? 1 : 0) : (v == kTrue ? 1 : 0);
		return 1;
	}
	if (v == kTrue) { *out = 1; return 1; }
	if (v == kFalse) { *out = 0; return 1; }
	return 0;
}

static int axm_val_int(CFTypeRef v, int *out) {
	if (!v || !axm_tid_num || !CFGetTypeID || CFGetTypeID(v) != axm_tid_num) return 0;
	double d = 0;
	if (!CFNumberGetValue(v, 6, &d)) return 0;
	*out = (int)d;
	return 1;
}

static int axm_is_array(CFTypeRef v) {
	return v && axm_tid_arr && CFGetTypeID && CFGetTypeID(v) == axm_tid_arr;
}

static int axm_is_ax(CFTypeRef v) {
	return v && axm_tid_ax && CFGetTypeID && CFGetTypeID(v) == axm_tid_ax;
}

/* Return a CFRetain'd AXMenu child from an AXChildren array, or NULL. */
static AXRef axm_find_menu_in_kids(CFTypeRef kids, char *first_role, int fr_cap) {
	if (first_role && fr_cap > 0) first_role[0] = 0;
	if (!axm_is_array(kids)) return 0;
	CFIndex n = CFArrayGetCount(kids);
	for (CFIndex i = 0; i < n; i++) {
		AXRef c = CFArrayGetValueAtIndex(kids, i);
		char role[64]; role[0] = 0;
		axm_get_str(c, kAXRole, role, sizeof role);
		if (i == 0 && first_role && fr_cap > 0) strncpy(first_role, role, (size_t)fr_cap - 1);
		if (!strcmp(role, "AXMenu"))
			return CFRetain(c);
	}
	return 0;
}

static AXRef axm_find_submenu_diag(AXRef item, int *err_out, CFIndex *nkids_out, char *first_role, int fr_cap) {
	if (err_out) *err_out = 0;
	if (nkids_out) *nkids_out = -1;
	if (first_role && fr_cap > 0) first_role[0] = 0;
	CFTypeRef kids = 0;
	int err = AXUIElementCopyAttributeValue(item, kAXChildren, &kids);
	if (err_out) *err_out = err;
	if (err != 0 || !kids) return 0;
	if (axm_is_array(kids) && nkids_out) *nkids_out = CFArrayGetCount(kids);
	AXRef m = axm_find_menu_in_kids(kids, first_role, fr_cap);
	CFRelease(kids);
	return m;
}

static AXRef axm_find_submenu(AXRef item) {
	return axm_find_submenu_diag(item, 0, 0, 0, 0);
}

static const char *axm_glyph_str(int g) {
	switch (g) {
	case 2: return "\xe2\x87\xa5";          /* Tab right */
	case 3: return "\xe2\x87\xa4";          /* Tab left */
	case 4: case 5: case 11: return "\xe2\x86\xa9";  /* Return */
	case 6: return "\xe2\x8c\xa6";          /* Forward delete */
	case 9: return "Space";
	case 10: case 23: return "\xe2\x8c\xab"; /* Backspace / Delete */
	case 27: return "\xe2\x8e\x8b";         /* Escape */
	case 28: return "\xe2\x8c\xa7";         /* Clear */
	case 98: return "\xe2\x87\x9e";         /* Page Up */
	case 99: return "\xe2\x87\xaa";         /* Caps Lock */
	case 100: return "\xe2\x86\x90";        /* Left */
	case 101: return "\xe2\x86\x92";        /* Right */
	case 102: return "\xe2\x86\x96";        /* Home */
	case 104: return "\xe2\x86\x91";        /* Up */
	case 105: return "\xe2\x86\x98";        /* End */
	case 106: return "\xe2\x86\x93";        /* Down */
	case 107: return "\xe2\x87\x9f";        /* Page Down */
	case 111: return "F1"; case 112: return "F2"; case 113: return "F3"; case 114: return "F4";
	case 115: return "F5"; case 116: return "F6"; case 117: return "F7"; case 118: return "F8";
	case 119: return "F9"; case 120: return "F10"; case 121: return "F11"; case 122: return "F12";
	case 135: return "F13"; case 136: return "F14"; case 137: return "F15";
	case 140: return "\xe2\x8f\x8f";        /* Eject */
	default: return 0;
	}
}

static const char *axm_vk_str(int vk) {
	switch (vk) {
	case 36: case 76: return "\xe2\x86\xa9";
	case 48: return "\xe2\x87\xa5";
	case 49: return "Space";
	case 51: return "\xe2\x8c\xab";
	case 53: return "\xe2\x8e\x8b";
	case 115: return "\xe2\x86\x96";
	case 116: return "\xe2\x87\x9e";
	case 117: return "\xe2\x8c\xa6";
	case 119: return "\xe2\x86\x98";
	case 121: return "\xe2\x87\x9f";
	case 122: return "F1"; case 120: return "F2"; case 99: return "F3"; case 118: return "F4";
	case 96: return "F5"; case 97: return "F6"; case 98: return "F7"; case 100: return "F8";
	case 101: return "F9"; case 109: return "F10"; case 103: return "F11"; case 111: return "F12";
	case 123: return "\xe2\x86\x90";
	case 124: return "\xe2\x86\x92";
	case 125: return "\xe2\x86\x93";
	case 126: return "\xe2\x86\x91";
	default: return 0;
	}
}

static int axm_append_str(char *dst, int pos, int cap, const char *s) {
	size_t n = strlen(s);
	if (pos + (int)n >= cap) return pos;
	memcpy(dst + pos, s, n);
	dst[pos + (int)n] = 0;
	return pos + (int)n;
}

static const char *axm_pua_str(uint32_t cp) {
	switch (cp) {
	case 0xF700: return "\xe2\x86\x91"; /* Up */
	case 0xF701: return "\xe2\x86\x93"; /* Down */
	case 0xF702: return "\xe2\x86\x90"; /* Left */
	case 0xF703: return "\xe2\x86\x92"; /* Right */
	case 0xF704: return "F1"; case 0xF705: return "F2"; case 0xF706: return "F3"; case 0xF707: return "F4";
	case 0xF708: return "F5"; case 0xF709: return "F6"; case 0xF70A: return "F7"; case 0xF70B: return "F8";
	case 0xF70C: return "F9"; case 0xF70D: return "F10"; case 0xF70E: return "F11"; case 0xF70F: return "F12";
	case 0xF710: return "F13"; case 0xF711: return "F14"; case 0xF712: return "F15"; case 0xF713: return "F16";
	case 0xF714: return "F17"; case 0xF715: return "F18"; case 0xF716: return "F19";
	case 0xF728: return "\xe2\x8c\xa6"; /* Forward delete */
	case 0xF729: return "\xe2\x86\x96"; /* Home */
	case 0xF72B: return "\xe2\x86\x98"; /* End */
	case 0xF72C: return "\xe2\x87\x9e"; /* Page Up */
	case 0xF72D: return "\xe2\x87\x9f"; /* Page Down */
	case 0xF739: return "\xe2\x8c\xa7"; /* Clear */
	default: return 0;
	}
}

static int axm_format_shortcut(const char *cmd, int cmd_len, int glyph, int vk, int mods, char *out, int cap) {
	out[0] = 0;
	const char *key_s = 0;
	char ch_buf[16];
	if (cmd_len > 0) {
		unsigned char c = (unsigned char)cmd[0];
		if (cmd_len == 1 && (c == '\r' || c == 0x03)) key_s = "\xe2\x86\xa9";
		else if (cmd_len == 1 && c == '\t') key_s = "\xe2\x87\xa5";
		else if (cmd_len == 1 && c == 0x19) key_s = "\xe2\x87\xa4";
		else if (cmd_len == 1 && c == 0x1b) key_s = "\xe2\x8e\x8b";
		else if (cmd_len == 1 && (c == 0x7f || c == 0x08)) key_s = "\xe2\x8c\xab";
		else if (cmd_len == 1 && c == ' ') key_s = "Space";
		else if (cmd_len == 1 && c >= 'a' && c <= 'z') { ch_buf[0] = (char)(c - 'a' + 'A'); ch_buf[1] = 0; key_s = ch_buf; }
		else if (cmd_len == 3 && (c & 0xF0) == 0xE0 && ((unsigned char)cmd[1] & 0xC0) == 0x80 && ((unsigned char)cmd[2] & 0xC0) == 0x80) {
			uint32_t cp = ((uint32_t)(c & 0x0F) << 12) | ((uint32_t)((unsigned char)cmd[1] & 0x3F) << 6) | (uint32_t)((unsigned char)cmd[2] & 0x3F);
			if (cp >= 0xF700 && cp <= 0xF8FF) key_s = axm_pua_str(cp);
			else { memcpy(ch_buf, cmd, 3); ch_buf[3] = 0; key_s = ch_buf; }
		} else if (cmd_len < (int)sizeof ch_buf && c >= 0x20) { memcpy(ch_buf, cmd, (size_t)cmd_len); ch_buf[cmd_len] = 0; key_s = ch_buf; }
	}
	if (!key_s && glyph > 0) key_s = axm_glyph_str(glyph);
	if (!key_s && vk > 0) key_s = axm_vk_str(vk);
	if (!key_s) return 0;

	int pos = 0;
	if (mods & 4) pos = axm_append_str(out, pos, cap, "\xe2\x8c\x83"); /* Control */
	if (mods & 2) pos = axm_append_str(out, pos, cap, "\xe2\x8c\xa5"); /* Option */
	if (mods & 1) pos = axm_append_str(out, pos, cap, "\xe2\x87\xa7"); /* Shift */
	if (!(mods & 8)) pos = axm_append_str(out, pos, cap, "\xe2\x8c\x98"); /* Command */
	pos = axm_append_str(out, pos, cap, key_s);
	return pos;
}

static int axm_pool_add(struct axm_reply *rep, const char *s, int len, uint16_t *off_out, uint16_t *len_out) {
	if (len <= 0) { *off_out = 0; *len_out = 0; return 1; }
	if (len > 1024) len = 1024;
	if ((uint32_t)rep->hdr.str_len + (uint32_t)len > CW_MENU_MAX_STR) return 0;
	*off_out = (uint16_t)rep->hdr.str_len;
	*len_out = (uint16_t)len;
	memcpy(rep->strings + rep->hdr.str_len, s, (size_t)len);
	rep->hdr.str_len += (uint32_t)len;
	return 1;
}

struct axm_qent {
	AXRef menu_el;
	int32_t parent_idx;
	uint32_t depth;
};

static void axm_walk_menu(int pid, uint32_t win_id, uint32_t menu_index, uint32_t seq, struct axm_reply *rep) {
	unsigned long long t0 = now_ns(), deadline = t0 + AXM_BUDGET_NS;
	memset(&rep->hdr, 0, sizeof rep->hdr);
	rep->hdr.id = win_id;
	rep->hdr.index = menu_index;
	rep->hdr.seq = seq;

	char mb_title[128]; mb_title[0] = 0;
	char first_skip_role[64]; first_skip_role[0] = 0;
	char mb_first_role[64]; mb_first_role[0] = 0;
	unsigned n_sub = 0, n_tick = 0, n_dis = 0;
	unsigned n_raw = 0, n_batch_ok = 0, n_batch_fail = 0, n_skip_role = 0, n_skip_sep = 0, n_skip_empty = 0, n_skip_alt = 0, n_prim_eq = 0, n_prim_other = 0;
	int batch_err = 0, root_err = 0;
	CFIndex nmb = -1, mb_sub_nkids = -1, root_nkids = -1;
	int mb_sub_err = 0;
	const char *fail_step = "ok";
	int fail_err = 0;

	AXRef app = AXUIElementCreateApplication(pid);
	if (!app) { fail_step = "create_app"; rep->hdr.flags = CW_MT_FALLBACK; goto finish; }
	if (AXUIElementSetMessagingTimeout) AXUIElementSetMessagingTimeout(app, AXM_MSG_TIMEOUT);

	CFTypeRef mb = 0, mb_kids = 0;
	fail_err = AXUIElementCopyAttributeValue(app, kAXMenuBar, &mb);
	if (fail_err != 0 || !mb) {
		fail_step = "menubar"; rep->hdr.flags = CW_MT_FALLBACK; CFRelease(app); goto finish;
	}
	fail_err = AXUIElementCopyAttributeValue(mb, kAXChildren, &mb_kids);
	if (fail_err != 0 || !axm_is_array(mb_kids)) {
		fail_step = "menubar_kids";
		if (mb_kids) CFRelease(mb_kids);
		CFRelease(mb); CFRelease(app);
		rep->hdr.flags = CW_MT_FALLBACK; goto finish;
	}
	nmb = CFArrayGetCount(mb_kids);
	if (menu_index == 0 || (CFIndex)menu_index >= nmb) {
		fail_step = "menu_index_oob";
		CFRelease(mb_kids); CFRelease(mb); CFRelease(app);
		rep->hdr.flags = CW_MT_FALLBACK; goto finish;
	}

	AXRef mb_item = CFArrayGetValueAtIndex(mb_kids, (CFIndex)menu_index);
	axm_get_str(mb_item, kAXTitle, mb_title, sizeof mb_title);
	AXRef root_menu = axm_find_submenu_diag(mb_item, &mb_sub_err, &mb_sub_nkids, mb_first_role, sizeof mb_first_role);
	CFRelease(mb_kids);
	CFRelease(mb);
	if (!root_menu) {
		fail_step = "no_root_axmenu"; fail_err = mb_sub_err;
		CFRelease(app);
		rep->hdr.flags = CW_MT_FALLBACK; goto finish;
	}

	struct axm_qent queue[AXM_MAX_Q];
	int qh = 0, qt = 0;
	queue[qt++] = (struct axm_qent){ root_menu, -1, 1 };

	while (qh < qt) {
		struct axm_qent q = queue[qh++];
		if (now_ns() >= deadline) {
			rep->hdr.flags |= CW_MT_PARTIAL;
			CFRelease(q.menu_el);
			break;
		}
		CFTypeRef kids = 0;
		int kerr = AXUIElementCopyAttributeValue(q.menu_el, kAXChildren, &kids);
		if (q.depth == 1) root_err = kerr;
		if (kerr != 0 || !axm_is_array(kids)) {
			if (kids) CFRelease(kids);
			CFRelease(q.menu_el);
			continue;
		}
		CFRelease(q.menu_el);

		CFIndex nkids = CFArrayGetCount(kids);
		if (q.depth == 1) root_nkids = nkids;
		uint32_t level_start = rep->hdr.count;
		int last_was_sep = 1;

		for (CFIndex i = 0; i < nkids; i++) {
			if (now_ns() >= deadline || rep->hdr.count >= CW_MENU_MAX_ITEMS) {
				rep->hdr.flags |= CW_MT_PARTIAL;
				break;
			}
			n_raw++;
			AXRef el = CFArrayGetValueAtIndex(kids, i);

			char role[64], subrole[64], title[1024], mark[32], cmd[32];
			role[0] = subrole[0] = title[0] = mark[0] = cmd[0] = 0;
			int title_len = 0, cmd_len = 0, enabled = 1, mods = 0, glyph = 0, vk = 0, is_alt = 0;
			AXRef sub_menu = 0;

			CFTypeRef vals = 0;
			int berr = -1;
			if (AXUIElementCopyMultipleAttributeValues && kAXItemAttrs)
				berr = AXUIElementCopyMultipleAttributeValues(el, kAXItemAttrs, 0, &vals);
			if (berr == 0 && axm_is_array(vals) && CFArrayGetCount(vals) == AXM_ATTR_COUNT) {
				n_batch_ok++;
				CFTypeRef v_prim = CFArrayGetValueAtIndex(vals, 10);
				if (v_prim && axm_is_ax(v_prim) && CFEqual) {
					if (CFEqual(v_prim, el)) {
						n_prim_eq++;
					} else {
						for (CFIndex j = i - 1; j >= 0 && j >= i - 8; j--) {
							if (CFEqual(v_prim, CFArrayGetValueAtIndex(kids, j))) { is_alt = 1; break; }
						}
						if (!is_alt) n_prim_other++;
					}
				}
				if (!is_alt) {
					axm_cfstr_copy(CFArrayGetValueAtIndex(vals, 0), role, sizeof role);
					axm_cfstr_copy(CFArrayGetValueAtIndex(vals, 1), subrole, sizeof subrole);
					title_len = axm_cfstr_copy(CFArrayGetValueAtIndex(vals, 2), title, sizeof title);
					int eb = 1; if (axm_val_bool(CFArrayGetValueAtIndex(vals, 3), &eb)) enabled = eb;
					axm_cfstr_copy(CFArrayGetValueAtIndex(vals, 4), mark, sizeof mark);
					cmd_len = axm_cfstr_copy(CFArrayGetValueAtIndex(vals, 5), cmd, sizeof cmd);
					axm_val_int(CFArrayGetValueAtIndex(vals, 6), &mods);
					axm_val_int(CFArrayGetValueAtIndex(vals, 7), &glyph);
					axm_val_int(CFArrayGetValueAtIndex(vals, 9), &vk);
					sub_menu = axm_find_menu_in_kids(CFArrayGetValueAtIndex(vals, 8), 0, 0);
				}
				CFRelease(vals);
			} else {
				if (AXUIElementCopyMultipleAttributeValues && kAXItemAttrs) {
					n_batch_fail++;
					if (!batch_err) batch_err = berr;
				}
				if (vals) CFRelease(vals);
				if (CFEqual && kAXPrimaryEl) {
					CFTypeRef vp = 0;
					if (AXUIElementCopyAttributeValue(el, kAXPrimaryEl, &vp) == 0 && vp) {
						if (axm_is_ax(vp)) {
							if (CFEqual(vp, el)) {
								n_prim_eq++;
							} else {
								for (CFIndex j = i - 1; j >= 0 && j >= i - 8; j--) {
									if (CFEqual(vp, CFArrayGetValueAtIndex(kids, j))) { is_alt = 1; break; }
								}
								if (!is_alt) n_prim_other++;
							}
						}
						CFRelease(vp);
					}
				}
				if (!is_alt) {
					axm_get_str(el, kAXRole, role, sizeof role);
					if (!strcmp(role, "AXMenuItem")) {
						title_len = axm_get_str(el, kAXTitle, title, sizeof title);
						if (title_len > 0) {
							axm_get_str(el, kAXSubrole, subrole, sizeof subrole);
							CFTypeRef ve = 0;
							if (AXUIElementCopyAttributeValue(el, kAXEnabled, &ve) == 0 && ve) {
								int eb = 1; if (axm_val_bool(ve, &eb)) enabled = eb;
								CFRelease(ve);
							}
							axm_get_str(el, kAXMarkChar, mark, sizeof mark);
							sub_menu = axm_find_submenu(el);
							if (!sub_menu) {
								cmd_len = axm_get_str(el, kAXCmdChar, cmd, sizeof cmd);
								CFTypeRef vm = 0;
								if (AXUIElementCopyAttributeValue(el, kAXCmdMods, &vm) == 0 && vm) { axm_val_int(vm, &mods); CFRelease(vm); }
								if (cmd_len == 0) {
									CFTypeRef vg = 0;
									if (AXUIElementCopyAttributeValue(el, kAXCmdGlyph, &vg) == 0 && vg) { axm_val_int(vg, &glyph); CFRelease(vg); }
									if (glyph == 0) {
										CFTypeRef vvk = 0;
										if (AXUIElementCopyAttributeValue(el, kAXCmdVK, &vvk) == 0 && vvk) { axm_val_int(vvk, &vk); CFRelease(vvk); }
									}
								}
							}
						}
					}
				}
			}

			if (is_alt) { n_skip_alt++; if (sub_menu) CFRelease(sub_menu); continue; }

			int is_sep_role = !strcmp(role, "AXMenuItemSeparator");
			if (!is_sep_role && strcmp(role, "AXMenuItem") != 0) {
				n_skip_role++;
				if (!first_skip_role[0]) strncpy(first_skip_role, role, sizeof first_skip_role - 1);
				if (sub_menu) CFRelease(sub_menu);
				continue;
			}
			if (is_sep_role || (title_len == 0 && !sub_menu)) {
				if (sub_menu) CFRelease(sub_menu);
				if (!last_was_sep) {
					struct cw_menu_item *it = &rep->items[rep->hdr.count++];
					memset(it, 0, sizeof *it);
					it->parent = q.parent_idx;
					it->ax_index = (uint32_t)i;
					it->flags = CW_MI_SEP;
					last_was_sep = 1;
				} else {
					n_skip_sep++;
				}
				continue;
			}
			if (title_len == 0) {
				n_skip_empty++;
				if (sub_menu) CFRelease(sub_menu);
				continue;
			}

			uint32_t iflags = 0;
			int is_hdr = !strcmp(subrole, "AXMenuItemSectionHeader") || !strcmp(subrole, "AXSectionHeader");
			if (is_hdr) iflags |= CW_MI_HEADER;
			else if (enabled) iflags |= CW_MI_ENABLED;
			else n_dis++;

			if (!strcmp(mark, "\xe2\x9c\x93") || !strcmp(mark, "\xe2\x9c\x94") || !strcmp(mark, "\xe2\x80\xa2")) {
				iflags |= CW_MI_TICKED; n_tick++;
			} else if (!strcmp(mark, "-") || !strcmp(mark, "\xe2\x88\x92") || !strcmp(mark, "\xe2\x80\x93")) {
				iflags |= CW_MI_MIXED;
			}

			char key_str[48]; key_str[0] = 0;
			int key_len = 0;
			if (!sub_menu && !is_hdr)
				key_len = axm_format_shortcut(cmd, cmd_len, glyph, vk, mods, key_str, sizeof key_str);

			uint16_t toff = 0, tlen = 0, koff = 0, klen = 0;
			if (!axm_pool_add(rep, title, title_len, &toff, &tlen) ||
			    !axm_pool_add(rep, key_str, key_len, &koff, &klen)) {
				if (sub_menu) CFRelease(sub_menu);
				rep->hdr.flags |= CW_MT_PARTIAL;
				break;
			}

			int32_t my_idx = (int32_t)rep->hdr.count;
			struct cw_menu_item *it = &rep->items[rep->hdr.count++];
			it->parent = q.parent_idx;
			it->ax_index = (uint32_t)i;
			it->flags = iflags;
			it->title_off = toff;
			it->title_len = tlen;
			it->key_off = koff;
			it->key_len = klen;
			last_was_sep = 0;

			if (sub_menu) {
				if (q.depth < CW_MENU_MAX_DEPTH) {
					it->flags |= CW_MI_SUBMENU;
					n_sub++;
					if (enabled && qt < AXM_MAX_Q)
						queue[qt++] = (struct axm_qent){ sub_menu, my_idx, q.depth + 1 };
					else
						CFRelease(sub_menu);
				} else {
					CFRelease(sub_menu);
				}
			}
			if (menu_dbg) {
				printf("axmenu:   #%d p=%d d=%u ax=%u \"%s\"%s%s%s%s%s%s%s\n", my_idx, q.parent_idx, q.depth, (unsigned)i, title,
					key_len ? " (" : "", key_len ? key_str : "", key_len ? ")" : "",
					(it->flags & CW_MI_SUBMENU) ? " ->" : "",
					(it->flags & CW_MI_TICKED) ? " [tick]" : (it->flags & CW_MI_MIXED) ? " [mixed]" : "",
					(it->flags & CW_MI_HEADER) ? " [hdr]" : "",
					!(it->flags & CW_MI_ENABLED) ? " [disabled]" : "");
			}
		}
		if (rep->hdr.count > level_start && (rep->items[rep->hdr.count - 1].flags & CW_MI_SEP))
			rep->hdr.count--;
		CFRelease(kids);
	}
	while (qh < qt) CFRelease(queue[qh++].menu_el);
	CFRelease(app);

	/* Count usable top-level items: if none, tell the host to fall back to macOS's menu. */
	uint32_t top_usable = 0;
	for (uint32_t i = 0; i < rep->hdr.count; i++)
		if (rep->items[i].parent == -1 && !(rep->items[i].flags & CW_MI_SEP)) top_usable++;
	if (top_usable == 0) {
		fail_step = "zero_usable";
		rep->hdr.flags |= CW_MT_FALLBACK;
		rep->hdr.count = 0;
		rep->hdr.str_len = 0;
	}

finish:
	if (menu_dbg) {
		printf("axmenu: dbg win=%u menu=%u \"%s\": step=%s err=%d nmb=%ld mb_sub=(err=%d n=%ld role=\"%s\") root=(err=%d n=%ld) raw=%u batch=%u/%u(err=%d) skip=(role=%u:\"%s\" sep=%u empty=%u alt=%u prim_eq=%u prim_other=%u)\n",
			win_id, menu_index, mb_title, fail_step, fail_err, (long)nmb,
			mb_sub_err, (long)mb_sub_nkids, mb_first_role, root_err, (long)root_nkids,
			n_raw, n_batch_ok, n_batch_fail, batch_err, n_skip_role, first_skip_role, n_skip_sep, n_skip_empty, n_skip_alt, n_prim_eq, n_prim_other);
	}
	printf("axmenu: win=%u menu=%u \"%s\" -> %u items (%u sub, %u tick, %u dis) in %llu ms%s%s\n",
		win_id, menu_index, mb_title, rep->hdr.count, n_sub, n_tick, n_dis,
		(now_ns() - t0) / 1000000ull,
		(rep->hdr.flags & CW_MT_PARTIAL) ? " [partial]" : "",
		(rep->hdr.flags & CW_MT_FALLBACK) ? " [fallback]" : "");
}

static void axm_do_get(const struct axm_get_job *job) {
	struct axm_reply *rep = &axm_work_reply;
	axm_walk_menu(job->pid, job->win_id, job->menu_index, job->seq, rep);

	axm_spin_lock();
	axm_reply_slot.hdr = rep->hdr;
	if (rep->hdr.count) memcpy(axm_reply_slot.items, rep->items, rep->hdr.count * sizeof(struct cw_menu_item));
	if (rep->hdr.str_len) memcpy(axm_reply_slot.strings, rep->strings, rep->hdr.str_len);
	axm_reply_slot.ready = 1;
	axm_spin_unlock();
	if (use_sck && !__atomic_exchange_n(&wake_pending, 1, __ATOMIC_ACQ_REL)) write(wake[1], "x", 1);
}

static void axm_do_act(struct axm_act_job *job) {
	if (job->depth == 0 || job->depth > CW_MENU_MAX_DEPTH) {
		if (job->win_ax) CFRelease(job->win_ax);
		return;
	}
	AXRef app = AXUIElementCreateApplication(job->pid);
	if (!app) {
		printf("axmenu: act win=%u menu=%u \"%s\" -> no app\n", job->win_id, job->menu_index, job->title);
		if (job->win_ax) CFRelease(job->win_ax);
		return;
	}
	if (AXUIElementSetMessagingTimeout) AXUIElementSetMessagingTimeout(app, AXM_ACT_TIMEOUT);
	if (kTrue) AXUIElementSetAttributeValue(app, kAXFrontmost, kTrue);
	if (job->win_ax) { AXUIElementPerformAction(job->win_ax, kAXRaise); CFRelease(job->win_ax); job->win_ax = 0; }

	CFTypeRef mb = 0, mb_kids = 0;
	if (AXUIElementCopyAttributeValue(app, kAXMenuBar, &mb) != 0 || !mb ||
	    AXUIElementCopyAttributeValue(mb, kAXChildren, &mb_kids) != 0 || !axm_is_array(mb_kids)) {
		printf("axmenu: act win=%u menu=%u \"%s\" -> no menu bar\n", job->win_id, job->menu_index, job->title);
		if (mb_kids) CFRelease(mb_kids);
		if (mb) CFRelease(mb);
		CFRelease(app);
		return;
	}
	if (job->menu_index == 0 || (CFIndex)job->menu_index >= CFArrayGetCount(mb_kids)) {
		printf("axmenu: act win=%u menu=%u \"%s\" -> menu index out of range\n", job->win_id, job->menu_index, job->title);
		CFRelease(mb_kids); CFRelease(mb); CFRelease(app);
		return;
	}
	AXRef cur = CFRetain(CFArrayGetValueAtIndex(mb_kids, (CFIndex)job->menu_index));
	CFRelease(mb_kids); CFRelease(mb);

	for (uint32_t d = 0; d < job->depth; d++) {
		AXRef m = axm_find_submenu(cur);
		CFRelease(cur); cur = 0;
		if (!m) { printf("axmenu: act win=%u menu=%u \"%s\" -> missing AXMenu at depth %u\n", job->win_id, job->menu_index, job->title, d); CFRelease(app); return; }
		CFTypeRef kids = 0;
		if (AXUIElementCopyAttributeValue(m, kAXChildren, &kids) != 0 || !axm_is_array(kids)) {
			if (kids) CFRelease(kids);
			CFRelease(m); CFRelease(app);
			printf("axmenu: act win=%u menu=%u \"%s\" -> no children at depth %u\n", job->win_id, job->menu_index, job->title, d);
			return;
		}
		CFRelease(m);
		if ((CFIndex)job->path[d] >= CFArrayGetCount(kids)) {
			printf("axmenu: act win=%u menu=%u \"%s\" -> index %u out of range (%ld) at depth %u\n",
				job->win_id, job->menu_index, job->title, job->path[d], (long)CFArrayGetCount(kids), d);
			CFRelease(kids); CFRelease(app);
			return;
		}
		cur = CFRetain(CFArrayGetValueAtIndex(kids, (CFIndex)job->path[d]));
		CFRelease(kids);
	}

	int enabled = 1;
	CFTypeRef ve = 0;
	if (AXUIElementCopyAttributeValue(cur, kAXEnabled, &ve) == 0 && ve) {
		int eb = 1; if (axm_val_bool(ve, &eb)) enabled = eb;
		CFRelease(ve);
	}
	char got[1025]; got[0] = 0;
	int got_len = axm_get_str(cur, kAXTitle, got, sizeof got);
	if (!enabled) {
		printf("axmenu: act win=%u menu=%u \"%s\" -> item disabled, ignored\n", job->win_id, job->menu_index, job->title);
	} else if (got_len != (int)job->title_len || (got_len > 0 && memcmp(got, job->title, (size_t)got_len) != 0)) {
		printf("axmenu: act win=%u menu=%u \"%s\" -> title mismatch (got \"%s\"), ignored\n", job->win_id, job->menu_index, job->title, got);
	} else {
		int err = AXUIElementPerformAction(cur, kAXPress);
		printf("axmenu: act win=%u menu=%u depth=%u \"%s\" -> pressed (err=%d)\n", job->win_id, job->menu_index, job->depth, job->title, err);
	}
	CFRelease(cur);
	CFRelease(app);
}

static void *axm_worker(void *arg) {
	(void)arg;
	for (;;) {
		dispatch_semaphore_wait(axm_sem, ~0ull);
		for (;;) {
			struct axm_act_job aj; int have_act = 0;
			struct axm_get_job gj; int have_get = 0;
			axm_spin_lock();
			if (axm_act_count > 0) {
				aj = axm_act_ring[axm_act_head];
				axm_act_head = (axm_act_head + 1) % AXM_ACT_RING;
				axm_act_count--;
				have_act = 1;
			} else if (axm_get_slot.pending) {
				gj = axm_get_slot;
				axm_get_slot.pending = 0;
				have_get = 1;
			}
			axm_spin_unlock();
			if (have_act) { axm_do_act(&aj); continue; }
			if (have_get) { axm_do_get(&gj); continue; }
			break;
		}
	}
	return 0;
}

static void axmenu_load_syms(void) {
	if (axm_syms_ok) return;
	LOAD(ax, AXUIElementSetMessagingTimeout);
	LOAD(ax, AXUIElementCopyMultipleAttributeValues);
	LOAD(ax, AXUIElementGetTypeID);
	LOAD(cf, CFGetTypeID);
	LOAD(cf, CFStringGetTypeID);
	LOAD(cf, CFBooleanGetTypeID);
	LOAD(cf, CFNumberGetTypeID);
	LOAD(cf, CFArrayGetTypeID);
	LOAD(cf, CFBooleanGetValue);
	LOAD(cf, CFEqual);
	LOAD(cf, CFArrayCreate);
	LOAD(cf, CFStringGetLength);
	LOAD(cf, CFStringGetBytes);
	if (CFStringGetTypeID) axm_tid_str = CFStringGetTypeID();
	if (CFBooleanGetTypeID) axm_tid_bool = CFBooleanGetTypeID();
	if (CFNumberGetTypeID) axm_tid_num = CFNumberGetTypeID();
	if (CFArrayGetTypeID) axm_tid_arr = CFArrayGetTypeID();
	if (AXUIElementGetTypeID) axm_tid_ax = AXUIElementGetTypeID();

	kAXMenuBar = CFStringCreateWithCString(0, "AXMenuBar", 0x08000100);
	kAXChildren = CFStringCreateWithCString(0, "AXChildren", 0x08000100);
	kAXRole = CFStringCreateWithCString(0, "AXRole", 0x08000100);
	kAXSubrole = CFStringCreateWithCString(0, "AXSubrole", 0x08000100);
	kAXTitle = CFStringCreateWithCString(0, "AXTitle", 0x08000100);
	kAXEnabled = CFStringCreateWithCString(0, "AXEnabled", 0x08000100);
	kAXMarkChar = CFStringCreateWithCString(0, "AXMenuItemMarkChar", 0x08000100);
	kAXCmdChar = CFStringCreateWithCString(0, "AXMenuItemCmdChar", 0x08000100);
	kAXCmdMods = CFStringCreateWithCString(0, "AXMenuItemCmdModifiers", 0x08000100);
	kAXCmdGlyph = CFStringCreateWithCString(0, "AXMenuItemCmdGlyph", 0x08000100);
	kAXCmdVK = CFStringCreateWithCString(0, "AXMenuItemCmdVirtualKey", 0x08000100);
	kAXPrimaryEl = CFStringCreateWithCString(0, "AXMenuItemPrimaryUIElement", 0x08000100);
	kAXPress = CFStringCreateWithCString(0, "AXPress", 0x08000100);
	kAXFrontmost = CFStringCreateWithCString(0, "AXFrontmost", 0x08000100);
	kAXRaise = CFStringCreateWithCString(0, "AXRaise", 0x08000100);

	void *ac = dlsym(cf, "kCFTypeArrayCallBacks");
	if (CFArrayCreate && ac && CFGetTypeID && axm_tid_str && axm_tid_bool && axm_tid_num && axm_tid_arr && axm_tid_ax) {
		const void *attrs[AXM_ATTR_COUNT] = {
			kAXRole, kAXSubrole, kAXTitle, kAXEnabled, kAXMarkChar,
			kAXCmdChar, kAXCmdMods, kAXCmdGlyph, kAXChildren, kAXCmdVK, kAXPrimaryEl
		};
		kAXItemAttrs = CFArrayCreate(0, attrs, AXM_ATTR_COUNT, ac);
	}
	axm_syms_ok = 1;
}

static void axmenu_init(void) {
	if (axm_started) return;
	void *sys = (void *)-2;
	if (!dispatch_semaphore_create) LOAD(sys, dispatch_semaphore_create);
	if (!dispatch_semaphore_wait) LOAD(sys, dispatch_semaphore_wait);
	if (!dispatch_semaphore_signal) LOAD(sys, dispatch_semaphore_signal);
	if (!dispatch_semaphore_create || !dispatch_semaphore_wait || !dispatch_semaphore_signal) {
		printf("axmenu: dispatch semaphore unavailable, host menus off\n");
		host_menus = 0; return;
	}
	axmenu_load_syms();
	axm_sem = dispatch_semaphore_create(0);
	unsigned long tid = 0;
	if (!axm_sem || pthread_create(&tid, 0, axm_worker, 0) != 0) {
		printf("axmenu: worker thread failed, host menus off\n");
		host_menus = 0; return;
	}
	axm_started = 1;
	printf("axmenu: host-drawn menu worker ready (batch=%s)\n", (AXUIElementCopyMultipleAttributeValues && kAXItemAttrs) ? "yes" : "no");
}

static int axmenu_find_pid_by_name(const char *app_owner) {
	CFTypeRef kOwner = key("kCGWindowOwnerName"), kPid = key("kCGWindowOwnerPID");
	CFTypeRef list = CGWindowListCopyWindowInfo(16 /* exclude desktop */, 0);
	if (!list) return 0;
	CFIndex n = CFArrayGetCount(list);
	int pid = 0;
	for (CFIndex i = 0; i < n; i++) {
		CFTypeRef d = CFArrayGetValueAtIndex(list, i);
		char owner[96]; double p = 0;
		str(d, kOwner, owner, sizeof owner);
		if (!strcmp(owner, app_owner) && num(d, kPid, &p) && p > 0) { pid = (int)p; break; }
	}
	CFRelease(list);
	return pid;
}

static int axmenu_dump_main(int argc, char **argv) {
	axmenu_load_syms();
	menu_dbg = 1;
	int any_items = 0;
	for (int a = 2; a < argc; a++) {
		const char *arg = argv[a];
		int pid = (arg[0] >= '0' && arg[0] <= '9') ? atoi(arg) : axmenu_find_pid_by_name(arg);
		if (pid <= 0) {
			printf("=== menudump %s: no running process found ===\n", arg);
			continue;
		}
		AXRef app = AXUIElementCreateApplication(pid);
		if (!app) { printf("=== menudump %s (pid=%d): AXUIElementCreateApplication failed ===\n", arg, pid); continue; }
		if (AXUIElementSetMessagingTimeout) AXUIElementSetMessagingTimeout(app, AXM_MSG_TIMEOUT);
		CFTypeRef mb = 0, mb_kids = 0;
		int e1 = AXUIElementCopyAttributeValue(app, kAXMenuBar, &mb);
		int e2 = (e1 == 0 && mb) ? AXUIElementCopyAttributeValue(mb, kAXChildren, &mb_kids) : -1;
		CFIndex nmb = (e2 == 0 && axm_is_array(mb_kids)) ? CFArrayGetCount(mb_kids) : 0;
		printf("=== menudump %s (pid=%d): menubar err=%d kids_err=%d menus=%ld (batch=%s) ===\n",
			arg, pid, e1, e2, nmb > 0 ? (long)(nmb - 1) : 0L,
			(AXUIElementCopyMultipleAttributeValues && kAXItemAttrs) ? "yes" : "no");
		if (mb_kids) CFRelease(mb_kids);
		if (mb) CFRelease(mb);
		CFRelease(app);
		for (CFIndex m = 1; m < nmb; m++) {
			axm_walk_menu(pid, (uint32_t)pid, (uint32_t)m, (uint32_t)m, &axm_work_reply);
			if (axm_work_reply.hdr.count > 0 && !(axm_work_reply.hdr.flags & CW_MT_FALLBACK)) any_items++;
		}
	}
	return any_items > 0 ? 0 : 1;
}

static void axmenu_enqueue_get(struct gw *g, const struct cw_menu_get *req) {
	if (!axm_started || !g) return;
	axm_spin_lock();
	axm_get_slot.pending = 1;
	axm_get_slot.win_id = req->id;
	axm_get_slot.menu_index = req->index;
	axm_get_slot.seq = req->seq;
	axm_get_slot.pid = g->t.pid;
	axm_spin_unlock();
	dispatch_semaphore_signal(axm_sem);
}

static void axmenu_enqueue_act(struct gw *g, const struct cw_menu_act *req, const char *title, uint32_t avail) {
	if (!axm_started || !g || req->depth == 0 || req->depth > CW_MENU_MAX_DEPTH) return;
	if (req->title_len > avail || req->title_len > 1024) return;
	axm_spin_lock();
	if (axm_act_count < AXM_ACT_RING) {
		struct axm_act_job *j = &axm_act_ring[(axm_act_head + axm_act_count) % AXM_ACT_RING];
		j->win_id = req->id;
		j->menu_index = req->menu_index;
		j->depth = req->depth;
		memcpy(j->path, req->path, sizeof j->path);
		j->pid = g->t.pid;
		j->win_ax = g->ax ? CFRetain(g->ax) : 0;
		j->title_len = req->title_len;
		if (req->title_len) memcpy(j->title, title, req->title_len);
		j->title[req->title_len] = 0;
		axm_act_count++;
	}
	axm_spin_unlock();
	dispatch_semaphore_signal(axm_sem);
}

static void axmenu_poll(void) {
	if (!axm_started) return;
	static struct axm_reply out;
	int have = 0;
	axm_spin_lock();
	if (axm_reply_slot.ready) {
		out.hdr = axm_reply_slot.hdr;
		if (out.hdr.count) memcpy(out.items, axm_reply_slot.items, out.hdr.count * sizeof(struct cw_menu_item));
		if (out.hdr.str_len) memcpy(out.strings, axm_reply_slot.strings, out.hdr.str_len);
		axm_reply_slot.ready = 0;
		have = 1;
	}
	axm_spin_unlock();
	if (!have) return;

	size_t items_bytes = out.hdr.count * sizeof(struct cw_menu_item);
	size_t body_bytes = items_bytes + out.hdr.str_len;
	unsigned char *body = body_bytes ? malloc(body_bytes) : 0;
	if (body_bytes && !body) return;
	if (items_bytes) memcpy(body, out.items, items_bytes);
	if (out.hdr.str_len) memcpy(body + items_bytes, out.strings, out.hdr.str_len);
	send_msg(CW_MENU_TREE, &out.hdr, sizeof out.hdr, body, body_bytes);
	free(body);
}
