/* SPDX-License-Identifier: GPL-2.0-or-later OR LGPL-3.0-or-later */
/*
 * hypr.inc: optional non-blocking Hyprland Unix IPC floating-state tracker.
 *
 * Included by corona-win.c. Standard Wayland compositors (Sway, Niri, KWin,
 * Mutter, River) signal tiling vs floating via XDG_TOPLEVEL_STATE_TILED_*.
 * Hyprland keeps all four TILED_* bits set even on floating windows so CSD
 * toolkits skip drop shadows. When HYPRLAND_INSTANCE_SIGNATURE is present,
 * we subscribe to Hyprland's .socket2.sock (changefloatingmode / openwindow)
 * and query .socket.sock (j/clients) directly over AF_UNIX (zero forks) to
 * keep w->tiled accurate in real time. On all other compositors this module
 * is inactive and XDG_TOPLEVEL_STATE_TILED_* is authoritative.
 */

static int hypr_active;
static int hypr_ev_fd = -1;
static char hypr_cmd_path[108];
static char hypr_ev_buf[4096];
static size_t hypr_ev_len;

struct hypr_cli_info {
	int pid;
	int floating;
	int w, h;
	char cls[160];
	char title[256];
	int matched;
};

static void hypr_apply_tiled(struct win *w, int new_tiled) {
	if (!w || !w->used || w->kind != CW_KIND_TOPLEVEL) return;
	if (w->tiled == new_tiled) return;
	w->tiled = new_tiled;
	fprintf(stderr, "corona-win: id=%u is now %s\n", w->id, w->tiled ? "tiled" : "floating");
	if (bar_mode == BAR_AUTO && !corona_bar_auto_hover_allowed(bar_mode, w->tiled, w->fs, wm_ssd) && !bar_menu_open(w)) {
		bar_hide(w);
	} else if (bar_of(w)->vis) {
		bar_draw(w);
	}
	if (w->configured && w->pend_w > 0 && w->pend_h > 0) {
		int32_t gw = to_guest_pt_w(w, w->pend_w), gh = to_guest_pt_w(w, w->pend_h);
		if (gw != w->sent_w || gh != w->sent_h) {
			if (!w->inflight) send_configure(w, gw, gh);
			else { w->cfg_imm = 1; w->cfg_due_ns = now_ns(); }
		}
	}
}

static const char *hypr_skip_ws(const char *p, const char *end) {
	while (p < end && (*p == ' ' || *p == '\t' || *p == '\r' || *p == '\n')) p++;
	return p;
}

static const char *hypr_parse_str(const char *p, const char *end, char *out, size_t cap) {
	if (p >= end || *p != '"') return NULL;
	p++;
	size_t w = 0;
	while (p < end && *p != '"') {
		char c = *p++;
		if (c == '\\' && p < end) {
			char e = *p++;
			if (e == 'n') c = '\n';
			else if (e == 'r') c = '\r';
			else if (e == 't') c = '\t';
			else c = e;
		}
		if (out && cap && w + 1 < cap) out[w++] = c;
	}
	if (out && cap) out[w] = '\0';
	if (p < end && *p == '"') p++;
	return p;
}

static const char *hypr_skip_val(const char *p, const char *end) {
	p = hypr_skip_ws(p, end);
	if (p >= end) return end;
	if (*p == '"') return hypr_parse_str(p, end, NULL, 0);
	if (*p == '{' || *p == '[') {
		char open = *p++, close_c = (open == '{') ? '}' : ']';
		int depth = 1;
		while (p < end && depth > 0) {
			if (*p == '"') { p = hypr_parse_str(p, end, NULL, 0); if (!p) return end; }
			else if (*p == open) { depth++; p++; }
			else if (*p == close_c) { depth--; p++; }
			else p++;
		}
		return p;
	}
	while (p < end && *p != ',' && *p != '}' && *p != ']') p++;
	return p;
}

static int hypr_parse_client_obj(const char *p, const char *end, struct hypr_cli_info *out) {
	memset(out, 0, sizeof *out);
	p = hypr_skip_ws(p, end);
	if (p >= end || *p != '{') return 0;
	p++;
	while (p < end) {
		p = hypr_skip_ws(p, end);
		if (p >= end || *p == '}') break;
		if (*p == ',') { p++; continue; }
		char key[64] = "";
		p = hypr_parse_str(p, end, key, sizeof key);
		if (!p) break;
		p = hypr_skip_ws(p, end);
		if (p >= end || *p != ':') break;
		p = hypr_skip_ws(p + 1, end);
		if (p >= end) break;
		if (!strcmp(key, "pid")) {
			out->pid = (int)strtol(p, NULL, 10);
			p = hypr_skip_val(p, end);
		} else if (!strcmp(key, "floating")) {
			out->floating = (p + 4 <= end && !strncmp(p, "true", 4)) ? 1 : 0;
			p = hypr_skip_val(p, end);
		} else if (!strcmp(key, "class")) {
			p = hypr_parse_str(p, end, out->cls, sizeof out->cls);
			if (!p) break;
		} else if (!strcmp(key, "title")) {
			p = hypr_parse_str(p, end, out->title, sizeof out->title);
			if (!p) break;
		} else if (!strcmp(key, "size") && *p == '[') {
			const char *q = hypr_skip_ws(p + 1, end);
			char *ep = NULL;
			long vw = strtol(q, &ep, 10);
			if (ep && ep > q) {
				q = hypr_skip_ws(ep, end);
				if (q < end && *q == ',') {
					q = hypr_skip_ws(q + 1, end);
					long vh = strtol(q, &ep, 10);
					if (ep && ep > q) { out->w = (int)vw; out->h = (int)vh; }
				}
			}
			p = hypr_skip_val(p, end);
		} else {
			p = hypr_skip_val(p, end);
		}
	}
	return out->pid > 0 && out->cls[0] != '\0';
}

static void hypr_sync_floating(void) {
	if (!hypr_active || !hypr_cmd_path[0]) return;
	int fd = socket(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0);
	if (fd < 0) return;
	struct timeval tv = { .tv_sec = 0, .tv_usec = 50000 };
	setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof tv);
	setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof tv);
	struct sockaddr_un un;
	memset(&un, 0, sizeof un);
	un.sun_family = AF_UNIX;
	snprintf(un.sun_path, sizeof un.sun_path, "%s", hypr_cmd_path);
	if (connect(fd, (struct sockaddr *)&un, sizeof un) < 0) { close(fd); return; }
	const char req[] = "j/clients";
	if (write(fd, req, sizeof req - 1) != (ssize_t)(sizeof req - 1)) { close(fd); return; }
	size_t cap = 16384, len = 0;
	char *buf = malloc(cap);
	if (!buf) { close(fd); return; }
	for (;;) {
		if (len + 4096 >= cap) {
			if (cap >= 512 * 1024) break;
			cap *= 2;
			char *nb = realloc(buf, cap);
			if (!nb) break;
			buf = nb;
		}
		ssize_t k = read(fd, buf + len, cap - 1 - len);
		if (k <= 0) break;
		len += (size_t)k;
	}
	close(fd);
	buf[len] = '\0';

	int mypid = (int)getpid();
	struct hypr_cli_info cis[MAXWIN];
	int nci = 0;
	const char *p = buf, *end = buf + len;
	while (p < end && nci < MAXWIN) {
		p = hypr_skip_ws(p, end);
		if (p >= end) break;
		if (*p == '[' || *p == ',' || *p == ']') { p++; continue; }
		if (*p == '{') {
			const char *obj_end = hypr_skip_val(p, end);
			struct hypr_cli_info ci;
			if (hypr_parse_client_obj(p, obj_end, &ci) && ci.pid == mypid) {
				cis[nci++] = ci;
			}
			p = obj_end;
		} else {
			p++;
		}
	}
	free(buf);
	if (nci == 0) return;

	int win_done[MAXWIN] = { 0 };
	for (int pass = 0; pass < 3; pass++) {
		for (int i = 0; i < MAXWIN; i++) {
			struct win *w = &wins[i];
			if (win_done[i] || !w->used || w->kind != CW_KIND_TOPLEVEL) continue;
			for (int j = 0; j < nci; j++) {
				if (cis[j].matched) continue;
				if (strcmp(cis[j].cls, w->app_id) != 0) continue;
				if (pass == 0 && strcmp(cis[j].title, w->title) != 0) continue;
				if (pass == 1 && (cis[j].w != w->pend_w || cis[j].h != w->pend_h)) continue;
				cis[j].matched = 1;
				win_done[i] = 1;
				hypr_apply_tiled(w, !cis[j].floating);
				break;
			}
		}
	}
}

static void hypr_init(void) {
	const char *sig = getenv("HYPRLAND_INSTANCE_SIGNATURE");
	if (!sig || !sig[0]) return;
	const char *rt = getenv("XDG_RUNTIME_DIR");
	char ev_path[108];
	int n1, n2;
	if (rt && rt[0]) {
		n1 = snprintf(hypr_cmd_path, sizeof hypr_cmd_path, "%s/hypr/%s/.socket.sock", rt, sig);
		n2 = snprintf(ev_path, sizeof ev_path, "%s/hypr/%s/.socket2.sock", rt, sig);
	} else {
		n1 = snprintf(hypr_cmd_path, sizeof hypr_cmd_path, "/tmp/hypr/%s/.socket.sock", sig);
		n2 = snprintf(ev_path, sizeof ev_path, "/tmp/hypr/%s/.socket2.sock", sig);
	}
	if (n1 < 0 || (size_t)n1 >= sizeof hypr_cmd_path || n2 < 0 || (size_t)n2 >= sizeof ev_path) {
		hypr_cmd_path[0] = '\0';
		return;
	}
	int fd = socket(AF_UNIX, SOCK_STREAM | SOCK_NONBLOCK | SOCK_CLOEXEC, 0);
	if (fd < 0) return;
	struct sockaddr_un un;
	memset(&un, 0, sizeof un);
	un.sun_family = AF_UNIX;
	snprintf(un.sun_path, sizeof un.sun_path, "%s", ev_path);
	if (connect(fd, (struct sockaddr *)&un, sizeof un) < 0 && errno != EINPROGRESS) {
		close(fd);
		hypr_cmd_path[0] = '\0';
		return;
	}
	hypr_ev_fd = fd;
	hypr_active = 1;
	hypr_ev_len = 0;
	fprintf(stderr, "corona-win: Hyprland IPC floating tracker active\n");
}

static void hypr_fini(void) {
	if (hypr_ev_fd >= 0) { close(hypr_ev_fd); hypr_ev_fd = -1; }
	hypr_active = 0;
}

static void hypr_event(void) {
	if (hypr_ev_fd < 0) return;
	int need_sync = 0;
	for (;;) {
		if (hypr_ev_len >= sizeof hypr_ev_buf - 1) hypr_ev_len = 0;
		ssize_t k = read(hypr_ev_fd, hypr_ev_buf + hypr_ev_len, sizeof hypr_ev_buf - 1 - hypr_ev_len);
		if (k <= 0) {
			if (k < 0 && (errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR)) break;
			close(hypr_ev_fd);
			hypr_ev_fd = -1;
			break;
		}
		hypr_ev_len += (size_t)k;
		hypr_ev_buf[hypr_ev_len] = '\0';
		char *line = hypr_ev_buf, *nl;
		while ((nl = strchr(line, '\n')) != NULL) {
			*nl = '\0';
			if (!strncmp(line, "changefloatingmode>>", 20) ||
			    !strncmp(line, "openwindow>>", 12)) {
				need_sync = 1;
			}
			line = nl + 1;
		}
		size_t rem = hypr_ev_len - (size_t)(line - hypr_ev_buf);
		if (rem > 0 && line != hypr_ev_buf) memmove(hypr_ev_buf, line, rem);
		hypr_ev_len = rem;
	}
	if (need_sync) hypr_sync_floating();
}
