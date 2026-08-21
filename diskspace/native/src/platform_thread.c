#include "platform_thread.h"
#include <stdlib.h>
#include <assert.h>

#ifdef _WIN32

#include <windows.h>

struct platform_thread { HANDLE handle; };

typedef struct { void (*fn)(void *); void *arg; } thread_trampoline_args;

static DWORD WINAPI thread_trampoline(LPVOID p) {
    thread_trampoline_args *t = (thread_trampoline_args *)p;
    void (*fn)(void *) = t->fn;
    void *arg = t->arg;
    free(t);
    fn(arg);
    return 0;
}

platform_thread *platform_thread_start(void (*fn)(void *arg), void *arg) {
    thread_trampoline_args *t = malloc(sizeof *t);
    if (!t) return NULL;
    t->fn = fn;
    t->arg = arg;

    HANDLE h = CreateThread(NULL, 0, thread_trampoline, t, 0, NULL);
    if (!h) { free(t); return NULL; }

    platform_thread *pt = malloc(sizeof *pt);
    if (!pt) { CloseHandle(h); return NULL; }
    pt->handle = h;
    return pt;
}

void platform_thread_join(platform_thread *t) {
    if (!t) return;
    WaitForSingleObject(t->handle, INFINITE);
    CloseHandle(t->handle);
    free(t);
}

static_assert(sizeof(CRITICAL_SECTION) <= sizeof(((platform_mutex *)0)->storage), "CRITICAL_SECTION too large");

void platform_mutex_init(platform_mutex *m)    { InitializeCriticalSection((CRITICAL_SECTION *)m->storage); }
void platform_mutex_lock(platform_mutex *m)    { EnterCriticalSection((CRITICAL_SECTION *)m->storage); }
void platform_mutex_unlock(platform_mutex *m)  { LeaveCriticalSection((CRITICAL_SECTION *)m->storage); }
void platform_mutex_destroy(platform_mutex *m) { DeleteCriticalSection((CRITICAL_SECTION *)m->storage); }

#else // POSIX

#include <pthread.h>

struct platform_thread { pthread_t handle; };

typedef struct { void (*fn)(void *); void *arg; } thread_trampoline_args;

static void *thread_trampoline(void *p) {
    thread_trampoline_args *t = (thread_trampoline_args *)p;
    void (*fn)(void *) = t->fn;
    void *arg = t->arg;
    free(t);
    fn(arg);
    return NULL;
}

platform_thread *platform_thread_start(void (*fn)(void *arg), void *arg) {
    thread_trampoline_args *t = malloc(sizeof *t);
    if (!t) return NULL;
    t->fn = fn;
    t->arg = arg;

    platform_thread *pt = malloc(sizeof *pt);
    if (!pt) { free(t); return NULL; }

    if (pthread_create(&pt->handle, NULL, thread_trampoline, t) != 0) {
        free(pt);
        free(t);
        return NULL;
    }
    return pt;
}

void platform_thread_join(platform_thread *t) {
    if (!t) return;
    pthread_join(t->handle, NULL);
    free(t);
}

static_assert(sizeof(pthread_mutex_t) <= sizeof(((platform_mutex *)0)->storage), "pthread_mutex_t too large");

void platform_mutex_init(platform_mutex *m)    { pthread_mutex_init((pthread_mutex_t *)m->storage, NULL); }
void platform_mutex_lock(platform_mutex *m)    { pthread_mutex_lock((pthread_mutex_t *)m->storage); }
void platform_mutex_unlock(platform_mutex *m)  { pthread_mutex_unlock((pthread_mutex_t *)m->storage); }
void platform_mutex_destroy(platform_mutex *m) { pthread_mutex_destroy((pthread_mutex_t *)m->storage); }

#endif
