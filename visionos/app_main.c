/* Game start for the headset build.
 *
 * The app is SwiftUI (visionos/App.swift): its main thread belongs to the
 * windows, the immersive space and RealityKit. The port's main() is
 * compiled as SDL_main (see CMakeLists.txt) and runs on a thread of its
 * own, started here by diorama_start_game(). SDL runs there without its
 * video subsystem; PsyZ renders each frame into an offscreen texture and
 * hands it to the host's frame sink (Psyz_SetExternalTarget,
 * patches/psyz/0003), which puts it on the screen in the room.
 *
 * It also supplies what the desktop build gets from its dialogs, which
 * do not exist on this platform:
 *   - the discs: the user's own images, copied into the app's Documents
 *     under exact names (kDiscNames), no search.
 *   - the config folder, with a settings file in place so the desktop
 *     first-run setup window is skipped;
 *   - once per install, a headset baseline: the port's defaults draw at
 *     the PS1's 320x224, which a headset window stretches until the text
 *     is hard to read, and its Settings menu is reachable only from a
 *     keyboard. The baseline raises the internal resolution and puts
 *     Settings on Create (Share on a DualShock 4), which a PS VR2
 *     Sense pair and a DualShock 4 both have. Written
 *     once, marked, then left to the player and the game.
 * Arguments given at launch still win: an explicit --disc is not overridden.
 */
#define SDL_MAIN_HANDLED
#include <SDL3/SDL.h>
#include <SDL3/SDL_main.h>

#include <errno.h>
#include <pthread.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

#include "diorama_bridge.h"

/* When a controller last did something (SDL ticks, ms); 0 for never. Read
 * from the main actor, written on the event thread: a stale read only
 * delays the diorama's handles by a frame. */
static volatile Uint64 last_pad_ms;

unsigned diorama_pad_idle_ms(void) {
    const Uint64 last = last_pad_ms;
    if (!last) {
        return 0xFFFFFFFFu;
    }
    const Uint64 idle = SDL_GetTicks() - last;
    return idle > 0xFFFFFFFFu ? 0xFFFFFFFFu : (unsigned)idle;
}

/* SDL internals; see ProbedMain. */
extern bool SDL_InitKeyboard(void);
extern void SDL_InitGCKeyboard(void);

int SDL_main(int argc, char *argv[]);

/* patches/psyz/0003 */
typedef void (*Psyz_ExternalFrameFn)(void *metal_texture, unsigned width,
                                     unsigned height, void *user);
void Psyz_SetExternalTarget(unsigned width, unsigned height,
                            Psyz_ExternalFrameFn fn, void *user);

static const char *const kDiscNames[2] = {
    "Parasite Eve (USA) (Disc 1).cue",
    "Parasite Eve (USA) (Disc 2).cue",
};

static int FileExists(const char *path) {
    struct stat st;
    return stat(path, &st) == 0 && S_ISREG(st.st_mode);
}

/* mkdir -p: a fresh container has no Library/Application Support yet. */
static void MakeDirectories(const char *path) {
    char partial[1024];
    snprintf(partial, sizeof partial, "%s", path);
    for (char *p = partial + 1; *p; ++p) {
        if (*p == '/') {
            *p = '\0';
            mkdir(partial, 0755);
            *p = '/';
        }
    }
    if (mkdir(partial, 0755) != 0 && errno != EEXIST) {
        fprintf(stderr, "[diorama] mkdir %s: %s\n", path, strerror(errno));
    }
}

static int HasArgument(int argc, char *argv[], const char *name) {
    for (int i = 1; i < argc; ++i) {
        if (strcmp(argv[i], name) == 0) {
            return 1;
        }
    }
    return 0;
}

/* Bump the suffix when the baseline changes and should reach installs
 * that already have one. The baseline is appended: the port reads the file
 * top to bottom, so these keys win over earlier ones, every other setting
 * survives, and the port rewrites the file whole on its next save. */
static const char kBaselineMarker[] = ".headset-baseline-6";

static const char kBaseline[] =
    "\n# Headset baseline, appended once by the visionOS entry shim.\n"
    "[graphics]\n"
    "internal_resolution = 4\n"
    /* Antialiasing renders at twice the internal resolution (8x here,
     * 8192x4096 VRAM targets); left to the player. */
    "antialiasing = false\n"
    "model_filtering = true\n"
    /* Spells and sparks projected with their own depth: the diorama
     * places them in the room (psyz patch 0005) only when this is on. */
    "effect_geometry_correction = true\n"
    "\n"
    /* Fast forward: right stick click toggles 4x (the port's own feature;
     * the game never reads R3). */
    "[game]\n"
    "speed = 4\n"
    "speed_toggle = 1\n"
    "\n"
    "[controller]\n"
    /* Create: the left Sense controller's back (b2) and the DualShock 4's
     * Share are both SDL's Back. The press still reaches the game as Select,
     * which the field and battle do not read. */
    "Settings = 4\n"
    "Settings2 = -1\n"
    "Speed = 8\n";

static void WriteBaselineOnce(const char *config, const char *settings) {
    char marker[1024];
    snprintf(marker, sizeof marker, "%s/%s", config, kBaselineMarker);
    if (FileExists(marker)) {
        return;
    }
    FILE *f = fopen(settings, "a");
    if (!f) {
        fprintf(stderr, "[diorama] cannot write %s: %s\n", settings, strerror(errno));
        return;
    }
    const bool written = fputs(kBaseline, f) >= 0;
    if (fclose(f) != 0 || !written) {
        fprintf(stderr, "[diorama] baseline write failed: %s\n", strerror(errno));
        return;
    }
    /* Marked only once the settings are on disk. */
    f = fopen(marker, "w");
    if (!f || fclose(f) != 0) {
        fprintf(stderr, "[diorama] cannot mark baseline: %s\n", strerror(errno));
        return;
    }
    fprintf(stderr, "[diorama] appended headset baseline\n");
}

/* A pad with no d-pad (a PS VR2 Sense left half) still has to drive the
 * port's own menus (skip cutscene, Settings), which react to SDL d-pad
 * button events. SDL's mappings cannot bind one stick to both stick and
 * d-pad (one input, first matching output), so the left stick's crossings
 * are turned into d-pad press and release events here. The PS1 game polls
 * pad state instead; PsyZ does the same translation there
 * (patches/psyz/0002). */
static void SendDpad(SDL_JoystickID which, SDL_GamepadButton button, bool down) {
    SDL_Event e;
    SDL_zero(e);
    e.type = down ? SDL_EVENT_GAMEPAD_BUTTON_DOWN : SDL_EVENT_GAMEPAD_BUTTON_UP;
    e.gbutton.timestamp = SDL_GetTicksNS();
    e.gbutton.which = which;
    e.gbutton.button = (Uint8)button;
    e.gbutton.down = down;
    SDL_PushEvent(&e);
}

/* The Settings menu changes tab on L1 and R1 (SDL's shoulders). A Sense
 * pair has none: its grips are SDL paddles, which the game reads as L1
 * and R1 through PsyZ's pad state but the menu never sees. So a pad with
 * no shoulders turns its right stick's left and right, and its grips, into
 * shoulder events too; the game itself reads pad state and is unaffected. */
static void StickToDpad(const SDL_GamepadAxisEvent *axis) {
    SDL_Gamepad *pad = SDL_GetGamepadFromID(axis->which);
    if (!pad) {
        return;
    }
    int slot;
    SDL_GamepadButton negative, positive;
    if (axis->axis == SDL_GAMEPAD_AXIS_LEFTX || axis->axis == SDL_GAMEPAD_AXIS_LEFTY) {
        if (SDL_GamepadHasButton(pad, SDL_GAMEPAD_BUTTON_DPAD_UP)) {
            return;
        }
        slot = axis->axis == SDL_GAMEPAD_AXIS_LEFTY;
        negative = slot ? SDL_GAMEPAD_BUTTON_DPAD_UP : SDL_GAMEPAD_BUTTON_DPAD_LEFT;
        positive = slot ? SDL_GAMEPAD_BUTTON_DPAD_DOWN : SDL_GAMEPAD_BUTTON_DPAD_RIGHT;
    } else if (axis->axis == SDL_GAMEPAD_AXIS_RIGHTX) {
        if (SDL_GamepadHasButton(pad, SDL_GAMEPAD_BUTTON_LEFT_SHOULDER)) {
            return;
        }
        slot = 2;
        negative = SDL_GAMEPAD_BUTTON_LEFT_SHOULDER;
        positive = SDL_GAMEPAD_BUTTON_RIGHT_SHOULDER;
    } else {
        return;
    }
    /* Per pad: bit 0 negative held, bit 1 positive held, per axis. */
    static Uint8 held[64][3];
    Uint8 *state = &held[axis->which % 64][slot];
    const int press = 16384, release = 11000;  /* hysteresis */
    const int v = axis->value;
    if (!(*state & 1) && v <= -press) { *state |= 1; SendDpad(axis->which, negative, true); }
    if ((*state & 1) && v > -release) { *state &= ~1; SendDpad(axis->which, negative, false); }
    if (!(*state & 2) && v >= press) { *state |= 2; SendDpad(axis->which, positive, true); }
    if ((*state & 2) && v < release) { *state &= ~2; SendDpad(axis->which, positive, false); }
}

/* Controller probe: every gamepad and raw joystick event SDL receives goes
 * to the run log with its device, so a run on the headset shows which
 * controls of which controller reach the app at all. */
/* Pads this file opened itself, closed again on removal so a Sense
 * controller that sleeps and reconnects (new id each time) does not leak. */
static SDL_Gamepad *opened_here[16];

static bool SDLCALL LogControllerEvent(void *userdata, SDL_Event *event) {
    (void)userdata;
    switch (event->type) {
    case SDL_EVENT_GAMEPAD_ADDED: {
        /* Open it here too: SDL sends a pad's button events only once it is
         * open, and the host's overlays can swallow this event before PsyZ
         * opens it. SDL counts opens; this one is closed on removal. */
        if (!SDL_GetGamepadFromID(event->gdevice.which)) {
            SDL_Gamepad *pad = SDL_OpenGamepad(event->gdevice.which);
            for (int i = 0; pad && i < 16; ++i) {
                if (!opened_here[i]) {
                    opened_here[i] = pad;
                    break;
                }
            }
        }
        char *mapping = SDL_GetGamepadMappingForID(event->gdevice.which);
        diorama_note("[pad] added %u \"%s\" mapping: %s\n",
                (unsigned)event->gdevice.which,
                SDL_GetGamepadNameForID(event->gdevice.which),
                mapping ? mapping : "(none)");
        SDL_free(mapping);
        break;
    }
    case SDL_EVENT_GAMEPAD_REMOVED:
        diorama_note("[pad] removed %u\n", (unsigned)event->gdevice.which);
        for (int i = 0; i < 16; ++i) {
            if (opened_here[i] && SDL_GetGamepadID(opened_here[i]) == event->gdevice.which) {
                SDL_CloseGamepad(opened_here[i]);
                opened_here[i] = NULL;
            }
        }
        break;
    case SDL_EVENT_GAMEPAD_BUTTON_DOWN:
    case SDL_EVENT_GAMEPAD_BUTTON_UP:
        last_pad_ms = SDL_GetTicks();
        if (event->gbutton.button == SDL_GAMEPAD_BUTTON_LEFT_PADDLE1 ||
            event->gbutton.button == SDL_GAMEPAD_BUTTON_RIGHT_PADDLE1) {
            SDL_Gamepad *pad = SDL_GetGamepadFromID(event->gbutton.which);
            if (pad && !SDL_GamepadHasButton(pad, SDL_GAMEPAD_BUTTON_LEFT_SHOULDER)) {
                /* paddle1 is the right grip, paddle2 the left (patches/psyz/0002). */
                SendDpad(event->gbutton.which,
                         event->gbutton.button == SDL_GAMEPAD_BUTTON_RIGHT_PADDLE1
                             ? SDL_GAMEPAD_BUTTON_RIGHT_SHOULDER : SDL_GAMEPAD_BUTTON_LEFT_SHOULDER,
                         event->gbutton.down);
            }
        }
        diorama_note("[pad] %u \"%s\" button %s %s\n",
                (unsigned)event->gbutton.which,
                SDL_GetGamepadNameForID(event->gbutton.which),
                SDL_GetGamepadStringForButton((SDL_GamepadButton)event->gbutton.button),
                event->gbutton.down ? "down" : "up");
        break;
    case SDL_EVENT_GAMEPAD_AXIS_MOTION: {
        StickToDpad(&event->gaxis);
        /* Only crossings of half travel, or the log floods. */
        static Sint16 last[64][SDL_GAMEPAD_AXIS_COUNT];
        const unsigned slot = (unsigned)event->gaxis.which % 64;
        const int was = last[slot][event->gaxis.axis] / 16384;
        const int now = event->gaxis.value / 16384;
        last[slot][event->gaxis.axis] = event->gaxis.value;
        if (event->gaxis.value > 8000 || event->gaxis.value < -8000) {
            last_pad_ms = SDL_GetTicks();
        }
        if (was != now) {
            diorama_note("[pad] %u axis %s %d\n", (unsigned)event->gaxis.which,
                    SDL_GetGamepadStringForAxis((SDL_GamepadAxis)event->gaxis.axis),
                    (int)event->gaxis.value);
        }
        break;
    }
    case SDL_EVENT_DID_ENTER_BACKGROUND:
        diorama_note("[app] background\n");
        break;
    case SDL_EVENT_DID_ENTER_FOREGROUND:
        diorama_note("[app] foreground\n");
        break;
    case SDL_EVENT_WINDOW_FOCUS_GAINED:
        diorama_note("[app] window focus gained\n");
        break;
    case SDL_EVENT_WINDOW_FOCUS_LOST:
        diorama_note("[app] window focus lost\n");
        break;
    case SDL_EVENT_JOYSTICK_BUTTON_DOWN:
        diorama_note("[joy] %u raw button %u down\n",
                (unsigned)event->jbutton.which, (unsigned)event->jbutton.button);
        break;
    default:
        break;
    }
    return true;
}

/* The debugging log: every line the diorama writes about what it saw and
 * did (rooms, bakes, overlays, controllers). Off unless DIORAMA_LOG=1 is
 * in the environment (DEVICECTL_CHILD_DIORAMA_LOG=1 before devicectl's
 * launch). Faults are written whatever it says. */
int diorama_log_on(void) {
    static int on = -1;
    if (on < 0) {
        const char *value = getenv("DIORAMA_LOG");
        on = value && *value && strcmp(value, "0") != 0;
    }
    return on;
}

void diorama_note(const char *format, ...) {
    if (!diorama_log_on()) {
        return;
    }
    va_list arguments;
    va_start(arguments, format);
    vfprintf(stderr, format, arguments);
    va_end(arguments);
}

/* Every 3 s: each controller SDL knows, and whether it is open. Only with
 * the debugging log on. */
static Uint32 SDLCALL Heartbeat(void *userdata, SDL_TimerID timer, Uint32 interval) {
    (void)userdata;
    (void)timer;
    int count = 0;
    SDL_JoystickID *ids = SDL_GetGamepads(&count);
    diorama_note("[beat] %d pad(s):", count);
    for (int i = 0; ids && i < count; ++i) {
        fprintf(stderr, " %u%s", (unsigned)ids[i], SDL_GetGamepadFromID(ids[i]) ? "(open)" : "(closed)");
    }
    fprintf(stderr, "\n");
    SDL_free(ids);
    return interval;
}

static int ProbedMain(int argc, char *argv[]) {
    /* This thread is SDL's main thread: it initializes events first. */
    SDL_SetMainReady();
    SDL_InitSubSystem(SDL_INIT_EVENTS | SDL_INIT_GAMEPAD);
    /* A keyboard with no window: SDL listens to GameController's keyboard
     * only from its video init, which this host never runs. These two are
     * SDL internals (linked statically), the same calls UIKit_VideoInit
     * makes. A Mac's keyboard reaches the app this way when the headset
     * shares it (Mac Virtual Display, looking at the app). */
    SDL_InitKeyboard();
    SDL_InitGCKeyboard();
    SDL_AddEventWatch(LogControllerEvent, NULL);
    if (diorama_log_on()) {
        SDL_AddTimer(3000, Heartbeat, NULL);
    }
    return SDL_main(argc, argv);
}

static DioramaFrameSink frame_sink;

/* mods/pe_quicksave (patches/parasite-eve-pc/0002). */
extern void pe_quicksave_request(int what);

void diorama_quick_save(void) { pe_quicksave_request(1); }
void diorama_quick_load(void) { pe_quicksave_request(2); }

void diorama_set_frame_sink(DioramaFrameSink sink) {
    frame_sink = sink;
}

static void ForwardFrame(void *metal_texture, unsigned width, unsigned height,
                         void *user) {
    (void)user;
    diorama_snapshot_room();
    if (frame_sink) {
        frame_sink(metal_texture, width, height);
    }
}

static int game_argc;
static char **game_argv;

static void *GameThread(void *unused) {
    (void)unused;
    const int status = ProbedMain(game_argc, game_argv);
    fprintf(stderr, "[diorama] game returned %d\n", status);
    return NULL;
}

/* Everything the old process entry did, then the game on its own thread. */
static int PrepareGame(int argc, char *argv[]) {
    static char discs[2][1024];
    static char config[1024];
    static char settings[1024];
    static char *args[64];

    const char *home = getenv("HOME");
    if (!home) {
        home = ".";
    }

    /* Settings and memory cards live with the app, not in Documents. */
    snprintf(config, sizeof config, "%s/Library/Application Support/pe1", home);
    MakeDirectories(config);

    /* A detached launch on the headset shows no console, so each run's
     * output goes to a file beside the settings, pulled with devicectl.
     * DIORAMA_CONSOLE=1 (the simulator script sets it) keeps the console. */
    const char *console = getenv("DIORAMA_CONSOLE");
    if (!console || strcmp(console, "1") != 0) {
        char log_path[1024];
        snprintf(log_path, sizeof log_path, "%s/last-run.log", config);
        if (freopen(log_path, "w", stderr)) {
            setvbuf(stderr, NULL, _IOLBF, 0);
            dup2(fileno(stderr), fileno(stdout));
            setvbuf(stdout, NULL, _IOLBF, 0);
        }
    }

    snprintf(settings, sizeof settings, "%s/parasite-eve.toml", config);
    WriteBaselineOnce(config, settings);
    setenv("PE_CONFIG_HOME", config, 1);

    int count = 0;
    for (int i = 0; i < argc && count < 59; ++i) {
        args[count++] = argv[i];
    }
    static const char *const kDiscFlags[2] = {"--disc", "--disc2"};
    for (int i = 0; i < 2; ++i) {
        /* Any explicit Disc 1 source (--disc, --game, --disc-env) wins. */
        const bool given = i == 0
            ? HasArgument(argc, argv, "--disc") || HasArgument(argc, argv, "--game") ||
              HasArgument(argc, argv, "--disc-env")
            : HasArgument(argc, argv, "--disc2");
        if (given) {
            continue;
        }
        snprintf(discs[i], sizeof discs[i], "%s/Documents/%s", home, kDiscNames[i]);
        if (FileExists(discs[i])) {
            args[count++] = (char *)kDiscFlags[i];
            args[count++] = discs[i];
        } else {
            fprintf(stderr, "[diorama] no %s in Documents\n", kDiscNames[i]);
        }
    }
    args[count] = NULL;

    for (int i = 0; i < count; ++i) {
        fprintf(stderr, "[diorama] arg %d: %s\n", i, args[i]);
    }
    fprintf(stderr, "[diorama] PE_CONFIG_HOME=%s settings %s\n", config,
            FileExists(settings) ? "present" : "missing");

    game_argc = count;
    game_argv = args;
    return 0;
}

void diorama_start_game(void) {
    static bool started;
    if (started) {
        return;
    }
    started = true;
    static char *argv0[] = {"parasite-eve-pc", NULL};
    PrepareGame(1, argv0);
    Psyz_SetExternalTarget(DIORAMA_FRAME_WIDTH, DIORAMA_FRAME_HEIGHT, ForwardFrame, NULL);

    pthread_attr_t attr;
    pthread_attr_init(&attr);
    pthread_attr_setstacksize(&attr, 16u << 20);  /* the port's recursion is deep */
    pthread_t thread;
    if (pthread_create(&thread, &attr, GameThread, NULL) != 0) {
        fprintf(stderr, "[diorama] cannot start the game thread: %s\n", strerror(errno));
    }
    pthread_attr_destroy(&attr);
}
