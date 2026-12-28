/* SPDX-License-Identifier: GPL-2.0-or-later OR LGPL-3.0-or-later */
/*
 * ctl.inc: local Unix domain control socket for corona-win.
 *
 * Included by corona-win.c. Provides non-blocking JSON-line control queries and
 * warm multi-app orchestration over CORONA_CTL_SOCK (default:
 * $XDG_RUNTIME_DIR/corona-ctl.sock or $HOME/.cache/corona/ctl.sock):
 *   STATUS                              -> JSON session & window summary
 *   LAUNCH\t<flags>\t<app>[\t<target>]  -> sends CW_LAUNCH_APP, awaits CW_LAUNCH_STATUS
 *   LAUNCH <app>                        -> shorthand with flags=CW_LAUNCH_ACTIVATE
 *   CATALOG [flags]                     -> sends CW_CATALOG_REQ, awaits CW_APP_CATALOG
 *   CLOSE <id|app>                      -> sends CW_CLOSE to matching window(s)
 */

#include <sys/stat.h>

#define MAXCTL 8
#define CTL_TIMEOUT_NS 12000000000ull

struct ctl_cli {
	int fd;
	char rbuf[8192];
	size_t rlen;
	int waiting;          /* 0=reading req, 1=launch_status, 2=app_catalog */
	int target_ci;
	uint32_t req_id;
	uint64_t deadline_ns;
};

static int ctl_ls = -1;
static char ctl_path[108];
static int ctl_owned;
static struct ctl_cli ctl_clis[MAXCTL];
static uint32_t ctl_next_req = 1;
static uint32_t ctl_next_seq = 1;

struct sbuf {
	char *data;
	size_t len, cap;
	int oom;
};

static void sb_reserve(struct sbuf *sb, size_t extra) {
	if (sb->oom) return;
	if (sb->len + extra + 1 <= sb->cap) return;
	size_t ncap = sb->cap ? sb->cap * 2 : 512;
	while (ncap < sb->len + extra + 1) ncap *= 2;
	char *nd = realloc(sb->data, ncap);
	if (!nd) { sb->oom = 1; return; }
	sb->data = nd;
	sb->cap = ncap;
}

static void sb_puts(struct sbuf *sb, const char *s) {
	size_t n = strlen(s);
	sb_reserve(sb, n);
	if (sb->oom) return;
	memcpy(sb->data + sb->len, s, n);
	sb->len += n;
	sb->data[sb->len] = '\0';
}

static void sb_printf(struct sbuf *sb, const char *fmt, ...) {
	if (sb->oom) return;
	char tmp[512];
	va_list ap;
	va_start(ap, fmt);
	int n = vsnprintf(tmp, sizeof tmp, fmt, ap);
	va_end(ap);
	if (n < 0) return;
	size_t un = (size_t)n;
	if (un >= sizeof tmp) un = sizeof tmp - 1;
	sb_reserve(sb, un);
	if (sb->oom) return;
	memcpy(sb->data + sb->len, tmp, un);
	sb->len += un;
	sb->data[sb->len] = '\0';
}

static void sb_json_str(struct sbuf *sb, const char *s, size_t n) {
	sb_puts(sb, "\"");
	for (size_t i = 0; i < n; i++) {
		unsigned char c = (unsigned char)s[i];
		if (c == '"' || c == '\\') {
			char esc[3] = { '\\', (char)c, 0 };
			sb_puts(sb, esc);
		} else if (c == '\n') sb_puts(sb, "\\n");
		else if (c == '\r') sb_puts(sb, "\\r");
		else if (c == '\t') sb_puts(sb, "\\t");
		else if (c < 0x20) sb_printf(sb, "\\u%04x", c);
		else {
			sb_reserve(sb, 1);
			if (!sb->oom) { sb->data[sb->len++] = (char)c; sb->data[sb->len] = '\0'; }
		}
	}
	sb_puts(sb, "\"");
}

static void ctl_close_cli(struct ctl_cli *cl) {
	if (cl->fd >= 0) close(cl->fd);
	memset(cl, 0, sizeof *cl);
	cl->fd = -1;
	cl->target_ci = -1;
}

static void ctl_reply_and_close(struct ctl_cli *cl, const char *line, size_t len) {
	if (cl->fd >= 0 && line && len) {
		(void)send_all(cl->fd, line, len);
	}
	ctl_close_cli(cl);
}

static void ctl_reply_err(struct ctl_cli *cl, uint32_t status, const char *msg) {
	struct sbuf sb = { 0 };
	sb_printf(&sb, "{\"ok\":false,\"status\":%u,\"error\":", status);
	sb_json_str(&sb, msg ? msg : "error", msg ? strlen(msg) : 5);
	sb_puts(&sb, "}\n");
	if (!sb.oom && sb.data) ctl_reply_and_close(cl, sb.data, sb.len);
	else ctl_close_cli(cl);
	free(sb.data);
}

static int ctl_find_conn_with_cap(uint32_t cap) {
	for (int i = 0; i < NCONN; i++)
		if (conns[i].fd >= 0 && (conns[i].handoff_caps & cap)) return i;
	return -1;
}

static int ctl_find_any_conn(void) {
	for (int i = 0; i < NCONN; i++)
		if (conns[i].fd >= 0) return i;
	return -1;
}

static void ctl_init(void) {
	for (int i = 0; i < MAXCTL; i++) {
		ctl_clis[i].fd = -1;
		ctl_clis[i].target_ci = -1;
	}
	const char *env = getenv("CORONA_CTL_SOCK");
	int explicit_path = 0;
	if (env) {
		if (!env[0] || !strcmp(env, "off") || !strcmp(env, "0")) return;
		snprintf(ctl_path, sizeof ctl_path, "%s", env);
		explicit_path = 1;
	} else {
		const char *rt = getenv("XDG_RUNTIME_DIR");
		const char *home = getenv("HOME");
		if (rt && rt[0]) snprintf(ctl_path, sizeof ctl_path, "%s/corona-ctl.sock", rt);
		else if (home && home[0]) snprintf(ctl_path, sizeof ctl_path, "%s/.cache/corona/ctl.sock", home);
		else return;
	}
	int fd = socket(AF_UNIX, SOCK_STREAM | SOCK_NONBLOCK | SOCK_CLOEXEC, 0);
	if (fd < 0) {
		fprintf(stderr, "corona-win: ctl socket() failed: %s\n", strerror(errno));
		return;
	}
	struct sockaddr_un un;
	memset(&un, 0, sizeof un);
	un.sun_family = AF_UNIX;
	if (strlen(ctl_path) >= sizeof un.sun_path) {
		fprintf(stderr, "corona-win: ctl socket path too long: %s\n", ctl_path);
		close(fd);
		return;
	}
	snprintf(un.sun_path, sizeof un.sun_path, "%s", ctl_path);
	unlink(ctl_path);
	if (bind(fd, (struct sockaddr *)&un, sizeof un) < 0 || listen(fd, 8) < 0) {
		fprintf(stderr, "corona-win: ctl bind/listen %s failed: %s%s\n",
		        ctl_path, strerror(errno), explicit_path ? "" : " (continuing without ctl socket)");
		close(fd);
		return;
	}
	chmod(ctl_path, 0600);
	ctl_ls = fd;
	ctl_owned = 1;
	fprintf(stderr, "corona-win: control socket listening at %s\n", ctl_path);
}

static void ctl_fini(void) {
	for (int i = 0; i < MAXCTL; i++) ctl_close_cli(&ctl_clis[i]);
	if (ctl_ls >= 0) { close(ctl_ls); ctl_ls = -1; }
	if (ctl_owned && ctl_path[0]) { unlink(ctl_path); ctl_owned = 0; }
}

static void ctl_on_conn_drop(int ci) {
	for (int i = 0; i < MAXCTL; i++) {
		if (ctl_clis[i].fd >= 0 && ctl_clis[i].waiting && ctl_clis[i].target_ci == ci)
			ctl_reply_err(&ctl_clis[i], CW_STATUS_FAILED, "guest disconnected");
	}
}

static void ctl_handle_status(struct ctl_cli *cl) {
	int ci = ctl_find_any_conn();
	uint32_t hcaps = 0, hver = 0;
	for (int i = 0; i < NCONN; i++) {
		if (conns[i].fd >= 0) {
			hcaps |= conns[i].handoff_caps;
			if (conns[i].handoff_ver > hver) hver = conns[i].handoff_ver;
		}
	}
	struct sbuf sb = { 0 };
	sb_printf(&sb,
	          "{\"ok\":true,\"connected\":%s,\"multi_app\":%s,\"app_catalog\":%s,\"non_overlap\":%s,"
	          "\"handoff_ver\":%u,\"handoff_caps\":%u,\"windows\":[",
	          ci >= 0 ? "true" : "false",
	          (hcaps & CW_CAP_MULTI_APP) ? "true" : "false",
	          (hcaps & CW_CAP_APP_CATALOG) ? "true" : "false",
	          (hcaps & CW_CAP_NON_OVERLAP) ? "true" : "false",
	          hver, hcaps);
	int first = 1;
	for (int i = 0; i < MAXWIN; i++) {
		struct win *w = &wins[i];
		if (!w->used || w->kind != CW_KIND_TOPLEVEL) continue;
		if (!first) sb_puts(&sb, ",");
		first = 0;
		int cw = 0, ch = 0;
		win_content_pts(w, &cw, &ch);
		sb_printf(&sb, "{\"id\":%u,\"app\":", w->id);
		sb_json_str(&sb, w->app, strlen(w->app));
		sb_puts(&sb, ",\"app_id\":");
		sb_json_str(&sb, w->app_id, strlen(w->app_id));
		sb_puts(&sb, ",\"title\":");
		sb_json_str(&sb, w->title, strlen(w->title));
		sb_printf(&sb,
		          ",\"w\":%d,\"h\":%d,\"pend_w\":%d,\"pend_h\":%d,\"focused\":%s,"
		          "\"tiled\":%s,\"fs\":%s,"
		          "\"nc_live\":%s,\"nc_x\":%d,\"nc_y\":%d,\"nc_w\":%d,\"nc_h\":%d}",
		          cw, ch, w->pend_w, w->pend_h,
		          w->focused ? "true" : "false",
		          w->tiled ? "true" : "false",
		          w->fs ? "true" : "false",
		          w->nc_live ? "true" : "false",
		          w->nc_x, w->nc_y, w->nc_w, w->nc_h);
	}
	sb_puts(&sb, "]}\n");
	if (!sb.oom && sb.data) ctl_reply_and_close(cl, sb.data, sb.len);
	else ctl_close_cli(cl);
	free(sb.data);
}

static void ctl_handle_launch(struct ctl_cli *cl, char *line) {
	uint32_t flags = CW_LAUNCH_ACTIVATE;
	const char *app = NULL, *target = "";
	if (!strncmp(line, "LAUNCH\t", 7)) {
		char *p = line + 7;
		char *t1 = strchr(p, '\t');
		if (!t1) { ctl_reply_err(cl, CW_STATUS_FAILED, "missing app argument"); return; }
		*t1++ = '\0';
		flags = (uint32_t)strtoul(p, NULL, 0);
		char *t2 = strchr(t1, '\t');
		if (t2) { *t2++ = '\0'; target = t2; }
		app = t1;
	} else if (!strncmp(line, "LAUNCH ", 7)) {
		app = line + 7;
		while (*app == ' ') app++;
	} else {
		ctl_reply_err(cl, CW_STATUS_FAILED, "malformed LAUNCH");
		return;
	}
	if (!app || !app[0]) { ctl_reply_err(cl, CW_STATUS_FAILED, "empty app argument"); return; }
	size_t alen = strlen(app), tlen = strlen(target);
	if (alen > CW_HANDOFF_BUNDLE_MAX || tlen > CW_HANDOFF_URL_MAX) {
		ctl_reply_err(cl, CW_STATUS_FAILED, "argument exceeds protocol bounds");
		return;
	}
	int ci = ctl_find_conn_with_cap(CW_CAP_MULTI_APP);
	if (ci < 0) {
		if (ctl_find_any_conn() < 0)
			ctl_reply_err(cl, CW_STATUS_FAILED, "no guest connected");
		else
			ctl_reply_err(cl, CW_STATUS_UNSUPPORTED, "guest does not support multi-app launch");
		return;
	}
	uint32_t req_id = ctl_next_req++;
	if (!req_id) req_id = ctl_next_req++;
	struct cw_launch_app la = {
		.req_id = req_id,
		.flags = flags,
		.bundle_id_len = (uint16_t)alen,
		.target_len = (uint16_t)tlen,
		.arg_len = 0,
		.pad = 0
	};
	size_t body_len = sizeof la + alen + tlen;
	uint8_t *body = malloc(body_len);
	if (!body) { ctl_reply_err(cl, CW_STATUS_FAILED, "out of memory"); return; }
	memcpy(body, &la, sizeof la);
	memcpy(body + sizeof la, app, alen);
	if (tlen) memcpy(body + sizeof la + alen, target, tlen);
	int save = cur_ci;
	cur_ci = ci;
	send_msg(CW_LAUNCH_APP, body, body_len);
	cur_ci = save;
	free(body);
	cl->waiting = 1;
	cl->target_ci = ci;
	cl->req_id = req_id;
	cl->deadline_ns = now_ns() + CTL_TIMEOUT_NS;
	fprintf(stderr, "corona-win: ctl launch req=%u flags=0x%x app=\"%s\" -> conn %d\n", req_id, flags, app, ci);
}

static void ctl_handle_catalog(struct ctl_cli *cl, char *line) {
	uint32_t flags = CW_CAT_FLAG_FULL;
	const char *arg = line + 7;
	while (*arg == ' ' || *arg == '\t') arg++;
	if (*arg) flags = (uint32_t)strtoul(arg, NULL, 0);
	int ci = ctl_find_conn_with_cap(CW_CAP_APP_CATALOG);
	if (ci < 0) {
		if (ctl_find_any_conn() < 0)
			ctl_reply_err(cl, CW_STATUS_FAILED, "no guest connected");
		else
			ctl_reply_err(cl, CW_STATUS_UNSUPPORTED, "guest does not support app catalog");
		return;
	}
	uint32_t seq = ctl_next_seq++;
	if (!seq) seq = ctl_next_seq++;
	struct cw_catalog_req req = { seq, flags };
	int save = cur_ci;
	cur_ci = ci;
	send_msg(CW_CATALOG_REQ, &req, sizeof req);
	cur_ci = save;
	cl->waiting = 2;
	cl->target_ci = ci;
	cl->req_id = seq;
	cl->deadline_ns = now_ns() + CTL_TIMEOUT_NS;
	fprintf(stderr, "corona-win: ctl catalog req seq=%u flags=0x%x -> conn %d\n", seq, flags, ci);
}

static void ctl_handle_close(struct ctl_cli *cl, char *line) {
	const char *arg = line + 5;
	while (*arg == ' ' || *arg == '\t') arg++;
	size_t alen = strlen(arg);
	while (alen > 0 && (arg[alen - 1] == ' ' || arg[alen - 1] == '\t')) alen--;
	if (alen == 0) {
		ctl_reply_err(cl, CW_STATUS_FAILED, "missing window id or app");
		return;
	}
	char target[256];
	if (alen >= sizeof target) alen = sizeof target - 1;
	memcpy(target, arg, alen);
	target[alen] = '\0';

	if (ctl_find_any_conn() < 0) {
		ctl_reply_err(cl, CW_STATUS_FAILED, "no guest connected");
		return;
	}

	int is_num = 1;
	for (size_t i = 0; i < alen; i++) {
		if (target[i] < '0' || target[i] > '9') { is_num = 0; break; }
	}
	uint32_t want_id = 0;
	if (is_num) {
		unsigned long v = strtoul(target, NULL, 10);
		if (v > 0 && v <= 0xfffffffful) want_id = (uint32_t)v;
		else is_num = 0;
	}
	char want_app_id[160] = "";
	if (!is_num) format_app_id(target, want_app_id, sizeof want_app_id);

	uint32_t closed_ids[MAXWIN];
	int nclosed = 0;
	for (int i = 0; i < MAXWIN; i++) {
		struct win *w = &wins[i];
		if (!w->used || w->kind != CW_KIND_TOPLEVEL) continue;
		int hit = 0;
		if (is_num) {
			hit = (w->id == want_id);
		} else {
			hit = (strcasecmp(w->app, target) == 0 ||
			       strcasecmp(w->app_id, target) == 0 ||
			       (want_app_id[0] && strcasecmp(w->app_id, want_app_id) == 0));
		}
		if (!hit) continue;
		int save = cur_ci;
		cur_ci = w->ci;
		struct cw_close c = { w->id };
		send_msg(CW_CLOSE, &c, sizeof c);
		cur_ci = save;
		closed_ids[nclosed++] = w->id;
		fprintf(stderr, "corona-win: ctl close id=%u app=\"%s\" -> conn %d\n", w->id, w->app, w->ci);
	}
	if (nclosed == 0) {
		ctl_reply_err(cl, CW_STATUS_NOT_FOUND, "window not found");
		return;
	}
	struct sbuf sb = { 0 };
	sb_printf(&sb, "{\"ok\":true,\"closed\":%d,\"ids\":[", nclosed);
	for (int i = 0; i < nclosed; i++) {
		if (i) sb_puts(&sb, ",");
		sb_printf(&sb, "%u", closed_ids[i]);
	}
	sb_puts(&sb, "]}\n");
	if (!sb.oom && sb.data) ctl_reply_and_close(cl, sb.data, sb.len);
	else ctl_close_cli(cl);
	free(sb.data);
}

static void ctl_dispatch_line(struct ctl_cli *cl, char *line) {
	size_t n = strlen(line);
	while (n > 0 && (line[n - 1] == '\r' || line[n - 1] == '\n')) line[--n] = '\0';
	if (!strcmp(line, "STATUS")) {
		ctl_handle_status(cl);
	} else if (!strncmp(line, "LAUNCH", 6) && (line[6] == '\t' || line[6] == ' ')) {
		ctl_handle_launch(cl, line);
	} else if (!strncmp(line, "CATALOG", 7) && (line[7] == '\0' || line[7] == ' ' || line[7] == '\t')) {
		ctl_handle_catalog(cl, line);
	} else if (!strncmp(line, "CLOSE", 5) && (line[5] == '\0' || line[5] == ' ' || line[5] == '\t')) {
		ctl_handle_close(cl, line);
	} else {
		ctl_reply_err(cl, CW_STATUS_UNSUPPORTED, "unknown control command");
	}
}

static void ctl_accept(void) {
	for (;;) {
		int c = accept4(ctl_ls, NULL, NULL, SOCK_NONBLOCK | SOCK_CLOEXEC);
		if (c < 0) break;
		int slot = -1;
		for (int i = 0; i < MAXCTL; i++) if (ctl_clis[i].fd < 0) { slot = i; break; }
		if (slot < 0) { close(c); continue; }
		memset(&ctl_clis[slot], 0, sizeof ctl_clis[slot]);
		ctl_clis[slot].fd = c;
		ctl_clis[slot].target_ci = -1;
		ctl_clis[slot].deadline_ns = now_ns() + 5000000000ull;
	}
}

static void ctl_read_cli(struct ctl_cli *cl) {
	if (cl->waiting) {
		char tmp[64];
		ssize_t k = read(cl->fd, tmp, sizeof tmp);
		if (k == 0 || (k < 0 && errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR))
			ctl_close_cli(cl);
		return;
	}
	ssize_t k = read(cl->fd, cl->rbuf + cl->rlen, sizeof cl->rbuf - 1 - cl->rlen);
	if (k <= 0) {
		if (k < 0 && (errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR)) return;
		ctl_close_cli(cl);
		return;
	}
	cl->rlen += (size_t)k;
	cl->rbuf[cl->rlen] = '\0';
	char *nl = strchr(cl->rbuf, '\n');
	if (nl) {
		*nl = '\0';
		ctl_dispatch_line(cl, cl->rbuf);
	} else if (cl->rlen >= sizeof cl->rbuf - 1) {
		ctl_reply_err(cl, CW_STATUS_FAILED, "request line too long");
	}
}

static void ctl_tick(void) {
	uint64_t t = now_ns();
	for (int i = 0; i < MAXCTL; i++) {
		if (ctl_clis[i].fd >= 0 && ctl_clis[i].deadline_ns && t >= ctl_clis[i].deadline_ns)
			ctl_reply_err(&ctl_clis[i], CW_STATUS_FAILED, "timed out waiting for guest");
	}
}

static int ctl_pending(void) {
	for (int i = 0; i < MAXCTL; i++)
		if (ctl_clis[i].fd >= 0) return 1;
	return 0;
}

static void on_handoff_caps(const uint8_t *b, size_t n) {
	if (n < sizeof(struct cw_handoff_caps)) return;
	struct cw_handoff_caps hc;
	memcpy(&hc, b, sizeof hc);
	conns[cur_ci].handoff_ver = hc.ext_version;
	conns[cur_ci].handoff_caps = hc.features;
	fprintf(stderr, "corona-win: guest handoff v%u caps=0x%x (connection %d)\n",
	        hc.ext_version, hc.features, cur_ci);
	struct cw_handoff_caps reply = {
		CW_HANDOFF_PROTO_VERSION,
		CW_CAP_MULTI_APP | CW_CAP_APP_CATALOG | CW_CAP_NON_OVERLAP
	};
	send_msg(CW_HANDOFF_CAPS, &reply, sizeof reply);
}

static void on_launch_status(const uint8_t *b, size_t n) {
	if (n < sizeof(struct cw_handoff_status)) return;
	struct cw_handoff_status st;
	memcpy(&st, b, sizeof st);
	size_t dlen = st.detail_len;
	if (n < sizeof st + dlen) dlen = n - sizeof st;
	const char *detail = (const char *)(b + sizeof st);
	fprintf(stderr, "corona-win: launch status req=%u status=%u pid=%d\n", st.req_id, st.status, st.pid);
	for (int i = 0; i < MAXCTL; i++) {
		struct ctl_cli *cl = &ctl_clis[i];
		if (cl->fd >= 0 && cl->waiting == 1 && cl->target_ci == cur_ci && cl->req_id == st.req_id) {
			struct sbuf sb = { 0 };
			sb_printf(&sb, "{\"ok\":%s,\"req_id\":%u,\"status\":%u,\"pid\":%d,\"detail\":",
			          st.status == CW_STATUS_OK ? "true" : "false", st.req_id, st.status, st.pid);
			sb_json_str(&sb, detail, dlen);
			sb_puts(&sb, "}\n");
			if (!sb.oom && sb.data) ctl_reply_and_close(cl, sb.data, sb.len);
			else ctl_close_cli(cl);
			free(sb.data);
			return;
		}
	}
}

static void on_app_catalog(const uint8_t *b, size_t n) {
	if (n < sizeof(struct cw_app_catalog)) return;
	struct cw_app_catalog cat;
	memcpy(&cat, b, sizeof cat);
	if (cat.total_bytes > CW_HANDOFF_CATALOG_MAX || n < sizeof cat + cat.total_bytes) return;
	fprintf(stderr, "corona-win: app catalog seq=%u count=%u (%u bytes)\n", cat.seq, cat.count, cat.total_bytes);

	struct sbuf sb = { 0 };
	sb_printf(&sb, "{\"ok\":true,\"seq\":%u,\"flags\":%u,\"count\":%u,\"apps\":[",
	          cat.seq, cat.flags, cat.count);
	const uint8_t *p = b + sizeof cat;
	size_t rem = cat.total_bytes;
	uint32_t emitted = 0;
	for (uint32_t i = 0; i < cat.count && rem >= sizeof(struct cw_app_entry); i++) {
		struct cw_app_entry e;
		memcpy(&e, p, sizeof e);
		size_t wsz = cw_app_entry_wire_size(&e);
		if (wsz > rem) break;
		const char *bid = (const char *)(p + sizeof e);
		const char *name = bid + e.bundle_id_len;
		const char *path = name + e.name_len;
		const char *icon = path + e.path_len;
		if (emitted++) sb_puts(&sb, ",");
		sb_puts(&sb, "{\"bundle_id\":");
		sb_json_str(&sb, bid, e.bundle_id_len);
		sb_puts(&sb, ",\"name\":");
		sb_json_str(&sb, name, e.name_len);
		sb_puts(&sb, ",\"path\":");
		sb_json_str(&sb, path, e.path_len);
		sb_puts(&sb, ",\"icon_path\":");
		sb_json_str(&sb, icon, e.icon_path_len);
		sb_printf(&sb, ",\"flags\":%u}", e.entry_flags);
		p += wsz;
		rem -= wsz;
	}
	sb_puts(&sb, "]}\n");

	for (int i = 0; i < MAXCTL; i++) {
		struct ctl_cli *cl = &ctl_clis[i];
		if (cl->fd >= 0 && cl->waiting == 2 && cl->target_ci == cur_ci && cl->req_id == cat.seq) {
			if (!sb.oom && sb.data) ctl_reply_and_close(cl, sb.data, sb.len);
			else ctl_close_cli(cl);
		}
	}
	free(sb.data);
}
