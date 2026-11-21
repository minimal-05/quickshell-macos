/*
 * privacy_payload.c — in-process privacy status observer for systemstatusd (arm64e)
 *
 * Runs inside systemstatusd, reads STLocalStatusServer publishedVolatileDataForDomain:7,
 * and broadcasts JSON state over UNIX domain socket /tmp/sekaipop_privacy.socket.
 */

#include <stdint.h>
#include <stddef.h>
#include <stdbool.h>
#include <pthread.h>
#include <unistd.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <sys/stat.h>
#include <sys/select.h>
#include <fcntl.h>
#include <errno.h>

#define PRIVACY_MAGIC 0x50524956414359ull /* PRIVACY */
#define SA_ST_RUNNING 0
#define SA_ST_OK      1
#define SA_ST_FAIL    2

struct privacy_dp {
    uint64_t magic;
    uint64_t dlsym;
    uint64_t status;
    char socket_path[108];
};

typedef void *id;
typedef void *SELv;
typedef unsigned long NSUInteger;
typedef void *(*dlsym_fn)(void *, const char *);
typedef void *(*msgsend_fn)(id, SELv, ...);

#define RTLD_DEFAULT ((void *)-2)

static inline void *sign_raw(void *p) {
    return __builtin_ptrauth_sign_unauthenticated(p, 0, 0);
}

#define MAX_CLIENTS 16
#define JSON_BUF_LEN 2048

static dlsym_fn p_dlsym;
static msgsend_fn p_objc_msgSend;
static id (*p_objc_getClass)(const char *);
static SELv (*p_sel_registerName)(const char *);
static intptr_t (*p_dyld_get_image_vmaddr_slide)(uint32_t);
static void *(*p_objc_autoreleasePoolPush)(void);
static void (*p_objc_autoreleasePoolPop)(void *);
static int (*p_unlink)(const char *);
static int (*p_socket)(int, int, int);
static int (*p_bind)(int, const struct sockaddr *, socklen_t);
static int (*p_listen)(int, int);
static int (*p_accept)(int, struct sockaddr *, socklen_t *);
static int (*p_chmod)(const char *, mode_t);
static int (*p_fcntl)(int, int, ...);
static int (*p_close)(int);
static int (*p_usleep)(useconds_t);
static ssize_t (*p_write)(int, const void *, size_t);

static inline SELv sel(const char *name) {
    return p_sel_registerName(name);
}

static void extract_names(id attrib_list, char *out, size_t out_len) {
    if (!attrib_list) {
        if (out_len > 2) { out[0] = '['; out[1] = ']'; out[2] = '\0'; }
        return;
    }
    NSUInteger count = (NSUInteger)(uintptr_t)p_objc_msgSend(attrib_list, sel("count"));
    size_t pos = 0;
    if (pos < out_len - 1) out[pos++] = '[';

    for (NSUInteger i = 0; i < count; i++) {
        id attrib = p_objc_msgSend(attrib_list, sel("objectAtIndex:"), i);
        if (!attrib) continue;
        id entity = p_objc_msgSend(attrib, sel("activeEntity"));
        if (!entity) entity = p_objc_msgSend(attrib, sel("attributedEntity"));
        if (!entity) continue;

        id name_obj = p_objc_msgSend(entity, sel("localizedDisplayName"));
        if (!name_obj) name_obj = p_objc_msgSend(entity, sel("localizedExecutableDisplayName"));
        if (!name_obj) name_obj = p_objc_msgSend(entity, sel("bundleIdentifier"));
        if (!name_obj) continue;

        const char *utf8 = (const char *)p_objc_msgSend(name_obj, sel("UTF8String"));
        if (!utf8 || !*utf8) continue;

        if (pos > 1 && pos < out_len - 1) out[pos++] = ',';
        if (pos < out_len - 1) out[pos++] = '"';
        while (*utf8 && pos < out_len - 2) {
            if (*utf8 == '"' || *utf8 == '\\') {
                if (pos < out_len - 3) out[pos++] = '\\';
            }
            out[pos++] = *utf8++;
        }
        if (pos < out_len - 1) out[pos++] = '"';
    }
    if (pos < out_len - 1) out[pos++] = ']';
    out[pos] = '\0';
}

static void *daemon_main(void *arg) {
    struct privacy_dp *dp = (struct privacy_dp *)arg;
    dp->status = 0xB1;

    // Resolve dyld & libc
    void *(*p_dlopen)(const char *, int) = (void *(*)(const char *, int))p_dlsym(RTLD_DEFAULT, "dlopen");
    p_objc_msgSend = (msgsend_fn)p_dlsym(RTLD_DEFAULT, "objc_msgSend");
    p_objc_getClass = (id (*)(const char *))p_dlsym(RTLD_DEFAULT, "objc_getClass");
    p_sel_registerName = (SELv (*)(const char *))p_dlsym(RTLD_DEFAULT, "sel_registerName");
    p_objc_autoreleasePoolPush = (void *(*)(void))p_dlsym(RTLD_DEFAULT, "objc_autoreleasePoolPush");
    p_objc_autoreleasePoolPop = (void (*)(void *))p_dlsym(RTLD_DEFAULT, "objc_autoreleasePoolPop");

    p_unlink = (int (*)(const char *))p_dlsym(RTLD_DEFAULT, "unlink");
    p_socket = (int (*)(int, int, int))p_dlsym(RTLD_DEFAULT, "socket");
    p_bind = (int (*)(int, const struct sockaddr *, socklen_t))p_dlsym(RTLD_DEFAULT, "bind");
    p_listen = (int (*)(int, int))p_dlsym(RTLD_DEFAULT, "listen");
    p_accept = (int (*)(int, struct sockaddr *, socklen_t *))p_dlsym(RTLD_DEFAULT, "accept");
    p_chmod = (int (*)(const char *, mode_t))p_dlsym(RTLD_DEFAULT, "chmod");
    p_fcntl = (int (*)(int, int, ...))p_dlsym(RTLD_DEFAULT, "fcntl");
    p_close = (int (*)(int))p_dlsym(RTLD_DEFAULT, "close");
    p_usleep = (int (*)(useconds_t))p_dlsym(RTLD_DEFAULT, "usleep");
    p_write = (ssize_t (*)(int, const void *, size_t))p_dlsym(RTLD_DEFAULT, "write");

    if (!p_objc_msgSend || !p_objc_getClass || !p_sel_registerName ||
        !p_unlink || !p_socket || !p_bind || !p_listen || !p_accept || !p_chmod || !p_fcntl || !p_close || !p_usleep || !p_write) {
        dp->status = 0xBA;
        return NULL;
    }

    if (p_dlopen) {
        p_dlopen("/System/Library/PrivateFrameworks/SystemStatus.framework/SystemStatus", 2);
    }

    // Create UNIX socket
    struct sockaddr_un un;
    un.sun_family = AF_UNIX;
    size_t len = 0;
    while (dp->socket_path[len] && len < sizeof(un.sun_path) - 1) {
        un.sun_path[len] = dp->socket_path[len];
        len++;
    }
    un.sun_path[len] = '\0';
    un.sun_len = (uint8_t)(2 + len + 1);

    p_unlink(un.sun_path);
    int listen_fd = p_socket(AF_UNIX, SOCK_STREAM, 0);
    if (listen_fd < 0) {
        dp->status = 0xBB;
        return NULL;
    }

    int flags = p_fcntl(listen_fd, F_GETFL, 0);
    p_fcntl(listen_fd, F_SETFL, flags | O_NONBLOCK);

    if (p_bind(listen_fd, (struct sockaddr *)&un, sizeof(un)) != 0) {
        p_close(listen_fd);
        dp->status = 0xBC;
        return NULL;
    }

    p_chmod(un.sun_path, 0666);
    if (p_listen(listen_fd, 16) != 0) {
        p_close(listen_fd);
        dp->status = 0xBD;
        return NULL;
    }

    // Instantiate STMediaStatusDomain
    id domainClass = p_objc_getClass("STMediaStatusDomain");
    id domain = NULL;
    if (domainClass) {
        id alloc_dom = p_objc_msgSend(domainClass, sel("alloc"));
        if (alloc_dom) {
            domain = p_objc_msgSend(alloc_dom, sel("init"));
        }
    }

    dp->status = SA_ST_OK; // 1 (Successfully up and running!)

    int client_fds[MAX_CLIENTS];
    for (int i = 0; i < MAX_CLIENTS; i++) client_fds[i] = -1;

    char last_json[JSON_BUF_LEN] = {0};
    char current_json[JSON_BUF_LEN] = {0};

    char mic_buf[512];
    char cam_buf[512];
    char screen_buf[512];
    char audio_buf[512];

    while (1) {
        // Accept incoming connections
        int new_fd = p_accept(listen_fd, NULL, NULL);
        if (new_fd >= 0) {
            int cflags = p_fcntl(new_fd, F_GETFL, 0);
            p_fcntl(new_fd, F_SETFL, cflags | O_NONBLOCK);

            // Send current state immediately on connect
            if (current_json[0]) {
                size_t jlen = 0;
                while (current_json[jlen]) jlen++;
                p_write(new_fd, current_json, jlen);
            }

            bool added = false;
            for (int i = 0; i < MAX_CLIENTS; i++) {
                if (client_fds[i] < 0) {
                    client_fds[i] = new_fd;
                    added = true;
                    break;
                }
            }
            if (!added) {
                p_close(new_fd);
            }
        }

        void *pool = p_objc_autoreleasePoolPush ? p_objc_autoreleasePoolPush() : NULL;

        // Query domain data
        if (domain) {
            id data = p_objc_msgSend(domain, sel("data"));
            if (data) {
                id cams = p_objc_msgSend(data, sel("cameraAttributions"));
                id mics = p_objc_msgSend(data, sel("microphoneAttributions"));
                id screens = p_objc_msgSend(data, sel("screenCaptureAttributions"));
                id audios = p_objc_msgSend(data, sel("systemAudioRecordingAttributions"));

                extract_names(mics, mic_buf, sizeof(mic_buf));
                extract_names(cams, cam_buf, sizeof(cam_buf));
                extract_names(screens, screen_buf, sizeof(screen_buf));
                extract_names(audios, audio_buf, sizeof(audio_buf));

                // Construct JSON line
                // {"mic":[...],"camera":[...],"screen":[...],"audio":[...]}\n
                size_t p = 0;
                const char prefix[] = "{\"mic\":";
                for (int k = 0; prefix[k]; k++) current_json[p++] = prefix[k];
                for (int k = 0; mic_buf[k]; k++) current_json[p++] = mic_buf[k];

                const char mid1[] = ",\"camera\":";
                for (int k = 0; mid1[k]; k++) current_json[p++] = mid1[k];
                for (int k = 0; cam_buf[k]; k++) current_json[p++] = cam_buf[k];

                const char mid2[] = ",\"screen\":";
                for (int k = 0; mid2[k]; k++) current_json[p++] = mid2[k];
                for (int k = 0; screen_buf[k]; k++) current_json[p++] = screen_buf[k];

                const char mid3[] = ",\"audio\":";
                for (int k = 0; mid3[k]; k++) current_json[p++] = mid3[k];
                for (int k = 0; audio_buf[k]; k++) current_json[p++] = audio_buf[k];

                current_json[p++] = '}';
                current_json[p++] = '\n';
                current_json[p] = '\0';

                // Check if changed
                bool changed = false;
                for (size_t k = 0; k <= p; k++) {
                    if (current_json[k] != last_json[k]) {
                        changed = true;
                        break;
                    }
                }

                if (changed) {
                    for (size_t k = 0; k <= p; k++) last_json[k] = current_json[k];

                    // Broadcast to all active clients
                    for (int i = 0; i < MAX_CLIENTS; i++) {
                        if (client_fds[i] >= 0) {
                            ssize_t written = p_write(client_fds[i], current_json, p);
                            if (written < 0 && (errno == EPIPE || errno == ECONNRESET)) {
                                p_close(client_fds[i]);
                                client_fds[i] = -1;
                            }
                        }
                    }
                }
            }
        }

        if (pool) p_objc_autoreleasePoolPop(pool);

        // Sleep 100ms
        p_usleep(100000);
    }

    return NULL;
}

__attribute__((noreturn, used))
void blob_entry(struct privacy_dp *dp) {
    if (!dp || dp->magic != PRIVACY_MAGIC || !dp->dlsym) {
        if (dp) dp->status = SA_ST_FAIL;
        for (;;) ;
    }
    dp->status = 0xA1;

    p_dlsym = (dlsym_fn)sign_raw((void *)dp->dlsym);
    dp->status = 0xA2;
    int (*p_pthread_create)(pthread_t *, const pthread_attr_t *, void *(*)(void *), void *) =
        (int (*)(pthread_t *, const pthread_attr_t *, void *(*)(void *), void *))
        p_dlsym(RTLD_DEFAULT, "pthread_create");

    if (!p_pthread_create) {
        dp->status = SA_ST_FAIL;
        for (;;) ;
    }
    dp->status = 0xA3;

    pthread_t tid;
    if (p_pthread_create(&tid, NULL, daemon_main, dp) != 0) {
        dp->status = SA_ST_FAIL;
        for (;;) ;
    }
    dp->status = 0xA4;

    for (;;) ;
}

__attribute__((noreturn, used))
void blob_spin(void) {
    for (;;) ;
}
