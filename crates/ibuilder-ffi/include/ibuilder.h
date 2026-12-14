/* ibuilder.h -- the C ABI of the Rust chain driver (crate ibuilder-ffi). Hand-written; keep it in step with src/lib.rs.
 *
 * It replaces gameapp_run_chain() and the CPython host of gameapp/gameapp_shim.c: the app links libibuilder_ffi.a (iOS: aarch64-apple-ios) and calls ibuilder_run_chain() from its
 * worker thread instead of starting CPython.  See docs/chain/PIPELINE-RUST.md ("How the C# app switches") for the P/Invoke declarations.
 *
 * Rules of the ABI
 *   * Plain C: opaque handle, integer / pointer / struct arguments, no C++ and no Rust types.  All strings are NUL-terminated UTF-8.
 *   * No panic crosses the boundary: every entry point catches panics (catch_unwind; release builds use panic=abort, where a panic hook logs the message first, then the process aborts).
 *     A caught panic makes the call return IBUILDER_E_PANIC (or NULL / -1) and ibuilder_last_error() says what happened.
 *   * Callbacks may be called from any thread the chain uses (the log and progress ones from the thread running ibuilder_run_chain and from stage 3's worker threads, the tool ones from
 *     the translation threads, the sign one from the chain thread).  They must not call back into ibuilder_run_chain / ibuilder_destroy on the same handle.
 *   * Buffers returned to the caller are filled into caller-owned memory (buf, cap): the functions return the length the full text needs, so a result longer than cap is detected by
 *     `needed >= cap` (the text is truncated and NUL-terminated).
 *   * Thread safety: ibuilder_cancel() and ibuilder_request_stop() may be called from any thread at any time; everything else on a handle is for one thread at a time.  One chain run per process is the
 *     iOS reality (the process is the unit that frees memory); a second ibuilder_run_chain on a handle that is running returns IBUILDER_E_BUSY.
 */
#ifndef IBUILDER_H
#define IBUILDER_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#define IBUILDER_ABI_VERSION 1u

/* ---- result codes of ibuilder_run_chain (the chain's own: what gameapp_run_chain returned) and ABI errors ---------------------------------- */
#define IBUILDER_RC_OK             0    /* the chain ran and no stage failed ("result=ok"; "shaders=none (...)" is a game with nothing to build, not a failure) */
#define IBUILDER_RC_FAILED         1    /* a stage that must succeed failed (NUP read, profile, rewrite), or a boot-only launch whose boot did not run (dlopen failed, no entry point) */
#define IBUILDER_RC_NO_EXTRACT_OUT 2    /* no extract_out in the config */
#define IBUILDER_RC_NOTHING_TO_BOOT 3   /* boot-only had nothing to boot */
#define IBUILDER_RC_NO_SHADER_LIBRARY 4 /* the game has no shader library and would draw nothing: stage 3 had to build one and could not ("shaders=failed (no library: ...)" in
                                         * ibuilder_chain_status(), "result=failed (shaders)").  A build went on to the assembly but booted nothing and wrote no framework stamp (the
                                         * game reads as not built); a boot-only launch refused the boot and consumed its request (the framework stays: a later boot tries the library
                                         * again).  "shaders=none (...)" (nothing to build) is not this: it keeps IBUILDER_RC_OK. */
#define IBUILDER_RC_NO_FRAMEWORK   5    /* no framework to play: stage 4 failed, the assembly or the signature ("assemble=failed" in ibuilder_chain_status(); the signer's rc 10-14 for a
                                         * missing or unreadable certificate, ...; with sign_adhoc set, 10, 12 and 13 sign ad hoc instead: see ibuilder_options).  Nothing was stamped or booted.  It wins over IBUILDER_RC_NO_SHADER_LIBRARY when stage 3 failed too
                                         * (the status names both).  It was IBUILDER_RC_OK, as in Python. */
#define IBUILDER_RC_RESTART        75   /* the chain ended on purpose before stage 3: close the app, the next launch continues (Documents/gameapp.continue) */
#define IBUILDER_RC_CANCELLED      130  /* ibuilder_cancel(), or ibuilder_request_stop(IBUILDER_STOP_CANCEL): stopped at the next safe point; the caller removes the partial build */
#define IBUILDER_RC_PAUSED         131  /* ibuilder_request_stop(IBUILDER_STOP_PAUSE): stopped at the next safe point with everything kept (the shader cache, the rewrite cache, the split's jobs): run the chain again to continue */
#define IBUILDER_E_BAD_ARG         (-1)
#define IBUILDER_E_BUSY            (-2)
#define IBUILDER_E_NUP             (-3)  /* ibuilder_nup_icon: the file is not a readable Switch 2 package (cannot be opened, is not a NUP, or its head is damaged or truncated) */
#define IBUILDER_E_IO              (-4)  /* ibuilder_begin_run: a file it had to write could not be written; ibuilder_last_error() says which and why */
#define IBUILDER_E_SFTP_HOSTKEY    (-5)  /* ibuilder_sftp_*: the server shows another key than the pinned one; nothing was sent to it; ibuilder_last_error() has both fingerprints */
#define IBUILDER_E_CANCELLED       (-6)  /* a call with a cancel flag (ibuilder_lan_*_cancellable, ibuilder_sftp_download / _upload) stopped through it; the .part stays */
#define IBUILDER_E_SFTP_CANCELLED  (-6)  /* the former name of IBUILDER_E_CANCELLED, kept for compatibility: always the same value */
#define IBUILDER_E_SFTP_AUTH       (-7)  /* ibuilder_sftp_*: the server refused the login */
#define IBUILDER_E_SFTP_PERMISSION (-8)  /* ibuilder_sftp_upload: the server refuses to write there (a read-only share, no right); ibuilder_last_error() says it in words */
#define IBUILDER_E_SFTP_NOSPACE    (-9)  /* ibuilder_sftp_upload: not enough room on the server (or a quota); ibuilder_last_error() has the numbers */
#define IBUILDER_E_PANIC           (-99)

/* ---- the handle -------------------------------------------------------------------------------------------------------------------------- */
typedef struct ibuilder ibuilder_t;   /* opaque */

/* line: one log line, no trailing newline.  stream 0 = Documents/pipeline.stages.log (the chain: stage lines, [mem:...], timings), 1 = Documents/gameapp.chain.log
 * ("[gameapp] ..." lines: the boot, its time limit, signals).  The same lines are written to those files; the callback is for a live view. */
typedef void (*ibuilder_log_fn)(void *user, int stream, const char *line);

/* A stage line was written (gameapp.stage): stage k of n, the text after "stage k/n: ", and where the progress bar stands (0..1). */
typedef void (*ibuilder_progress_fn)(void *user, int stage_k, int stage_n, const char *text, double fraction);

/* A native tool run in process, as gameapp_tool_fn in the shim: argv is the tool's command line, program name first; returns the return code and sets *out_stdout / *out_stderr to
 * malloc()ed NUL-terminated strings (or NULL); the library free()s them.  xlate is the engine's dmsh_xlate (C#), spirv_cross is SPIRV-Cross (C), glslang is glslang (C++). */
typedef int (*ibuilder_tool_fn)(int argc, const char **argv, char **out_stdout, char **out_stderr);

/* Zero-disk in-memory shader tool callbacks (process-wide, optional; registered alongside opts.xlate / opts.spirv_cross). */
typedef int (*ibuilder_xlate_mem_fn)(const uint8_t *jobs_json, int jobs_json_len, int count, const char *const *keys, const uint8_t *const *codes, const int *code_lens, uint8_t **out_blob, int *out_blob_len, void (**out_free)(uint8_t *), char **out_stderr);
typedef int (*ibuilder_spvc_mem_fn)(const uint8_t *spv_bytes, size_t spv_len, int argc, const char **argv, char **out_msl, char **out_stderr);
void ibuilder_set_xlate_mem(ibuilder_xlate_mem_fn fn);
void ibuilder_set_spirv_cross_mem(ibuilder_spvc_mem_fn fn);

/* Sign <framework_dir>/<exe> in process (zsign: ad hoc on the simulator, the device identity when the app carries embedded.mobileprovision).  Fill mode ("device(zsign, in-memory .p12)"),
 * identifier (in/out: if the caller pre-fills a non-empty NUL-terminated identifier, sign with it; otherwise use this app's CodeDirectory identifier and write it back) and err (a message when rc != 0).  rc: 0 signed, 10 no embedded.mobileprovision, 11 unreadable (the profile, or no memory to read the Keychain item), 12 no certificate in this app's
 * Keychain, 13 the item carries no .p12 (no "p12" entry, or one that is not data), 14 the .p12's passphrase is longer than the caller can hand over (the shim reads 511 bytes) OR is not a string, 20 the signer itself refused.  The Keychain and the .p12 stay on the caller's side:
 * this library never sees a secret.
 * mode, identifier and err are buffers of the *_cap bytes given: write a NUL-TERMINATED string of at most cap-1 characters into each (like snprintf).  The library does not trust that: it forces the LAST
 * byte of each buffer to 0 after the call, so a text that fills a buffer to the end is cut to cap-1 characters instead of being read past the buffer. */
typedef int (*ibuilder_sign_fn)(void *user, const char *framework_dir, const char *exe, char *mode, int mode_cap, char *identifier, int identifier_cap, char *err, int err_cap);

/* The live-shader view hook (a "GameAppLiveShader" notification in the app): busy = 1 when the first game thread starts waiting for a translation, 0 when the last stops. */
typedef void (*ibuilder_live_notify_fn)(void *user, int busy);
/* One HTTPS GET for the profile stage (upstream game profiles, docs/UPSTREAM-PROFILES.md): write the response body to out_path (create or truncate) and return the HTTP status
 * (200, 404, 403, ...), whatever it is; or a negative number when there was no HTTP answer (offline, timeout, TLS, a body larger than max_bytes), with a NUL-terminated message in err.
 * accept is the Accept header to send; send no credential, no cookie, nothing else that names the user.  Called on the chain's thread during stage 1 only, and only when the config says
 * profile_upstream=1 (the app's switch); the URL is always https://api.github.com/repos/seedds/nxnative/... or https://raw.githubusercontent.com/seedds/nxnative/<commit>/dm/games/<id>/... */
typedef int (*ibuilder_fetch_fn)(void *user, const char *url, const char *accept, int64_t max_bytes, const char *out_path, char *err, int err_cap);

#define IBUILDER_FLAG_BOOT_IN_PROCESS 0x1u  /* PIPELINE_BOOT=1: stage 5 runs in this process (the app).  Without it the chain only builds. */
#define IBUILDER_FLAG_MOCK_STAGES     0x2u  /* deterministic stand-in stage workers (only in a build with the mock-stages feature: a test aid, refused otherwise) */
#define IBUILDER_FLAG_GPU_NO_BC       0x4u  /* the device's GPU has no BC texture formats (MTLDevice.supportsBCTextureCompression is NO, asked by the caller): every boot sets DM_PROF_TEX_BC_CPU=1, so the
                                             * host decodes BC1-7 on the CPU (nvn_bcdec.c) instead of stopping at mtl_init.  Not set (a GPU with them, or not known): nothing changes. */

typedef struct ibuilder_options {
    uint32_t struct_size;               /* sizeof(ibuilder_options): lets the struct grow without breaking old callers */
    const char *documents_dir;          /* Documents: the config, the markers, the logs, extract/, shaders/ ... */
    const char *bundle_dir;             /* the .app folder: dm/games/<id>/game.tsv of the games the engine knows, host-prebuilt.dylib */
    ibuilder_log_fn log;                void *log_user;        /* may be NULL */
    ibuilder_progress_fn progress;      void *progress_user;   /* may be NULL */
    ibuilder_sign_fn sign;              void *sign_user;       /* NULL: the Rust signer (ibuilder-sign, ad hoc only) */
    ibuilder_tool_fn xlate;             /* NULL: stage 3 cannot translate shaders */
    ibuilder_tool_fn spirv_cross;
    ibuilder_live_notify_fn live_notify; void *live_notify_user; /* may be NULL */
    uint32_t flags;
    /* Stage 4b's fallback when sign returned 10, 12 or 13 (no identity on this install: no profile, no certificate, no .p12): sign the framework AD HOC (called with sign_user, same
     * buffers and rc as sign).  The build then succeeds for EXPORT ONLY: the framework stamp says "signature=adhoc-export", no boot starts from it (iOS refuses to map such a framework
     * from Documents on a device), and the app offers Export as its own app (the installer re-signs every executable of the IPA).  NULL: no fallback, rc 10-13 fail the build as before. */
    ibuilder_sign_fn sign_adhoc;
    /* APPENDED 2026-11-23 (fields are only ever appended: a caller compiled against an older header passes its smaller struct_size, and every field past it reads as NULL).
     * glslang's glslangValidator in process, for OpenGL games' GLSL (the app: gameapp_glslang, app/c/glslang_cli.cpp over glslang 16.6.0): the same ibuilder_tool_fn contract as
     * spirv_cross, program name first.  NULL: an OpenGL game's shaders cannot be compiled (it is not supported); every other game is unaffected. */
    ibuilder_tool_fn glslang;
    /* APPENDED 2026-11-28: the fetch the profile stage asks the engine's repository with, for a game no bundled table knows (docs/UPSTREAM-PROFILES.md).  NULL: no request is ever
     * made; a profile already in Documents/profiles-cache is still used, any other unknown game gets the provisional profile as before. */
    ibuilder_fetch_fn fetch;            void *fetch_user;
} ibuilder_options;

/* Newer start-time tables for the games the app bundles, and the list of compatible games (docs/UPSTREAM-PROFILES.md).  Only in a build with real stages (the app's).
 *   ibuilder_upstream_refresh: one pass, through `fetch` (NULL: nothing is asked and the result says "off").  It compares the bundle's pso_manifest.tsv / shader_seen.tsv / bench.tsv of each
 *     `title_ids` game (LF or comma separated) with the engine repository's by content hash, at most once a day per game (REFRESH_FORCE: a player's request), and keeps the newer ones in
 *     Documents/profiles-refresh/<id>/; the pack takes them at the next start of the game.  The CALLER decides when it may run: never during a build or a game, never on a metered or
 *     Low Data connection.  max_games: games looked at on the network (<= 0: 24); max_titles: titles of online-only games fetched for the list (0: none).  own_chain: this app's shader chain id
 *     (scripts/rust-shader-chain.txt) or NULL.  The JSON result: {commit, chain, chain_matches, index_asked, titles_fetched, calls, rate_limited, error, games:[{id,status,detail}], log:[...]}.
 *   ibuilder_upstream_status: local files only: {index:{commit,fetched_unix,chain,games}, last_checked_unix, last_changed_unix, last_changed_commit, refreshed:[{id,commit,checked_unix,changed_unix,files,notes}]}.
 *   ibuilder_games_list: local files only: {index_commit,index_unix,chain,games:[{id,title,bundled,online,note,version,fps_target,seed_rows,seen_rows,status_in_readme,refreshed_commit}]}.
 * All three: the length the whole text needs (the buf/cap protocol), IBUILDER_E_BAD_ARG for a NULL path.  A pass is NOT repeatable (it asks the network): call ibuilder_upstream_refresh ONCE with a buffer
 * big enough (64 KiB is plenty), not a first call to size it; what does not fit is dropped whole (the log, then the per-game rows), never cut, so the answer is always valid JSON. */
#define IBUILDER_REFRESH_FORCE 0x1u
#define IBUILDER_REFRESH_INDEX_ONLY 0x2u
int ibuilder_upstream_refresh(const char *documents_dir, const char *bundle_dir, const char *title_ids, const char *own_chain, uint32_t flags, int max_games, int max_titles,
                              ibuilder_fetch_fn fetch, void *fetch_user, char *buf, int cap);
int ibuilder_upstream_status(const char *documents_dir, char *buf, int cap);
int ibuilder_games_list(const char *documents_dir, const char *bundle_dir, char *buf, int cap);

uint32_t ibuilder_abi_version(void);          /* IBUILDER_ABI_VERSION of the library: compare with the header you compiled against */
const char *ibuilder_version(void);           /* crate version, static string */
/* Copy the last error of this thread (a caught panic, a bad argument) into buf; returns the length needed.  "" when there is none. */
int ibuilder_last_error(char *buf, int cap);

/* Create a handle.  NULL on error with *err set (IBUILDER_E_BAD_ARG: a NULL option, a struct_size smaller than the struct up to and including sign_adhoc (the fields before the appended ones), or the mock
 * flag in a build without it).  Only struct_size bytes of *opts are read.  Installs the fatal-signal
 * logger and the panic hook (once per process). */
ibuilder_t *ibuilder_create(const ibuilder_options *opts, int *err);
void ibuilder_destroy(ibuilder_t *h);
/* Ask the running chain to stop at the next safe point (between modules, between stages, and after each shader of stage 3).  Thread-safe.  The run then returns IBUILDER_RC_CANCELLED.
 * Equal to ibuilder_request_stop(IBUILDER_STOP_CANCEL) (the run's handle is cleared when the run starts: a cancel that came before a run is forgotten). */
void ibuilder_cancel(ibuilder_t *h);

/* ---- pause and cancel of a running chain ---------------------------------------------------------------------------------------------------------
 * A request is one byte of the PROCESS (no handle): the UI thread raises it while the chain runs on a thread of its own.  Every long loop of the chain reads it at its safe points -- between stages,
 * between the modules of the rewrite, after EACH shader of stage 3 (every worker finishes the shader in hand, writes it whole into the shader cache and starts no other), in the waits for a hot phone or
 * for memory -- so a run ends within about one shader (stage 3: the translator call in hand, a fraction of a second) once it is asked to.  Stage 2's rewrite ends between its modules (one module in hand is
 * finished) and the reading of the game's shaders at the start of stage 3 ends when it is done (seconds).
 *   IBUILDER_STOP_PAUSE   the run ends with IBUILDER_RC_PAUSED and ibuilder_chain_status() says "result=paused: by the user at <where>".  Nothing is thrown away: call ibuilder_run_chain again to continue.
 *   IBUILDER_STOP_CANCEL  the run ends with IBUILDER_RC_CANCELLED ("result=cancelled").  Same stop, same state on disk; the caller removes the partial build and keeps the shader cache.
 * A cancel overrides a pause; a pause never overrides a cancel.  The chain clears the request when a run STARTS: one that comes before a run (or after the last one ended) is not for the next one, so raise it
 * only while ibuilder_run_chain is on the stack.  Every line the stop adds to Documents/pipeline.stages.log starts with "[stop] ". */
#define IBUILDER_STOP_NONE   0
#define IBUILDER_STOP_PAUSE  1
#define IBUILDER_STOP_CANCEL 2
/* kind: IBUILDER_STOP_PAUSE or IBUILDER_STOP_CANCEL; any other value (0 is the clean one) withdraws the request.  Returns the request in effect afterwards (0, 1 or 2). */
int ibuilder_request_stop(int kind);
/* The request in effect now: 0 none, 1 pause, 2 cancel. */
int ibuilder_stop_requested(void);

/* ---- build mode ------------------------------------------------------------------------------------------------------------------------------------
 * The build screen's "Mode": 1 = Fast (the build's workers keep the QoS of the thread that runs the chain: faster and hotter, the UI may lag), 0 = Cool (utility QoS: the UI keeps its priority).
 * Process-wide, from any thread, at any time.  Each run starts from the app setting fast_build (gameapp.settings.tsv, default 0); a change during a run reaches the shader translation within a shader
 * (the tool callbacks call ibuilder_qos_follow), the other stages from the next run.  Timing only, never a result. */
void ibuilder_set_fast_build(int on);
/* Gentle background build mode: 1 = workers run at background QoS (efficiency cores); 0 = normal Cool/Fast policy. */
void ibuilder_set_gentle_build(int on);
/* Typed Rust-internal build options (replaces setenv("IBUILDER_*", ...) so the app never mutates POSIX environ for Rust-only switches). */
#define IBUILDER_FAST_BOOT_OFF        0
#define IBUILDER_FAST_BOOT_SEEN       1
#define IBUILDER_FAST_BOOT_NO_EFFECTS 2

#define IBUILDER_SHADER_CARVE_OFF      0
#define IBUILDER_SHADER_CARVE_FALLBACK 1
#define IBUILDER_SHADER_CARVE_ON       2

#define IBUILDER_AIR_EMIT_UNSET (-1)
#define IBUILDER_AIR_EMIT_OFF     0
#define IBUILDER_AIR_EMIT_ON      1

typedef struct ibuilder_build_options {
    uint32_t struct_size;               /* sizeof(ibuilder_build_options) */
    uint8_t romfs_source;               /* 0/1: IBUILDER_ROMFS_SOURCE */
    uint8_t build_gentle;               /* 0/1: IBUILDER_BUILD_GENTLE */
    uint8_t build_gentle_live;          /* 0/1: IBUILDER_BUILD_GENTLE_LIVE */
    uint8_t adaptive_thermal;           /* 0/1: IBUILDER_ADAPTIVE_THERMAL */
    uint8_t fast_boot;                  /* IBUILDER_FAST_BOOT_* */
    uint8_t shader_carve;               /* IBUILDER_SHADER_CARVE_* */
    uint8_t msl_minify;                 /* 0/1: IBUILDER_MSL_MINIFY */
    uint8_t lib_dedup;                  /* 0/1: IBUILDER_LIB_DEDUP */
    uint8_t single_file_cas;            /* 0/1: IBUILDER_SINGLE_FILE_CAS */
    int8_t  air_emit;                   /* IBUILDER_AIR_EMIT_UNSET (-1), 0, or 1 */
    uint8_t shader_pull;                /* 0/1: IBUILDER_SHADER_PULL */
    uint8_t apple_silicon_turbo;        /* 0/1: IBUILDER_APPLE_SILICON_TURBO */
} ibuilder_build_options;
/* Store the typed Rust-internal build options in memory (thread-safe; never touches POSIX environ). Returns 0 or IBUILDER_E_BAD_ARG. */
int ibuilder_set_build_options(const ibuilder_build_options *opts);
/* For the translator and SPIRV-Cross callbacks: the calling build worker moves to the mode in effect if it changed.  A no-op on any other thread. */
void ibuilder_qos_follow(void);
/* Run the chain (gameapp_run_chain): read the config, then profile -> rewrite -> shaders -> assemble -> sign -> (boot).  config_path NULL = <Documents>/gameapp.config.  Blocks until the chain
 * ends; with IBUILDER_FLAG_BOOT_IN_PROCESS the guest runs inside this call and the process may end (its own SIGTERM) without the call returning. */
int ibuilder_run_chain(ibuilder_t *h, const char *config_path);
/* "stage=status" lines of the last run ("profile=ok\nrewrite=ok\nshaders=none (...)\nassemble=ok\n") and, last, "result=<timings result>".  Returns the length needed. */
int ibuilder_chain_status(ibuilder_t *h, char *buf, int cap);

/* ---- memory: the kernel's numbers (gameapp_memline, gameapp_available, gameapp_free, py_mem) ----------------------------------------------------------- */
typedef struct ibuilder_mem {
    uint64_t resident, peak, footprint;
    uint64_t available;                 /* os_proc_available_memory(): the ceiling iOS still grants; 0 where there is none (a Mac, the simulator) */
    uint64_t free_bytes;                /* free space on the volume of Documents (or HOME when documents is NULL) */
} ibuilder_mem;
int ibuilder_mem_info(const char *documents_dir, ibuilder_mem *out);                         /* 0 ok */
int ibuilder_mem_line(const char *documents_dir, char *buf, int cap);                        /* "Used N MB, Available N MB | free X GiB" */
int64_t ibuilder_available_bytes(void);                                                      /* -1 where there is no ceiling */
int64_t ibuilder_free_bytes(const char *path);                                               /* -1 when unreadable */

typedef struct ibuilder_address_space {
    uint64_t free_total, largest;       /* bytes of free address space now, and the largest hole */
    int32_t extended;                   /* Extended Virtual Addressing is in this app's signature */
    int32_t increased_memory;           /* the increased-memory-limit entitlement: 1, 0, -1 unreadable */
    int32_t get_task_allow;             /* 1 development signature, 0 distribution, -1 unreadable */
} ibuilder_address_space;
int ibuilder_address_space_info(ibuilder_address_space *out);                                /* 0 ok, -1 not available on this platform */

/* Does game title_id's memory fit THIS device (the game page's memory advisory, informational)?  The engine's own rule for the guest's memory (anonymous when the pool
 * and half of it again fit the room to the memory limit, else in sparse files with the host's half-pool left to fit) and the guest block against the largest free
 * address range, with the game's game.tsv (Documents/profile-derived, <bundle_dir>/dm/games, Documents/profiles-cache) and env.txt.  Text, "key\tvalue" per line:
 * level (fits | tight | nofit | unknown: no memory limit on this host, or no profile), ceiling, room, pool, margin, files (1/0/empty), block, largest, alias,
 * extended, source; then "reason\t<level>\t<code>\t<a>\t<b>" per reason, worst first (levels info | fits | tight | nofit; a and b in bytes, their meaning the code's).
 * Returns the length needed (buf/cap protocol); <0 on bad arguments. */
int ibuilder_memory_fit(const char *documents_dir, const char *bundle_dir, const char *title_id, char *buf, int cap);
int ibuilder_self_identifier(char *buf, int cap);                                           /* this app's CodeDirectory identifier */

/* ---- the guest ------------------------------------------------------------------------------------------------------------------------------- */
/* Before the boot: the game view's CAMetalLayer (the caller keeps it alive: CFRetain it first).  Handed to the host's dm_front_set_layer right after the dlopen. */
void ibuilder_set_game_layer(void *layer);
/* dlsym on the loaded host (dm_front_pad_create, dm_front_pad_layout, ...); NULL before the framework is loaded or when the host lacks the symbol. */
void *ibuilder_host_symbol(const char *name);
/* The player's "Quit game": logs the cause, consumes the boot request, SIGTERM to self (the host answers with its graceful exit). */
void ibuilder_quit_game(const char *documents_dir);
/* The player's "Quit game" that keeps the app open: the host tears itself down in this process (dm_host_teardown_for_shell: audio, graphics, the guest's threads and address space) and the
 * boot comes back to the app as if the game had returned.  Blocking (seconds): call it off the main thread.  0 done; 1 not possible here (no game running in this process, or a host without the
 * teardown): nothing was done, take ibuilder_quit_game instead. */
int ibuilder_quit_game_in_process(const char *documents_dir);
/* 1 when a game ran in this process and its host was torn down by ibuilder_quit_game_in_process: no game can be booted again until the app is opened again; 0 otherwise. */
int ibuilder_host_torn_down(void);
/* 1 when this process's host is spent: torn down by ibuilder_quit_game_in_process (ibuilder_host_torn_down), or its boot ended after the dlopen without the player's quit (the
 * entry point returned, or was never called).  No game runs and none can be booted until the app is opened again; 0 otherwise. */
int ibuilder_host_spent(void);
/* 1 when the last boot was refused because another build of the game framework is already loaded in this process (the shader extraction's Oodle decoder, or an earlier
 * game): dyld would run that one; or because a game already ran in this process and its host is spent (quit, or its entry point returned): only closing and reopening the
 * app lets the game boot. 0 otherwise. */
int ibuilder_boot_refused_reload(void);
/* A Mach-O initializer calls this first thing in a launch (iOS: before the managed runtime), to take the guest's address-space block early (DECISIONS traps 22-27).  Only on iOS. */
void ibuilder_early_init(const char *documents_dir);
/* The host's callback for a shader its library lacks (nvn_live_set): int handler(key, ctl, nctl, code, ncode, stage, cap).  Exported for callers that register it themselves.
 * key is NUL-terminated; ctl / code are valid for nctl / ncode bytes; stage is writable for cap bytes and receives a NUL-TERMINATED stage name (cut to cap-1 characters) for a result of 1 or 2.
 * Returns -1 refused / off / failed, 0 not translated yet (ask again), 1 translated by this ask, 2 translated by an earlier one.  Like every entry point it never lets a panic out: a failure of the
 * library itself answers -1 and leaves its message in ibuilder_last_error() (on the calling thread). */
int ibuilder_live_handler(const char *key, const void *ctl, uint32_t nctl, const void *code, uint32_t ncode, char *stage, int cap);
/* Thread-safe live override for DM_LIVE_SHADERS while a game runs (avoids setenv in a multi-threaded process): 0 = off, 1 = skip, 2 = pause, < 0 = follow env. */
#define IBUILDER_LIVE_SHADERS_OFF   0
#define IBUILDER_LIVE_SHADERS_SKIP  1
#define IBUILDER_LIVE_SHADERS_PAUSE 2
void ibuilder_set_live_shaders_mode(int mode);

/* ---- the launch state machine (what GameAppMain.cs / GameAppUi.cs decided) ---------------------------------------------------------------------- */
#define IBUILDER_BOOT_REQUEST_NONE      0
#define IBUILDER_BOOT_REQUEST_ARMED     1
#define IBUILDER_BOOT_REQUEST_ATTEMPTED 2
int ibuilder_classify_boot_request(int exists, const char *content);                         /* content NULL = unreadable (reads as attempted) */
#define IBUILDER_FRAMEWORK_NONE  0
#define IBUILDER_FRAMEWORK_FRESH 1
#define IBUILDER_FRAMEWORK_STALE 2
int ibuilder_classify_framework(int on_disk, const char *stamp_content, const char *current_build);
/* The same with this app's framework id (GameAppBuild.FrameworkId; NULL or "" for none): FRESH when the stamp's framework_id= equals it, or, for a stamp written before framework ids
 * (no framework_id= line), when its app_build= equals current_build. ibuilder_classify_framework (above) compares the build ids only, as it always did. */
int ibuilder_classify_framework_id(int on_disk, const char *stamp_content, const char *current_build, const char *current_framework_id);
/* « Lancer avec le moteur d'origine »: a STALE framework (built by another engine) that can boot with the engine it holds: "ok <chain>" ("ok": no chain needed) or "no <reason>"
 * (French). pack_dir: the game's shader pack, Documents/shaders/<profile>/<id>. Returns the length needed (buf/cap protocol). The boot (boot_only) applies the same rule. */
int ibuilder_framework_previous_engine(const char *stamp_content, const char *pack_dir, char *buf, int cap);
#define IBUILDER_PREV_DESIGNED_END 0
#define IBUILDER_PREV_PLAYER_END   1
#define IBUILDER_PREV_DESIGNED_END_NO_CLEAN_EXIT 2
#define IBUILDER_PREV_FAULT_IN_GUEST 3
#define IBUILDER_PREV_KILLED_OR_UNKNOWN 4
#define IBUILDER_PREV_GUEST_EXIT 5   /* the game ended itself: the guest called svcExitProcess (not the player's Quit, the time limit or a fault) */
int ibuilder_classify_previous_run(const char *stage_line, const char *chain_last, const char *guest_last);   /* any may be NULL */
/* The same with the guest log's last "[dm] received <cause>: graceful exit" line (NULL: none): a game that called svcExitProcess is IBUILDER_PREV_GUEST_EXIT. */
int ibuilder_classify_previous_run_exit(const char *stage_line, const char *chain_last, const char *guest_last, const char *exit_cause);
/* The guest log's last "[dm] received <cause>: graceful exit" line, read from the end of the file, into buf (NUL-terminated):
 * 1 when the log holds one, 0 when it holds none (or cannot be read), IBUILDER_E_BAD_ARG for a NULL path. Pass it as exit_cause above:
 * a game that called svcExitProcess and then let the host write more lines is otherwise KILLED_OR_UNKNOWN (4), which the OTA host
 * reconcile counts as an abnormal start. */
int ibuilder_last_exit_cause(const char *guest_log, char *buf, int cap);

typedef struct ibuilder_stage {
    int32_t valid, step, of;
    double fraction;                    /* where the bar stands when the step starts */
    char text[256];
} ibuilder_stage;
int ibuilder_parse_stage(const char *line, ibuilder_stage *out);                             /* GameAppUi.ParseStage; returns out->valid */
int ibuilder_is_boot_stage(const char *line);

/* The app's version and the device's model (« 1.0 (12) », « iPhone17,1 »), given once at launch: one "app" line in
 * Documents/gameapp.decisions.tsv, and the launch lines carry them, so a shared journal says where it comes from.  Returns 0. */
int ibuilder_set_journal_context(const char *documents_dir, const char *app_version, const char *device_model);
/* Decide what a launch does (ReportInterruptedRunIfAny + the auto-run branches of ViewDidLoad) from the files in Documents.  Performs their file effects (marker removed, killed note,
 * one-shot args renamed to .done, withdrawn boot requests) and returns JSON:
 *   {"interrupted":bool, "action":{"kind":"nothing"|"run"|"continue"|"boot_only", ...}, "notes":["line for the screen's log", ...]}
 * "run" carries "request":"chain-only"|"boot-only"|"extraction" and, for an extraction, keys/base/update/out/flag; "continue" carries game, stage, why. */
int ibuilder_decide_launch(const char *documents_dir, const char *current_build, int cannot_run_here, const char *framework_path, const char *flat_dir, char *buf, int cap);
/* The interrupted-run marker of BeginRun / Finish. */
int ibuilder_begin_run(const char *documents_dir, const char *game, int boot_only);          /* writes gameapp.running, consumes gameapp.args; 0 ok, IBUILDER_E_IO the boot-only request
                                                                                             * could not be written (ibuilder_last_error()), IBUILDER_E_BAD_ARG a NULL documents_dir */
void ibuilder_finish_run(const char *documents_dir);                                         /* removes gameapp.running */

/* ---- log rotation (LogWindow): the last 10 minutes of every log file -------------------------------------------------------------------------------- */
int ibuilder_logs_mark(const char *documents_dir, int64_t now_epoch_secs);                   /* record each log file's length (every 30 s) */
int ibuilder_log_trim(const char *documents_dir, const char *name, int64_t now_epoch_secs);  /* 1 trimmed, 0 nothing to drop */

/* ---- a Switch 2 package's cover (the head of the .nup only) ------------------------------------------------------------------------------------------ */
/* The icon of the .nup at nup_path and the title it names the game by, for a library cover before any build.  Reads ONLY the head of the file: the 0x80-byte superblock, the table of
 * contents (15 MB for the real Ocarina package's 372,587 files, which is 25.6 GB long), the application package's meta block (the NACP and the icons, some kilobytes) and the
 * NPDMs (a few kilobytes each): no game file, no zstd frame of the content.  A NUP is not encrypted: no prod.keys are needed and none is read.  The icon is the one the build writes to
 * extract/icon.jpg for that package (the icon record, else the en-US localized one, else the first localized one); the package is the base game, else the first (the build's own choice
 * for application data).  Safe to call from any thread, one call at a time per file; a few milliseconds to a few hundred (the table of contents is parsed whole).
 *
 * Returns the icon's length in bytes:
 *   > 0                  the icon.  It is copied into buf when it fits (the result is <= cap); when it is larger NOTHING is written, and the caller calls again with a buffer of that
 *                        size.  The bytes are the image as stored (a JPEG, in every package seen), not NUL-terminated.
 *   0                    the package carries no icon (the real Ocarina of Time package carries none: its meta block has the NPDM and three small records, no NACP and no icon).
 *   IBUILDER_E_NUP       not a readable package; ibuilder_last_error() says why (never a crash, whatever the damage).
 *   IBUILDER_E_BAD_ARG   a NULL path, a negative cap, or a NULL buf with a cap > 0.  (buf NULL and cap 0 asks only for the length.)
 *   IBUILDER_E_PANIC     a panic was caught (debug builds; a release build aborts).
 * *title_id (when not NULL) is set whenever the result is >= 0: the program ID the build names the game by (the title ID of Documents/games/<id>/), or 0 when the file does not say. */
int ibuilder_nup_icon(const char *nup_path, uint8_t *buf, int cap, uint64_t *title_id);

/* ---- HyperExperimentalFlags: the per-game acceleration switches (contracts/hyper_abi.h) ----
 * One flag word per game, in Documents/games/<title id>/hyperflags.tsv.  The Rust core owns the
 * file format: the app lists the toggles with ibuilder_flags_catalogue, reads with _load and writes
 * with _save, so an unknown bit written by a newer build survives a round trip.
 *   _load: 0 ok (no file = the guaranteed core, 0), IBUILDER_E_BAD_ARG (NULL), IBUILDER_E_IO (the
 *          file exists but is damaged or unreadable; ibuilder_last_error() says why).
 *   _save: 0 ok, IBUILDER_E_BAD_ARG, IBUILDER_E_IO.
 *   _catalogue: "0x00000080<TAB>HYPER_EXP_MTL_BINDLESS_TIER2" per toggle, then HYPER_EXP_DEFAULT;
 *          returns the length needed (the usual buf/cap protocol).
 *   _cache_dir: "classic_v1" or "bindless_v1" for a flag word: the shader cache sub-directory.
 *   _engine_env: the engine switches a flag word turns on, one "DM_NAME=value" line per switch,
 *          empty when the flag has no proven engine switch yet (docs/ENGINE-ACCEL.md). The app
 *          sets exactly these before the host starts and lists the rest as unwired.
 *   _statuses: one "0x00000080<TAB>HYPER_EXP_...<TAB>wired|pending|discarded<TAB>reason" line per
 *          flag: the verdict the UI prints ("câblé", "à câbler", "écarté : <raison>"). A discarded
 *          flag is a dated decision (docs/ENGINE-ACCEL.md §0) and sets no switch, ever. */
int ibuilder_flags_load(const char *game_dir, uint32_t *out_flags);
int ibuilder_flags_save(const char *game_dir, uint32_t flags);
int ibuilder_flags_catalogue(char *buf, int cap);
int ibuilder_flags_cache_dir(uint32_t flags, char *buf, int cap);
int ibuilder_flags_engine_env(uint32_t flags, char *buf, int cap);
int ibuilder_flags_statuses(char *buf, int cap);

/* ibuilder_nup_icon for a package that is not a local file (a .nup on the NAS, read over SFTP: app patch 0084): the same answer, the same buffer protocol; the bytes are asked of `read`
 * (offset, buffer, length -> how many bytes were read, 0 at the end, < 0 a failure) at the offsets the head needs, on the calling thread, inside this call.  `size` is the package's length.
 * IBUILDER_E_BAD_ARG also for a NULL read. */
typedef int64_t (*ibuilder_nup_read_fn)(void *ctx, uint64_t offset, uint8_t *buf, int len);
int ibuilder_nup_icon_read(ibuilder_nup_read_fn read, void *ctx, uint64_t size, uint8_t *buf, int cap, uint64_t *title_id);

/* ---- DirectArchive for .nsp / .xci: the RomFS mounted, not extracted (contracts/hyper_abi.h, seam 1) ----
 * A DMROMFS2 image (index only, the data region a hole) beside a DMSRC002 sidecar that names the
 * container RELATIVE to the Documents root (IBUILDER_DOCS_ROOT, else $HOME/Documents) and maps the
 * image onto the programme's logical RomFS (decrypted, LZ4-decoded, base + update merged).
 *   _set_keys: loads prod.keys for this process (0, IBUILDER_E_BAD_ARG, IBUILDER_E_IO).  The keys stay
 *          in the Rust heap: never logged, never in a sidecar, never handed to the engine.
 *   _write: the image + sidecar for `container` (+ `update_container` when not NULL, the same path
 *          for a SuperXCI); paths absolute inside, or relative to, the Documents root.  0 and the
 *          report line in buf, or IBUILDER_E_BAD_ARG / IBUILDER_E_IO and the reason in buf (a solid
 *          .ncz is refused: it has no random access; a container outside Documents is refused).
 *   ibuilder_hyper_fs_ops: the process's `const hyper_fs_ops_t *` (static), to hand to the host's
 *          dm_romfs_set_fs_ops BEFORE the in-process boot (engine-patches/0550).  Typed void here so
 *          this header does not depend on hyper_abi.h. */
int ibuilder_direct_set_keys(const char *prod_keys_path);
int ibuilder_direct_write(const char *container, const char *update_container, const char *image, char *buf, int cap);
const void *ibuilder_hyper_fs_ops(void);
/* ---- DLC (add-on content) of a .nsp / .xci / .nsz game, docs/DLC.md ----
 *   ibuilder_dlc_inspect: the add-on contents a container holds (the keys of ibuilder_direct_set_keys), for the game sheet's DLC list.  One line per add-on content,
 *          "title_id TAB application TAB version TAB romfs_bytes TAB status LF": 16-hex DLC title id, 16-hex application it belongs to (its meta's: compare with the game's),
 *          "1.0.0" or "-", RomFS length (0 when unreadable), "ok" or the reason.  Headers and metas only, never the data.  The usual buf/cap protocol: the length the whole text needs
 *          (0 and an empty buf: no add-on content), IBUILDER_E_BAD_ARG, or IBUILDER_E_IO with the reason in buf and ibuilder_last_error().  The build takes the DLC through the config key `nsp_dlc` (`|`-separated paths) and writes
 *          Documents/games/<title id>/aoc/<index>.img. */
int ibuilder_dlc_inspect(const char *container, char *buf, int cap);
/*   ibuilder_dlc_import: late DLC import without a rebuild: the container's add-ons of title_id become full images in
 *          documents/games/<title_id>/aoc/<index>.img (read at the next boot); other indices untouched. Keys loaded.
 *          Returns how many DLC were written, or a negative code with the reason in buf. */
int ibuilder_dlc_import(const char *container, const char *documents, const char *title_id, char *buf, int cap);
/*   ibuilder_content_meta: what a .nsp / .xci / .nsz / .xcz says it is, from its content metas (CNMT), for the library's import list when the file name carries no [0100…] id.
 *          One line per meta, "title_id TAB kind TAB version TAB application TAB source LF": the meta's own 16-hex title id, "application" / "patch" / "addon" (or the type byte,
 *          "0x83"...), the raw version in decimal (an update's release is version >> 16), the 16-hex application it belongs to, "meta" (its extended header named it) or
 *          "convention" (patch id & ~0xFFF, add-on id & ~0xFFF - 0x1000).  The container and NCA headers and each meta NCA's small section only, never a programme or a RomFS;
 *          a meta the loaded keys cannot decrypt is left out (0 and an empty buf: none could be read).  The usual buf/cap protocol: the length the whole text needs,
 *          IBUILDER_E_BAD_ARG, or IBUILDER_E_IO (no keys loaded with ibuilder_direct_set_keys, an unreadable or unknown container) with the reason in buf and ibuilder_last_error(). */
int ibuilder_content_meta(const char *container, char *buf, int cap);

/* ---- Réseau local (HyperForge LAN, crates/hc-forge-lan): the client side, for Réglages › Sources ----
 * Opt-in on the app side, ONE address (the one given: `host:port`), no discovery, no multicast.  IBFL0001 has no authentication and no encryption.  Blocking calls: run them on a worker thread.
 *
 * ibuilder_lan_list_cancellable      HELLO + LIST.  Fills buf with one game per line, "title_id TAB name TAB version TAB payload TAB size LF" (a tab or line break inside a field is
 *                                    replaced by a blank), NUL-terminated; returns the length the whole text needs (more than cap-1 means it was cut).
 * ibuilder_lan_download_cancellable  HELLO + LIST + GET into <dest_dir>/<TitleID>/<payload>.part, renamed once the SHA-256 announced by LIST matches; a .part left by a cut connection is
 *                                    resumed (a complete one, or a finished file already there, is hashed instead of fetched).  On 0, out_path receives the finished file's path.
 * cancel (both): NULL (never cancelled) or points to an int, valid for the whole call, that the caller sets to non-zero from another thread.  It is looked at every 50 ms or so at every
 *   step: the name resolution and TCP connect, the HELLO exchange, LIST, between and inside the chunks (a blocked read is cut by shutting the socket down), and between the 1 MiB blocks
 *   of every hash; the call then returns IBUILDER_E_CANCELLED promptly (the .part stays for a later call).  A flag already set returns at once without connecting.
 * Return codes (both): >= 0 as above; IBUILDER_E_CANCELLED (stopped through cancel; only when the cancel caused the failure: a real failure that came with it keeps its own code);
 *   IBUILDER_E_IO for anything else: the server cannot be reached or answers wrongly, unknown title, a disk error (e.g. no space left), a SHA-256 mismatch, a different file already at the
 *   final path (ibuilder_last_error() says which); IBUILDER_E_BAD_ARG for a NULL argument or a negative cap / a NULL buffer with cap > 0; IBUILDER_E_PANIC for a caught panic.
 * ibuilder_lan_list / ibuilder_lan_download: the same with cancel NULL (kept for older callers). */
int ibuilder_lan_list(const char *addr, char *buf, int cap);
int ibuilder_lan_list_cancellable(const char *addr, int *cancel, char *buf, int cap);
int ibuilder_lan_download(const char *addr, const char *title_id, const char *dest_dir, char *out_path, int cap);
int ibuilder_lan_download_cancellable(const char *addr, const char *title_id, const char *dest_dir, int *cancel, char *out_path, int cap);

/* ---- Export as an IPA (docs/EXPORT-LIVECONTAINER.md): a built game as <Name>.ipa, importable by SideStore, AltStore and LiveContainer ----
 * The IPA is this app's bundle made into the game's own player (bundle id dev.ibuildernx.game.<title id>, the game's name and icon) with the built game inside:
 * Frameworks/DmGameProbe.framework, ExportedGame/ (manifest, rewritten modules, shader library, the game's files or their descriptor).  Every Mach-O is signed again.
 *   flags IBUILDER_EXPORT_IDENTITY: sign every Mach-O through `sign` (the app's zsign and the .p12 of its Keychain: this library never sees a certificate or a passphrase);
 *          without it the signature is ad hoc (ibuilder-sign, entitlements reduced to the memory ones).  A signer that refuses (no certificate...) fails the export: no silent fallback.
 *   full_image: a DMROMFS1 file written by ibuilder_export_full_image (key free, as big as the game's files); NULL: a DirectArchive image travels as its index + descriptor
 *          (the container and, for .nsp/.xci, prod.keys must then be in the player's Documents), a full image already on disk is shipped whole.
 *   free_bytes: free space on the volume of out_dir, or < 0 when unknown; the export refuses to start without the room (the IPA + the Mach-Os it stages + 64 MiB).
 * Return values: 0 ok, IBUILDER_E_BAD_ARG, IBUILDER_E_IO (the reason in buf and ibuilder_last_error()).  A buffer longer than cap is cut (the usual protocol).
 *   _plan: key=value lines (ipa, bundle_id, app, game, shaders, romfs, total, needed, files, romfs_kind full|descriptor1|descriptor2, romfs_image_len, containers, shaders_omitted, total_with_shaders, total_without_shaders) then `warning: ...`.
 *   _full_image: the game's files as a full image at `image`, read through the container the descriptor names (the keys of ibuilder_direct_set_keys); cancelled by ibuilder_export_cancel.
 *   _ipa: writes <out_dir>/<Name>.ipa; buf gets ipa=, size=, bundle_id=, entries=, one `signed<TAB>entry<TAB>identifier<TAB>mode` per Mach-O, `warning: ...` lines. */
#define IBUILDER_EXPORT_IDENTITY     0x1u
#define IBUILDER_EXPORT_KEEP_BRIDGE  0x2u  /* keep RyujinxShaderBridge.framework (~35 MB): only a build needs it */
#define IBUILDER_EXPORT_NO_SHADERS   0x4u  /* « sans les shaders »: the shader library (ExportedGame/pack, 11 GB for Ocarina of Time) stays out of the IPA; only its small tables travel
                                            * (ExportedGame/shader-tables/) and the manifest says `shaders absent`: the player needs the game's <id>.shaders.tar in its Documents before it can play.
                                            * _plan keeps weighing both ways (shaders_omitted, total_with_shaders, total_without_shaders), whichever this flag says. */
#define IBUILDER_EXPORT_CUSTOM_ENTITLEMENTS 0x8u  /* honor the 3 memory-entitlement bits below instead of auto-filtering */
#define IBUILDER_EXPORT_ENT_INCREASED_MEM   0x10u /* com.apple.developer.kernel.increased-memory-limit */
#define IBUILDER_EXPORT_ENT_EXTENDED_VA     0x20u /* com.apple.developer.kernel.extended-virtual-addressing */
#define IBUILDER_EXPORT_ENT_DEBUG_MEM       0x40u /* com.apple.developer.kernel.increased-debugging-memory-limit */
#define IBUILDER_EXPORT_NO_ROMFS            0x80u /* « sans RomFS.img »: omit RomFS.img from the IPA (player prompts for RomFS.img in Documents) */
#define IBUILDER_EXPORT_TARGET_TVOS         0x100u /* « pour Apple TV »: the player is a standard tvOS package (its Info.plist claims AppleTVOS, device family 3, landscape), written as <Name>-tvOS.ipa, its manifest saying `platform tvos`: sideloaded on the TV itself or loaded by TVContainer */

typedef struct ibuilder_export_options {
    uint32_t struct_size;               /* sizeof(ibuilder_export_options) */
    const char *app_bundle;             /* the running .app */
    const char *documents_dir;          /* Documents: the framework, extract/, profile.tsv, games/<id>/ the build left */
    const char *out_dir;                /* where <Name>.ipa goes (Documents/Exports) */
    const char *title_id;
    const char *game_name;
    const char *shader_pack;            /* the game's shader library folder, inside Documents (shaders/<cache>/<id>) */
    const char *full_image;             /* see above; may be NULL */
    const char *icon_2x;                /* 120 px PNG of the game's cover, or NULL */
    const char *icon_3x;                /* 180 px PNG, or NULL */
    uint32_t flags;
    ibuilder_sign_fn sign;              void *sign_user;       /* IBUILDER_EXPORT_IDENTITY: the app's signer (gameapp_sign) */
    ibuilder_log_fn log;                void *log_user;        /* may be NULL */
    ibuilder_progress_fn progress;      void *progress_user;   /* may be NULL; text is the phase (signature, archive), fraction 0..1 */
    int64_t free_bytes;
    const char *expected_framework_id;  /* the framework id the app expects now (HyperBuild.plist's with the ACTIVE OTA host folded in), or NULL: the bundle's own */
    const char *host_sha;               /* the OTA host the game was assembled with, or NULL: the bundled host (written to the manifest) */
    const char *host_label;
    const char *icon_tv;                /* 400x240 PNG of the game's cover for the TV home screen, or NULL (tvOS export only) */
    const char *icon_tv_2x;             /* its 800x480 @2x, or NULL */
    const char *topshelf;               /* 1920x720 Top Shelf banner, or NULL */
    const char *topshelf_wide;          /* 2320x720 wide Top Shelf banner, or NULL */
} ibuilder_export_options;

int ibuilder_export_plan(const ibuilder_export_options *o, char *buf, int cap);
int ibuilder_export_ipa(const ibuilder_export_options *o, char *buf, int cap);
int ibuilder_export_full_image(const char *documents_dir, const char *image, ibuilder_log_fn log, void *log_user,
                               ibuilder_progress_fn progress, void *progress_user, char *buf, int cap);
void ibuilder_export_cancel(void);
void ibuilder_export_reset_cancel(void);
/* 1 while an export is running and ibuilder_export_cancel() has been called, else 0 (polled by the C zsign shim during signing). */
int ibuilder_export_is_cancelled(void);
/* The title id (upper case) of the game the last build left in Documents (profile.tsv): the one game that can be exported.  0 and the id in buf, IBUILDER_E_IO when nothing was built. */
int ibuilder_export_built_game(const char *documents_dir, char *buf, int cap);

/* ---- NAS (SFTP, crates/ibuilder-sftp: russh, pure Rust): Réglages > Sources.  Opt-in on the app side, ONE host:port, the one given.  The server's key is read first WITHOUT logging in
 * (ibuilder_sftp_hostkey) and the user trusts it; every other call takes that fingerprint and refuses another key BEFORE the password or the private key is used.  The secret is read for the call,
 * wiped when it ends and is in no error text.  auth_kind is "password" (secret = the password) or "key" (secret = the private key as text, passphrase = its passphrase or NULL).  Blocking: run them
 * on a worker thread.
 *
 * ibuilder_sftp_hostkey   Fills buf with "SHA256:<base64> TAB <algorithm>"; returns the length the whole text needs.
 * ibuilder_sftp_list      Fills buf with "root TAB <folder as the server names it> LF", an optional "note TAB <text> LF", then one "file TAB <path under the folder> TAB <size> TAB <full remote path> LF" per
 *                         regular file of the folder and of its direct subfolders (200 at most, NAS system folders and hidden files left out).  folder NULL or "" is the login folder.  Returns the length needed.
 * ibuilder_sftp_download  Copies remote into part (a .part file, continued where it stops when it is already there; the caller renames it).  cancel is NULL or points to an int the caller
 *                         sets to 1 from another thread to stop it (IBUILDER_E_SFTP_CANCELLED, the part stays).  0 on success.
 * All three: IBUILDER_E_BAD_ARG (a NULL argument, a port outside 1..65535, an auth_kind that is neither), IBUILDER_E_SFTP_HOSTKEY, IBUILDER_E_SFTP_AUTH, IBUILDER_E_IO (anything else, ibuilder_last_error() says what). */
int ibuilder_sftp_hostkey(const char *host, int port, char *buf, int cap);
int ibuilder_sftp_list(const char *host, int port, const char *user, const char *auth_kind, const char *secret, const char *passphrase, const char *pinned, const char *folder, char *buf, int cap);
int ibuilder_sftp_list_dirs(const char *host, int port, const char *user, const char *auth_kind, const char *secret, const char *passphrase, const char *pinned, const char *folder, char *buf, int cap);
int ibuilder_sftp_download(const char *host, int port, const char *user, const char *auth_kind, const char *secret, const char *passphrase, const char *pinned, const char *remote, const char *part, int *cancel);

/* ibuilder_sftp_upload    Sends the local file to the remote path (the folders above it are created): the bytes go to "<remote>.part", renamed once whole (an old file is replaced only then); a part left
 *                         by a cut connection or a cancel is continued after its last 64 KB were compared with the local file (a part that does not match starts again).  cancel as for the download;
 *                         progress is NULL or points to two int64 kept up to date (bytes done, bytes total).  prod.keys, title.keys, certificates (.p12 .pfx .pem .key) and .mobileprovision are
 *                         refused by name (IBUILDER_E_IO), whatever the destination.  0 on success, IBUILDER_E_SFTP_PERMISSION, IBUILDER_E_SFTP_NOSPACE, IBUILDER_E_SFTP_CANCELLED, or the codes above. */
int ibuilder_sftp_upload(const char *host, int port, const char *user, const char *auth_kind, const char *secret, const char *passphrase, const char *pinned, const char *local, const char *remote, int *cancel, int64_t *progress);

/* ---- Covers before the download (crates/ibuilder-ffi remote_cover.rs): the icon of a game that is only on a source, read from the head of its file.  .nup: no key (the package's meta block);
 * .nsp .xci (.nsz .xcz with a plain control NCA): the control NCA only (a few hundred KB), decrypted with prod.keys (keys_path; NULL: not read).  Per game at most `budget` bytes are read (0 or less:
 * 4 MiB) through aligned blocks and ranged reads; past it the answer is "budget" and the app uses the generated cover.  items is one game per line, "key TAB remote TAB size TAB ext LF" (key: the
 * cover's file name without extension, no slash; remote: the full remote path (SFTP) or the title id (LAN); ext: nsp, xci, nsz, xcz or nup).  Each cover found is written to <out_dir>/<key>.jpg.
 * buf gets one line per game, "key TAB status TAB bytes read TAB requests TAB title id TAB message LF", status being icon, none (no icon in the package, said why), keys (prod.keys needed), budget,
 * failed.  Returns the length the whole text needs, or a negative code when the session itself could not be opened (SFTP: IBUILDER_E_SFTP_HOSTKEY / _AUTH / IBUILDER_E_IO).  cancel as above:
 * looked at before each game and before each ranged read.  A cancel is NOT an error code: the call stops and returns the text of the games finished before it (their covers stay
 * written); the game being read when it came has no line (read it again later, as a game the cancel came before), and the games after it have none either.  Key material is never
 * printed or put in a result.
 * ibuilder_sftp_covers    one SFTP session for the whole list (same arguments and guarantees as the other ibuilder_sftp_*).  A ranged read under way when cancel is set ends first.
 * ibuilder_lan_covers     HyperForge LAN: ranged GETs on one connection; no login (the protocol has none).  Every step stops within about 50 ms of cancel being set, not after the 60 s
 *                         read timeout: the connect (name, TCP, HELLO; the call then returns the empty list, 0, as a cancel before the first game does) and every ranged GET, a
 *                         response that stalls half received included (the connection is shut down under the read).
 * ibuilder_local_covers   Game files in a folder the app can read but has not copied (a share the Files app mounted): "remote" is the absolute path, read with positioned reads, so only the head is
 *                         touched.  The caller holds any security scope for the call. */
int ibuilder_sftp_covers(const char *host, int port, const char *user, const char *auth_kind, const char *secret, const char *passphrase, const char *pinned, const char *items, const char *keys_path, const char *out_dir, int64_t budget, int *cancel, char *buf, int cap);
int ibuilder_lan_covers(const char *addr, const char *items, const char *keys_path, const char *out_dir, int64_t budget, int *cancel, char *buf, int cap);
int ibuilder_local_covers(const char *items, const char *keys_path, const char *out_dir, int64_t budget, int *cancel, char *buf, int cap);

/* ---- Mods et cheats (crates/ibuilder-mods, `manage`): the game sheet's side.  Nothing here applies a mod: stage 2 applies the code patches, the boot the RomFS files and the cheats, both
 * reading the store these calls write (<docs>/games/<TITLE ID>/mods/<mod>/{romfs,exefs,cheats} and mods.tsv).  title_id is 16 hex digits.
 *
 * ibuilder_mods_list    One row per line: "mod TAB name TAB on TAB romfs files TAB code patch files TAB cheat files TAB bytes", each followed by its "patch TAB mod TAB block TAB on" and
 *                       "cheat TAB mod TAB section TAB on" rows.  Returns the length the whole text needs (more than cap-1 means it was cut).
 * ibuilder_mods_set     kind is "mod", "patch" or "cheat"; name is the patch block or cheat section (NULL for a mod); on is 0 or 1.  0, or IBUILDER_E_IO (ibuilder_last_error() says why).
 * ibuilder_mods_delete  The mod's files and its rows of mods.tsv.  0, or IBUILDER_E_IO.
 * ibuilder_mods_import  A .zip file or a folder (Atmosphere, Ryujinx/yuzu and loose layouts; only what belongs to this game is kept).  0 and "mod TAB name" / "kept TAB n" / "note TAB text"
 *                       lines in report, or IBUILDER_E_IO and the reason in report.  Blocking: run it on a worker thread.
 * ibuilder_mods_rebuild_needed  1 when the enabled mods' code patches differ from what the last build applied (mods.applied), else 0; IBUILDER_E_BAD_ARG for a bad argument. */
int ibuilder_mods_list(const char *docs, const char *title_id, char *buf, int cap);
int ibuilder_mods_set(const char *docs, const char *title_id, const char *kind, const char *mod, const char *name, int on);
int ibuilder_mods_delete(const char *docs, const char *title_id, const char *mod);
int ibuilder_mods_import(const char *docs, const char *title_id, const char *path, char *report, int cap);
int ibuilder_mods_rebuild_needed(const char *docs, const char *title_id);

/* ---- the engine host's over-the-air update (docs/HOST-OTA.md) ----
 * The host (host-prebuilt.dylib) can be replaced by a signed .ibhost pack WITHOUT a new IPA, as long as nothing the app produces or reads changes: the pack's shader chain id must be the
 * one this app's stage 3 produces, its ABI and the symbols the app resolves must match, and the app build must be inside its range.  NO key is pinned in the library: a pack (IBHOST02) carries
 * the Ed25519 key of its publisher, covered by its signature, and who may provide an engine is the USER's choice, taken on first use (like SSH): the app keeps the list of trusted publishers in the
 * Keychain and passes it, as JSON, in `trusted` to every call that needs it (NULL, empty or unreadable = nobody is trusted: fail closed).  A pack from an unknown publisher is never installed:
 * ibuilder_host_assess gives the fingerprint to show, the app asks "Faire confiance à cet éditeur ?", and only a yes adds the publisher to its list (ibuilder_host_trust_add) before the install.
 * Packs are verified in full before anything is written, and signed in the app with the user's certificate through `sign` (gameapp_sign).  Hosts live in Documents/engine/hosts/<sha256>/ with
 * their publisher's fingerprint; the bundled host is the permanent fallback and needs no trust.  A host whose publisher is no longer trusted stays listed but cannot be activated, and the active one
 * is dropped at the next resolve.  A new host is on trial until a game session with it ends normally; two abnormal ends in a row roll it back to the last confirmed trusted host (or the bundled one).
 * Nothing changes while a build or a game runs.
 *
 * Every call that reports a reason returns IBUILDER_E_HOST (-8) with the reason, in French, in buf (and in ibuilder_last_error()), or IBUILDER_E_HOST_UNTRUSTED (-9) when the cause is an untrusted publisher. */
#define IBUILDER_E_HOST            (-8)
#define IBUILDER_E_HOST_UNTRUSTED  (-9)  /* ibuilder_host_install / _activate: the publisher is not (or no longer) trusted; nothing was written */
typedef struct ibuilder_host_app {
    uint32_t struct_size;               /* sizeof(ibuilder_host_app) */
    uint32_t platform;                  /* 0 iOS device, 1 simulator */
    uint64_t build;                     /* CFBundleVersion as an integer (yyyymmddhhmm) */
    const char *chain;                  /* the shader chain this app's stage 3 produces: shader_chain of HyperBuild.plist */
} ibuilder_host_app;
/* The list of trusted publishers, as the app keeps it: {"format":"ibpublishers/1","publishers":[{"name","fingerprint":"ed25519:<64 hex = SHA-256 of the key>","key":"<64 hex or empty>","added":<epoch>}]}.
 * trust_list returns it as the library reads it (only coherent entries survive); trust_add takes the user's name and the 64 hex of the public key or the FULL fingerprint (an abbreviated one is
 * refused); trust_remove takes the full fingerprint.  add / remove write the new JSON in buf and return 0, or IBUILDER_E_HOST with the reason.  list returns the length the text needs. */
int ibuilder_host_trust_list(const char *list_json, char *buf, int cap);
int ibuilder_host_trust_add(const char *list_json, const char *name, const char *key_or_fingerprint, char *buf, int cap);
int ibuilder_host_trust_remove(const char *list_json, const char *fingerprint, char *buf, int cap);
/* The whole card as JSON: active, max_kept, disk_bytes, trusted_count, app_chain, last_rollback (kind crash|incompatible|corrupt|untrusted), entries[] (id = sha256 or "bundled", status
 * active|confirmed|pending|rolled_back, status_reason, chain, engine_base, installed_at, size, pinned, publisher = full fingerprint, publisher_name, publisher_trusted, usable, disabled_reason, deletable)
 * and events[].  Returns the length the text needs (the usual protocol). */
int ibuilder_host_state(const char *docs, const ibuilder_host_app *app, const char *trusted, char *buf, int cap);
/* The host a build must graft the game onto: the active OTA host's path, else bundled_path.  Re-checks trust, compatibility, presence and hash; falls back by itself (and records why). */
int ibuilder_host_resolve(const char *docs, const ibuilder_host_app *app, const char *trusted, const char *bundled_path, char *buf, int cap);
/* What the app asks of the engine (contracts/host-surface.tsv, built in) against what the dylib at dylib_path EXPORTS, read from its export trie without loading it.
 * One line per contract symbol: "symbol TAB live(0/1) TAB exported(0/1) TAB note LF".  Exported is not "works" (a symbol can be a stub).  Returns the length the text needs;
 * IBUILDER_E_HOST when the file is unreadable or not an arm64 dylib (ibuilder_last_error() says why). */
int ibuilder_host_surface(const char *dylib_path, char *buf, int cap);
/* base_framework_id (HyperBuild.plist) with the active host folded in; reads the active pointer only.  Returns the length the text needs. */
int ibuilder_host_framework_id(const char *docs, const char *base_framework_id, char *buf, int cap);
/* What a .ibhost is, WITHOUT writing anything: authentic (signed by the key it carries), compatible with this app, not already kept.  buf gets the JSON: publisher (full fingerprint), publisher_short,
 * publisher_groups (8 groups of 8 hex, for the question), publisher_key (hex), trusted, trusted_name, others_trusted (how many OTHER publishers are trusted: a stronger warning when > 0), lookalike
 * (name of a trusted publisher whose fingerprint looks like this one), sha, title, version, created, label, engine_base, engine_series, chain, platform, size.  0 or IBUILDER_E_HOST (bad signature, the
 * old key-less IBHOST01 format, a chain that needs an app update, ...); an unknown publisher is NOT an error here. */
int ibuilder_host_assess(const char *docs, const ibuilder_host_app *app, const char *trusted, const char *pack_path, char *buf, int cap);
/* Verify, gate, require a trusted publisher, sign (sign = gameapp_sign, same contract as ibuilder_sign_fn) and keep a .ibhost; activate != 0 makes it the active host, on trial.
 * 0, IBUILDER_E_HOST_UNTRUSTED (unknown publisher: ask first) or IBUILDER_E_HOST. */
int ibuilder_host_install(const char *docs, const ibuilder_host_app *app, const char *trusted, const char *pack_path, ibuilder_sign_fn sign, void *sign_user, int activate, char *buf, int cap);
/* Make id (a sha256, or "bundled") the active host, older or newer.  Refused while a build or a game runs, for a version this app can no longer use and (IBUILDER_E_HOST_UNTRUSTED) for a host whose publisher
 * is not trusted; "bundled" always works.  0 or IBUILDER_E_HOST. */
int ibuilder_host_activate(const char *docs, const ibuilder_host_app *app, const char *trusted, const char *id, char *buf, int cap);
int ibuilder_host_pin(const char *docs, const char *id, int on);                              /* a pinned version is never removed automatically; 0 or IBUILDER_E_HOST */
int ibuilder_host_delete(const char *docs, const char *id, char *buf, int cap);              /* never the active or the bundled host; refused while running; 0 or IBUILDER_E_HOST */
int ibuilder_host_set_max_kept(const char *docs, int n);                                      /* 1..10, default 3; returns the value in force */
/* At launch, with the verdict of ibuilder_classify_previous_run_exit (0..5, -1 for none): 0 nothing to say, 1 the active host was rolled back (buf says why), 2 it is now confirmed. */
int ibuilder_host_reconcile(const char *docs, const ibuilder_host_app *app, const char *trusted, int previous_code, char *buf, int cap);

/* ---- « Préparer les shaders » (docs/SHADERS-PREPARE.md): a built game's Metal libraries compiled BEFORE its first session, so that Metal's compile cache already holds them when the engine asks.
 * The compile stays on the app's side (a callback: the engine host is never loaded into the app for this); the plan, the order (what was played, what the playtests saw, the seed list, the rest),
 * the workers (QoS, heat, memory), the pause / cancel and the resume (Documents/games/<ID>/prepare.tsv) are here.  Pipelines are not prepared: the engine builds them while the game runs. */
#define IBUILDER_E_PREPARE         (-10)  /* ibuilder_prepare_start: no compile function registered, or nothing to prepare (the reason, in French, is in ibuilder_last_error()) */
/* Compile one library for Metal's cache: text is len bytes of Metal source named name; flags bit 0 = compile for size (the engine's DM_MTL_OPT_SIZE, on by default).  Write the milliseconds the compile
 * took into *ms and return 0, or return another value and the reason in err (err_cap bytes).  Called from the worker threads, at their QoS, possibly several at once. */
#define IBUILDER_PREPARE_COMPILE_SERVICE_DIED 3  /* a compile function's return value: the compiler SERVICE died (MTLCompilerService, an XPC connection interrupted or invalid), not "this source is wrong": the library is marked failed for this stamp, never retried, and the run pauses ~2 s so the service can restart */
typedef int (*ibuilder_prepare_compile_fn)(void *user, const char *name, const void *text, uint64_t len, uint32_t flags, double *ms, char *err, int err_cap);
void ibuilder_prepare_set_compiler(ibuilder_prepare_compile_fn f, void *user);   /* NULL removes it; once at launch */
/* What a run would do for title_id (16 hex), without compiling: JSON {title, chain, total, in_pack, groups{played,seen,seed,learned,rest}, pipelines, prepared, done_cap_mib, start{total, done_cap_mib}, huge_skipped, huge_skipped_mib, huge_named, nothing}.
 * prepared: libraries a past run prepared under this stamp (ibuilder_prepare_stamp: OS, engine, compile options; not the app build) and level.  done_cap_mib: a WHOLE-pack run finished (0: no cap hit, n: finished at the n MiB cap), else null.
 * start: the « Début du jeu » scope (played + seen groups): total = its libraries, done_cap_mib = same meaning, for a run of that scope that covered them all, else null.  huge_skipped / huge_skipped_mib: libraries over 1 MiB that no list names (no S / C / R / M row, not seen, not played), left out of total and never compiled; huge_named: ones over 1 MiB that a list names (kept).  total is in IMPORTANCE order, most important first; a run compiles it backwards.  nothing: why there is nothing to prepare (a French sentence), else null.  Returns the length the JSON needs. */
int ibuilder_prepare_plan(const char *docs, const char *shaders_root, const char *title_id, const char *chain, const char *stamp, int size_level, char *buf, int cap);
/* Start the preparation: 0, IBUILDER_E_BUSY (a run is under way, or a game runs in this process), IBUILDER_E_PREPARE, IBUILDER_E_BAD_ARG.  cap: libraries at most (0: no limit); cap_mib: MiB of
 * SOURCE at most (0: 700; Metal's compile cache is a ring of about 1 GiB per app, an entry is about as big as its source and the game compiles some libraries itself; INT_MAX: none).  The run keeps the most important libraries that fit and compiles them from the least to the most important, so the start of the game is the newest in that FIFO ring; workers 1..8 (0: 2);
 * qos 0 background, 1 utility, 2 default; flags bit 0 = compile for size, bit 4 (16) = scope « Début du jeu » (only the played + seen groups; IBUILDER_E_PREPARE when the game has neither;
 * such a run never marks the whole pack as prepared), bit 5 (32) = « Mode doux » (see ibuilder_prepare_set_cooling), bit 6 (64) = « Pause quand l'iPhone chauffe » (see ibuilder_prepare_set_heat_pause).  Existing callers pass neither bit: nothing changes.  Resumes where an earlier run stopped; a finished run is replaced. */
int ibuilder_prepare_start(const char *docs, const char *shaders_root, const char *title_id, const char *chain, const char *stamp, int cap, int cap_mib, int workers, int qos, uint32_t flags);
/* The run as JSON: {state: idle|running|paused|done|cancelled|failed, title, total, done, compiled, hit, skipped, failed, ms, elapsed, pipelines, groups, start_begin, start_end, huge_skipped, service_deaths, workers, message, compiler, log[]}.
 * hit: compiles that took a cache hit's time; total / done count the libraries the run keeps, in COMPILE order (least important first; a repeated source counts done).  The start of the game (played + seen + the boot head + the compute kernels the game uses) is the tail [start_begin, start_end) with start_end == total (both 0: none).  Returns the length the JSON needs. */
int ibuilder_prepare_state(char *buf, int cap);
void ibuilder_prepare_pause(int on);              /* the workers finish the library under way */
void ibuilder_prepare_cancel(void);               /* what is done is kept: the next run goes on from there */
void ibuilder_prepare_set_workers(int n);         /* the player's number of tasks, live (1..8) */
void ibuilder_prepare_set_heat(int thermal_state, int low_performance);   /* every few seconds. The thermal state only counts while heat_pause is on (off by default): then fair runs one worker, serious or worse none. Low performance: one worker either way */
void ibuilder_prepare_set_cooling(int on);        /* « Mode doux », live: one worker at most (the caller runs it at the low QoS). Says nothing about heat: see heat_pause */
void ibuilder_prepare_set_heat_pause(int on);     /* « Pause quand l'iPhone chauffe », live (default off): on, fair runs one worker (also with the Mode doux) and serious or worse none until it cools; off, no thermal state pauses or reduces the run */
/* The stamp for plan / start: "iOS <os_version> fw <framework_id> opts <options_rev>": what makes the compile cache stale (OS, engine, the app's compile options), never the app build.  Returns the length the text needs. */
/* The libraries the engine's boot head needs, to compile again just before the game starts (« Vérification des shaders du démarrage »): JSON {lines, missing, nothing, items[{n, p, o, s}]}.  The head of this game's prewarm lists
 * (Documents/games/<ID>/pso_user.tsv, then the seed pso_manifest.tsv with shader_seen.tsv first, DM_PSO_SEEN_FIRST), as long as DM_PSO_PREPARE_PERCENT makes the host's head (about 600 lines for Ocarina), plus the compute kernels
 * played and seen, each library with its _bx / _bf side libraries; n = library file name, p = file to read (the pack's library image or a loose file), o = offset of the source in it (null: the whole file), s = its size; lines = the
 * lines the head covers, missing = names the lists give that the pack does not hold, nothing = why there is nothing (null otherwise).  The app compiles them itself, with the run's compile function.  Returns the length the JSON needs. */
int ibuilder_prepare_boot_head(const char *docs, const char *shaders_root, const char *title_id, const char *chain, char *buf, int cap);
int ibuilder_prepare_stamp(const char *os_version, const char *framework_id, uint32_t options_rev, char *buf, int cap);
int ibuilder_prepare_clear(void);                 /* forget a run that ended (state: idle); IBUILDER_E_BUSY while it runs */
int ibuilder_prepare_reset(const char *docs, const char *title_id);        /* forget a game's rows: 1 when there was a file, else 0 */

/* ---- profile packs (.ibota, crates/hc-ota `trusted`): game profiles (Documents/games/<TitleID>/game.tsv) in a signed pack, Réglages > Avancé > Packs de profils ----
 * Trusted exactly as the engine host is: against the user's list of publishers (the same Keychain JSON as ibuilder_host_trust_*, passed in `trusted` at every call; NULL, empty or unreadable = nobody:
 * fail closed).  An IBOTA001 pack carries no publisher key, so it is recognised by the key of a trusted publisher that has one (a publisher added by its fingerprint alone cannot be); the public
 * development key hc-ota used to pin is NOT tried (its seed is in the README).  The same key can sign an engine and profiles; removing the publisher from the list withdraws both.
 *   _assess     what the pack is and what installing it would do, nothing written.  Returns the length the JSON needs: {"title","version","publisher_name","publisher","publisher_short",
 *               "profiles":[{"title_id","version","display_version","size","action":"create|replace|unchanged|refused","existing"?,"why"?}],"refused":n,"installable":bool}.
 *   _install    verifies again, installs atomically (all or nothing: an installed profile that is newer refuses the whole pack) and records the install in Documents/profile-packs.json.  0 and the
 *               record as JSON in buf.  The app refuses it while a build or a game runs.
 *   _installed  the registry, newest first: {"packs":[{"title","version","publisher_name","publisher","installed":epoch,"profiles":[{"title_id","version","display_version","action"}]}]}.
 * _assess / _install return IBUILDER_E_PACK_UNTRUSTED (no publisher the user trusts signed it: nothing was read past the header) or IBUILDER_E_PACK (altered, unreadable, a path that leaves the
 * folder, a newer profile installed...) with the reason, in French, in buf and in ibuilder_last_error(). */
#define IBUILDER_E_PACK            (-12)   /* -10 is IBUILDER_E_PREPARE */
#define IBUILDER_E_PACK_UNTRUSTED  (-11)
int ibuilder_profiles_assess(const char *docs, const char *trusted, const char *pack_path, char *buf, int cap);
int ibuilder_profiles_install(const char *docs, const char *trusted, const char *pack_path, char *buf, int cap);
int ibuilder_profiles_installed(const char *docs, char *buf, int cap);

/* ---- JKSV saves (the Switch's save manager): a zip of the save's files at its root, or a plain folder of them ----
 *   _export  writes <zip_path> (via <zip_path>.part, renamed) from the files of save_dir.  0 and "files=N bytes=M" in buf, or IBUILDER_E_IO with the reason (an empty save is refused).
 *   _import  reads a JKSV zip or folder (`source`) into the NEW folder dest_dir (absent or empty; removed again on failure).  An entry that leaves the folder (absolute, "..") refuses the whole import;
 *            __MACOSX, .DS_Store and ._* are skipped; a zip with no file in it is refused.  The caller keeps the current save and swaps dest_dir in; nothing here knows where a save lives. */
int ibuilder_jksv_export(const char *save_dir, const char *zip_path, char *buf, int cap);
int ibuilder_jksv_import(const char *source, const char *dest_dir, char *buf, int cap);

/* ---- DirectArchive v2 / AOT NRO / Hot-Reassemble / Mods BuildIDs ------------------------------------------------------------------------------- */
uint64_t ibuilder_direct_trim_cache(int target_blocks);
int ibuilder_direct_stats(uint64_t *out_reads, uint64_t *out_hits, uint64_t *out_misses, uint64_t *out_readahead);
int ibuilder_direct_set_nro_dirs(const char *documents_dir, const char *bundle_dir);
int ibuilder_reassemble_host(ibuilder_t *h, const char *config_path);
int ibuilder_mods_build_ids(const char *docs, const char *title_id, char *buf, int cap);

#ifdef IBUILDER_TESTING
/* Only in a build with the mock-stages feature: panic inside an entry point (see tests/c/panic_abort.c). */
int ibuilder_test_panic(ibuilder_t *h);
#endif

/* The settings.tsv rows a profile sets for a game, in the game sheet's own vocabulary ("row\tvalue\n" per line: rows among fps, render_scale, mode, upscaler, mip_skip, memless, prewarm, framegen, pso_nowait, coolboost; values among the ones the sheet accepts).
 * Empty for "standard" or an unknown profile.  Returns the length needed (buf/cap protocol of the header, like the other text functions); <0 on bad arguments. */
int ibuilder_preset_rows(const char *preset, const char *title_id, char *buf, int cap);

/* Export a built game's shader pack (<TID>/<files>) to out_tar_path (.shaders.tar) atomically. Returns 0 on success. */
int ibuilder_shader_pack_export(const char *documents_dir, const char *title_id, const char *cache_profile, const char *out_tar_path, char *err, int err_cap);
/* ibuilder_shader_pack_export for the pack an export « sans les shaders » writes beside its IPA: stops (IBUILDER_E_IO, no file left) when ibuilder_export_cancel ends the export session. */
int ibuilder_export_shader_pack(const char *documents_dir, const char *title_id, const char *cache_profile, const char *out_tar_path, char *err, int err_cap);

/* The player of an export « sans les shaders » (IBUILDER_EXPORT_NO_SHADERS) has no library and cannot translate the game's shaders: it is given the <TID>.shaders.tar the main app made.
 *   _state:   what the game's library is under Documents/shaders/<cache_profile>/<TID>: "ready" (a library of shader_chain and its map), "tar" (a <TID>.shaders.tar waits in Documents) or
 *             "missing", in buf.  Writes nothing.  cache_profile and shader_chain may be NULL (the profile-less Documents/shaders, any chain).
 *   _install: unpacks the waiting <TID>.shaders.tar into Documents/shaders/<cache_profile>/<TID> (the boot does the same by itself); 0 when the library is there afterwards,
 *             IBUILDER_E_IO with the reason in err otherwise.  Slow for a big library: call it off the main thread. */
int ibuilder_shader_pack_state(const char *documents_dir, const char *title_id, const char *cache_profile, const char *shader_chain, char *buf, int cap);
int ibuilder_shader_pack_install(const char *documents_dir, const char *title_id, const char *cache_profile, const char *shader_chain, char *err, int err_cap);

/* The shader-pack NAS sync (Réglages › Sources): what makes a game's pack this app's beyond its title, chain and cache profile, in buf as "air_fp TAB <fp> LF air_emit TAB <0|1> LF":
 * air_fp is the AIR compiler fingerprint this library links (ibuilder_air::COMPILER_FP, the air_emit_fp row of a pack.txt; EMPTY in a library without stage 3: share nothing then),
 * air_emit whether stage 3 would build this game's library as AIR (the same air_emit_wanted it asks: the game's settings.tsv, IBUILDER_AIR_EMIT, the app's shader_air_emit).
 * Writes nothing.  Returns the length the text needs; IBUILDER_E_BAD_ARG for a title id that is not 16 hex digits. */
int ibuilder_shader_pack_sync_key(const char *documents_dir, const char *title_id, char *buf, int cap);

#ifdef __cplusplus
}
#endif
#endif /* IBUILDER_H */
