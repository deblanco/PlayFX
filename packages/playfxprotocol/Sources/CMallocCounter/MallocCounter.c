#include "MallocCounter.h"

#include <dlfcn.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdint.h>

typedef void (*malloc_logger_t)(uint32_t type, uintptr_t arg1, uintptr_t arg2, uintptr_t arg3, uintptr_t result,
                                uint32_t frames_to_skip);

#define SLOT_COUNT 16
// stack_logging_type_alloc: malloc, calloc, realloc (a free is stack_logging_type_dealloc, 4).
#define ALLOCATION_EVENT 2u

static _Atomic(pthread_t) threads[SLOT_COUNT];
static _Atomic long counts[SLOT_COUNT];
static _Atomic int registered;

static malloc_logger_t *logger_slot(void) {
    return (malloc_logger_t *)dlsym(RTLD_DEFAULT, "malloc_logger");
}

static void hook(uint32_t type, uintptr_t arg1, uintptr_t arg2, uintptr_t arg3, uintptr_t result,
                 uint32_t frames_to_skip) {
    (void)arg1; (void)arg2; (void)arg3; (void)result; (void)frames_to_skip;
    if ((type & ALLOCATION_EVENT) == 0) return;
    pthread_t me = pthread_self();
    int n = atomic_load_explicit(&registered, memory_order_acquire);
    for (int i = 0; i < n; i++) {
        if (atomic_load_explicit(&threads[i], memory_order_relaxed) == me) {
            atomic_fetch_add_explicit(&counts[i], 1, memory_order_relaxed);
            return;
        }
    }
}

bool pfx_malloc_counter_available(void) { return logger_slot() != NULL; }

void pfx_malloc_counter_reset(void) {
    atomic_store_explicit(&registered, 0, memory_order_release);
    for (int i = 0; i < SLOT_COUNT; i++) {
        atomic_store_explicit(&threads[i], NULL, memory_order_relaxed);
        atomic_store_explicit(&counts[i], 0, memory_order_relaxed);
    }
}

void pfx_malloc_counter_register_current_thread(void) {
    static pthread_mutex_t lock = PTHREAD_MUTEX_INITIALIZER;
    pthread_t me = pthread_self();
    pthread_mutex_lock(&lock);
    int n = atomic_load_explicit(&registered, memory_order_relaxed);
    int known = 0;
    for (int i = 0; i < n; i++) {
        if (atomic_load_explicit(&threads[i], memory_order_relaxed) == me) known = 1;
    }
    if (!known && n < SLOT_COUNT) {
        atomic_store_explicit(&threads[n], me, memory_order_relaxed);
        atomic_store_explicit(&counts[n], 0, memory_order_relaxed);
        atomic_store_explicit(&registered, n + 1, memory_order_release);
    }
    pthread_mutex_unlock(&lock);
}

bool pfx_malloc_counter_start(void) {
    malloc_logger_t *slot = logger_slot();
    if (slot == NULL) return false;
    for (int i = 0; i < SLOT_COUNT; i++) atomic_store_explicit(&counts[i], 0, memory_order_relaxed);
    *slot = hook;
    return true;
}

long pfx_malloc_counter_stop(void) {
    malloc_logger_t *slot = logger_slot();
    if (slot != NULL) *slot = NULL;
    long total = 0;
    int n = atomic_load_explicit(&registered, memory_order_acquire);
    for (int i = 0; i < n; i++) total += atomic_load_explicit(&counts[i], memory_order_relaxed);
    return total;
}
