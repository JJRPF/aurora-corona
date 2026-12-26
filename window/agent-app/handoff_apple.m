/* SPDX-License-Identifier: GPL-2.0-or-later OR LGPL-3.0-or-later */
/*
 * handoff_apple.m: macOS CoronaAgent.app URL/file handoff, app catalog scanner,
 * and LaunchServices default-handler CLI helper.
 *
 * Uses only public macOS frameworks (Foundation, AppKit, CoreServices).
 * Contains zero Apple proprietary code.
 *
 * On macOS:
 *   clang -fobjc-arc -O2 -Wall -Wextra \
 *     -framework Foundation -framework AppKit -framework CoreServices \
 *     handoff_apple.m -o CoronaHandoff
 *
 * On Linux (non-Apple hosts):
 *   Cleanly guarded so syntax/header checks succeed without Apple frameworks.
 */

#include "handoff-proto.h"

#include <errno.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define CORONA_AGENT_BUNDLE_ID "org.aurora-silicon.corona.agent"

#if defined(__APPLE__) && defined(__MACH__)

#import <AppKit/AppKit.h>
#import <CoreServices/CoreServices.h>
#import <Foundation/Foundation.h>

#include <arpa/inet.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <sys/socket.h>
#include <unistd.h>

/* Standard public AppleEvent FourCC codes (Carbon / AEDataModel). */
#ifndef kInternetEventClass
#define kInternetEventClass 0x4755524Cu /* 'GURL' */
#endif
#ifndef kAEGetURL
#define kAEGetURL 0x4755524Cu /* 'GURL' */
#endif
#ifndef keyDirectObject
#define keyDirectObject 0x2D2D2D2Du /* '----' */
#endif

/* ------------------------------------------------------------------------- */
/* Wire transport helpers                                                    */
/* ------------------------------------------------------------------------- */

static int corona_write_all(int fd, const void *buf, size_t len)
{
	const uint8_t *p = (const uint8_t *)buf;
	while (len > 0) {
		ssize_t n = write(fd, p, len);
		if (n < 0) {
			if (errno == EINTR)
				continue;
			return -1;
		}
		if (n == 0)
			return -1;
		p += (size_t)n;
		len -= (size_t)n;
	}
	return 0;
}

static int corona_connect_host(const char *host, uint16_t port)
{
	int fd = socket(AF_INET, SOCK_STREAM, 0);
	if (fd < 0)
		return -1;

	int nodelay = 1;
	(void)setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &nodelay, sizeof(nodelay));

	struct sockaddr_in addr;
	memset(&addr, 0, sizeof(addr));
	addr.sin_family = AF_INET;
	addr.sin_port = htons(port);
	if (inet_pton(AF_INET, host, &addr.sin_addr) != 1) {
		close(fd);
		return -1;
	}
	if (connect(fd, (struct sockaddr *)&addr, sizeof(addr)) != 0) {
		close(fd);
		return -1;
	}
	return fd;
}

static int corona_send_packet(int fd, uint32_t type,
                              const void *fixed, size_t fixed_len,
                              const void *extra, size_t extra_len)
{
	if (fd < 0)
		return -1;
	struct cw_hdr hdr;
	hdr.len = (uint32_t)(fixed_len + extra_len);
	hdr.type = type;

	if (corona_write_all(fd, &hdr, sizeof(hdr)) != 0)
		return -1;
	if (fixed_len > 0 && corona_write_all(fd, fixed, fixed_len) != 0)
		return -1;
	if (extra_len > 0 && corona_write_all(fd, extra, extra_len) != 0)
		return -1;
	return 0;
}

/* ------------------------------------------------------------------------- */
/* URL & File Handoff (AppleEvents + NSApplicationDelegate)                  */
/* ------------------------------------------------------------------------- */

static BOOL corona_scheme_allowed(NSString *scheme, NSArray<NSString *> *allowlist)
{
	if (!scheme || scheme.length == 0)
		return NO;
	NSString *lower = [scheme lowercaseString];
	for (NSString *s in allowlist) {
		if ([lower isEqualToString:[s lowercaseString]])
			return YES;
	}
	return NO;
}

@interface CoronaHandoffDelegate : NSObject <NSApplicationDelegate>
@property (nonatomic, copy) NSString *hostAddr;
@property (nonatomic, assign) uint16_t hostPort;
@property (nonatomic, assign) int sockFd;
@property (nonatomic, assign) uint32_t nextReqId;
@property (nonatomic, copy) NSArray<NSString *> *allowedSchemes;
@property (nonatomic, copy) NSString *sharedMountPrefix;

- (instancetype)initWithHost:(NSString *)host port:(uint16_t)port;
- (BOOL)forwardURL:(NSURL *)url;
- (void)handleGetURLEvent:(NSAppleEventDescriptor *)event
           withReplyEvent:(NSAppleEventDescriptor *)replyEvent;
@end

@implementation CoronaHandoffDelegate

- (instancetype)initWithHost:(NSString *)host port:(uint16_t)port
{
	self = [super init];
	if (self) {
		_hostAddr = host ? [host copy] : @"127.0.0.1";
		_hostPort = port ? port : 7077;
		_sockFd = -1;
		_nextReqId = 1;
		_allowedSchemes = @[ @"http", @"https", @"mailto" ];
		_sharedMountPrefix = @"/Volumes/CoronaHost";
	}
	return self;
}

- (void)dealloc
{
	if (_sockFd >= 0) {
		close(_sockFd);
		_sockFd = -1;
	}
}

- (BOOL)ensureConnected
{
	if (self.sockFd >= 0)
		return YES;
	self.sockFd = corona_connect_host([self.hostAddr UTF8String], self.hostPort);
	if (self.sockFd < 0)
		return NO;

	struct cw_handoff_caps caps;
	caps.ext_version = CW_HANDOFF_PROTO_VERSION;
	caps.features = CW_CAP_MULTI_APP | CW_CAP_URL_HANDOFF |
	                CW_CAP_FILE_HANDOFF | CW_CAP_APP_CATALOG |
	                CW_CAP_NON_OVERLAP;
	(void)corona_send_packet(self.sockFd, CW_HANDOFF_CAPS, &caps, sizeof(caps), NULL, 0);
	return YES;
}

- (BOOL)sendOpenURLString:(NSString *)urlStr
{
	NSData *utf8 = [urlStr dataUsingEncoding:NSUTF8StringEncoding];
	if (!utf8 || utf8.length == 0 || utf8.length > CW_HANDOFF_URL_MAX)
		return NO;

	if (![self ensureConnected]) {
		fprintf(stderr, "corona-handoff: offline; would forward URL: %s\n",
		        [urlStr UTF8String]);
		return NO;
	}

	struct cw_open_url msg;
	memset(&msg, 0, sizeof(msg));
	msg.req_id = self.nextReqId++;
	msg.flags = 0;
	msg.url_len = (uint16_t)utf8.length;
	msg.src_bundle_len = 0;

	if (corona_send_packet(self.sockFd, CW_OPEN_URL, &msg, sizeof(msg),
	                       utf8.bytes, utf8.length) != 0) {
		close(self.sockFd);
		self.sockFd = -1;
		return NO;
	}
	return YES;
}

- (BOOL)sendOpenFilePath:(NSString *)path
{
	if (!path || path.length == 0)
		return NO;

	uint32_t flags = CW_OPEN_FILE_GUEST_PATH;
	NSString *wirePath = path;
	if (self.sharedMountPrefix.length > 0 &&
	    [path hasPrefix:self.sharedMountPrefix]) {
		NSString *rel = [path substringFromIndex:self.sharedMountPrefix.length];
		if ([rel hasPrefix:@"/"])
			rel = [rel substringFromIndex:1];
		wirePath = rel;
		flags = CW_OPEN_FILE_VIRTIOFS_REL;
	}

	NSData *utf8 = [wirePath dataUsingEncoding:NSUTF8StringEncoding];
	if (!utf8 || utf8.length == 0 || utf8.length > CW_HANDOFF_PATH_MAX)
		return NO;

	if (![self ensureConnected]) {
		fprintf(stderr, "corona-handoff: offline; would forward file: %s\n",
		        [wirePath UTF8String]);
		return NO;
	}

	struct cw_open_file msg;
	memset(&msg, 0, sizeof(msg));
	msg.req_id = self.nextReqId++;
	msg.flags = flags;
	msg.path_len = (uint16_t)utf8.length;

	if (corona_send_packet(self.sockFd, CW_OPEN_FILE, &msg, sizeof(msg),
	                       utf8.bytes, utf8.length) != 0) {
		close(self.sockFd);
		self.sockFd = -1;
		return NO;
	}
	return YES;
}

- (BOOL)forwardURL:(NSURL *)url
{
	if (!url)
		return NO;
	if ([url isFileURL]) {
		return [self sendOpenFilePath:url.path];
	}
	if (!corona_scheme_allowed(url.scheme, self.allowedSchemes)) {
		fprintf(stderr, "corona-handoff: ignoring disallowed scheme: %s\n",
		        url.scheme ? [url.scheme UTF8String] : "(null)");
		return NO;
	}
	return [self sendOpenURLString:url.absoluteString];
}

- (void)applicationWillFinishLaunching:(NSNotification *)notification
{
	(void)notification;
	[[NSAppleEventManager sharedAppleEventManager]
		setEventHandler:self
		    andSelector:@selector(handleGetURLEvent:withReplyEvent:)
		  forEventClass:(AEEventClass)kInternetEventClass
		     andEventID:(AEEventID)kAEGetURL];
}

- (void)handleGetURLEvent:(NSAppleEventDescriptor *)event
           withReplyEvent:(NSAppleEventDescriptor *)replyEvent
{
	(void)replyEvent;
	NSString *urlStr = [[event paramDescriptorForKeyword:(AEKeyword)keyDirectObject] stringValue];
	if (!urlStr || urlStr.length == 0)
		return;
	NSURL *url = [NSURL URLWithString:urlStr];
	if (url)
		[self forwardURL:url];
}

- (void)application:(NSApplication *)application openURLs:(NSArray<NSURL *> *)urls
{
	(void)application;
	for (NSURL *url in urls)
		[self forwardURL:url];
}

@end

/* ------------------------------------------------------------------------- */
/* Application Catalog Scanner (/Applications + optional Linux apps mount)   */
/* ------------------------------------------------------------------------- */

static void corona_scan_directory(NSString *dirPath,
                                  uint32_t dirFlags,
                                  NSMutableArray<NSDictionary *> *out)
{
	NSFileManager *fm = [NSFileManager defaultManager];
	BOOL isDir = NO;
	if (![fm fileExistsAtPath:dirPath isDirectory:&isDir] || !isDir)
		return;

	NSError *err = nil;
	NSArray<NSString *> *items = [fm contentsOfDirectoryAtPath:dirPath error:&err];
	if (!items)
		return;

	for (NSString *item in items) {
		if (![item hasSuffix:@".app"])
			continue;
		NSString *appPath = [dirPath stringByAppendingPathComponent:item];
		NSString *plistPath = [appPath stringByAppendingPathComponent:@"Contents/Info.plist"];
		NSDictionary *info = [NSDictionary dictionaryWithContentsOfFile:plistPath];
		if (!info)
			continue;

		NSString *bundleId = info[@"CFBundleIdentifier"];
		if (![bundleId isKindOfClass:[NSString class]] || bundleId.length == 0)
			continue;
		if ([bundleId isEqualToString:@CORONA_AGENT_BUNDLE_ID])
			continue;

		NSString *name = info[@"CFBundleDisplayName"];
		if (![name isKindOfClass:[NSString class]] || name.length == 0)
			name = info[@"CFBundleName"];
		if (![name isKindOfClass:[NSString class]] || name.length == 0)
			name = [item stringByDeletingPathExtension];

		uint32_t entryFlags = dirFlags;
		if ([info[@"LSUIElement"] boolValue] || [info[@"LSBackgroundOnly"] boolValue])
			entryFlags |= CW_APP_ENTRY_HIDDEN;

		NSString *iconRel = info[@"CFBundleIconFile"];
		NSString *iconPath = @"";
		if ([iconRel isKindOfClass:[NSString class]] && iconRel.length > 0) {
			if (![iconRel hasSuffix:@".icns"] && ![iconRel hasSuffix:@".png"])
				iconRel = [iconRel stringByAppendingString:@".icns"];
			NSString *cand = [[appPath stringByAppendingPathComponent:@"Contents/Resources"]
			                  stringByAppendingPathComponent:iconRel];
			if ([fm fileExistsAtPath:cand])
				iconPath = cand;
		}

		[out addObject:@{
			@"bundle_id": bundleId,
			@"name": name,
			@"path": appPath,
			@"icon_path": iconPath,
			@"flags": @(entryFlags)
		}];
	}
}

static NSArray<NSDictionary *> *corona_scan_app_catalog(NSString *linuxMountDir)
{
	NSMutableArray<NSDictionary *> *apps = [NSMutableArray array];
	corona_scan_directory(@"/Applications", 0, apps);
	corona_scan_directory(@"/System/Applications", CW_APP_ENTRY_SYSTEM, apps);
	if (linuxMountDir && linuxMountDir.length > 0)
		corona_scan_directory(linuxMountDir, CW_APP_ENTRY_LINUX_STUB, apps);
	return apps;
}

static NSData *corona_serialize_catalog(NSArray<NSDictionary *> *apps,
                                        uint32_t seq,
                                        uint32_t flags,
                                        struct cw_app_catalog *outHdr)
{
	NSMutableData *buf = [NSMutableData data];
	uint32_t count = 0;

	for (NSDictionary *app in apps) {
		NSData *bid = [app[@"bundle_id"] dataUsingEncoding:NSUTF8StringEncoding];
		NSData *name = [app[@"name"] dataUsingEncoding:NSUTF8StringEncoding];
		NSData *path = [app[@"path"] dataUsingEncoding:NSUTF8StringEncoding];
		NSData *icon = [app[@"icon_path"] dataUsingEncoding:NSUTF8StringEncoding];
		if (!bid || !name || !path)
			continue;
		if (bid.length > CW_HANDOFF_BUNDLE_MAX || path.length > CW_HANDOFF_PATH_MAX)
			continue;

		struct cw_app_entry e;
		memset(&e, 0, sizeof(e));
		e.entry_flags = [app[@"flags"] unsignedIntValue];
		e.bundle_id_len = (uint16_t)bid.length;
		e.name_len = (uint16_t)name.length;
		e.path_len = (uint16_t)path.length;
		e.icon_path_len = icon ? (uint16_t)icon.length : 0;

		size_t wire_sz = cw_app_entry_wire_size(&e);
		if (buf.length + wire_sz > CW_HANDOFF_CATALOG_MAX)
			break;

		[buf appendBytes:&e length:sizeof(e)];
		[buf appendData:bid];
		[buf appendData:name];
		[buf appendData:path];
		if (icon && icon.length > 0)
			[buf appendData:icon];

		size_t raw = sizeof(e) + bid.length + name.length + path.length +
		             (icon ? icon.length : 0);
		if (wire_sz > raw) {
			uint8_t zeros[4] = { 0, 0, 0, 0 };
			[buf appendBytes:zeros length:(wire_sz - raw)];
		}
		count++;
	}

	if (outHdr) {
		outHdr->seq = seq;
		outHdr->count = count;
		outHdr->total_bytes = (uint32_t)buf.length;
		outHdr->flags = flags;
	}
	return buf;
}

/* ------------------------------------------------------------------------- */
/* LaunchServices default-handler helper CLI                                 */
/* ------------------------------------------------------------------------- */

static int corona_register_default_schemes(NSArray<NSString *> *schemes)
{
	int rc = 0;
	CFStringRef bundleRef = CFSTR(CORONA_AGENT_BUNDLE_ID);

	for (NSString *scheme in schemes) {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
		OSStatus st = LSSetDefaultHandlerForURLScheme((__bridge CFStringRef)scheme, bundleRef);
#pragma clang diagnostic pop
		if (st != noErr) {
			fprintf(stderr, "corona-handoff: failed to set default handler for '%s' (OSStatus %d)\n",
			        [scheme UTF8String], (int)st);
			rc = 1;
		} else {
			printf("registered %s -> %s\n", [scheme UTF8String], CORONA_AGENT_BUNDLE_ID);
		}
	}
	return rc;
}

static int corona_show_default_schemes(NSArray<NSString *> *schemes)
{
	for (NSString *scheme in schemes) {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
		CFStringRef cur = LSCopyDefaultHandlerForURLScheme((__bridge CFStringRef)scheme);
#pragma clang diagnostic pop
		NSString *curStr = cur ? CFBridgingRelease(cur) : @"(none)";
		printf("%s\t%s\n", [scheme UTF8String], [curStr UTF8String]);
	}
	return 0;
}

#ifndef CORONA_HANDOFF_NO_MAIN
int main(int argc, const char *argv[])
{
	@autoreleasepool {
		NSArray<NSString *> *defaultSchemes = @[ @"http", @"https", @"mailto" ];

		if (argc >= 2 && strcmp(argv[1], "--register-defaults") == 0) {
			NSMutableArray<NSString *> *schemes = [NSMutableArray array];
			for (int i = 2; i < argc; i++)
				[schemes addObject:[NSString stringWithUTF8String:argv[i]]];
			return corona_register_default_schemes(schemes.count > 0 ? schemes : defaultSchemes);
		}

		if (argc >= 2 && strcmp(argv[1], "--show-defaults") == 0) {
			NSMutableArray<NSString *> *schemes = [NSMutableArray array];
			for (int i = 2; i < argc; i++)
				[schemes addObject:[NSString stringWithUTF8String:argv[i]]];
			return corona_show_default_schemes(schemes.count > 0 ? schemes : defaultSchemes);
		}

		if (argc >= 2 && strcmp(argv[1], "--scan-apps") == 0) {
			NSString *linuxDir = (argc >= 3)
				? [NSString stringWithUTF8String:argv[2]]
				: @"/Volumes/CoronaLinuxApps";
			NSArray<NSDictionary *> *apps = corona_scan_app_catalog(linuxDir);
			struct cw_app_catalog hdr;
			NSData *wire = corona_serialize_catalog(apps, 0,
			                                        CW_CAT_FLAG_FULL | CW_CAT_FLAG_INCLUDE_LINUX,
			                                        &hdr);
			for (NSDictionary *app in apps) {
				printf("%s\t%s\t%s\t0x%x\n",
				       [app[@"bundle_id"] UTF8String],
				       [app[@"name"] UTF8String],
				       [app[@"path"] UTF8String],
				       [app[@"flags"] unsignedIntValue]);
			}
			fprintf(stderr, "catalog: %u apps (%u wire bytes)\n",
			        hdr.count, (unsigned)wire.length);
			return 0;
		}

		/* Daemon mode for CoronaAgent.app */
		NSString *host = @"127.0.0.1";
		uint16_t port = 7077;
		for (int i = 1; i < argc; i++) {
			if (strcmp(argv[i], "--host") == 0 && i + 1 < argc)
				host = [NSString stringWithUTF8String:argv[++i]];
			else if (strcmp(argv[i], "--port") == 0 && i + 1 < argc)
				port = (uint16_t)atoi(argv[++i]);
		}

		NSApplication *app = [NSApplication sharedApplication];
		[app setActivationPolicy:NSApplicationActivationPolicyAccessory];
		CoronaHandoffDelegate *delegate = [[CoronaHandoffDelegate alloc] initWithHost:host port:port];
		[app setDelegate:delegate];
		[app run];
	}
	return 0;
}
#endif /* CORONA_HANDOFF_NO_MAIN */

#else /* !(__APPLE__ && __MACH__) */

/*
 * Non-Apple host guard: keeps headers and build checks clean on Linux hosts
 * without requiring any Apple SDK or Objective-C runtime.
 */
#ifndef CORONA_HANDOFF_NO_MAIN
int main(int argc, char **argv)
{
	(void)argc;
	(void)argv;
	fprintf(stderr,
	        "handoff_apple (%s): macOS-only helper (protocol ext v%u); "
	        "build on macOS or with an arm64-apple-macos toolchain.\n",
	        CORONA_AGENT_BUNDLE_ID,
	        (unsigned)CW_HANDOFF_PROTO_VERSION);
	return 78; /* EX_CONFIG / unsupported host platform */
}
#endif

#endif /* __APPLE__ && __MACH__ */
