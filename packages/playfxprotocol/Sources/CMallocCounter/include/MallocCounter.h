#ifndef PLAYFX_MALLOC_COUNTER_H
#define PLAYFX_MALLOC_COUNTER_H

#include <stdbool.h>

// Counts the allocations made by registered threads, through libmalloc's `malloc_logger` hook (the transport
// benchmark and the allocation tests).
//
// The hook runs inside every malloc and free of every thread of the process while it is installed, so it is plain C
// that touches nothing but atomics: a hook written in Swift reaches the Swift runtime from inside malloc (a debug
// build's exclusivity checks keep a per-thread context that is itself allocated on a thread's first use), which can
// recurse into the hook until the stack overflows (SIGBUS on the guard page).

/// True when libmalloc exposes `malloc_logger`.
bool pfx_malloc_counter_available(void);

/// Forgets the registered threads and their counts. Call while the hook is not installed.
void pfx_malloc_counter_reset(void);

/// Adds the calling thread to the counted ones (up to 16; once only). Never allocates.
void pfx_malloc_counter_register_current_thread(void);

/// Zeroes the counts and installs the hook. False when `malloc_logger` is not available.
bool pfx_malloc_counter_start(void);

/// Removes the hook and returns the allocations the registered threads made since `pfx_malloc_counter_start`.
long pfx_malloc_counter_stop(void);

#endif
