/* Bondtun (tools/android-patches.sh 9): the borrowed lines' JNI calls
 * (NativeBridge.kt relay*), built into libmqvpn_jni. The engine thread unless
 * a call says otherwise. */
#include <errno.h>
#include <jni.h>
#include <netinet/in.h>
#include <string.h>
#include <sys/socket.h>
#include <time.h>
#include <unistd.h>

#include "bt_relay.h"
#include "libmqvpn.h"
#include "reactor.h"

#define RELAY_FN(name) Java_com_mqvpn_sdk_native_1_NativeBridge_##name

/* mqvpn_jni.c: the server address clientSetServerAddr resolved. 1, or 0 when
 * this client has none yet. */
int bt_jni_server_addr(mqvpn_client_t *client, struct sockaddr_storage *out, socklen_t *len);
/* engine-patches.sh 9 */
int mqvpn_bondtun_send_refused_ms(mqvpn_client_t *c, mqvpn_path_handle_t path);

/* A Java byte[n] into out; 0 when it is null or another length. */
static int
bytes_of(JNIEnv *env, jbyteArray a, uint8_t *out, jsize n)
{
    if (!a || (*env)->GetArrayLength(env, a) != n) return 0;
    (*env)->GetByteArrayRegion(env, a, 0, n, (jbyte *)out);
    return 1;
}

static int
lender_addr(JNIEnv *env, jbyteArray ip, struct sockaddr_in *sin)
{
    memset(sin, 0, sizeof(*sin));
    sin->sin_family = AF_INET;
    sin->sin_port = htons(BT_RELAY_PORT);
    return bytes_of(env, ip, (uint8_t *)&sin->sin_addr, 4);
}

/* relaySocket() -> fd or -1: a non-blocking UDP socket for a probe or one
 * borrowed line. Tied to no network: VpnService.protect() keeps it out of the
 * tunnel, and Android then routes it to the local network the lender is on,
 * this phone's own hotspot included. Any thread. */
JNIEXPORT jint JNICALL
RELAY_FN(relaySocket)(JNIEnv *env, jobject thiz)
{
    (void)env;
    (void)thiz;
    int fd = socket(AF_INET, SOCK_DGRAM | SOCK_NONBLOCK | SOCK_CLOEXEC, 0);
    if (fd < 0) return -1;
    int buf = 1 << 20;
    setsockopt(fd, SOL_SOCKET, SO_SNDBUF, &buf, sizeof(buf));
    setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &buf, sizeof(buf));
    /* as on the iPhone: a datagram bigger than the local network takes is
     * split on the way to the lender, not refused */
    int pmtu = IP_PMTUDISC_DONT;
    setsockopt(fd, IPPROTO_IP, IP_MTU_DISCOVER, &pmtu, sizeof(pmtu));
    struct sockaddr_in any = {.sin_family = AF_INET};
    if (bind(fd, (struct sockaddr *)&any, sizeof(any)) != 0) {
        close(fd);
        return -1;
    }
    return fd;
}

/* relaySetName(name in UTF-8): this phone's name, sent with every probe and
 * hello from now on. Any thread. */
JNIEXPORT void JNICALL
RELAY_FN(relaySetName)(JNIEnv *env, jobject thiz, jbyteArray name)
{
    (void)thiz;
    char buf[BT_NAME_MAX + 1] = {0};
    jsize n = name ? (*env)->GetArrayLength(env, name) : 0;
    if (n > BT_NAME_MAX) n = BT_NAME_MAX;
    if (n > 0) (*env)->GetByteArrayRegion(env, name, 0, n, (jbyte *)buf);
    bt_relay_set_name(buf);
}

/* clientSetPathPriority(client, handle, level) -> 0 or an error: 1 fill this
 * line first, -1 last, 0 normal (engine-patches.sh 21). Not only borrowed ones. */
JNIEXPORT jint JNICALL
RELAY_FN(clientSetPathPriority)(JNIEnv *env, jobject thiz, jlong client, jlong handle, jint level)
{
    (void)env;
    (void)thiz;
    return mqvpn_client_bondtun_set_path_priority((mqvpn_client_t *)(intptr_t)client,
                                                  (mqvpn_path_handle_t)handle, level);
}

/* relayProbe(fd, lender ip, token) -> 0 or -1: asks an address for its lines. */
JNIEXPORT jint JNICALL
RELAY_FN(relayProbe)(JNIEnv *env, jobject thiz, jint fd, jbyteArray ip, jbyteArray token)
{
    (void)thiz;
    struct sockaddr_in to;
    uint8_t tok[8];
    if (!lender_addr(env, ip, &to) || !bytes_of(env, token, tok, 8)) return -1;
    return bt_relay_probe_send(fd, (struct sockaddr *)&to, sizeof(to), tok);
}

/* relayReadOffer(fd) -> the next offer that came in, or null: 4 bytes of
 * address, the lines on offer (1 cellular, 2 Wi-Fi), then the name in UTF-8. */
JNIEXPORT jbyteArray JNICALL
RELAY_FN(relayReadOffer)(JNIEnv *env, jobject thiz, jint fd)
{
    (void)thiz;
    for (int i = 0; i < 64; i++) {
        uint8_t buf[256];
        struct sockaddr_in from;
        socklen_t len = sizeof(from);
        ssize_t n = recvfrom(fd, buf, sizeof(buf), 0, (struct sockaddr *)&from, &len);
        if (n < 0) {
            /* an address without a lender may answer "port unreachable" */
            if (errno == EAGAIN || errno == EWOULDBLOCK) return NULL;
            continue;
        }
        uint8_t mask;
        char name[40];
        if (from.sin_port != htons(BT_RELAY_PORT) ||
            !bt_relay_parse_offer(buf, (size_t)n, &mask, name, sizeof(name)))
            continue;
        jsize nl = (jsize)strlen(name);
        jbyteArray out = (*env)->NewByteArray(env, 5 + nl);
        if (!out) return NULL; /* OutOfMemoryError pending */
        (*env)->SetByteArrayRegion(env, out, 0, 4, (const jbyte *)&from.sin_addr);
        (*env)->SetByteArrayRegion(env, out, 4, 1, (const jbyte *)&mask);
        (*env)->SetByteArrayRegion(env, out, 5, nl, (const jbyte *)name);
        return out;
    }
    return NULL;
}

/* relayAddPath(...) -> path handle, or -1 with the fd untouched: bonds the
 * cellular of the lender at ip under this name. */
JNIEXPORT jlong JNICALL
RELAY_FN(relayAddPath)(JNIEnv *env, jobject thiz, jlong reactor, jlong client, jint fd,
                       jbyteArray name, jbyteArray ip, jbyteArray token, jint flags)
{
    (void)thiz;
    mqvpn_client_t *c = (mqvpn_client_t *)(intptr_t)client;
    struct sockaddr_in lender;
    struct sockaddr_storage server;
    socklen_t server_len = 0;
    uint8_t tok[8];
    char label[16] = {0};
    jsize nl = name ? (*env)->GetArrayLength(env, name) : 0;
    if (!reactor || !c || nl < 1 || nl > 15 || !lender_addr(env, ip, &lender) ||
        !bytes_of(env, token, tok, 8) || !bt_jni_server_addr(c, &server, &server_len))
        return -1;
    (*env)->GetByteArrayRegion(env, name, 0, nl, (jbyte *)label);
    return (jlong)mqvpn_android_reactor_add_relay(
        (mqvpn_android_reactor_t *)(intptr_t)reactor, c, fd, label, (struct sockaddr *)&lender,
        sizeof(lender), (struct sockaddr *)&server, server_len, BT_UPLINK_CELL, tok,
        (uint32_t)flags);
}

/* relayHello(reactor, handle) -> 0, or -1 when it is no borrowed line in use. */
JNIEXPORT jint JNICALL
RELAY_FN(relayHello)(JNIEnv *env, jobject thiz, jlong reactor, jlong handle)
{
    (void)env;
    (void)thiz;
    return mqvpn_android_reactor_relay_hello((mqvpn_android_reactor_t *)(intptr_t)reactor,
                                             (mqvpn_path_handle_t)handle);
}

/* relayStatus(reactor, client, handle) -> [the lender's last answer (-1: none
 * yet), ms since it last said it is forwarding (-1: never), ms this phone has
 * refused every send], or null when it is no borrowed line in use. */
JNIEXPORT jlongArray JNICALL
RELAY_FN(relayStatus)(JNIEnv *env, jobject thiz, jlong reactor, jlong client, jlong handle)
{
    (void)thiz;
    bt_relay_status_t st;
    if (mqvpn_android_reactor_relay_status((mqvpn_android_reactor_t *)(intptr_t)reactor,
                                           (mqvpn_path_handle_t)handle, &st) != 0)
        return NULL;
    struct timespec ts; /* bt_relay.c's clock */
    clock_gettime(CLOCK_MONOTONIC, &ts);
    uint64_t now = (uint64_t)ts.tv_sec * 1000u + (uint64_t)ts.tv_nsec / 1000000u;
    int refused = mqvpn_bondtun_send_refused_ms((mqvpn_client_t *)(intptr_t)client,
                                                (mqvpn_path_handle_t)handle);
    const jlong out[3] = {st.last_status,
                          st.acked_ms ? (jlong)(now - st.acked_ms) : -1,
                          refused > 0 ? refused : 0};
    jlongArray a = (*env)->NewLongArray(env, 3);
    if (a) (*env)->SetLongArrayRegion(env, a, 0, 3, out);
    return a;
}
