/*
 * The module has no files and no console. The trusted setup is parsed by the Java build step and
 * passed in as bytes, so the FILE based loader is compiled but is never exported or reachable.
 */
#pragma once
#include <stddef.h>
typedef struct kzg_no_file FILE;
int fscanf(FILE *in, const char *format, ...);
int printf(const char *format, ...);
