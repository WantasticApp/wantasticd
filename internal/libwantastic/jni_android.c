//go:build android

// JNI entry points of libwantastic.so for app.wantastic.core.NativeCore
// (docs/embed-core-contract.md §12). Each one calls the matching wt_*
// export; strings cross as real UTF-8 (String.getBytes / new String with
// "UTF-8", not the modified UTF-8 of GetStringUTFChars), and the strings
// the core returns are freed here, so Kotlin never sees wt_free.
//
// Upcalls (CoreHost.protect, CoreHost.onEvent) run on Go threads: each is
// attached to the VM as a daemon once, and detached by a thread-specific
// destructor if the thread ever exits (Go ends the OS thread of a goroutine
// that exits locked to it; ART aborts on a thread that exits attached).

#include <jni.h>
#include <pthread.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <android/log.h>
#include <android/multinetwork.h>

#include "_cgo_export.h"

#define TAG "wantastic-core"

static JavaVM *g_vm;
static jclass g_string;          // java.lang.String
static jmethodID g_string_init;  // String(byte[], String)
static jmethodID g_string_bytes; // byte[] getBytes(String)
static jstring g_utf8;           // "UTF-8"

// The CoreHost of setHost and its methods; g_mu guards them.
static pthread_mutex_t g_mu = PTHREAD_MUTEX_INITIALIZER;
static jobject g_host;
static jmethodID g_protect;  // boolean protect(int fd)
static jmethodID g_on_event; // void onEvent(String kind)

// g_detach's destructor detaches a thread jni_env attached when it exits.
static pthread_key_t g_detach;

static void detach_thread(void *env) {
	(void)env;
	(*g_vm)->DetachCurrentThread(g_vm);
}

static JNIEnv *jni_env(void) {
	JNIEnv *env = NULL;
	jint rc = (*g_vm)->GetEnv(g_vm, (void **)&env, JNI_VERSION_1_6);
	if (rc == JNI_EDETACHED) {
		if ((*g_vm)->AttachCurrentThreadAsDaemon(g_vm, &env, NULL) != JNI_OK) {
			return NULL;
		}
		// Non-NULL, so the destructor runs at thread exit.
		pthread_setspecific(g_detach, env);
	} else if (rc != JNI_OK) {
		return NULL;
	}
	return env;
}

// clear_exception logs and clears a pending Java exception; it reports
// whether there was one.
static int clear_exception(JNIEnv *env, const char *what) {
	if (!(*env)->ExceptionCheck(env)) {
		return 0;
	}
	(*env)->ExceptionDescribe(env);
	(*env)->ExceptionClear(env);
	__android_log_print(ANDROID_LOG_WARN, TAG, "%s threw", what);
	return 1;
}

// to_utf8 returns s as a NUL-terminated UTF-8 copy the caller frees, or
// NULL for a null s.
static char *to_utf8(JNIEnv *env, jstring s) {
	if (s == NULL) {
		return NULL;
	}
	jbyteArray b = (jbyteArray)(*env)->CallObjectMethod(env, s, g_string_bytes, g_utf8);
	if (clear_exception(env, "String.getBytes") || b == NULL) {
		return NULL;
	}
	jsize n = (*env)->GetArrayLength(env, b);
	char *out = malloc((size_t)n + 1);
	if (out != NULL) {
		(*env)->GetByteArrayRegion(env, b, 0, n, (jbyte *)out);
		out[n] = 0;
	}
	(*env)->DeleteLocalRef(env, b);
	return out;
}

// take_string turns a string the core returned into a Java string and frees
// it; NULL stays null.
static jstring take_string(JNIEnv *env, char *s) {
	if (s == NULL) {
		return NULL;
	}
	jsize n = (jsize)strlen(s);
	jbyteArray b = (*env)->NewByteArray(env, n);
	jstring out = NULL;
	if (b != NULL) {
		(*env)->SetByteArrayRegion(env, b, 0, n, (const jbyte *)s);
		out = (jstring)(*env)->NewObject(env, g_string, g_string_init, b, g_utf8);
		clear_exception(env, "new String");
		(*env)->DeleteLocalRef(env, b);
	}
	wt_free(s);
	return out;
}

// host_ref returns a local reference to the current CoreHost, or NULL.
static jobject host_ref(JNIEnv *env, jmethodID *protect, jmethodID *on_event) {
	pthread_mutex_lock(&g_mu);
	jobject host = g_host ? (*env)->NewLocalRef(env, g_host) : NULL;
	if (protect) {
		*protect = g_protect;
	}
	if (on_event) {
		*on_event = g_on_event;
	}
	pthread_mutex_unlock(&g_mu);
	return host;
}

// wt_android_protect is the upcall of jni_android.go: CoreHost.protect(fd)
// (VpnService.protect), then the socket is bound to the underlying network
// of the last network.changed. 0 allows the socket.
int wt_android_protect(int fd, int64_t net_handle) {
	JNIEnv *env = jni_env();
	if (env == NULL) {
		return -1;
	}
	jmethodID protect;
	jobject host = host_ref(env, &protect, NULL);
	if (host == NULL) {
		return -2;
	}
	jboolean ok = (*env)->CallBooleanMethod(env, host, protect, (jint)fd);
	int threw = clear_exception(env, "CoreHost.protect");
	(*env)->DeleteLocalRef(env, host);
	if (threw || !ok) {
		return -3;
	}
	// A network that is gone fails the bind; the socket then leaves on the
	// default network, still outside the tunnel.
	if (net_handle != 0 && android_setsocknetwork((net_handle_t)net_handle, fd) != 0) {
		__android_log_print(ANDROID_LOG_WARN, TAG, "bind socket %d to network %lld failed", fd, (long long)net_handle);
	}
	return 0;
}

static void on_event(const char *kind) {
	JNIEnv *env = jni_env();
	if (env == NULL) {
		return;
	}
	jmethodID method;
	jobject host = host_ref(env, NULL, &method);
	if (host == NULL) {
		return;
	}
	jstring k = (*env)->NewStringUTF(env, kind); // ASCII
	if (k != NULL) {
		(*env)->CallVoidMethod(env, host, method, k);
		clear_exception(env, "CoreHost.onEvent");
		(*env)->DeleteLocalRef(env, k);
	}
	(*env)->DeleteLocalRef(env, host);
}

JNIEXPORT jint JNI_OnLoad(JavaVM *vm, void *reserved) {
	(void)reserved;
	g_vm = vm;
	JNIEnv *env;
	if ((*vm)->GetEnv(vm, (void **)&env, JNI_VERSION_1_6) != JNI_OK) {
		return JNI_ERR;
	}
	if (pthread_key_create(&g_detach, detach_thread) != 0) {
		return JNI_ERR;
	}
	jclass s = (*env)->FindClass(env, "java/lang/String");
	if (s == NULL) {
		return JNI_ERR;
	}
	g_string = (jclass)(*env)->NewGlobalRef(env, s);
	(*env)->DeleteLocalRef(env, s);
	g_string_init = (*env)->GetMethodID(env, g_string, "<init>", "([BLjava/lang/String;)V");
	g_string_bytes = (*env)->GetMethodID(env, g_string, "getBytes", "(Ljava/lang/String;)[B");
	jstring u = (*env)->NewStringUTF(env, "UTF-8");
	if (g_string_init == NULL || g_string_bytes == NULL || u == NULL) {
		return JNI_ERR;
	}
	g_utf8 = (jstring)(*env)->NewGlobalRef(env, u);
	(*env)->DeleteLocalRef(env, u);
	return JNI_VERSION_1_6;
}

// The natives of `object NativeCore` (declared @JvmStatic external, so the
// second argument is the class; an instance method would pass the object,
// which these never use).

JNIEXPORT jstring JNICALL Java_app_wantastic_core_NativeCore_start(JNIEnv *env, jclass cls, jstring config, jint tunFd, jstring stateDir) {
	(void)cls;
	char *c = to_utf8(env, config);
	char *d = to_utf8(env, stateDir);
	char *err = wt_start(c ? c : "", (int)tunFd, d ? d : "");
	free(c);
	free(d);
	return take_string(env, err);
}

JNIEXPORT void JNICALL Java_app_wantastic_core_NativeCore_stop(JNIEnv *env, jclass cls) {
	(void)env;
	(void)cls;
	wt_stop();
}

JNIEXPORT jstring JNICALL Java_app_wantastic_core_NativeCore_request(JNIEnv *env, jclass cls, jstring json) {
	(void)cls;
	char *j = to_utf8(env, json);
	jstring out = take_string(env, wt_request(j ? j : ""));
	free(j);
	return out;
}

JNIEXPORT jstring JNICALL Java_app_wantastic_core_NativeCore_networkSettings(JNIEnv *env, jclass cls) {
	(void)cls;
	return take_string(env, wt_network_settings());
}

JNIEXPORT jstring JNICALL Java_app_wantastic_core_NativeCore_setTun(JNIEnv *env, jclass cls, jint fd) {
	(void)cls;
	return take_string(env, wt_set_tun((int)fd));
}

// setHost(host): CoreHost with `fun protect(fd: Int): Boolean` and
// `fun onEvent(kind: String)`; null removes it. Call it before start.
JNIEXPORT void JNICALL Java_app_wantastic_core_NativeCore_setHost(JNIEnv *env, jclass cls, jobject host) {
	(void)cls;
	if (host == NULL) {
		wt_android_set_host(0);
		wt_set_event_callback(NULL);
		pthread_mutex_lock(&g_mu);
		jobject old = g_host;
		g_host = NULL;
		pthread_mutex_unlock(&g_mu);
		if (old != NULL) {
			(*env)->DeleteGlobalRef(env, old);
		}
		return;
	}
	jclass c = (*env)->GetObjectClass(env, host);
	jmethodID protect = (*env)->GetMethodID(env, c, "protect", "(I)Z");
	jmethodID event = protect ? (*env)->GetMethodID(env, c, "onEvent", "(Ljava/lang/String;)V") : NULL;
	(*env)->DeleteLocalRef(env, c);
	if (protect == NULL || event == NULL) {
		return; // NoSuchMethodError is pending for the caller
	}
	jobject ref = (*env)->NewGlobalRef(env, host);
	pthread_mutex_lock(&g_mu);
	jobject old = g_host;
	g_host = ref;
	g_protect = protect;
	g_on_event = event;
	pthread_mutex_unlock(&g_mu);
	if (old != NULL) {
		(*env)->DeleteGlobalRef(env, old);
	}
	wt_set_event_callback(on_event);
	wt_android_set_host(1);
}
