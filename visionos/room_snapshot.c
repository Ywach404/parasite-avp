/* The room as the game holds it, copied out once per frame on the game
 * thread for the diorama: the view camera (the matrix and projection the
 * game draws with) and the walkable floor triangles from the room's
 * collision database. Read-only: nothing here changes game state.
 *
 * Units are the game's own (PS1 GTE space: +Y down). The Swift side turns
 * them into a model; see Diorama.swift. */
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "common.h"
#include <libgpu.h>
#include "pe1/collision_database.h"
#include "pe1/geom_state.h"
#include "pe1/player_entity.h"

#include "diorama_bridge.h"

static pthread_mutex_t lock = PTHREAD_MUTEX_INITIALIZER;
static DioramaCamera camera;
static float floor_xyz[DIORAMA_MAX_FLOOR_TRIANGLES * 9];
static unsigned floor_count;
/* The room's whole floor, and which of its triangles are shown (Reach). */
static float floor_whole_xyz[DIORAMA_MAX_FLOOR_TRIANGLES * 9];
static unsigned floor_whole_count;
static u8 floor_kept[DIORAMA_MAX_FLOOR_TRIANGLES];
static uint64_t floor_kept_hash;
static uint64_t kept_tables;
static unsigned floor_generation;
static uint64_t floor_signature;
/* Per corner: room x, y, z; atlas u, v; screen sx, sy; kind. */
#define FIGURE_STRIDE DIORAMA_FIGURE_STRIDE
#define CAPTURE_STRIDE 10 /* PSYZ_CAPTURE_STRIDE, patches/psyz/0004 */
static float figure_data[DIORAMA_MAX_FIGURE_TRIANGLES * 3 * FIGURE_STRIDE];
static float figure_light = 1.0f;
static unsigned figure_count;
static unsigned figure_frame;

/* What the game draws over the room, from the same capture (psyz patch
 * 0006). The flat triangles of its screen layers, per corner: x, y in
 * screen pixels (from the target point for the ones that hang from it),
 * atlas u, v, and the group. And the range dome's edges, in the room. */
#define SCREEN_STRIDE DIORAMA_SCREEN_STRIDE
static float screen_data[DIORAMA_MAX_SCREEN_TRIANGLES * 3 * SCREEN_STRIDE];
static unsigned screen_count, screen_frame;
static float screen_anchor[4]; /* room x, y, z; room units per screen pixel there */
static int screen_anchored;
#define WIRE_STRIDE DIORAMA_WIRE_STRIDE
static float wire_data[DIORAMA_MAX_WIRE_SEGMENTS * WIRE_STRIDE];
static unsigned wire_count, wire_frame;

/* patches/psyz/0004: this frame's model triangles, (sx, sy, w) per corner. */
extern const float *Psyz_TakeModelCapture(unsigned *triangles);
extern void Psyz_GetPicturePlacement(float out[4]);
extern void Psyz_SetModelCaptureHook(void (*hook)(void));

/* Screen point and view depth back to the room: undo the projection, then
 * the camera (rotation is orthonormal, so its inverse is its transpose). */
/* A captured corner back to the room, through the GTE screen offset its
 * model was projected with (in[8], in[9]). */
static void Unproject(const DioramaCamera *c, const float *in, float *out) {
    const float w = in[2];
    const float v[3] = {
        (in[0] - in[8]) * w / c->projection - c->translation[0],
        (in[1] - in[9]) * w / c->projection - c->translation[1],
        w - c->translation[2],
    };
    for (int k = 0; k < 3; ++k) {
        out[k] = c->rotation[0 * 3 + k] * v[0] + c->rotation[1 * 3 + k] * v[1] +
                 c->rotation[2 * 3 + k] * v[2];
    }
}


/* Page word marks of the capture's records that are not models. */
#define CAPTURE_EFFECT 0x20000u
#define CAPTURE_SCREEN 0x40000u  /* a flat triangle of the screen layers */
#define CAPTURE_ANCHOR 0x80000u  /* the screen point the target marker hangs from */
#define CAPTURE_WIRE 0x100000u   /* an edge of the range dome, in the room */
#define CAPTURE_NOT_MODEL (CAPTURE_SCREEN | CAPTURE_ANCHOR | CAPTURE_WIRE)

extern int diorama_atlas_place_screen(const float *corners, unsigned stride, float uv[6]);

/* The range dome's edges: each once (two faces share an edge). */
static void CopyWires(const float *tri, unsigned n) {
    unsigned kept = 0;
    for (unsigned i = 0; i < n && kept < DIORAMA_MAX_WIRE_SEGMENTS; ++i) {
        const float *r = &tri[i * 3 * CAPTURE_STRIDE];
        if (!((unsigned)r[5] & CAPTURE_WIRE)) continue;
        const float *a = r, *b = r + CAPTURE_STRIDE;
        const float floor_edge = ((unsigned)r[7] & 255) == 0 && (((unsigned)r[7] >> 16) & 255) != 0;
        int known = 0;
        for (unsigned k = 0; k < kept && !known; ++k) {
            const float *w = &wire_data[k * WIRE_STRIDE];
            known = (memcmp(w, a, 3 * sizeof(float)) == 0 && memcmp(w + 3, b, 3 * sizeof(float)) == 0) ||
                    (memcmp(w, b, 3 * sizeof(float)) == 0 && memcmp(w + 3, a, 3 * sizeof(float)) == 0);
        }
        if (known) continue;
        float *w = &wire_data[kept * WIRE_STRIDE];
        memcpy(w, a, 3 * sizeof(float));
        memcpy(w + 3, b, 3 * sizeof(float));
        w[6] = floor_edge;
        ++kept;
    }
    wire_count = kept;
    ++wire_frame;
}

/* The screen layers' triangles. With a target point this frame (the game
 * is aiming), the marker on it and everything joined to it (the pointer,
 * the leader line, the box at its end) is one group, given from that point,
 * and the point is found in the room: the depth of the nearest model corner
 * on the screen, which is the enemy the marker sits on. The rest is given
 * in screen pixels. */
/* Whether the target point CopyScreen is given is the last capture's,
 * standing in (CopyOverlays). */
static int anchor_is_held;

static unsigned CopyScreen(const DioramaCamera *c, const float *tri, unsigned n, const float *anchor) {
    static float box[DIORAMA_MAX_SCREEN_TRIANGLES][4];
    static unsigned char grouped[DIORAMA_MAX_SCREEN_TRIANGLES];
    unsigned kept = 0, dropped = 0, parked = 0, fades = 0;
    for (unsigned i = 0; i < n && kept < DIORAMA_MAX_SCREEN_TRIANGLES; ++i) {
        const float *corners = &tri[i * 3 * CAPTURE_STRIDE];
        if (!((unsigned)corners[5] & CAPTURE_SCREEN)) continue;
        /* Blended if any corner says so: PsyZ marks one corner of a
         * blended rectangle apart, and half of it came through as solid (a
         * fade between rooms as one huge white triangle). */
        const unsigned page = (unsigned)corners[5] | (((unsigned)corners[CAPTURE_STRIDE + 5] |
                                                       (unsigned)corners[2 * CAPTURE_STRIDE + 5]) & 0x10000u);
        float x0 = 1e9f, y0 = 1e9f, x1 = -1e9f, y1 = -1e9f;
        for (int k = 0; k < 3; ++k) {
            const float x = corners[k * CAPTURE_STRIDE], y = corners[k * CAPTURE_STRIDE + 1];
            x0 = x < x0 ? x : x0;
            y0 = y < y0 ? y : y0;
            x1 = x > x1 ? x : x1;
            y1 = y > y1 ? y : y1;
        }
        /* A corner at the coordinate limits (the rectangle this replaced
         * ran to -1024 and 1023 on every frame), or nothing of it near the
         * screen. The widescreen view draws past 320 across, so the sides
         * are left wide. */
        if (x0 < -512 || y0 < -512 || x1 > 832 || y1 > 752 || x1 <= -160 || y1 <= 0 || x0 >= 480 || y0 >= 240) {
            ++parked;
            continue;
        }
        /* A blended plain colour over the whole screen is a fade of the
         * picture, not something drawn on it. */
        if ((page & 0x8000) && (page & 0x10000) && x1 - x0 >= 300 && y1 - y0 >= 200) {
            ++fades;
            continue;
        }
        float flat[3 * CAPTURE_STRIDE];
        memcpy(flat, corners, sizeof flat);
        flat[5] = (float)page;
        /* A plain triangle shaded from corner to corner (a menu's
         * gradient, the inventory's scroll bar) is cut into smaller ones
         * of one colour each: the atlas gives a triangle one colour, and
         * a thin shaded bar came out as two flat halves split on the
         * slant. One step of the cut for every 16 of colour between its
         * corners. */
        unsigned cuts = 1;
        if (page & 0x8000) {
            unsigned most = 0;
            for (int k = 0; k < 3; ++k) {
                const unsigned a = (unsigned)corners[k * CAPTURE_STRIDE + 7];
                const unsigned b = (unsigned)corners[((k + 1) % 3) * CAPTURE_STRIDE + 7];
                for (int ch = 0; ch < 24; ch += 8) {
                    const int d = (int)((a >> ch) & 255) - (int)((b >> ch) & 255);
                    most = (unsigned)(d < 0 ? -d : d) > most ? (unsigned)(d < 0 ? -d : d) : most;
                }
            }
            cuts = most < 16 ? 1 : most / 16 + 1;
            cuts = cuts > 6 ? 6 : cuts;
            while (cuts > 1 && kept + cuts * cuts > DIORAMA_MAX_SCREEN_TRIANGLES) --cuts;
        }
        int placed = 0;
        for (unsigned i2 = 0; i2 < cuts; ++i2) {
            for (unsigned j2 = 0; j2 < 2 * (cuts - i2) - 1; ++j2) {
                /* Row i2 of the cut: upright pieces at even j2, the
                 * inverted ones between them at odd. In steps of the
                 * edges from corner 0 to corners 1 and 2. */
                const unsigned j = j2 / 2;
                unsigned at[3][2];
                if (j2 % 2 == 0) {
                    at[0][0] = i2, at[0][1] = j;
                    at[1][0] = i2 + 1, at[1][1] = j;
                    at[2][0] = i2, at[2][1] = j + 1;
                } else {
                    at[0][0] = i2 + 1, at[0][1] = j;
                    at[1][0] = i2 + 1, at[1][1] = j + 1;
                    at[2][0] = i2, at[2][1] = j + 1;
                }
                float piece[3 * CAPTURE_STRIDE];
                memcpy(piece, flat, sizeof piece);
                if (cuts > 1) {
                    for (int k = 0; k < 3; ++k) {
                        const float b = (float)at[k][0] / (float)cuts, c = (float)at[k][1] / (float)cuts;
                        const float a = 1.0f - b - c;
                        float *out = &piece[k * CAPTURE_STRIDE];
                        out[0] = a * flat[0] + b * flat[CAPTURE_STRIDE] + c * flat[2 * CAPTURE_STRIDE];
                        out[1] = a * flat[1] + b * flat[CAPTURE_STRIDE + 1] + c * flat[2 * CAPTURE_STRIDE + 1];
                        unsigned rgb = 0;
                        for (int ch = 0; ch < 24; ch += 8) {
                            const float v = a * (float)(((unsigned)flat[7] >> ch) & 255) +
                                            b * (float)(((unsigned)flat[CAPTURE_STRIDE + 7] >> ch) & 255) +
                                            c * (float)(((unsigned)flat[2 * CAPTURE_STRIDE + 7] >> ch) & 255);
                            rgb |= ((unsigned)(v + 0.5f) & 255) << ch;
                        }
                        out[7] = (float)rgb;
                    }
                }
                float uv[6];
                if (kept >= DIORAMA_MAX_SCREEN_TRIANGLES || !diorama_atlas_place_screen(piece, CAPTURE_STRIDE, uv)) {
                    continue;
                }
                placed = 1;
                /* The whole triangle's box, for every piece of it: they
                 * hang from the target together or not at all. */
                box[kept][0] = x0;
                box[kept][1] = y0;
                box[kept][2] = x1;
                box[kept][3] = y1;
                grouped[kept] = 0;
                for (int k = 0; k < 3; ++k) {
                    float *out = &screen_data[(kept * 3 + k) * SCREEN_STRIDE];
                    out[0] = piece[k * CAPTURE_STRIDE];
                    out[1] = piece[k * CAPTURE_STRIDE + 1];
                    out[2] = uv[k * 2];
                    out[3] = uv[k * 2 + 1];
                    out[4] = 0;
                }
                ++kept;
            }
        }
        if (!placed) {
            ++dropped;
        }
    }
    /* A capture with models and no flat shapes at all, between two that
     * have them, keeps the last one's: only a short run of them clears
     * the overlays (else the card blinks). */
    static unsigned bare_run;
    static unsigned was_kept, was_hung, was_total;
    static int was_anchor, was_placed;
    static unsigned transitions;
    if (!kept && screen_count && ++bare_run < 4) {
        if (transitions < 400) {
            ++transitions;
            diorama_note("[overlay] capture %u: no flat shapes among %u triangles, the last %u held (%u of 3)\n",
                    screen_frame, n, screen_count, bare_run);
        }
        return screen_count;
    }
    if (kept) {
        bare_run = 0;
    }
    screen_anchored = 0;
    unsigned hung = 0;
    if (anchor && c && kept) {
        /* The depth there: the middle one of the model corners close
         * around the point (the nearest alone is the enemy's near side
         * one frame and its far side the next, and the card jumped), or
         * failing that the nearest corner a little further out. */
        static float near_depth[512];
        unsigned near_count = 0;
        const float *nearest = NULL;
        float best = 40.0f * 40.0f;
        for (unsigned i = 0; i < n; ++i) {
            const float *corners = &tri[i * 3 * CAPTURE_STRIDE];
            if ((unsigned)corners[5] & (CAPTURE_NOT_MODEL | CAPTURE_EFFECT)) continue;
            for (int k = 0; k < 3; ++k) {
                const float *v = &corners[k * CAPTURE_STRIDE];
                const float dx = v[0] - anchor[0], dy = v[1] - anchor[1];
                const float d = dx * dx + dy * dy;
                if (d < best) {
                    best = d;
                    nearest = v;
                }
                if (d < 14.0f * 14.0f && near_count < 512) {
                    near_depth[near_count++] = v[2];
                }
            }
        }
        /* A capture can hold the marker's shapes without the model it
         * points at (the two are captured at different moments of a
         * frame): the last place found stands for a few captures, or the
         * box left the card for the sheet and came back. */
        static unsigned placed_age = 99;
        int placed = nearest != NULL;
        if (placed) {
            placed_age = 0;
        } else if (placed_age < 4) {
            ++placed_age;
            placed = 2;
        }
        if (placed == 1) {
            float depth = nearest[2];
            if (near_count >= 3) {
                for (unsigned i = 1; i < near_count; ++i) {
                    const float v = near_depth[i];
                    unsigned j = i;
                    for (; j > 0 && near_depth[j - 1] > v; --j) near_depth[j] = near_depth[j - 1];
                    near_depth[j] = v;
                }
                depth = near_depth[near_count / 2];
            }
            /* The marker's own point at that depth. */
            float at[CAPTURE_STRIDE];
            memcpy(at, nearest, sizeof at);
            at[0] = anchor[0];
            at[1] = anchor[1];
            at[2] = depth;
            Unproject(c, at, screen_anchor);
            screen_anchor[3] = depth / c->projection;
        }
        if (placed) {
            screen_anchored = 1;
            /* Grow the group from the triangles on the point, through the
             * ones that touch it, among those near enough to be its box. */
            int grew = 1;
            for (unsigned i = 0; i < kept; ++i) {
                /* 12: the leader line starts 8 from the point, and must
                 * join even when the marker's sprite has no texture. */
                grouped[i] = box[i][0] - 12 <= anchor[0] && box[i][2] + 12 >= anchor[0] &&
                             box[i][1] - 12 <= anchor[1] && box[i][3] + 12 >= anchor[1] &&
                             box[i][2] - box[i][0] < 200;
            }
            while (grew) {
                grew = 0;
                for (unsigned i = 0; i < kept; ++i) {
                    if (grouped[i] || box[i][2] - box[i][0] >= 200 || box[i][0] < anchor[0] - 170 ||
                        box[i][2] > anchor[0] + 170 || box[i][1] < anchor[1] - 100 || box[i][3] > anchor[1] + 100) {
                        continue;
                    }
                    for (unsigned j = 0; j < kept; ++j) {
                        if (grouped[j] && box[i][0] <= box[j][2] + 2 && box[i][2] >= box[j][0] - 2 &&
                            box[i][1] <= box[j][3] + 2 && box[i][3] >= box[j][1] - 2) {
                            grouped[i] = 1;
                            grew = 1;
                            break;
                        }
                    }
                }
            }
            for (unsigned i = 0; i < kept; ++i) {
                if (!grouped[i]) continue;
                ++hung;
                for (int k = 0; k < 3; ++k) {
                    float *out = &screen_data[(i * 3 + k) * SCREEN_STRIDE];
                    out[0] -= anchor[0];
                    out[1] -= anchor[1];
                    out[4] = 1;
                }
            }
        }
    }
    screen_count = kept;
    ++screen_frame;
    /* Often at first (a battle may not last 300 captures), then now and
     * then: enough to read a wrong place or scale off one run. */
    /* Every change of state, with the capture's number: a blink in the
     * data reads as alternating lines here, a blink in the drawing as
     * none. */
    {
        const int now_anchor = !anchor ? 0 : anchor_is_held ? 2 : 1;
        const unsigned jump = hung > was_hung ? hung - was_hung : was_hung - hung;
        if (((kept != 0) != (was_kept != 0) || (hung != 0) != (was_hung != 0) || now_anchor != was_anchor ||
             screen_anchored != was_placed || jump >= 6) && transitions < 400) {
            ++transitions;
            diorama_note("[overlay] capture %u: %u flat, %u on the target, target point %s, %s; of %u triangles, atlas %u (was %u flat, %u on the target, of %u)\n",
                    screen_frame, kept, hung, now_anchor == 1 ? "sent" : now_anchor ? "held from an earlier capture" : "not sent",
                    screen_anchored ? "placed" : "not placed", n, diorama_atlas_generation(), was_kept, was_hung, was_total);
        }
        was_kept = kept;
        was_hung = hung;
        was_total = n;
        was_anchor = now_anchor;
        was_placed = screen_anchored;
    }
    /* Also whenever the count moves well away from the last one written
     * (a window opening or closing over the gauge), on its own budget. */
    static unsigned said, said_moves, last_said = ~0u;
    const unsigned moved = last_said == ~0u ? 0 : kept > last_said ? kept - last_said : last_said - kept;
    const int move = moved >= 16 && said_moves < 200;
    if ((kept || wire_count || anchor || move) && (said < 40 || screen_frame % 300 == 1 || move)) {
        if (move) {
            ++said_moves;
        } else {
            ++said;
        }
        last_said = kept;
        float lo[2] = {1e9f, 1e9f}, hi[2] = {-1e9f, -1e9f};
        for (unsigned i = 0; i < kept; ++i) {
            lo[0] = box[i][0] < lo[0] ? box[i][0] : lo[0];
            lo[1] = box[i][1] < lo[1] ? box[i][1] : lo[1];
            hi[0] = box[i][2] > hi[0] ? box[i][2] : hi[0];
            hi[1] = box[i][3] > hi[1] ? box[i][3] : hi[1];
        }
        diorama_note("[overlay] capture %u: %u flat triangles over %.0f,%.0f..%.0f,%.0f (%u on the target, %u without a texture, %u off the screen, %u fades)\n",
                screen_frame, kept, lo[0], lo[1], hi[0], hi[1], hung, dropped, parked, fades);
        if (anchor) {
            diorama_note("[overlay] target at screen %.0f,%.0f: %s, room %.0f,%.0f,%.0f, %.3f room units a pixel\n",
                    anchor[0], anchor[1], screen_anchored ? "placed" : "no model corner within 40 pixels",
                    screen_anchor[0], screen_anchor[1], screen_anchor[2], screen_anchor[3]);
        }
        if (wire_count) {
            float wl[3] = {1e9f, 1e9f, 1e9f}, wh[3] = {-1e9f, -1e9f, -1e9f};
            for (unsigned i = 0; i < wire_count * 2; ++i) {
                const float *q = &wire_data[(i / 2) * WIRE_STRIDE + (i % 2) * 3];
                for (int k = 0; k < 3; ++k) {
                    wl[k] = q[k] < wl[k] ? q[k] : wl[k];
                    wh[k] = q[k] > wh[k] ? q[k] : wh[k];
                }
            }
            /* To set beside the floor's bounds in the [room] floor line. */
            diorama_note("[overlay] dome %u edges, x %.0f..%.0f y %.0f..%.0f z %.0f..%.0f\n",
                    wire_count, wl[0], wh[0], wl[1], wh[1], wl[2], wh[2]);
        }
    }
    return kept;
}

static void CopyOverlays(const DioramaCamera *c, const float *tri, unsigned n, const float *anchor) {
    static unsigned nothing_run;
    /* The target's point is sent as the frame is built and its shapes as
     * the frame is drawn: a capture cut between the two has the shapes
     * alone. The last point stands for a few captures. */
    static float held_anchor[CAPTURE_STRIDE];
    static unsigned anchor_age = 99;
    anchor_is_held = 0;
    if (anchor) {
        memcpy(held_anchor, anchor, sizeof held_anchor);
        anchor_age = 0;
    } else if (n && anchor_age < 4) {
        ++anchor_age;
        anchor = held_anchor;
        anchor_is_held = 1;
    }
    if (n) {
        nothing_run = 0;
        CopyWires(tri, n);
        CopyScreen(c, tri, n, anchor);
    } else if (++nothing_run >= 8 && (screen_count || wire_count)) {
        screen_count = 0;
        screen_anchored = 0;
        wire_count = 0;
        ++screen_frame;
        ++wire_frame;
    }
}

static void CopyFigures(const DioramaCamera *c, const float *tri, unsigned n) {
    unsigned models = 0, flats = 0, wires = 0;
    const float *anchor = NULL;
    for (unsigned i = 0; i < n; ++i) {
        const unsigned page = (unsigned)tri[i * 3 * CAPTURE_STRIDE + 5];
        if (page & CAPTURE_WIRE) {
            ++wires;
        } else if (page & CAPTURE_ANCHOR) {
            anchor = &tri[i * 3 * CAPTURE_STRIDE];
        } else if (page & CAPTURE_SCREEN) {
            ++flats;
        } else {
            ++models;
        }
    }
    /* The game draws at 30 fps and the frame is shown twice: the repeat
     * draws nothing, so an empty capture keeps what the last one held
     * (else it flickers). Only a run of empty captures clears it. */
    const int vram = diorama_atlas_begin_frame();
    (void)flats;
    (void)wires;
    /* The same for the figures, which a menu, a movie or a room with
     * nobody in it also leaves out. */
    static unsigned empty_run;
    if (!c || (models == 0 && ++empty_run < 8)) {
        CopyOverlays(c, tri, n, anchor);
        diorama_atlas_end_frame();
        return;
    }
    if (models) {
        empty_run = 0;
    }
    unsigned kept = 0, dropped_shadow = 0, dropped_atlas = 0, from_picture = 0, cutout = 0, effects = 0;
    float light = 0;
    unsigned lit = 0;
    if (vram || models == 0) {
        for (unsigned i = 0; i < n && kept < DIORAMA_MAX_FIGURE_TRIANGLES; ++i) {
            const float *corners = &tri[i * 3 * CAPTURE_STRIDE];
            /* Subtractive primitives (blob shadows) stay in the picture on
             * the floor; they are not solid. Other blended ones are kept
             * as solid, the closest an opaque model gets. */
            const unsigned page = (unsigned)corners[5];
            if (page & CAPTURE_NOT_MODEL) {
                continue;
            }
            if ((page & 0x10000u) && ((page >> 5) & 3) == 2) {
                ++dropped_shadow;
                continue;
            }
            float uv[6];
            const int placed = diorama_atlas_place(corners, CAPTURE_STRIDE, uv);
            if (!placed) {
                ++dropped_atlas;
                continue;
            }
            int kind = placed - 1;
            /* An effect (psyz patch 0005: drawn through the effect
             * projection, 0x20000). Its texture must be known: the picture
             * under a glow is the room, not the glow. */
            if (page & 0x20000u) {
                if (kind == DIORAMA_FIGURE_PICTURE) {
                    ++dropped_atlas;
                    continue;
                }
                kind = DIORAMA_FIGURE_EFFECT;
                ++effects;
            }
            if (kind == DIORAMA_FIGURE_PICTURE) {
                ++from_picture;
            } else if (kind == DIORAMA_FIGURE_CUTOUT) {
                ++cutout;
            }
            for (int k = 0; k < 3; ++k) {
                const float *in = &corners[k * CAPTURE_STRIDE];
                float *out = &figure_data[(kept * 3 + k) * FIGURE_STRIDE];
                Unproject(c, in, out);
                out[3] = uv[k * 2];
                out[4] = uv[k * 2 + 1];
                out[5] = in[0];
                out[6] = in[1];
                out[7] = (float)kind;
                if (!((unsigned)in[5] & 0x8000u)) {
                    /* Textured: the colour is the light on it, 128 = 1.0. */
                    const unsigned rgb = (unsigned)in[7];
                    light += ((rgb & 255) + ((rgb >> 8) & 255) + ((rgb >> 16) & 255)) / (3.0f * 128.0f);
                    ++lit;
                }
            }
            ++kept;
        }
    }
    /* After the figures: when the atlas is full, they keep their tiles. */
    CopyOverlays(c, tri, n, anchor);
    diorama_atlas_end_frame();
    figure_count = kept;
    figure_light = lit ? light / (float)lit : 1.0f;
    ++figure_frame;
    if (kept && figure_frame % 300 == 1) {
        diorama_note("[room] figures %u of %u triangles (%u cut out, %u coloured from the picture, %u effect, %u shadow, %u past the atlas), light %.2f\n",
                kept, models, cutout, from_picture, effects, dropped_shadow, dropped_atlas, figure_light);
    }
}

static int CopyCamera(DioramaCamera *out) {
    const GteMatrix *m = g_GeomScroll.words.viewMatrix;
    const s32 *h = g_GeomScroll.words.projectionDistance;
    if (!m || !h || *h <= 0) {
        return 0;
    }
    for (int r = 0; r < 3; ++r) {
        for (int c = 0; c < 3; ++c) {
            out->rotation[r * 3 + c] = m->m[r][c] / 4096.0f;
        }
        out->translation[r] = (float)m->t[r];
    }
    out->projection = (float)*h;
    const GeomScrollCoordinates *p = &g_GeomScroll.state.position;
    /* Models draw with the scrolled offset; before a room sets one it is
     * the centre of the 320x224 picture. */
    out->offsetX = p->screenOffsetX ? p->screenOffsetX : 160.0f;
    out->offsetY = p->screenOffsetY ? p->screenOffsetY : 112.0f;
    float map[4];
    Psyz_GetPicturePlacement(map);
    if (!(map[1] > 0 && map[3] > 0)) {
        return 0;
    }
    out->mapX = map[0];
    out->scaleX = map[1];
    out->mapY = map[2];
    out->scaleY = map[3];
    return 1;
}

static unsigned CopyFloor(const CollisionDatabase *db, float *xyz, const u8 *kept) {
    const int sloped = db->planes.pointer != NULL;
    unsigned n = 0;
    for (unsigned i = 0; i < db->triangleCount && i < DIORAMA_MAX_FLOOR_TRIANGLES; ++i) {
        const u16 *idx;
        if (kept && !kept[i]) {
            continue;
        }
        float y = 0.0f;
        if (sloped) {
            idx = db->triangles.xyz[i].layout.links.vertices;
        } else {
            const CollisionTriangleXZ *t = &db->triangles.xz[i];
            idx = t->layout.links.vertices;
            const CollisionFlatRegion *region = db->regions[t->header.region].flat;
            y = region ? region->height : 0.0f;
        }
        for (int v = 0; v < 3; ++v) {
            float *out = &xyz[(n * 3 + v) * 3];
            if (sloped) {
                const CollisionVertexXYZ *p = &db->vertices.xyz[idx[v]];
                out[0] = (s16)p->x; out[1] = (s16)p->y; out[2] = (s16)p->z;
            } else {
                const CollisionVertexXZ *p = &db->vertices.xz[idx[v]];
                out[0] = (s16)p->x; out[1] = y; out[2] = (s16)p->z;
            }
        }
        ++n;
    }
    return n;
}

static uint64_t Hash(uint64_t h, const void *data, size_t size) {
    const u8 *bytes = data;
    for (size_t i = 0; i < size; ++i) {
        h = (h ^ bytes[i]) * 0x100000001b3ull;
    }
    return h;
}

static uint64_t FloorSignature(const CollisionDatabase *db) {
    if (!db || !db->triangleCount || !db->triangles.pointer || !db->vertices.pointer) {
        return 0;
    }
    const int sloped = db->planes.pointer != NULL;
    const size_t triangle_size = sloped ? sizeof(CollisionTriangleXYZ) : 22;
    uint64_t h = Hash(0xcbf29ce484222325ull, &db->triangleCount, sizeof db->triangleCount);
    h = Hash(h, db->triangles.pointer, db->triangleCount * triangle_size);
    /* The vertex count is not stored; the first 256 bytes tell rooms apart. */
    return Hash(h, db->vertices.pointer, 256);
}

static const CollisionTriangleLinks *Links(const CollisionDatabase *db, unsigned i) {
    return db->planes.pointer ? &db->triangles.xyz[i].layout.links : &db->triangles.xz[i].layout.links;
}

/* Bit 0x80 of a triangle's kind: nobody may step onto it from a
 * neighbour (Geo_ClipToFloorBoundary, src/main/field/actor_collision.c). */
static int Closed(const CollisionDatabase *db, unsigned i) {
    return (db->planes.pointer ? db->triangles.xyz[i].kind : db->triangles.xz[i].kind) & 0x80;
}

static void Corner(const CollisionDatabase *db, unsigned index, long *x, long *z) {
    if (db->planes.pointer) {
        *x = (s16)db->vertices.xyz[index].x;
        *z = (s16)db->vertices.xyz[index].z;
    } else {
        *x = (s16)db->vertices.xz[index].x;
        *z = (s16)db->vertices.xz[index].z;
    }
}

/* The triangle the player stands on, by position (the integer halves of
 * the 16.16 coordinates, as Entity_FindFloor takes them), or -1. A
 * position is checked against this room's own triangles, so one left over
 * from the room before fails here far more often than it misleads. */
static int PlayerTriangle(const CollisionDatabase *db, unsigned n) {
    const FieldActor *player = g_PlayerEntity;
    if (!player) {
        return -1;
    }
    const long px = (s16)((u32)player->pos_x >> 16);
    const long pz = (s16)((u32)player->pos_z >> 16);
    for (unsigned i = 0; i < n; ++i) {
        const u16 *v = Links(db, i)->vertices;
        long x[3], z[3], side[3];
        for (int k = 0; k < 3; ++k) {
            Corner(db, v[k], &x[k], &z[k]);
        }
        for (int k = 0; k < 3; ++k) {
            const int m = (k + 1) % 3;
            side[k] = (x[m] - x[k]) * (pz - z[k]) - (z[m] - z[k]) * (px - x[k]);
        }
        const int in = (side[0] >= 0 && side[1] >= 0 && side[2] >= 0) ||
                       (side[0] <= 0 && side[1] <= 0 && side[2] <= 0);
        if (in && (side[0] || side[1] || side[2])) {
            return (int)i;
        }
    }
    return -1;
}

/* How much of a set of floor triangles the composed picture shows as
 * opaque black, among the samples that land inside the picture (by
 * area); `inside` is the share that did. */
static float BlackShare(const float *whole, const u8 *set, unsigned n, float *inside) {
    enum { GRID = 6 };
    double black = 0.0, colour = 0.0, off = 0.0;
    for (unsigned i = 0; i < n; ++i) {
        if (!set[i]) {
            continue;
        }
        const float *a = &whole[i * 9], *b = a + 3, *c = a + 6;
        double area = ((double)(b[0] - a[0]) * (c[2] - a[2]) - (double)(b[2] - a[2]) * (c[0] - a[0])) * 0.5;
        area = area < 0.0 ? -area : area;
        const double each = area / (GRID * (GRID + 1) / 2);
        for (int u = 0; u < GRID; ++u) {
            for (int v = 0; v < GRID - u; ++v) {
                const float wu = (u + 1.0f / 3.0f) / GRID, wv = (v + 1.0f / 3.0f) / GRID;
                const float ww = 1.0f - wu - wv;
                const int shows = diorama_background_shows(wu * a[0] + wv * b[0] + ww * c[0],
                                                           wu * a[1] + wv * b[1] + ww * c[1],
                                                           wu * a[2] + wv * b[2] + ww * c[2]);
                *(shows == 2 ? &colour : shows == 1 ? &black : &off) += each;
            }
        }
    }
    const double seen = black + colour, all = seen + off;
    *inside = all > 0.0 ? (float)(seen / all) : 0.0f;
    return seen > 0.0 ? (float)(black / seen) : 0.0f;
}

/* The floor that is shown: floor_kept, and its hash.
 *
 * A room's script closes a passage by setting bit 0x80 of a triangle in
 * it (Script_SetObjEntryFlag80, src/main/script/system_opcodes.c) and
 * the event that opens the passage clears the bit. The prop room's wall
 * is one: until it is broken the hidden room behind it is floor the
 * player cannot reach, the picture is black there, and walls laid along
 * the whole floor showed the passage as a gash.
 *
 * The bit alone does not say "hidden". About 130 room scripts set it,
 * and most of those close off floor that is in plain view: behind a
 * counter, inside a cell, past a gate, through a door that opens on
 * every use. So floor goes only when two things agree:
 *   - the game: links join it to the player's floor only through a
 *     closed triangle (it, and the closed triangles leading to it);
 *   - the picture: it shows that floor as black, and shows the floor the
 *     player stands on. The black share of the closed-off floor must
 *     exceed the reachable floor's by 0.2, with at least half of each
 *     inside the picture and the reachable floor under 0.15 black (a
 *     fade, a dark room, or the last room's picture fail that, and
 *     nothing is decided on them).
 * Measured on the prop room's own pictures: closed-off floor 0.39 black
 * against 0.03 before the wall opens, 0.11 against 0.03 after (with the
 * bit pretended set). One room; the thresholds sit between its numbers.
 * A hidden room wholly behind a wall would show no black and stay.
 *
 * One verdict per state of the tables, so the floor is not new at every
 * view: hidden may become shown (another view shows it), never the
 * reverse. Triangles no link joins to the player's (a platform a script
 * moves the player to) always stay, and so does a closed triangle with
 * nothing behind it (something standing on the floor).
 *
 * Without a player on this floor nothing is worked out: the last answer
 * for these tables stands, and for new tables everything is shown. */
static uint64_t Reach(const CollisionDatabase *db, uint64_t tables) {
    static u8 reached[DIORAMA_MAX_FLOOR_TRIANGLES], linked[DIORAMA_MAX_FLOOR_TRIANGLES];
    static u8 gate[DIORAMA_MAX_FLOOR_TRIANGLES], cut[DIORAMA_MAX_FLOOR_TRIANGLES];
    static u16 stack[DIORAMA_MAX_FLOOR_TRIANGLES];
    static float whole[DIORAMA_MAX_FLOOR_TRIANGLES * 9];
    static int verdict; /* 0 none yet, 1 hidden, 2 shown */
    static int shown_run;
    static uint64_t noted_tables;
    const unsigned n = db->triangleCount < DIORAMA_MAX_FLOOR_TRIANGLES ? db->triangleCount
                                                                      : DIORAMA_MAX_FLOOR_TRIANGLES;
    if (kept_tables != tables) {
        kept_tables = tables;
        verdict = 0;
        shown_run = 0;
        memset(floor_kept, 1, n);
    }
    const int start = verdict == 2 ? -1 : PlayerTriangle(db, n);
    if (start >= 0) {
        unsigned top = 0, cut_count = 0;
        memset(reached, 0, n);
        memset(linked, 0, n);
        memset(gate, 0, n);
        reached[start] = 1;
        stack[top++] = (u16)start;
        while (top) {
            const u16 *next = Links(db, stack[--top])->neighbours;
            for (int e = 0; e < 3; ++e) {
                const unsigned j = next[e]; /* 0xFFFF: no neighbour */
                if (j < n && !reached[j] && !Closed(db, j)) {
                    reached[j] = 1;
                    stack[top++] = (u16)j;
                }
            }
        }
        linked[start] = 1;
        stack[top++] = (u16)start;
        while (top) {
            const u16 *next = Links(db, stack[--top])->neighbours;
            for (int e = 0; e < 3; ++e) {
                const unsigned j = next[e];
                if (j < n && !linked[j]) {
                    linked[j] = 1;
                    stack[top++] = (u16)j;
                }
            }
        }
        /* Closed triangles that touch open floor the player cannot
         * reach, and the closed ones joined to those. */
        for (unsigned i = 0; i < n; ++i) {
            if (!linked[i] || reached[i] || !Closed(db, i)) {
                continue;
            }
            const u16 *next = Links(db, i)->neighbours;
            for (int e = 0; e < 3 && !gate[i]; ++e) {
                const unsigned j = next[e];
                if (j < n && !reached[j] && !Closed(db, j)) {
                    gate[i] = 1;
                    stack[top++] = (u16)i;
                }
            }
        }
        while (top) {
            const u16 *next = Links(db, stack[--top])->neighbours;
            for (int e = 0; e < 3; ++e) {
                const unsigned j = next[e];
                if (j < n && !gate[j] && !reached[j] && Closed(db, j)) {
                    gate[j] = 1;
                    stack[top++] = (u16)j;
                }
            }
        }
        for (unsigned i = 0; i < n; ++i) {
            cut[i] = linked[i] && !reached[i] && (!Closed(db, i) || gate[i]);
            cut_count += cut[i];
        }
        if (!cut_count) {
            /* Nothing closed off (most rooms): nothing to decide, and
             * nothing to look at again until the tables change. */
            verdict = 2;
            memset(floor_kept, 1, n);
        } else if (CopyFloor(db, whole, NULL) == n) {
            float cut_inside, reach_inside;
            const float cut_black = BlackShare(whole, cut, n, &cut_inside);
            const float reach_black = BlackShare(whole, reached, n, &reach_inside);
            const int lit = cut_inside >= 0.5f && reach_inside >= 0.5f && reach_black <= 0.15f;
            const int now = !lit ? 0 : cut_black >= reach_black + 0.2f ? 1 : 2;
            if (noted_tables != tables && now) {
                noted_tables = tables;
                diorama_note(
                        "[floor] %u of %u triangles closed off from the player's (triangle %d): the picture is "
                        "black on %.2f of them and %.2f of the reachable floor (%.2f and %.2f inside it)\n",
                        cut_count, n, start, cut_black, reach_black, cut_inside, reach_inside);
            }
            /* Hidden at once; shown only after a second of pictures that
             * all say so (the room's first frame can still hold the last
             * room's picture, and shown is final). */
            shown_run = now == 2 ? shown_run + 1 : 0;
            const int next = now == 1 ? 1 : shown_run >= 30 ? 2 : verdict;
            if (next != verdict) {
                verdict = next;
                diorama_note("[floor] closed-off floor %s\n", next == 1 ? "hidden" : "shown");
            }
            for (unsigned i = 0; i < n; ++i) {
                floor_kept[i] = verdict != 1 || !cut[i];
            }
        }
    }
    return Hash(0xcbf29ce484222325ull, floor_kept, n);
}

/* The camera as the frame's models were projected with it, taken from
 * the capture hook (game thread only). The game submits a frame's drawing
 * and then runs the next frame's logic before the blank presents it, so in
 * a scrolling room the camera read at the present is already a step on:
 * unprojecting with it moves everything that stands still by that step,
 * only while the room scrolls. */
static DioramaCamera capture_camera;
static int capture_camera_ok;
static DioramaCamera paired_camera;
static unsigned paired_age = ~0u;

/* A HUD texture the game drew into video memory, read back for the atlas
 * (figure_atlas.c). Here, as a frame starts, the game could read video
 * memory itself; inside the frame sink the renderer is mid-present. */
static void ReadBackWanted(void) {
    static u16 words[256 * 256];
    int page[4], palette[4];
    if (!diorama_atlas_next_wanted(page, palette)) {
        return;
    }
    RECT rect = {(short)page[0], (short)page[1], (short)page[2], (short)page[3]};
    StoreImage(&rect, (u_long *)words);
    DrawSync(0);
    diorama_atlas_store(page, words);
    if (palette[2] > 0) {
        RECT row = {(short)palette[0], (short)palette[1], (short)palette[2], (short)palette[3]};
        StoreImage(&row, (u_long *)words);
        DrawSync(0);
        diorama_atlas_store(palette, words);
    }
}

static void OnModelCapture(void) {
    capture_camera_ok = CopyCamera(&capture_camera);
    ReadBackWanted();
}

void diorama_snapshot_room(void) {
    static int hooked;
    if (!hooked) {
        hooked = 1;
        Psyz_SetModelCaptureHook(OnModelCapture);
    }
    DioramaCamera cam = {0};
    int have_camera = CopyCamera(&cam);
    unsigned n = 0;
    const float *tri = Psyz_TakeModelCapture(&n);
    if (n && capture_camera_ok) {
        paired_camera = capture_camera;
        paired_age = 0;
    } else if (paired_age != ~0u) {
        ++paired_age;
    }
    capture_camera_ok = 0;
    /* A frame shown twice keeps its pairing; with no models for a while
     * the present's camera is all there is. The picture's placement is
     * always the present's. */
    if (have_camera && paired_age < 8) {
        const float map[4] = {cam.mapX, cam.scaleX, cam.mapY, cam.scaleY};
        cam = paired_camera;
        cam.mapX = map[0];
        cam.scaleX = map[1];
        cam.mapY = map[2];
        cam.scaleY = map[3];
    }
    diorama_background_update();
    const CollisionDatabase *db = g_CollisionDb;

    pthread_mutex_lock(&lock);
    if (have_camera) {
        cam.generation = camera.generation;
        if (memcmp(&cam, &camera, sizeof cam) != 0) {
            cam.generation = camera.generation + 1;
            camera = cam;
        }
    }
    CopyFigures(have_camera ? &cam : NULL, tri, n);
    /* Rooms load into the same buffers, so a new room is told by its
     * contents: a hash of the triangle and vertex tables, a few KB. */
    const uint64_t signature = FloorSignature(db);
    /* The room's identity stays the hash of its tables alone (things are
     * remembered by it); the floor is also new when what is shown of it
     * changes, which is not every step: only when a passage opens or the
     * player turns up on the other side of one. */
    const uint64_t kept_hash = signature ? Reach(db, signature) : 0;
    if (signature != floor_signature || kept_hash != floor_kept_hash) {
        floor_signature = signature;
        floor_kept_hash = kept_hash;
        floor_whole_count = db && db->triangleCount ? CopyFloor(db, floor_whole_xyz, NULL) : 0;
        floor_count = db && db->triangleCount ? CopyFloor(db, floor_xyz, signature ? floor_kept : NULL) : 0;
        ++floor_generation;
        if (floor_whole_count) {
            unsigned closed = 0;
            for (unsigned i = 0; i < db->triangleCount && i < DIORAMA_MAX_FLOOR_TRIANGLES; ++i) {
                closed += Closed(db, i) != 0;
            }
            diorama_note("[floor] shown %u of %u triangles (%u closed by the game)\n", floor_count,
                    floor_whole_count, closed);
        }
        if (floor_count) {
            float lo[3], hi[3];
            for (int k = 0; k < 3; ++k) lo[k] = hi[k] = floor_xyz[k];
            for (unsigned i = 0; i < floor_count * 3; ++i) {
                for (int k = 0; k < 3; ++k) {
                    const float v = floor_xyz[i * 3 + k];
                    lo[k] = v < lo[k] ? v : lo[k];
                    hi[k] = v > hi[k] ? v : hi[k];
                }
            }
            diorama_note("[room] floor %u triangles (%s), x %.0f..%.0f y %.0f..%.0f z %.0f..%.0f; camera H %.0f offset %.0f,%.0f t %.0f,%.0f,%.0f\n",
                    floor_count, db->planes.pointer ? "sloped" : "flat",
                    lo[0], hi[0], lo[1], hi[1], lo[2], hi[2],
                    camera.projection, camera.offsetX, camera.offsetY,
                    camera.translation[0], camera.translation[1], camera.translation[2]);
        }
    }
    pthread_mutex_unlock(&lock);
}

int diorama_copy_camera(DioramaCamera *out) {
    pthread_mutex_lock(&lock);
    *out = camera;
    pthread_mutex_unlock(&lock);
    return out->generation != 0;
}

unsigned diorama_copy_floor(float *xyz, unsigned max_triangles, unsigned *generation) {
    pthread_mutex_lock(&lock);
    const unsigned n = floor_count < max_triangles ? floor_count : max_triangles;
    memcpy(xyz, floor_xyz, (size_t)n * 9 * sizeof(float));
    *generation = floor_generation;
    pthread_mutex_unlock(&lock);
    return n;
}

unsigned diorama_copy_floor_whole(float *xyz, unsigned max_triangles) {
    pthread_mutex_lock(&lock);
    const unsigned n = floor_whole_count < max_triangles ? floor_whole_count : max_triangles;
    memcpy(xyz, floor_whole_xyz, (size_t)n * 9 * sizeof(float));
    pthread_mutex_unlock(&lock);
    return n;
}

unsigned diorama_copy_figures(float *data, unsigned max_triangles, unsigned *frame, float *light) {
    pthread_mutex_lock(&lock);
    const unsigned n = figure_count < max_triangles ? figure_count : max_triangles;
    memcpy(data, figure_data, (size_t)n * 3 * FIGURE_STRIDE * sizeof(float));
    if (light) {
        *light = figure_light;
    }
    *frame = figure_frame;
    pthread_mutex_unlock(&lock);
    return n;
}

unsigned diorama_copy_screen(float *data, unsigned max_triangles, float anchor[4], int *anchored, unsigned *frame) {
    pthread_mutex_lock(&lock);
    const unsigned n = screen_count < max_triangles ? screen_count : max_triangles;
    memcpy(data, screen_data, (size_t)n * 3 * SCREEN_STRIDE * sizeof(float));
    memcpy(anchor, screen_anchor, sizeof screen_anchor);
    *anchored = screen_anchored;
    *frame = screen_frame;
    pthread_mutex_unlock(&lock);
    return n;
}

unsigned diorama_copy_wires(float *data, unsigned max_segments, unsigned *frame) {
    pthread_mutex_lock(&lock);
    const unsigned n = wire_count < max_segments ? wire_count : max_segments;
    memcpy(data, wire_data, (size_t)n * WIRE_STRIDE * sizeof(float));
    *frame = wire_frame;
    pthread_mutex_unlock(&lock);
    return n;
}

unsigned long long diorama_room_key(void) {
    pthread_mutex_lock(&lock);
    const unsigned long long key = floor_signature;
    pthread_mutex_unlock(&lock);
    return key;
}

