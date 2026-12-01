/* The figures' own textures, decoded from the game's video memory into one
 * atlas the headset samples like any other texture.
 *
 * Every model triangle the renderer receives names its texture: a texel
 * (u, v) in a texture page, and for 4 and 8 bit pages a palette (CLUT).
 * PsyZ keeps a CPU copy of video memory (Psyz_GpuSetVramCopy), so each
 * page and palette pair a frame uses is decoded here into a 256x256 tile,
 * exactly as the PlayStation would look it up, and the triangle's corners
 * point into that tile. The model then wears its real textures on every
 * side, not the camera's picture of it.
 *
 * A tile is decoded again only when the video memory under it changes
 * (a hash of its page and palette words, checked once per frame). Colour
 * only primitives get a texel of their colour in the last tile. */
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>

#include "diorama_bridge.h"

#define VRAM_W 1024
#define VRAM_H 512
#define TILE 256
#define COLUMNS (DIORAMA_ATLAS_WIDTH / TILE)
#define ROWS (DIORAMA_ATLAS_HEIGHT / TILE)
#define TILES (COLUMNS * ROWS)
#define PAGE_TILES (TILES - 1) /* the last tile holds plain colours */

extern const unsigned short *Psyz_GpuGetVramCopy(const unsigned char **known);

static pthread_mutex_t lock = PTHREAD_MUTEX_INITIALIZER;
static uint8_t atlas[DIORAMA_ATLAS_WIDTH * DIORAMA_ATLAS_HEIGHT * 4];
static unsigned generation = 1;

static struct {
    unsigned key;  /* page | clut << 16, 0 when free */
    unsigned tint; /* 0, or the colour the texels are multiplied by, plus one */
    uint64_t hash;
    unsigned used, checked;
    int unreliable; /* the source was not in the CPU copy, or all clear */
    int clear;      /* decoded to nothing but clear texels */
    unsigned told;  /* log lines spent on it */
} tiles[PAGE_TILES];
static unsigned frame;

/* Colour texels: open addressing over the last tile's 65536 texels. */
static uint32_t colour_keys[TILE * TILE];
static uint8_t colour_used[TILE * TILE];
static unsigned colour_count;

static uint64_t Hash(uint64_t h, const unsigned short *words, int count) {
    for (int i = 0; i < count; ++i) {
        h = (h ^ words[i]) * 0x100000001b3ull;
    }
    return h;
}

static int PageMode(unsigned page) { return (page >> 7) & 3; }

static uint64_t SourceHash(const unsigned short *vram, unsigned page, unsigned clut) {
    const int mode = PageMode(page);
    const int px = (page & 15) * 64, py = ((page >> 4) & 1) * 256;
    const int width = mode == 0 ? 64 : mode == 1 ? 128 : 256;
    uint64_t h = 0xcbf29ce484222325ull ^ (page | ((uint64_t)clut << 16));
    for (int v = 0; v < TILE; ++v) {
        const int row = (py + v) & (VRAM_H - 1);
        const int x0 = px, x1 = px + width;
        if (x1 <= VRAM_W) {
            h = Hash(h, &vram[row * VRAM_W + x0], width);
        } else {
            h = Hash(h, &vram[row * VRAM_W + x0], VRAM_W - x0);
            h = Hash(h, &vram[row * VRAM_W], x1 - VRAM_W);
        }
    }
    if (mode < 2) {
        const int cx = (clut & 63) * 16, cy = (clut >> 6) & (VRAM_H - 1);
        const int entries = mode == 0 ? 16 : 256;
        h = Hash(h, &vram[cy * VRAM_W + cx], cx + entries <= VRAM_W ? entries : VRAM_W - cx);
    }
    return h;
}

/* `tint` is 0, or one more than a colour (r | g << 8 | b << 16) the texel
 * is multiplied by as the PlayStation does: 128 is times one. */
static void PutTexel(int tile, int u, int v, unsigned short c, unsigned tint) {
    const int tx = (tile % COLUMNS) * TILE + u, ty = (tile / COLUMNS) * TILE + v;
    uint8_t *p = &atlas[(ty * DIORAMA_ATLAS_WIDTH + tx) * 4];
    const int r = c & 31, g = (c >> 5) & 31, b = (c >> 10) & 31;
    p[0] = (uint8_t)((r << 3) | (r >> 2));
    p[1] = (uint8_t)((g << 3) | (g >> 2));
    p[2] = (uint8_t)((b << 3) | (b >> 2));
    if (tint) {
        const unsigned t = tint - 1;
        for (int k = 0; k < 3; ++k) {
            const unsigned x = p[k] * ((t >> (k * 8)) & 255) / 128;
            p[k] = (uint8_t)(x > 255 ? 255 : x);
        }
    }
    p[3] = c == 0 ? 0 : 255; /* texel 0 is transparent on the PlayStation */
}

/* Whether the page or palette the tile reads was uploaded (the CPU copy
 * keeps uploads; what the game draws into video memory is unknown). */
static int SourceKnown(const unsigned char *known, unsigned page, unsigned clut) {
    if (!known) {
        return 1;
    }
    const int mode = PageMode(page);
    const int px = (page & 15) * 64, py = ((page >> 4) & 1) * 256;
    const int width = mode == 0 ? 64 : mode == 1 ? 128 : 256;
    unsigned missing = 0, total = 0;
    for (int v = 0; v < TILE; v += 4) {
        const int row = (py + v) & (VRAM_H - 1);
        for (int x = 0; x < width; x += 4) {
            missing += !known[row * VRAM_W + ((px + x) & (VRAM_W - 1))];
            ++total;
        }
    }
    if (mode < 2) {
        const int cx = (clut & 63) * 16, cy = (clut >> 6) & (VRAM_H - 1);
        if (!known[cy * VRAM_W + cx]) {
            return 0;
        }
    }
    return missing * 2 < total;
}

static int Decode(const unsigned short *vram, int tile, unsigned page, unsigned clut, unsigned tint) {
    int opaque = 0;
    const int mode = PageMode(page);
    const int px = (page & 15) * 64, py = ((page >> 4) & 1) * 256;
    const int cx = (clut & 63) * 16, cy = (clut >> 6) & (VRAM_H - 1);
    const unsigned short *palette = &vram[cy * VRAM_W];
    for (int v = 0; v < TILE; ++v) {
        const unsigned short *row = &vram[((py + v) & (VRAM_H - 1)) * VRAM_W];
        for (int u = 0; u < TILE; ++u) {
            unsigned short c;
            if (mode == 0) {
                const unsigned short w = row[(px + (u >> 2)) & (VRAM_W - 1)];
                c = palette[(cx + ((w >> ((u & 3) * 4)) & 15)) & (VRAM_W - 1)];
            } else if (mode == 1) {
                const unsigned short w = row[(px + (u >> 1)) & (VRAM_W - 1)];
                c = palette[(cx + ((w >> ((u & 1) * 8)) & 255)) & (VRAM_W - 1)];
            } else {
                c = row[(px + u) & (VRAM_W - 1)];
            }
            PutTexel(tile, u, v, c, tint);
            opaque |= c != 0;
        }
    }
    return opaque;
}

/* The tile for a page, palette and tint, decoded and current; -1 when
 * full. */
static int TileFor(const unsigned short *vram, unsigned page, unsigned clut, unsigned tint) {
    page &= 0x1FF;
    if (PageMode(page) >= 2) {
        clut = 0;
    }
    const unsigned key = (page | (clut << 16)) + 1;
    int slot = -1, oldest = -1;
    for (int i = 0; i < PAGE_TILES; ++i) {
        if (tiles[i].key == key && tiles[i].tint == tint) {
            slot = i;
            break;
        }
        if (tiles[i].used != frame && (oldest < 0 || tiles[i].used < tiles[oldest].used)) {
            oldest = i;
        }
    }
    if (slot < 0) {
        if (oldest < 0) {
            return -1;
        }
        slot = oldest;
        tiles[slot].key = key;
        tiles[slot].tint = tint;
        /* A tile taken from another page: a full atlas trading tiles a
         * frame would blink what wears them. */
        static unsigned traded;
        if (tiles[slot].key && traded < 40) {
            ++traded;
            diorama_note("[atlas] tile %d taken for page %03x palette %04x tint %06x at frame %u\n", slot, page,
                    clut, tint, frame);
        }
        tiles[slot].hash = 0;
        tiles[slot].checked = 0;
        tiles[slot].told = 0;
    }
    tiles[slot].used = frame;
    if (tiles[slot].checked != frame) {
        tiles[slot].checked = frame;
        const uint64_t h = SourceHash(vram, page, clut);
        if (h != tiles[slot].hash) {
            const unsigned char *known = NULL;
            Psyz_GpuGetVramCopy(&known);
            /* A tile whose source changed under it: a HUD page the game
             * redraws would blink between what was read back and what the
             * copy holds, and this says when. */
            if (tiles[slot].hash && tiles[slot].told < 6) {
                ++tiles[slot].told;
                diorama_note("[atlas] page %03x palette %04x tint %06x decoded again at frame %u\n", page, clut,
                        tint, frame);
            }
            tiles[slot].hash = h;
            const int opaque = Decode(vram, slot, page, clut, tint);
            tiles[slot].clear = !opaque;
            tiles[slot].unreliable = !opaque || !SourceKnown(known, page, clut);
            ++generation;
        }
    }
    return slot;
}

/* A texel holding one plain colour (r | g << 8 | b << 16 | alpha << 24);
 * returns its index in the last tile. */
static int ColourTexel(uint32_t rgb) {
    if (colour_count >= TILE * TILE / 2) {
        memset(colour_used, 0, sizeof colour_used);
        colour_count = 0;
    }
    unsigned i = (rgb * 2654435761u) & (TILE * TILE - 1);
    while (colour_used[i] && colour_keys[i] != rgb) {
        i = (i + 1) & (TILE * TILE - 1);
    }
    if (!colour_used[i]) {
        colour_used[i] = 1;
        colour_keys[i] = rgb;
        ++colour_count;
        const int tile = TILES - 1;
        const int tx = (tile % COLUMNS) * TILE + (int)(i % TILE);
        const int ty = (tile / COLUMNS) * TILE + (int)(i / TILE);
        uint8_t *p = &atlas[(ty * DIORAMA_ATLAS_WIDTH + tx) * 4];
        p[0] = rgb & 255;
        p[1] = (rgb >> 8) & 255;
        p[2] = (rgb >> 16) & 255;
        p[3] = (uint8_t)(rgb >> 24);
        ++generation;
    }
    return (int)i;
}

int diorama_atlas_begin_frame(void) {
    pthread_mutex_lock(&lock);
    ++frame;
    return Psyz_GpuGetVramCopy(NULL) != NULL;
}

void diorama_atlas_end_frame(void) { pthread_mutex_unlock(&lock); }

unsigned diorama_atlas_generation(void) { return generation; }

/* Whether any texel in the box around a triangle's texels is clear. The
 * box over-counts a little, which only costs a solid triangle a place in
 * the cut out pass. */
static int CoversClear(int tile, const float *corners, unsigned stride) {
    float u0 = 255, u1 = 0, v0 = 255, v1 = 0;
    for (int k = 0; k < 3; ++k) {
        const float u = corners[k * stride + 3], v = corners[k * stride + 4];
        u0 = u < u0 ? u : u0;
        u1 = u > u1 ? u : u1;
        v0 = v < v0 ? v : v0;
        v1 = v > v1 ? v : v1;
    }
    const int ox = (tile % COLUMNS) * TILE, oy = (tile / COLUMNS) * TILE;
    const int x0 = u0 < 0 ? 0 : (int)u0, x1 = u1 > TILE - 1 ? TILE - 1 : (int)u1;
    const int y0 = v0 < 0 ? 0 : (int)v0, y1 = v1 > TILE - 1 ? TILE - 1 : (int)v1;
    for (int y = y0; y <= y1; ++y) {
        const uint8_t *row = &atlas[((oy + y) * DIORAMA_ATLAS_WIDTH + ox) * 4];
        for (int x = x0; x <= x1; ++x) {
            if (row[x * 4 + 3] == 0) {
                return 1;
            }
        }
    }
    return 0;
}

/* Inside begin/end. Atlas coordinates (0..1, top-left origin) for a
 * triangle's three corners. Returns its DIORAMA_FIGURE_* kind plus one, or
 * 0 when it cannot be placed. Solid triangles draw in RealityKit's opaque
 * pass, which writes depth; only the few that cover clear texels need the
 * cut out pass, which by default does not. */
int diorama_atlas_place(const float *corners, unsigned stride, float uv[6]) {
    const unsigned short *vram = Psyz_GpuGetVramCopy(NULL);
    const unsigned page = (unsigned)corners[5];
    const unsigned clut = (unsigned)corners[6];
    const float width = (float)DIORAMA_ATLAS_WIDTH, height = (float)DIORAMA_ATLAS_HEIGHT;
    if (page & 0x8000) {
        /* No texture: one colour for the triangle (the first corner's). */
        const int texel = ColourTexel((uint32_t)corners[7] | 0xFF000000u);
        const int tile = TILES - 1;
        const float x = (tile % COLUMNS) * TILE + texel % TILE + 0.5f;
        const float y = (tile / COLUMNS) * TILE + texel / TILE + 0.5f;
        for (int k = 0; k < 3; ++k) {
            uv[k * 2] = x / width;
            uv[k * 2 + 1] = y / height;
        }
        return DIORAMA_FIGURE_SOLID + 1;
    }
    if (!vram) {
        return 0;
    }
    const int tile = TileFor(vram, page, clut, 0);
    if (tile < 0) {
        return 0;
    }
    if (tiles[tile].unreliable) {
        return DIORAMA_FIGURE_PICTURE + 1;
    }
    const float ox = (float)((tile % COLUMNS) * TILE), oy = (float)((tile / COLUMNS) * TILE);
    for (int k = 0; k < 3; ++k) {
        uv[k * 2] = (ox + corners[k * stride + 3]) / width;
        uv[k * 2 + 1] = (oy + corners[k * stride + 4]) / height;
    }
    return (CoversClear(tile, corners, stride) ? DIORAMA_FIGURE_CUTOUT : DIORAMA_FIGURE_SOLID) + 1;
}

/* Sources the copy of video memory does not vouch for, wanted by the
 * screen layers. The game draws some of its HUD textures into video memory
 * with primitives, which the copy does not follow; these are read back from
 * the renderer instead, one at a time and not often (a read waits for the
 * GPU), at a point between frames (diorama_atlas_next_wanted). */
static struct {
    unsigned page, clut;
    unsigned asked, read; /* frames */
    int used;
    int u0, v0, u1, v1; /* the texels the shapes use, in the page */
} wanted[8];
static unsigned last_read;

/* Only the texels the shapes use are read back, not the page. The HUD's
 * page lies over a framebuffer but for its last rows: reading the whole
 * page made the renderer draw the frame in hand first, once a second,
 * and the capture around each read came out wrong (one with the flat
 * shapes twice, the next with none; the gauge's see-through backing
 * doubled and its light shifted). It also stored the framebuffer's
 * picture in the copy of video memory, so every tile of the page was
 * decoded and the atlas sent again, twice a read. */
static void Want(unsigned page, unsigned clut, const float *corners, unsigned stride) {
    int u0 = 255, v0 = 255, u1 = 0, v1 = 0;
    for (int k = 0; k < 3; ++k) {
        const int u = (int)corners[k * stride + 3], v = (int)corners[k * stride + 4];
        u0 = u < u0 ? u : u0;
        v0 = v < v0 ? v : v0;
        u1 = u > u1 ? u : u1;
        v1 = v > v1 ? v : v1;
    }
    u0 = u0 < 0 ? 0 : u0;
    v0 = v0 < 0 ? 0 : v0;
    u1 = u1 > 255 ? 255 : u1;
    v1 = v1 > 255 ? 255 : v1;
    int slot = 0;
    for (int i = 0; i < 8; ++i) {
        if (wanted[i].used && wanted[i].page == page && wanted[i].clut == clut) {
            wanted[i].asked = frame;
            wanted[i].u0 = u0 < wanted[i].u0 ? u0 : wanted[i].u0;
            wanted[i].v0 = v0 < wanted[i].v0 ? v0 : wanted[i].v0;
            wanted[i].u1 = u1 > wanted[i].u1 ? u1 : wanted[i].u1;
            wanted[i].v1 = v1 > wanted[i].v1 ? v1 : wanted[i].v1;
            return;
        }
        if (!wanted[i].used || (wanted[slot].used && wanted[i].asked < wanted[slot].asked)) {
            slot = i;
        }
    }
    wanted[slot].used = 1;
    wanted[slot].page = page;
    wanted[slot].clut = clut;
    wanted[slot].asked = frame;
    wanted[slot].read = 0;
    wanted[slot].u0 = u0;
    wanted[slot].v0 = v0;
    wanted[slot].u1 = u1;
    wanted[slot].v1 = v1;
}

/* Whether the copy of video memory vouches for every word of a
 * rectangle. */
static int AllKnown(const unsigned char *known, const int rect[4]) {
    for (int y = 0; y < rect[3]; ++y) {
        for (int x = 0; x < rect[2]; ++x) {
            if (!known[(rect[1] + y) * VRAM_W + rect[0] + x]) {
                return 0;
            }
        }
    }
    return 1;
}

int diorama_atlas_next_wanted(int page_rect[4], int palette_rect[4]) {
    int found = 0;
    const unsigned char *known = NULL;
    Psyz_GpuGetVramCopy(&known);
    pthread_mutex_lock(&lock);
    if (frame - last_read >= 6) {
        for (int i = 0; i < 8 && !found; ++i) {
            if (!wanted[i].used || frame - wanted[i].asked > 4 || (wanted[i].read && frame - wanted[i].read < 30)) {
                continue;
            }
            const unsigned page = wanted[i].page, clut = wanted[i].clut;
            const int mode = PageMode(page);
            /* Texels a word: 4, 2 or 1. */
            const int per = mode == 0 ? 4 : mode == 1 ? 2 : 1;
            page_rect[0] = (page & 15) * 64 + wanted[i].u0 / per;
            page_rect[1] = ((page >> 4) & 1) * 256 + wanted[i].v0;
            page_rect[2] = wanted[i].u1 / per - wanted[i].u0 / per + 1;
            if (page_rect[0] + page_rect[2] > VRAM_W) {
                page_rect[2] = VRAM_W - page_rect[0];
            }
            page_rect[3] = wanted[i].v1 - wanted[i].v0 + 1;
            palette_rect[0] = (clut & 63) * 16;
            palette_rect[1] = (clut >> 6) & (VRAM_H - 1);
            palette_rect[2] = mode == 0 ? 16 : mode == 1 ? 256 : 0;
            if (palette_rect[0] + palette_rect[2] > VRAM_W) {
                palette_rect[2] = VRAM_W - palette_rect[0];
            }
            palette_rect[3] = 1;
            wanted[i].read = frame;
            /* What the copy already vouches for needs no read: the page
             * failed the trust test as a whole, not where it is used. */
            if (known && AllKnown(known, page_rect) && (palette_rect[2] <= 0 || AllKnown(known, palette_rect))) {
                static unsigned told;
                if (told < 12) {
                    ++told;
                    diorama_note("[atlas] page %03x palette %04x: the copy of video memory vouches for the texels in use (%d,%d %dx%d), no read\n",
                            page, clut, page_rect[0], page_rect[1], page_rect[2], page_rect[3]);
                }
                continue;
            }
            {
                static unsigned told;
                if (told < 40) {
                    ++told;
                    diorama_note("[atlas] page %03x palette %04x: reading %d,%d %dx%d back from the renderer at frame %u\n",
                            page, clut, page_rect[0], page_rect[1], page_rect[2], page_rect[3], frame);
                }
            }
            last_read = frame;
            found = 1;
        }
    }
    pthread_mutex_unlock(&lock);
    return found;
}

void diorama_atlas_store(const int rect[4], const unsigned short *words) {
    const unsigned char *known_const = NULL;
    const unsigned short *vram_const = Psyz_GpuGetVramCopy(&known_const);
    if (!vram_const || !known_const || rect[2] <= 0 || rect[3] <= 0 || rect[0] < 0 || rect[1] < 0 ||
        rect[0] + rect[2] > VRAM_W || rect[1] + rect[3] > VRAM_H) {
        return;
    }
    /* The copy is PsyZ's; what was read back is what it would hold had it
     * followed the drawing. */
    unsigned short *vram = (unsigned short *)vram_const;
    unsigned char *known = (unsigned char *)known_const;
    pthread_mutex_lock(&lock);
    for (int y = 0; y < rect[3]; ++y) {
        memcpy(&vram[(rect[1] + y) * VRAM_W + rect[0]], &words[y * rect[2]], (size_t)rect[2] * sizeof(unsigned short));
        memset(&known[(rect[1] + y) * VRAM_W + rect[0]], 1, (size_t)rect[2]);
    }
    pthread_mutex_unlock(&lock);
}

/* A flat triangle of the game's screen layers (text, menus, the HUD). It
 * is drawn alone, see-through, so what the PlayStation does while drawing
 * has to be in its texels: the colour a sprite is tinted with (the target
 * marker is a grey sprite tinted red), and how much a blended plain colour
 * covers. */
int diorama_atlas_place_screen(const float *corners, unsigned stride, float uv[6]) {
    const unsigned short *vram = Psyz_GpuGetVramCopy(NULL);
    const unsigned page = (unsigned)corners[5];
    const unsigned clut = (unsigned)corners[6];
    const float width = (float)DIORAMA_ATLAS_WIDTH, height = (float)DIORAMA_ATLAS_HEIGHT;
    if (page & 0x8000) {
        unsigned rgb[3] = {0, 0, 0};
        for (int k = 0; k < 3; ++k) {
            const unsigned c = (unsigned)corners[k * stride + 7];
            rgb[0] += c & 255;
            rgb[1] += (c >> 8) & 255;
            rgb[2] += (c >> 16) & 255;
        }
        unsigned r = rgb[0] / 3, g = rgb[1] / 3, b = rgb[2] / 3, a = 255;
        if (page & 0x10000) {
            /* Blended with the picture behind: half and half, added, taken
             * away (which only darkens: black, as strong as it is bright),
             * or a quarter added. */
            const unsigned most = r > g ? (r > b ? r : b) : (g > b ? g : b);
            switch ((page >> 5) & 3) {
            case 0: a = 128; break;
            case 1: a = most; break;
            case 2: a = most; r = g = b = 0; break;
            default: a = most / 4; break;
            }
        }
        /* In steps of 8, so a fading colour does not send the atlas to
         * the headset again every frame. */
        r |= 7;
        g |= 7;
        b |= 7;
        a |= 7;
        const int texel = ColourTexel(r | (g << 8) | (b << 16) | (a << 24));
        const int tile = TILES - 1;
        const float x = (tile % COLUMNS) * TILE + texel % TILE + 0.5f;
        const float y = (tile / COLUMNS) * TILE + texel / TILE + 0.5f;
        for (int k = 0; k < 3; ++k) {
            uv[k * 2] = x / width;
            uv[k * 2 + 1] = y / height;
        }
        return 1;
    }
    if (!vram) {
        return 0;
    }
    /* Tints in steps of 16 a channel, so a fade does not use a tile a
     * frame; near 128 is no tint. */
    const unsigned c = (unsigned)corners[7];
    unsigned tint = 0;
    const unsigned r = c & 255, g = (c >> 8) & 255, b = (c >> 16) & 255;
    if (r < 120 || r > 136 || g < 120 || g > 136 || b < 120 || b > 136) {
        tint = ((r & 0xF0) | 8) | (((g & 0xF0) | 8) << 8) | (((b & 0xF0) | 8) << 16);
        tint += 1;
    }
    const int tile = TileFor(vram, page, clut, tint);
    /* A tile the copy of video memory only partly vouches for is still
     * used when it decoded to something: the HUD's pages share video
     * memory with areas the game draws into, which the copy stops
     * vouching for, and there is no picture to fall back on here. */
    if (tile >= 0 && tiles[tile].unreliable) {
        Want(page & 0x1FF, PageMode(page) >= 2 ? 0 : clut, corners, stride);
    }
    if (tile < 0 || tiles[tile].clear) {
        static unsigned told[16], told_count;
        const unsigned key = (page & 0x1FF) | (clut << 16);
        int known = 0;
        for (unsigned i = 0; i < told_count; ++i) known |= told[i] == key;
        if (!known && told_count < 16) {
            told[told_count++] = key;
            diorama_note("[overlay] no texture for page %03x palette %04x: %s\n", page & 0x1FF, clut,
                    tile < 0 ? "the atlas is full" : "nothing in the copy of video memory yet");
        }
        return 0;
    }
    if (tiles[tile].unreliable) {
        static unsigned told[16], told_count;
        const unsigned key = (page & 0x1FF) | (clut << 16);
        int known = 0;
        for (unsigned i = 0; i < told_count; ++i) known |= told[i] == key;
        if (!known && told_count < 16) {
            told[told_count++] = key;
            diorama_note("[overlay] page %03x palette %04x is not vouched for by the copy of video memory: read back from the renderer\n",
                    page & 0x1FF, clut);
        }
    }
    const float ox = (float)((tile % COLUMNS) * TILE), oy = (float)((tile / COLUMNS) * TILE);
    /* The corners' texels are drawn in a little from the shape's edges.
     * The headset smooths edges by sampling a pixel the shape only partly
     * covers at its centre, which can lie outside the shape, a part of a
     * texel past its edge: and there the page holds the next letter.
     * Specks of it showed around the text as the head moved. */
    float lo[2] = {1e9f, 1e9f}, hi[2] = {-1e9f, -1e9f};
    for (int k = 0; k < 3; ++k) {
        for (int a = 0; a < 2; ++a) {
            const float t = corners[k * stride + 3 + a];
            lo[a] = t < lo[a] ? t : lo[a];
            hi[a] = t > hi[a] ? t : hi[a];
        }
    }
    for (int k = 0; k < 3; ++k) {
        float t[2];
        for (int a = 0; a < 2; ++a) {
            const float inset = hi[a] - lo[a] >= 1.0f ? 0.35f : 0.0f;
            t[a] = corners[k * stride + 3 + a];
            if (t[a] == lo[a]) {
                t[a] += inset;
            } else if (t[a] == hi[a]) {
                t[a] -= inset;
            }
        }
        uv[k * 2] = (ox + t[0]) / width;
        uv[k * 2 + 1] = (oy + t[1]) / height;
    }
    return 1;
}

int diorama_copy_atlas(unsigned char *rgba, unsigned char *mask, unsigned *known_generation) {
    pthread_mutex_lock(&lock);
    const int changed = generation != *known_generation;
    if (changed) {
        memcpy(rgba, atlas, sizeof atlas);
        if (mask) {
            for (size_t i = 0; i < sizeof atlas; i += 4) {
                memset(&mask[i], atlas[i + 3], 4);
            }
        }
        *known_generation = generation;
    }
    pthread_mutex_unlock(&lock);
    return changed;
}
