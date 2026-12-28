/* Bondtun (tools/android-patches.sh 11): the backup server's JNI call
 * (NativeBridge.kt switchServer), built into libmqvpn_jni. */
#include <jni.h>
#include <netinet/in.h>
#include <stdint.h>
#include <string.h>
#include <sys/socket.h>

#include "libmqvpn.h"
#include "reactor.h"

/* mqvpn_jni.c: where borrowed lines are told to forward to. */
void bt_jni_set_server_addr(mqvpn_client_t *client, const struct sockaddr *addr, socklen_t len);
/* engine-patches.sh 20 */
int mqvpn_bondtun_switch_server(mqvpn_client_t *c, const char *host, int port, const char *sni,
                                const char *key, int insecure, const char *pin,
                                const struct sockaddr *addr, socklen_t addrlen);

/* A Java String into out; 0 when it is null or too long. */
static int
text_of(JNIEnv *env, jstring s, char *out, size_t size)
{
    if (!s) return 0;
    jsize bytes = (*env)->GetStringUTFLength(env, s);
    if ((size_t)bytes >= size) return 0;
    (*env)->GetStringUTFRegion(env, s, 0, (*env)->GetStringLength(env, s), out);
    out[bytes] = 0;
    return 1;
}

/* switchServer(reactor, client, ip (4 or 16 bytes), host, port, site name, key,
 * pin) -> 0, or -1: not now, nothing changed. Engine thread, never from a
 * callback. */
JNIEXPORT jint JNICALL
Java_com_mqvpn_sdk_native_1_NativeBridge_switchServer(JNIEnv *env, jobject thiz, jlong reactor,
                                                      jlong client, jbyteArray ip, jstring host,
                                                      jint port, jstring site, jstring key,
                                                      jstring pin)
{
    (void)thiz;
    mqvpn_client_t *c = (mqvpn_client_t *)(intptr_t)client;
    char h[256], s[256], k[512], p[64];
    if (!c || !reactor || !ip || port < 1 || port > 65535 || !text_of(env, host, h, sizeof(h)) ||
        !text_of(env, site, s, sizeof(s)) || !text_of(env, key, k, sizeof(k)) ||
        !text_of(env, pin, p, sizeof(p)))
        return -1;

    struct sockaddr_storage ss;
    socklen_t len;
    memset(&ss, 0, sizeof(ss));
    jsize n = (*env)->GetArrayLength(env, ip);
    if (n == 4) {
        struct sockaddr_in *sin = (struct sockaddr_in *)&ss;
        sin->sin_family = AF_INET;
        sin->sin_port = htons((uint16_t)port);
        (*env)->GetByteArrayRegion(env, ip, 0, 4, (jbyte *)&sin->sin_addr);
        len = sizeof(*sin);
    } else if (n == 16) {
        struct sockaddr_in6 *sin6 = (struct sockaddr_in6 *)&ss;
        sin6->sin6_family = AF_INET6;
        sin6->sin6_port = htons((uint16_t)port);
        (*env)->GetByteArrayRegion(env, ip, 0, 16, (jbyte *)&sin6->sin6_addr);
        len = sizeof(*sin6);
    } else {
        return -1;
    }

    if (mqvpn_bondtun_switch_server(c, h, port, s, k, 0, p, (struct sockaddr *)&ss, len) != 0)
        return -1;
    bt_jni_set_server_addr(c, (struct sockaddr *)&ss, len);
    mqvpn_android_reactor_relay_set_server((mqvpn_android_reactor_t *)(intptr_t)reactor,
                                           (struct sockaddr *)&ss, len);
    return 0;
}
