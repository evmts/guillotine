/* Freestanding declarations for the bytecode build. Implemented in kzg_module.c. */
#pragma once
#include <stddef.h>
void *malloc(size_t size);
void *calloc(size_t count, size_t size);
void free(void *ptr);
_Noreturn void abort(void);
