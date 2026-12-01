/* The C side of the headset app, as Swift sees it (bridging header). */
#ifndef DIORAMA_BRIDGE_H
#define DIORAMA_BRIDGE_H

/* Size of the frame the game renders for the screen in the room: 4:3,
 * the PS1 picture, at a resolution the 4x internal render fills. */
#define DIORAMA_FRAME_WIDTH 1280
#define DIORAMA_FRAME_HEIGHT 960

/* Called on the game thread with each finished frame (an id<MTLTexture>,
 * BGRA8 unorm). The sink must finish with the texture before returning. */
typedef void (*DioramaFrameSink)(void *metal_texture, unsigned width, unsigned height);

void diorama_set_frame_sink(DioramaFrameSink sink);

/* The debugging log, off unless DIORAMA_LOG=1 is in the environment
 * (app_main.c). diorama_note writes a line of it to stderr, which a run on
 * the headset sends to last-run.log; faults are written without it. */
int diorama_log_on(void);
void diorama_note(const char *format, ...) __attribute__((format(printf, 1, 2)));

/* Prepares discs, settings and the log, then starts the game thread.
 * Once per process; later calls do nothing. */
void diorama_start_game(void);

/* Quick save and quick load (the game's own card save, made anywhere in the
 * field). Any thread; the game takes the request on its next frame and
 * shows the result on the screen. */
void diorama_quick_save(void);
void diorama_quick_load(void);

/* The room, for the diorama (room_snapshot.c). Game units, PS1 GTE space
 * (+Y down). A point p in the room is seen at
 *   v = rotation * p + translation
 *   screen = (offsetX + v.x * projection / v.z, offsetY + v.y * projection / v.z)
 * in the game's 320x224 picture. */
typedef struct DioramaCamera {
    float rotation[9]; /* row major */
    float translation[3];
    float projection;
    float offsetX, offsetY;
    /* A screen point (sx, sy) lands in the DIORAMA_FRAME texture at pixel
     * (mapX + sx * scaleX, mapY + sy * scaleY), widescreen view included. */
    float mapX, scaleX, mapY, scaleY;
    unsigned generation; /* bumped on every change; 0 means none yet */
} DioramaCamera;

#define DIORAMA_MAX_FLOOR_TRIANGLES 4096

/* Game thread, once per frame, before the frame goes to the sink. */
void diorama_snapshot_room(void);

/* Any thread. The latest camera; returns 0 before the first room. */
int diorama_copy_camera(DioramaCamera *out);

/* Any thread. Copies the floor's triangles (9 floats each: three x, y, z
 * corners) and returns how many; generation changes with the room. This is
 * the floor that is shown: floor the game keeps out of the player's reach
 * behind a closed passage is left out until the passage opens (a new
 * generation). */
unsigned diorama_copy_floor(float *xyz, unsigned max_triangles, unsigned *generation);

/* Any thread. The room's whole floor, closed-off parts included, in the
 * same form: the walls are worked out on this, so that hiding a part moves
 * no wall of the rest. */
unsigned diorama_copy_floor_whole(float *xyz, unsigned max_triangles);

/* Any thread. The current room's identity, the same on every visit (a hash
 * of its collision floor), for remembering things per room. */
unsigned long long diorama_room_key(void);

#define DIORAMA_MAX_FIGURE_TRIANGLES 16384

/* Any thread. The last frame's 3D models (Aya, enemies, props drawn as
 * models), as triangles of three corners of DIORAMA_FIGURE_STRIDE floats:
 * room x, y, z; atlas u, v (0..1 from the top left, see
 * diorama_copy_atlas); the corner's point on the game's screen; and the
 * triangle's kind (DIORAMA_FIGURE_*). frame changes every frame; light is
 * the average light the game put on them (1.0 is full). */
#define DIORAMA_FIGURE_STRIDE 8
#define DIORAMA_FIGURE_SOLID 0   /* every texel it covers is opaque */
#define DIORAMA_FIGURE_CUTOUT 1  /* covers clear texels: cut out, drawn last */
#define DIORAMA_FIGURE_PICTURE 2 /* texture unknown: coloured from the picture */
#define DIORAMA_FIGURE_EFFECT 3  /* a spell, spark or glow: see-through, its dark texels clear */
unsigned diorama_copy_figures(float *data, unsigned max_triangles, unsigned *frame, float *light);

/* Any thread. What the game draws flat over the room (text, menus, the
 * inventory, the battle HUD), as triangles of three corners of
 * DIORAMA_SCREEN_STRIDE floats: x, y in the game's screen pixels (320 by
 * 240, y down); atlas u, v as the figures'; and the group. Group 0 is given
 * from the screen's top left. Group 1 hangs from the target (the marker on
 * an enemy, its pointer, leader line and box) and is given from the target
 * point, which `anchor` places: room x, y, z, and the room units one screen
 * pixel spans there; `anchored` is 0 when there is no such point. In the
 * game's drawing order, back to front. frame changes with the contents. */
#define DIORAMA_MAX_SCREEN_TRIANGLES 4096
#define DIORAMA_SCREEN_STRIDE 5
unsigned diorama_copy_screen(float *data, unsigned max_triangles, float anchor[4], int *anchored, unsigned *frame);

/* Any thread. The edges of the range dome the game draws around the player
 * while aiming, whole (the game draws only the side its camera sees), as
 * DIORAMA_WIRE_STRIDE floats each: two room points, then 1 for an edge on
 * the floor (cyan in the game) and 0 above it (green). */
#define DIORAMA_MAX_WIRE_SEGMENTS 2048
#define DIORAMA_WIRE_STRIDE 7
unsigned diorama_copy_wires(float *data, unsigned max_segments, unsigned *frame);

/* The figures' textures, decoded from video memory (figure_atlas.c):
 * DIORAMA_ATLAS_WIDTH by DIORAMA_ATLAS_HEIGHT, RGBA8, sRGB encoded, alpha 0
 * where the game's texel is transparent. Copies and returns 1 only when it
 * changed since *known_generation, which it updates. `mask`, when not
 * NULL, receives the same size with the alpha in all four channels.
 *
 * 127 pages of 256 by 256 and one of plain colours. A page is one texture
 * page under one palette, and a figure wears many palettes: three people
 * in a street overran the 63 of a 2048 square, and the last drawn went
 * without (331 to 567 of some 2500 triangles a frame, the player's among
 * them). */
#define DIORAMA_ATLAS_WIDTH 4096
#define DIORAMA_ATLAS_HEIGHT 2048
int diorama_copy_atlas(unsigned char *rgba, unsigned char *mask, unsigned *known_generation);

/* Game thread, room_snapshot.c only. */
int diorama_atlas_begin_frame(void);
void diorama_atlas_end_frame(void);
/* Inside begin/end: counts every change to the atlas's texels. */
unsigned diorama_atlas_generation(void);
/* 0: cannot be placed; else a DIORAMA_FIGURE_* kind plus one. */
int diorama_atlas_place(const float *corners, unsigned stride, float uv[6]);
/* Game thread, between frames. A page and palette the screen layers need
 * that the copy of video memory lacks, as rectangles of video memory (x, y,
 * width, height; the palette's width is 0 when there is none): 1 when one
 * is due to be read back, to be handed to diorama_atlas_store. */
int diorama_atlas_next_wanted(int page_rect[4], int palette_rect[4]);
void diorama_atlas_store(const int rect[4], const unsigned short *words);
/* 1 when placed: a flat triangle of the screen layers. */
int diorama_atlas_place_screen(const float *corners, unsigned stride, float uv[6]);


/* The room's background, composed whole from its tiles in video memory
 * (background_bake.c), for baking the floor once instead of sampling the
 * picture on screen. Only the base layers: entries drawn over models
 * (door frames, pillars) are left out, as are animated or wrapping ones.
 *
 * A point the camera projects to (vx, vy, vz) shows background pixel
 *   x = originX + vx * H / vz,  y = originY + vy * H / vz
 * with H the camera's projection; the scroll does not enter into it.
 * Pixels no tile covers are alpha 0. */
#define DIORAMA_BACKGROUND_MAX 1024
typedef struct DioramaBackground {
    unsigned width, height;
    float originX, originY;
    unsigned generation; /* changes with the room, the view, or the tiles */
    unsigned tiles, skipped;
    /* The camera of the view this picture belongs to, from the same view
     * record: row-major rotation, translation, projection distance (as
     * DioramaCamera's). Bake with this one, never the live camera, which
     * changes later than the picture does. */
    float viewRotation[9];
    float viewTranslation[3];
    float viewProjection;
} DioramaBackground;

/* Any thread. Copies the image (RGBA8, sRGB encoded, width * height,
 * rows from the top, at most DIORAMA_BACKGROUND_MAX square) only when
 * info->generation differs from *known_generation, which it updates;
 * returns 1 then. Fills info either way; 0 width when there is none. */
int diorama_copy_background(unsigned char *rgba, DioramaBackground *info, unsigned *known_generation);

/* Game thread only. What the composed picture shows at a room point,
 * through its own view's camera: 0 nothing (off the picture, or no tile),
 * 1 opaque black (a picture is tiled edge to edge; outside the room, and
 * over a room the game has not opened, its tiles are black), 2 colour. */
int diorama_background_shows(float x, float y, float z);

/* Game thread, from room_snapshot.c once per frame: recompose when the
 * room, the active view, or the video memory under the tiles changed. */
void diorama_background_update(void);

/* Any thread. Milliseconds since a game controller last pressed a button
 * or moved a stick past a small dead zone; the maximum when never. */
unsigned diorama_pad_idle_ms(void);


/* The scenery cards (background_bake.c): the background's nearer layers
 * (door frames, racks, curtains, a desk: what the game sorts against its
 * models), cut into cards, each standing at the depth the game sorts it
 * at, facing the game's camera. Composed with the background, under the
 * same generation.
 *
 * A card covers background pixels [x, x + width) by [y, y + height), in
 * the same space as DioramaBackground (so the background formula places
 * its corners), and its texels sit at [u, u + width) by [v, v + height)
 * in the card atlas (DIORAMA_CARD_ATLAS square, RGBA8, sRGB encoded, alpha
 * 0 where the card is clear). depth is the view depth (the camera's z, as
 * w in the model capture) the game sorts the card's tiles at. */
#define DIORAMA_MAX_CARDS 256u /* unsigned, so Swift sees the max argument's type */
#define DIORAMA_CARD_ATLAS 2048
typedef struct DioramaCard {
    float x, y, width, height;
    float u, v;
    float depth;
    unsigned slot;  /* the game's draw slot, for the log and later toggles */
    unsigned entry; /* the background entry it came from */
} DioramaCard;

/* Any thread. Copies the atlas and up to max cards only when the
 * generation differs from *known_generation, which it updates; returns 1
 * then. *count is set either way. */
int diorama_copy_cards(unsigned char *atlas, DioramaCard *cards, unsigned max, unsigned *count,
                       unsigned *known_generation);

#endif
