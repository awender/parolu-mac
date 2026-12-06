#include "ParoluNative.h"
#include "onnxruntime_c_api.h"
#include <stdio.h>
#include <stdlib.h>

struct VeraHandle {
    const OrtApi *api;
    OrtEnv *environment;
    OrtSession *session;
    OrtMemoryInfo *memory;
};

static int ort_ok(const OrtApi *api, OrtStatus *status, char *error, size_t size) {
    if (!status) return 1;
    snprintf(error, size, "%s", api->GetErrorMessage(status));
    api->ReleaseStatus(status);
    return 0;
}

VeraHandle *vera_open(const char *model, int threads, char *error, size_t size) {
    const OrtApi *api = OrtGetApiBase()->GetApi(ORT_API_VERSION);
    VeraHandle *voice = calloc(1, sizeof(*voice));
    if (!api || !voice) {
        snprintf(error, size, "La rultempo ONNX ne estas disponebla.");
        free(voice);
        return NULL;
    }
    voice->api = api;
    OrtSessionOptions *options = NULL;
    int success = ort_ok(api, api->CreateEnv(ORT_LOGGING_LEVEL_ERROR, "Vera", &voice->environment), error, size)
        && ort_ok(api, api->CreateSessionOptions(&options), error, size)
        && ort_ok(api, api->SetIntraOpNumThreads(options, threads), error, size)
        && ort_ok(api, api->SetInterOpNumThreads(options, 1), error, size)
        && ort_ok(api, api->CreateSession(voice->environment, model, options, &voice->session), error, size)
        && ort_ok(api, api->CreateCpuMemoryInfo(OrtArenaAllocator, OrtMemTypeDefault, &voice->memory), error, size);
    if (options) api->ReleaseSessionOptions(options);
    if (!success) {
        vera_close(voice);
        return NULL;
    }
    return voice;
}

void vera_close(VeraHandle *voice) {
    if (!voice) return;
    if (voice->memory) voice->api->ReleaseMemoryInfo(voice->memory);
    if (voice->session) voice->api->ReleaseSession(voice->session);
    if (voice->environment) voice->api->ReleaseEnv(voice->environment);
    free(voice);
}

int vera_run(VeraHandle *voice, const int64_t *ids, size_t count, const float *scales,
             float **samples, size_t *frames, char *error, size_t size) {
    const OrtApi *api = voice->api;
    OrtValue *values[3] = {NULL, NULL, NULL};
    OrtValue *output = NULL;
    OrtTensorTypeAndShapeInfo *shape = NULL;
    ONNXTensorElementDataType type = ONNX_TENSOR_ELEMENT_DATA_TYPE_UNDEFINED;
    const char *names[] = {"input", "input_lengths", "scales"};
    const char *output_name = "output";
    int64_t length = (int64_t)count;
    int64_t input_shape[] = {1, length};
    int64_t length_shape[] = {1};
    int64_t scales_shape[] = {3};
    void *data = NULL;
    int success = ort_ok(api, api->CreateTensorWithDataAsOrtValue(voice->memory, (void *)ids, count * sizeof(*ids), input_shape, 2, ONNX_TENSOR_ELEMENT_DATA_TYPE_INT64, &values[0]), error, size)
        && ort_ok(api, api->CreateTensorWithDataAsOrtValue(voice->memory, &length, sizeof(length), length_shape, 1, ONNX_TENSOR_ELEMENT_DATA_TYPE_INT64, &values[1]), error, size)
        && ort_ok(api, api->CreateTensorWithDataAsOrtValue(voice->memory, (void *)scales, 3 * sizeof(*scales), scales_shape, 1, ONNX_TENSOR_ELEMENT_DATA_TYPE_FLOAT, &values[2]), error, size)
        && ort_ok(api, api->Run(voice->session, NULL, names, (const OrtValue *const *)values, 3, &output_name, 1, &output), error, size)
        && ort_ok(api, api->GetTensorTypeAndShape(output, &shape), error, size)
        && ort_ok(api, api->GetTensorElementType(shape, &type), error, size)
        && ort_ok(api, api->GetTensorShapeElementCount(shape, frames), error, size)
        && ort_ok(api, api->GetTensorMutableData(output, &data), error, size);
    if (success) {
        success = type == ONNX_TENSOR_ELEMENT_DATA_TYPE_FLOAT && *frames > 0 && *frames <= SIZE_MAX / sizeof(**samples);
        if (success) {
            *samples = malloc(*frames * sizeof(**samples));
            success = *samples != NULL;
            if (success) memcpy(*samples, data, *frames * sizeof(**samples));
        }
        if (!success) snprintf(error, size, "La modelo kreis nevalidan sonon.");
    }
    if (shape) api->ReleaseTensorTypeAndShapeInfo(shape);
    if (output) api->ReleaseValue(output);
    for (int i = 0; i < 3; i++) if (values[i]) api->ReleaseValue(values[i]);
    return success;
}
