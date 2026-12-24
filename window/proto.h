/* corona wire protocol v1: guest agent <-> host window client. Little endian. See DESIGN.md.
 * Every message: struct cw_hdr { len = body bytes, type }, then the body. Strings follow their struct, unterminated. */
#ifndef CORONA_PROTO_H
#define CORONA_PROTO_H
#include <stdint.h>
#define CW_VERSION 1
enum { CW_HELLO = 1, CW_WIN_ADD, CW_WIN_TITLE, CW_WIN_GEOM, CW_WIN_FRAME, CW_WIN_REMOVE,   /* guest -> host */
       CW_CONFIGURE = 100, CW_CLOSE };                                                    /* host -> guest */
enum { CW_KIND_TOPLEVEL = 0, CW_KIND_POPUP = 1 };
enum { CW_FMT_ARGB8888 = 0 };          /* premultiplied alpha, as wl_shm ARGB8888 and macOS's BGRA8 premultiplied */
struct cw_hdr { uint32_t len, type; };
struct cw_hello { uint32_t version; char token[32]; };
struct cw_win_add { uint32_t id, kind, parent; int32_t w, h; uint32_t scale_milli; int32_t minw, minh, maxw, maxh;
                    uint16_t applen, titlelen; /* app bytes, title bytes */ };
struct cw_win_title { uint32_t id; uint16_t titlelen; uint16_t pad; };
struct cw_win_geom { uint32_t id; int32_t w, h; uint32_t scale_milli; };   /* the size the app really has, in points */
struct cw_win_frame { uint32_t id; int32_t w, h; uint32_t stride, format; /* then h*stride bytes (v1: whole frame) */ };
struct cw_win_remove { uint32_t id; };
struct cw_configure { uint32_t id; int32_t w, h; };                         /* the compositor wants this size (points) */
struct cw_close { uint32_t id; };
#endif
