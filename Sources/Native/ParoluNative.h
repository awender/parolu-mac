#pragma once
#include <stddef.h>
#include <stdint.h>

typedef struct VeraHandle VeraHandle;
VeraHandle *vera_open(const char *model, int threads, char *error, size_t error_size);
void vera_close(VeraHandle *voice);
int vera_run(VeraHandle *voice, const int64_t *ids, size_t count, const float *scales,
             float **samples, size_t *frames, char *error, size_t error_size);
