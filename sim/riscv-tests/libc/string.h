/* The few C-library declarations env/v needs. The toolchain here has no newlib headers;
   env/v/string.c implements these functions. Used by: Makefile (ENV=v). */
#ifndef _LIBC_STRING_H
#define _LIBC_STRING_H
#include <stddef.h>
void*  memcpy(void* dest, const void* src, size_t len);
void*  memset(void* dest, int byte, size_t len);
int    memcmp(const void* s1, const void* s2, size_t n);
size_t strlen(const char* s);
int    strcmp(const char* s1, const char* s2);
char*  strcpy(char* dest, const char* src);
#endif
