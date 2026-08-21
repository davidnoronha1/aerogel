#ifndef DISKSPACE_PLATFORM_THREAD_H
#define DISKSPACE_PLATFORM_THREAD_H

#include <stddef.h> // max_align_t

// Minimal thread + mutex primitives for scan.c's background scan thread.
// Deliberately not C11 <threads.h>: MSVC still doesn't ship it, and this
// codebase already has a per-platform-file convention (fs_scan_*.c,
// os_hooks_*.c) rather than relying on portable libc threading. Given how
// little surface is needed (start, join, lock, unlock), one file with
// #ifdef _WIN32 was less churn than a third platform_thread_*.c pair.

typedef struct platform_thread platform_thread;
typedef struct platform_mutex platform_mutex;

// Starts `fn(arg)` running on a new thread. Returns NULL on failure (caller
// treats that as "could not go async" and should fail synchronously instead).
platform_thread *platform_thread_start(void (*fn)(void *arg), void *arg);

// Blocks until the thread finishes and releases its handle. Safe to call on
// a thread that has already finished running.
void platform_thread_join(platform_thread *t);

// Fixed-size storage so a platform_mutex can be embedded directly in a
// caller's struct (scan_state) with no separate allocation. Alignment matters
// here, not just size: pthread_mutex_t/CRITICAL_SECTION need natural (pointer-
// width) alignment, and a plain `unsigned char[64]` member only guarantees
// 1-byte alignment — embedded after odd-sized fields (e.g. a preceding bool)
// that can and did land it on an odd address, which corrupts the futex word
// the platform mutex relies on (confirmed the hard way: a misaligned mutex
// address makes glibc's futex_wait abort the process outright rather than
// silently misbehave).
struct platform_mutex { _Alignas(max_align_t) unsigned char storage[64]; };

void platform_mutex_init(platform_mutex *m);
void platform_mutex_lock(platform_mutex *m);
void platform_mutex_unlock(platform_mutex *m);
void platform_mutex_destroy(platform_mutex *m);

#endif
