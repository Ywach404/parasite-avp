/* The room's background, composed whole from its tiles in video memory, so
 * the diorama can bake its floor once instead of sampling the picture.
 *
 * A field room's background is 16x16 sprites (code 0x7c) cut from 8 bit
 * paletted texture pages the room loads into video memory once. The tile
 * lists stay in RAM in g_GeomState for as long as the room is shown: per
 * mesh entry (GeomEntry, include/pe1/geom_state.h:87-120) a position word
 * and a texture record per tile (include/pe1/background.h:27-40). Each
 * frame Render_BuildMeshList draws the entries of the active view
 * (src/main/render/mesh_list.c:655-679) and Render_DrawSpriteEntry places
 * a tile at
 *   draw_x = scr_x + out_disp_x + (pos >> 22)            (mesh_list.c:350,474)
 *   out_disp_x = disp_src_x - (position.x - 160)          (mesh_list.c:662)
 * while models are drawn with the screen offset
 *   screenOffsetX = 160 - (position.x - width / 2)        (camera.c:868, 734)
 * (Y alike with 112 and the view's height). A model point at view space
 * (vx, vy, vz) and a tile pixel meet on screen where
 *   scr_x + (pos >> 22) + px = width / 2 - disp_src_x + vx * H / vz
 * so tiles are placed here at scr_x + (pos >> 22), each with its own entry's
 * scr_x, and only the terms every tile shares go into the origin:
 *   originX = width / 2 - disp_src_x - minX
 * with minX the smallest placed x. The scroll (position.x) cancels.
 *
 * Which tiles are the base. The renderer sorts every tile on its own into
 * the ordering table at
 *   index = field26 + entry depth + (pos & 0xFFF)          (mesh_list.c:358-361,437,484)
 * with entry depth = (head.packed >> 8) & 0xFFF. The table is cleared
 * reversed (ClearOTagR, src/main/boot/frame_loop.c:173) and drawn from its
 * last slot, so a higher index is farther back, and a tile is drawn only
 * when 8 <= index <= 0xFF8 (the ((index - 8) & 0xFFFF) < 0xFF1 test). The
 * base layer is the set of tiles at the very back, where no model can be
 * behind them. Neither an entry flag nor entry order says so (a door frame
 * and the full screen grid are both flag 0x2 entries of the same group, and
 * one entry can mix far and near tiles), but the depth does: a survey of
 * all 403 room layouts in PE.IMG on the US disc 1 found, over 301,466 drawn
 * tiles, 237,985 at static index 0xFF8 (the full screen grids, entry depth
 * 4088 and tile depth 0, or entry depth 8 and tile depth 4080) and 924 at
 * 0xFF7 (the far parts of door frame and pillar entries, one slot in front
 * of the grid), then a gap: one tile at 4083, one at 4063, and the rest at
 * 3982 or nearer, the occluders. So a tile is base when its static index
 * (entry depth plus tile depth, field26 left out) is 0xFF8 or 0xFF7.
 * Taking 0xFF7 in is a choice the survey supports, not a rule the code
 * states: models link at any slot from 1 to 4095 (src/main/fieldfx/
 * model.c:298), so a model that far back could in principle pass behind
 * one; BASE_NEAREST is the switch (0xFF8 keeps only the grids). field26 is
 * left out because it shifts every tile alike and is live state: the fade
 * parks it at 0x1FF0, which culls everything (mesh_list.c:736), and the
 * bake must not go blank with it. Tiles past 0xFF8 are never drawn
 * (the cull test) and are left out too.
 *
 * Paint order follows the game: index 0xFF8 first, then 0xFF7 over it.
 * Within one index the renderer links each tile at the head of its slot
 * (LINK_PACKET_PRELOADED, mesh_list.c:36-41), so the last entry and the
 * last tile linked are drawn first, underneath; entries and tiles are
 * painted here in reverse for that reason. Texel 0 is transparent.
 *
 * Left out and counted in `skipped` (tiles at base depth only): entries
 * that wrap (flag 0x4, mesh_list.c:374-458), whose position follows the
 * camera (flag 0x8, mesh_list.c:859-866), or that a group animation swaps
 * in and out (any entry a control with more than one frame lists,
 * camera.c:49-80); a running animation would otherwise change the bake
 * every few frames. The semi-transparency bit of a tile (texture word 1,
 * 0x10000000, mesh_entry.c:426) is ignored: tiles are composed opaque.
 *
 * The scenery cards. The nearer tiles of composed entries (static index
 * 8 to BASE_NEAREST - 1: door frames, racks, curtains, a desk) are what the
 * game sorts against its models, so they are cut into cards, each to stand
 * at the depth the game sorts it at. A card is a group of one entry's
 * tiles that touch (8-neighbour: |dx| and |dy| at most 16 px) while the
 * group's slots stay within CARD_TOLERANCE of each other. Its texels come
 * only from its own tiles, so it carries nothing of what is behind it.
 *
 * Slot to depth. Model faces link at
 *   slot = (z[a] + z[b] + z[c] + z[d]) >> 4    (src/main/render/object.c:1534-1541)
 *   slot = (z[a] + z[b] + z[c]) / 3 >> 2       (object.c:1578-1582)
 * where z is D_800A636C, the vertex work words + 3 (include/pe1/
 * render_object.h:661), filled by gte_stsz3c, GTE data registers 17-19,
 * SZ1-SZ3 (object.c:2417-2447, include/pe1/gte.h:605): the view z. The
 * field model path agrees: AVSZ3 with ZSF3 = 0x155 (psyz libgte.c:1200) is
 * the sum over 12 (src/main/fieldfx/model.c:293-298). Tiles link into the
 * same table, D_800B0E38.ordering[active] (mesh_list.c:337, 442, 489), at
 * their index with no scale. So slot s holds faces whose average view z is
 * 4s to 4s + 3, and a card's depth is 4 times its median slot. The bias
 * field26 is per room: a structural scan of US disc 1 for room layouts
 * (GeomState headers whose entries draw tiles at load) found about 351; it
 * is 0 in 345, 1 to 6 in five, and 4088 in one (with depth_offset 4092). Render_ClipPoint (mesh_list.c:634-649) sets it to
 * depth_offset plus a script's z; the fade parks it at 0x1FF0. It is added
 * when below 0x1000; otherwise the last value seen for that room holds.
 *
 * The bake is redone only when a hash of the room, the view, the display
 * source point, the bias, every composed entry's drawn tiles (base and
 * nearer), and the video memory under those tiles and their palettes
 * changes; background and cards share one generation. */
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "common.h"
#include "pe1/geom_state.h"

#include "diorama_bridge.h"

#define VRAM_W 1024
#define VRAM_H 512
#define BASE_INDEX 0xFF8   /* the farthest slot a tile is drawn at */
#define BASE_NEAREST 0xFF7 /* the nearest slot still counted as base */
#define MAX_PALETTES 64
/* Slots a card may span. In the same scan, over the 332 views with nearer
 * tiles, touching nearer tiles of one entry differ by 24 slots or less in
 * 79% of pairs (16: 71%, 32: 84%), and grouping at 24 gives a median of 17
 * cards a view (p90 65, p99 129, at most 186), within DIORAMA_MAX_CARDS,
 * packed into at most 546 rows of the atlas. Without a limit one group
 * spans a median 49 slots and up to 2806: a receding wall, which one flat
 * card at one depth cannot stand for. */
#define CARD_TOLERANCE 24
#define MAX_NEAR 8192 /* nearer tiles a view may have; the rest are counted */

extern const unsigned short *Psyz_GpuGetVramCopy(const unsigned char **known);
/* libgpu, as Render_LoadMeshEntry packs a tile's page and palette. */
unsigned short GetClut(int x, int y);
unsigned short GetTPage(int tp, int abr, int x, int y);

static pthread_mutex_t lock = PTHREAD_MUTEX_INITIALIZER;
static uint8_t image[DIORAMA_BACKGROUND_MAX * DIORAMA_BACKGROUND_MAX * 4];
static DioramaBackground published;
static uint64_t published_hash;
static uint8_t card_atlas[DIORAMA_CARD_ATLAS * DIORAMA_CARD_ATLAS * 4];
static DioramaCard cards[DIORAMA_MAX_CARDS];
static unsigned card_count;

/* Game thread only. */
static uint8_t animated[65536];
static const GeomState *bias_state;
static int bias;

static uint64_t Mix(uint64_t h, uint64_t w) {
    h = ((h << 5) | (h >> 59)) ^ w;
    return h * 0x100000001b3ull;
}

/* count halfwords of row y from x, wrapping at the right edge as the GPU
 * does; eight bytes at a time where the run is contiguous. */
static uint64_t HashRow(uint64_t h, const unsigned short *vram, int y, int x, int count) {
    const unsigned short *row = &vram[(y & (VRAM_H - 1)) * VRAM_W];
    x &= VRAM_W - 1;
    while (count > 0) {
        int run = VRAM_W - x < count ? VRAM_W - x : count;
        const unsigned short *p = &row[x];
        int i = 0;
        for (; i + 4 <= run; i += 4) {
            uint64_t w;
            memcpy(&w, p + i, sizeof w);
            h = Mix(h, w);
        }
        for (; i < run; ++i) {
            h = Mix(h, p[i]);
        }
        count -= run;
        x = 0;
    }
    return h;
}

static int PageMode(unsigned page) { return (page >> 7) & 3; }

/* A tile's texture record (two words, include/pe1/background.h:35-40)
 * unpacked exactly as Render_LoadMeshEntry does (mesh_entry.c:420-440). */
typedef struct Tile {
    int x, y; /* placed: scr + position, before minX/minY */
    unsigned page, clut;
    int u, v;
} Tile;

static Tile Unpack(const GeomEntry *e, u32 pos, const u32 *uv) {
    Tile t;
    const u32 w0 = uv[0], w1 = uv[1];
    t.x = (s16)e->scr_x + (int)(pos >> 22);
    t.y = (s16)e->scr_y + (int)((pos >> 12) & 1023);
    t.u = w1 & 255;  /* texture->bytes[4] */
    t.v = w0 >> 24;  /* texture->bytes[3] */
    t.clut = GetClut((w0 >> 5) & 0x3f0, w0 & 511);
    t.page = GetTPage(1, (w0 >> 22) & 3, (w0 >> 10) & 0x3c0, (w0 >> 7) & 256) & 0x1FF;
    return t;
}

/* The colour of one texel, as the PlayStation looks it up (figure_atlas.c
 * Decode); u and v wrap inside the page. */
static unsigned short Texel(const unsigned short *vram, unsigned page, unsigned clut, int u, int v) {
    const int mode = PageMode(page);
    const int px = (page & 15) * 64, py = ((page >> 4) & 1) * 256;
    const unsigned short *row = &vram[((py + (v & 255)) & (VRAM_H - 1)) * VRAM_W];
    const int cx = (clut & 63) * 16, cy = (clut >> 6) & (VRAM_H - 1);
    const unsigned short *palette = &vram[cy * VRAM_W];
    u &= 255;
    if (mode == 0) {
        const unsigned short w = row[(px + (u >> 2)) & (VRAM_W - 1)];
        return palette[(cx + ((w >> ((u & 3) * 4)) & 15)) & (VRAM_W - 1)];
    }
    if (mode == 1) {
        const unsigned short w = row[(px + (u >> 1)) & (VRAM_W - 1)];
        return palette[(cx + ((w >> ((u & 1) * 8)) & 255)) & (VRAM_W - 1)];
    }
    return row[(px + u) & (VRAM_W - 1)];
}

/* The room as read this frame; 0 when there is none to read. */
typedef struct Room {
    const GeomState *state;
    const GeomEntry *entries;
    unsigned count;
    unsigned group;
    const CameraViewport *view; /* the active view's record */
    int width, height; /* the active view's */
    int bias;          /* field26 as the cards take it */
} Room;

static int ReadRoom(Room *r) {
    const GeomState *state = g_GeomState;
    if (!state) {
        return 0;
    }
    const u8 *bytes = (const u8 *)state;
    u32 size;
    u16 views;
    memcpy(&size, bytes, sizeof size);       /* native size (room_load.c:1197) */
    memcpy(&views, bytes + 10, sizeof views); /* view count (room_load.c:1170) */
    const unsigned group = g_GeomScroll.state.position.groupSelect;
    const unsigned count = state->entry_count06;
    if (group >= views || state->entry_offset <= 0 || state->entry_offset_1C <= 0 ||
        (u64)state->entry_offset + (u64)count * sizeof(GeomEntry) > size ||
        (u64)state->entry_offset_1C + (u64)views * sizeof(CameraViewport) > size) {
        return 0;
    }
    const CameraViewport *view = (const CameraViewport *)(bytes + state->entry_offset_1C) + group;
    r->state = state;
    r->entries = (const GeomEntry *)(bytes + state->entry_offset);
    r->count = count;
    r->group = group;
    r->view = view;
    r->width = (s16)view->width;
    r->height = (s16)view->height;
    /* The fade's park value (0x1FF0) is not a depth: hold the last one. */
    if (state != bias_state) {
        bias_state = state;
        bias = 0;
    }
    if (state->field26 < 0x1000) {
        bias = state->field26;
    }
    r->bias = bias;

    /* Entries a group animation swaps (Render_StepGroupAnimations). */
    memset(animated, 0, count);
    const unsigned controls = state->entry_count;
    if (state->ctrl_offset > 0 && (u64)state->ctrl_offset + (u64)controls * sizeof(GeomCtrlEntry) <= size) {
        const GeomCtrlEntry *ctrl = (const GeomCtrlEntry *)(bytes + state->ctrl_offset);
        for (unsigned i = 0; i < controls; ++i) {
            const u32 frames = ctrl[i].head.packed >> 8;
            const s64 at = (s64)state->ctrl_offset + (s64)i * sizeof(GeomCtrlEntry) + ctrl[i].slot_offset;
            if (frames < 2 || at < 0 || (u64)at + (u64)frames * sizeof(GeomAnimationSlot) > size) {
                continue;
            }
            const GeomAnimationSlot *slots = (const GeomAnimationSlot *)(bytes + at);
            for (u32 k = 0; k < frames; ++k) {
                if (slots[k].entry < count) {
                    animated[slots[k].entry] = 1;
                }
            }
        }
    }
    return 1;
}

enum { NOT_DRAWN, COMPOSED, SKIPPED };

static int Classify(const Room *r, unsigned i) {
    const GeomEntry *e = &r->entries[i];
    if (!(e->head.b.flags & 2) || e->group != r->group || !e->prim_count) {
        return NOT_DRAWN;
    }
    /* Animated entries (doors, things the player works) are composed in
     * the state the game shows now; the hash covers their tiles and video
     * memory, so a door that opens recomposes. Left out, the floor and
     * walls showed what lies under them. Wrapping and camera-following
     * entries are still left out. */
    if (e->head.b.flags & 0xC) {
        return SKIPPED;
    }
    return COMPOSED;
}

static const u32 *Positions(const GeomEntry *e) { return (const u32 *)((const u8 *)e + e->u28.pos_ptr); }
static const u32 *Textures(const GeomEntry *e) { return (const u32 *)((const u8 *)e + e->u2C.uv_ptr); }

static unsigned TileIndex(const GeomEntry *e, u32 pos) {
    return ((e->head.packed >> 8) & 0xFFF) + (pos & 0xFFF);
}

static int IsBase(unsigned index) { return index >= BASE_NEAREST && index <= BASE_INDEX; }

/* Nearer than the base and still drawn: the holes' fill and the cards. */
static int IsNear(unsigned index) { return index >= 8 && index < BASE_NEAREST; }

/* The hash of everything the bake depends on; counts the tiles too. */
static uint64_t Signature(const Room *r, const unsigned short *vram, unsigned *tiles, unsigned *skipped) {
    uint64_t h = 0xcbf29ce484222325ull;
    h = Mix(h, (uint64_t)(uintptr_t)r->state);
    h = Mix(h, r->count | (uint64_t)r->group << 16 | (uint64_t)(u16)r->width << 32 | (uint64_t)(u16)r->height << 48);
    h = Mix(h, r->state->disp_src_x | (uint64_t)r->state->disp_src_y << 16 | (uint64_t)(unsigned)r->bias << 32);
    unsigned palettes[MAX_PALETTES];
    unsigned palette_count = 0, last_palette = ~0u;
    *tiles = *skipped = 0;
    for (unsigned i = 0; i < r->count; ++i) {
        const int kind = Classify(r, i);
        if (kind == NOT_DRAWN) {
            continue;
        }
        const GeomEntry *e = &r->entries[i];
        const u32 *pos = Positions(e);
        if (kind == SKIPPED) {
            for (unsigned t = 0; t < e->prim_count; ++t) {
                *skipped += IsBase(TileIndex(e, pos[t]));
            }
            continue;
        }
        const u32 *uv = Textures(e);
        int header = 0;
        for (unsigned t = 0; t < e->prim_count; ++t) {
            const unsigned index = TileIndex(e, pos[t]);
            const int base = IsBase(index);
            if (!base && !IsNear(index)) {
                continue;
            }
            /* Nearer tiles enter the hash as well: the cards are cut from
             * them (and the holes filled), so an occluder a script shows,
             * moves or re-depths redoes the bake, the floor included. */
            if (!header) {
                header = 1;
                h = Mix(h, i | (uint64_t)e->head.packed << 32);
                h = Mix(h, e->scr_x | (uint64_t)e->scr_y << 16 | (uint64_t)e->prim_count << 32);
            }
            *tiles += base;
            h = Mix(h, pos[t]);
            h = Mix(h, uv[t * 2] | (uint64_t)uv[t * 2 + 1] << 32);
            const Tile tile = Unpack(e, pos[t], &uv[t * 2]);
            const int mode = PageMode(tile.page);
            const int per_word = mode == 0 ? 4 : mode == 1 ? 2 : 1;
            const int px = (tile.page & 15) * 64, py = ((tile.page >> 4) & 1) * 256;
            const int first = tile.u / per_word, words = (tile.u + 15) / per_word - first + 1;
            for (int row = 0; row < 16; ++row) {
                h = HashRow(h, vram, py + ((tile.v + row) & 255), px + first, words);
            }
            if (mode < 2) {
                const unsigned key = tile.clut | (unsigned)mode << 16;
                if (key != last_palette) {
                    last_palette = key;
                    unsigned k = 0;
                    while (k < palette_count && palettes[k] != key) {
                        ++k;
                    }
                    if (k == palette_count) {
                        if (palette_count < MAX_PALETTES) {
                            palettes[palette_count++] = key;
                        } else {
                            h = HashRow(h, vram, (tile.clut >> 6), (tile.clut & 63) * 16, mode == 0 ? 16 : 256);
                        }
                    }
                }
            }
        }
    }
    for (unsigned k = 0; k < palette_count; ++k) {
        const unsigned clut = palettes[k] & 0xFFFF;
        h = HashRow(h, vram, clut >> 6, (clut & 63) * 16, (palettes[k] >> 16) == 0 ? 16 : 256);
    }
    return h;
}

/* Paints a tile into the width x height window at dst (rows stride pixels
 * apart) whose top left is placed point (ox, oy), with the given alpha
 * (never 0, which marks an unpainted pixel). */
static void PaintTile(uint8_t *dst, unsigned stride, const unsigned short *vram, const Tile *t, int ox, int oy,
                      unsigned width, unsigned height, uint8_t alpha) {
    for (int row = 0; row < 16; ++row) {
        const int y = t->y - oy + row;
        if (y < 0 || y >= (int)height) {
            continue;
        }
        uint8_t *line = &dst[(size_t)y * stride * 4];
        for (int col = 0; col < 16; ++col) {
            const int x = t->x - ox + col;
            if (x < 0 || x >= (int)width) {
                continue;
            }
            const unsigned short c = Texel(vram, t->page, t->clut, t->u + col, t->v + row);
            if (c == 0) {
                continue; /* transparent: what is under it stays */
            }
            uint8_t *p = &line[x * 4];
            const int r = c & 31, g = (c >> 5) & 31, b = (c >> 10) & 31;
            p[0] = (uint8_t)((r << 3) | (r >> 2));
            p[1] = (uint8_t)((g << 3) | (g >> 2));
            p[2] = (uint8_t)((b << 3) | (b >> 2));
            p[3] = alpha;
        }
    }
}

/* One nearer tile, for the card cut. */
typedef struct NearTile {
    unsigned short tile, slot; /* slot: the static index, field26 left out */
    short x, y;                /* placed, as Tile */
} NearTile;

static int ByCutOrder(const void *a, const void *b) { /* slot, then y, then x */
    const NearTile *p = a, *q = b;
    if (p->slot != q->slot) return p->slot < q->slot ? -1 : 1;
    if (p->y != q->y) return p->y < q->y ? -1 : 1;
    return (p->x > q->x) - (p->x < q->x);
}

static int ByIndex(const void *a, const void *b) {
    return (int)*(const unsigned short *)a - (int)*(const unsigned short *)b;
}

static const NearTile *paint_run;
static int ByPaintOrder(const void *a, const void *b) { /* farther slot, then later tile, first */
    const NearTile *p = &paint_run[*(const unsigned short *)a], *q = &paint_run[*(const unsigned short *)b];
    if (p->slot != q->slot) return p->slot > q->slot ? -1 : 1;
    return (p->tile < q->tile) - (p->tile > q->tile);
}

static int Touch(const NearTile *a, const NearTile *b) {
    return abs(a->x - b->x) <= 16 && abs(a->y - b->y) <= 16;
}

/* Under the lock, after the background: cuts the cards, in the
 * background's pixel space (placed point minus min_x, min_y, clipped to
 * width x height). Logs one line. */
static void CutCards(const Room *r, const unsigned short *vram, int min_x, int min_y, unsigned width,
                     unsigned height) {
    static NearTile run[MAX_NEAR];
    static unsigned short stack[MAX_NEAR], members[MAX_NEAR];
    static uint8_t used[MAX_NEAR];
    unsigned listed = 0, past = 0, dropped = 0;
    unsigned shelf_x = 0, shelf_y = 0, shelf_h = 0;
    unsigned slot_lo = ~0u, slot_hi = 0;
    card_count = 0;
    memset(card_atlas, 0, sizeof card_atlas);
    for (unsigned i = 0; i < r->count; ++i) {
        if (Classify(r, i) != COMPOSED) {
            continue;
        }
        const GeomEntry *e = &r->entries[i];
        const u32 *pos = Positions(e);
        const u32 *uv = Textures(e);
        /* This entry's nearer tiles; the cap holds for the whole view. */
        unsigned n = 0;
        for (unsigned t = 0; t < e->prim_count; ++t) {
            const unsigned index = TileIndex(e, pos[t]);
            if (!IsNear(index)) {
                continue;
            }
            if (listed + n >= MAX_NEAR) {
                ++past;
                continue;
            }
            const Tile tile = Unpack(e, pos[t], &uv[t * 2]);
            run[n].tile = (unsigned short)t;
            run[n].slot = (unsigned short)index;
            run[n].x = (short)tile.x;
            run[n].y = (short)tile.y;
            ++n;
        }
        listed += n;
        if (!n) {
            continue;
        }
        /* Grow each group from its nearest unused tile, taking tiles that
         * touch a member while the group's slots stay within the
         * tolerance. */
        qsort(run, n, sizeof run[0], ByCutOrder);
        memset(used, 0, n);
        for (unsigned seed = 0; seed < n; ++seed) {
            if (used[seed]) {
                continue;
            }
            used[seed] = 1;
            unsigned lo = run[seed].slot, hi = lo, depth_of_stack = 0, m = 0;
            stack[depth_of_stack++] = (unsigned short)seed;
            members[m++] = (unsigned short)seed;
            while (depth_of_stack) {
                const unsigned b = stack[--depth_of_stack];
                for (unsigned c = 0; c < n; ++c) {
                    if (used[c] || !Touch(&run[b], &run[c])) {
                        continue;
                    }
                    const unsigned s = run[c].slot;
                    if ((s > hi ? s : hi) - (s < lo ? s : lo) > CARD_TOLERANCE) {
                        continue;
                    }
                    used[c] = 1;
                    lo = s < lo ? s : lo;
                    hi = s > hi ? s : hi;
                    stack[depth_of_stack++] = (unsigned short)c;
                    members[m++] = (unsigned short)c;
                }
            }
            if (card_count >= DIORAMA_MAX_CARDS) {
                ++dropped;
                continue;
            }
            /* The rect, in background pixels, clipped to the image. */
            int x0 = run[seed].x, y0 = run[seed].y, x1 = x0 + 16, y1 = y0 + 16;
            for (unsigned k = 0; k < m; ++k) {
                const NearTile *q = &run[members[k]];
                if (q->x < x0) x0 = q->x;
                if (q->y < y0) y0 = q->y;
                if (q->x + 16 > x1) x1 = q->x + 16;
                if (q->y + 16 > y1) y1 = q->y + 16;
            }
            x0 -= min_x, x1 -= min_x, y0 -= min_y, y1 -= min_y;
            if (x0 < 0) x0 = 0;
            if (y0 < 0) y0 = 0;
            if (x1 > (int)width) x1 = (int)width;
            if (y1 > (int)height) y1 = (int)height;
            if (x1 <= x0 || y1 <= y0) {
                ++dropped;
                continue;
            }
            const unsigned w = (unsigned)(x1 - x0), h = (unsigned)(y1 - y0);
            /* Shelf packing, a clear texel between cards. */
            if (shelf_x + w > DIORAMA_CARD_ATLAS) {
                shelf_x = 0;
                shelf_y += shelf_h + 1;
                shelf_h = 0;
            }
            if (w > DIORAMA_CARD_ATLAS || shelf_y + h > DIORAMA_CARD_ATLAS) {
                ++dropped;
                continue;
            }
            const unsigned u = shelf_x, v = shelf_y;
            shelf_x += w + 1;
            shelf_h = h > shelf_h ? h : shelf_h;
            /* The median slot: members sorted by index are sorted by slot. */
            qsort(members, m, sizeof members[0], ByIndex);
            const unsigned slot = run[members[(m - 1) / 2]].slot + (unsigned)r->bias;
            /* Paint as the game draws them: the farther slot first, and in
             * one slot the last tile linked first, underneath. */
            paint_run = run;
            qsort(members, m, sizeof members[0], ByPaintOrder);
            uint8_t *dst = &card_atlas[((size_t)v * DIORAMA_CARD_ATLAS + u) * 4];
            for (unsigned k = 0; k < m; ++k) {
                const unsigned t = run[members[k]].tile;
                const Tile tile = Unpack(e, pos[t], &uv[t * 2]);
                PaintTile(dst, DIORAMA_CARD_ATLAS, vram, &tile, min_x + x0, min_y + y0, w, h, 255);
            }
            DioramaCard *card = &cards[card_count++];
            card->x = (float)x0;
            card->y = (float)y0;
            card->width = (float)w;
            card->height = (float)h;
            card->u = (float)u;
            card->v = (float)v;
            card->depth = 4.0f * (float)slot;
            card->slot = slot;
            card->entry = i;
            slot_lo = slot < slot_lo ? slot : slot_lo;
            slot_hi = slot > slot_hi ? slot : slot_hi;
        }
    }
    if (card_count) {
        diorama_note("[room] cards %u from %u nearer tiles (%u dropped, %u past the list), slots %u..%u, depth %u..%u, bias %d\n",
                card_count, listed, dropped, past, slot_lo, slot_hi, slot_lo * 4, slot_hi * 4, r->bias);
    } else {
        diorama_note("[room] cards 0 from %u nearer tiles (%u dropped, %u past the list), bias %d\n", listed, dropped,
                past, r->bias);
    }
}

/* Under the lock. */
static void Compose(const Room *r, const unsigned short *vram, unsigned tiles, unsigned skipped) {
    int min_x = 0, min_y = 0, max_x = 0, max_y = 0, any = 0;
    for (unsigned i = 0; i < r->count; ++i) {
        if (Classify(r, i) != COMPOSED) {
            continue;
        }
        const GeomEntry *e = &r->entries[i];
        const u32 *pos = Positions(e);
        for (unsigned t = 0; t < e->prim_count; ++t) {
            /* The nearer layers too: in a low view the upper walls and the
             * ceiling can be nearer tiles only, and a picture cut to the
             * base stopped the walls short. */
            const unsigned index = TileIndex(e, pos[t]);
            if (!IsBase(index) && !IsNear(index)) {
                continue;
            }
            const int x = (s16)e->scr_x + (int)(pos[t] >> 22);
            const int y = (s16)e->scr_y + (int)((pos[t] >> 12) & 1023);
            if (!any || x < min_x) min_x = x;
            if (!any || y < min_y) min_y = y;
            if (!any || x + 16 > max_x) max_x = x + 16;
            if (!any || y + 16 > max_y) max_y = y + 16;
            any = 1;
        }
    }
    DioramaBackground info = {0};
    info.generation = published.generation + 1;
    info.tiles = tiles;
    info.skipped = skipped;
    /* The view's camera, from the same record its tiles are chosen by: the
     * game copies these words into its live matrix when it selects the view
     * (Render_LoadGeomState, camera.c:694), so the picture and the camera
     * here always belong together. The live matrix as the diorama reads it
     * (paired with the last models drawn) changes a frame or more after
     * the picture does. The record's fields are unsigned; the matrix is
     * signed 4.12 and the translation signed. */
    {
        const GeomViewportGpuPrefix *v = &r->view->prefix.gpu;
        const u16 *m = &v->half02;
        for (int k = 0; k < 9; ++k) {
            info.viewRotation[k] = (float)(s16)m[k] / 4096.0f;
        }
        info.viewTranslation[0] = (float)(s32)v->word14;
        info.viewTranslation[1] = (float)(s32)v->word18;
        info.viewTranslation[2] = (float)(s32)v->word1C;
        info.viewProjection = (float)v->geom_screen;
    }
    if (any) {
        info.width = (unsigned)(max_x - min_x) < DIORAMA_BACKGROUND_MAX ? (unsigned)(max_x - min_x) : DIORAMA_BACKGROUND_MAX;
        info.height = (unsigned)(max_y - min_y) < DIORAMA_BACKGROUND_MAX ? (unsigned)(max_y - min_y) : DIORAMA_BACKGROUND_MAX;
        info.originX = (float)(r->width / 2 - (s16)r->state->disp_src_x - min_x);
        info.originY = (float)(r->height / 2 - (s16)r->state->disp_src_y - min_y);
        memset(image, 0, (size_t)info.width * info.height * 4);
        for (unsigned index = BASE_INDEX; index >= BASE_NEAREST; --index) {
            for (unsigned i = r->count; i-- > 0;) {
                if (Classify(r, i) != COMPOSED) {
                    continue;
                }
                const GeomEntry *e = &r->entries[i];
                const u32 *pos = Positions(e);
                const u32 *uv = Textures(e);
                for (unsigned t = e->prim_count; t-- > 0;) {
                    if (TileIndex(e, pos[t]) != index) {
                        continue;
                    }
                    const Tile tile = Unpack(e, pos[t], &uv[t * 2]);
                    PaintTile(image, info.width, vram, &tile, min_x, min_y, info.width, info.height, 255);
                }
            }
        }
        /* The nearer layers, farthest first, painted over the base: the
         * picture is the game's own without its models, so the floor and
         * walls carry what stands in front of them (a closed door, a
         * curtain, a wardrobe's doors) instead of what the base has behind
         * it. The scenery cards stand the same layers up besides; left out
         * here when the cards were on, a door showed only on its card, and
         * the cards miss many.
         *
         * Each nearer pixel's alpha carries its tile's slot over 16 (1 to
         * 254; 255 is the base): the depth the game sorts it at, about 64
         * alpha units of view z per step. The floor and wall bake reads it
         * to tell a room point hidden behind furniture from one the pixel
         * really shows. */
        static struct { unsigned short index, entry, tile; } near[8192];
        unsigned near_count = 0;
        for (unsigned i = 0; i < r->count; ++i) {
            if (Classify(r, i) != COMPOSED) {
                continue;
            }
            const GeomEntry *e = &r->entries[i];
            const u32 *pos = Positions(e);
            for (unsigned t = 0; t < e->prim_count && near_count < 8192; ++t) {
                const unsigned index = TileIndex(e, pos[t]);
                if (index < BASE_NEAREST && index >= 8) {
                    near[near_count].index = (unsigned short)index;
                    near[near_count].entry = (unsigned short)i;
                    near[near_count].tile = (unsigned short)t;
                    ++near_count;
                }
            }
        }
        for (unsigned a = 1; a < near_count; ++a) { /* farthest (largest index) first */
            const __typeof__(near[0]) k = near[a];
            unsigned b = a;
            while (b > 0 && near[b - 1].index < k.index) {
                near[b] = near[b - 1];
                --b;
            }
            near[b] = k;
        }
        for (unsigned n = 0; n < near_count; ++n) {
            const GeomEntry *e = &r->entries[near[n].entry];
            const unsigned t = near[n].tile;
            const Tile tile = Unpack(e, Positions(e)[t], &Textures(e)[t * 2]);
            const unsigned step = near[n].index >> 4;
            const uint8_t alpha = (uint8_t)(step < 1 ? 1 : step > 254 ? 254 : step);
            PaintTile(image, info.width, vram, &tile, min_x, min_y, info.width, info.height, alpha);
        }

        /* The live offsets give the same origin when the scroll position
         * follows the screen offset (camera.c:734 vs 748); printed beside
         * it as a check. */
        const GeomScrollCoordinates *p = &g_GeomScroll.state.position;
        diorama_note("[room] background %ux%u from %u tiles (%u skipped), group %u, view H %.0f t %.0f,%.0f,%.0f, origin %.0f,%.0f (live %d,%d)\n",
                info.width, info.height, tiles, skipped, r->group, info.viewProjection,
                info.viewTranslation[0], info.viewTranslation[1], info.viewTranslation[2],
                info.originX, info.originY,
                (s16)p->screenOffsetX - r->state->out_disp_x - min_x,
                (s16)p->screenOffsetY - r->state->out_disp_y - min_y);
        CutCards(r, vram, min_x, min_y, info.width, info.height);
    } else {
        card_count = 0;
    }
    published = info;
}

void diorama_background_update(void) {
    const unsigned short *vram = Psyz_GpuGetVramCopy(NULL);
    Room room;
    const int have = vram && ReadRoom(&room);
    unsigned tiles = 0, skipped = 0;
    const uint64_t hash = have ? Signature(&room, vram, &tiles, &skipped) : 0;
    if (hash == published_hash) {
        return;
    }
    pthread_mutex_lock(&lock);
    published_hash = hash;
    if (have) {
        Compose(&room, vram, tiles, skipped);
    } else {
        const unsigned g = published.generation + 1;
        memset(&published, 0, sizeof published);
        published.generation = g;
        card_count = 0;
    }
    pthread_mutex_unlock(&lock);
}

int diorama_background_shows(float x, float y, float z) {
    /* Game thread, as the composing is: no lock needed to read. */
    const DioramaBackground *b = &published;
    if (!b->width || !b->height || b->viewProjection <= 0.0f) {
        return 0;
    }
    const float *r = b->viewRotation, *t = b->viewTranslation;
    const float vz = r[6] * x + r[7] * y + r[8] * z + t[2];
    if (vz <= 1.0f) {
        return 0;
    }
    const float px = b->originX + (r[0] * x + r[1] * y + r[2] * z + t[0]) * b->viewProjection / vz;
    const float py = b->originY + (r[3] * x + r[4] * y + r[5] * z + t[1]) * b->viewProjection / vz;
    if (px < 0.0f || py < 0.0f || px >= (float)b->width || py >= (float)b->height) {
        return 0;
    }
    const uint8_t *c = &image[((size_t)py * b->width + (size_t)px) * 4];
    if (!c[3]) {
        return 0;
    }
    return c[0] || c[1] || c[2] ? 2 : 1;
}

int diorama_copy_background(unsigned char *rgba, DioramaBackground *info, unsigned *known_generation) {
    pthread_mutex_lock(&lock);
    *info = published;
    const int changed = published.generation != *known_generation;
    if (changed) {
        memcpy(rgba, image, (size_t)published.width * published.height * 4);
        *known_generation = published.generation;
    }
    pthread_mutex_unlock(&lock);
    return changed;
}

int diorama_copy_cards(unsigned char *atlas, DioramaCard *out, unsigned max, unsigned *count,
                       unsigned *known_generation) {
    pthread_mutex_lock(&lock);
    *count = card_count < max ? card_count : max;
    const int changed = published.generation != *known_generation;
    if (changed) {
        memcpy(atlas, card_atlas, sizeof card_atlas);
        memcpy(out, cards, (size_t)*count * sizeof cards[0]);
        *known_generation = published.generation;
    }
    pthread_mutex_unlock(&lock);
    return changed;
}
