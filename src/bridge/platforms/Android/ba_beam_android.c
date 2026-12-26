/* Android entry to the shared in-process OTP host (../iOS/ba_beam.c), called
 * by BeamRuntime.kt. Output and startup follow GenericJam/mob, MIT Copyright
 * (c) 2026 Kevin Smith. */
#include "ba_beam.h"
#include <android/log.h>
#include <jni.h>
#include <pthread.h>
#include <stdio.h>
#include <unistd.h>

static void *log_lines(void *stream) {
    char line[1024];
    while (fgets(line, sizeof(line), stream)) __android_log_write(ANDROID_LOG_INFO, "BEAM", line);
    fclose(stream);
    return NULL;
}

/* An app's standard output goes nowhere: send it to logcat, so that startup
 * errors of the emulator can be read. The Device itself logs to runtime.log. */
static void output_to_logcat(void) {
    int ends[2];
    pthread_t reader;
    if (pipe(ends)) return;
    FILE *stream = fdopen(ends[0], "r");
    if (!stream || pthread_create(&reader, NULL, log_lines, stream)) {
        close(ends[0]);
        close(ends[1]);
        return;
    }
    pthread_detach(reader);
    dup2(ends[1], STDOUT_FILENO);
    dup2(ends[1], STDERR_FILENO);
    close(ends[1]);
    setvbuf(stdout, NULL, _IOLBF, 0);
}

/* Never returns during normal operation. */
JNIEXPORT void JNICALL Java_org_beamaudio_runtime_BeamRuntime_run(
        JNIEnv *env, jobject self, jstring root, jstring data, jint port) {
    (void)self;
    const char *root_path = (*env)->GetStringUTFChars(env, root, NULL);
    const char *data_path = (*env)->GetStringUTFChars(env, data, NULL);
    if (!root_path || !data_path) return;
    output_to_logcat();
    ba_beam_start(root_path, data_path, (uint16_t)port);
}
