#ifndef PCM_QUEUE_H
#define PCM_QUEUE_H

#include <stdatomic.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

// An unbounded byte queue for one producer thread and one consumer thread.
//
// Reading never locks, allocates, or frees, so it is safe on a real-time audio
// thread. Each write frees the chunks that the consumer has moved past, so the
// last ones stay allocated until the next write or disposal.

typedef struct PcmChunk {
    _Atomic(struct PcmChunk *) next;
    size_t length;
    uint8_t bytes[];
} PcmChunk;

typedef struct {
    PcmChunk *oldest;              // producer only
    PcmChunk *newest;              // producer only
    _Atomic(PcmChunk *) current;   // advanced by the consumer
    size_t offset;                 // consumer only
    _Atomic(uint64_t) written;
    _Atomic(uint64_t) read;
} PcmQueue;

static inline PcmChunk *PcmChunkCreate(const void *bytes, size_t length) {
    PcmChunk *chunk = malloc(sizeof(PcmChunk) + length);
    if (chunk == NULL) {return NULL;}
    atomic_init(&chunk->next, NULL);
    chunk->length = length;
    if (length > 0) {memcpy(chunk->bytes, bytes, length);}
    return chunk;
}

static inline bool PcmQueueInit(PcmQueue *queue) {
    PcmChunk *empty = PcmChunkCreate(NULL, 0);
    if (empty == NULL) {return false;}
    queue->oldest = empty;
    queue->newest = empty;
    queue->offset = 0;
    atomic_init(&queue->current, empty);
    atomic_init(&queue->written, 0);
    atomic_init(&queue->read, 0);
    return true;
}

// Neither thread may be using the queue.
static inline void PcmQueueDispose(PcmQueue *queue) {
    PcmChunk *chunk = queue->oldest;
    while (chunk != NULL) {
        PcmChunk *next = atomic_load_explicit(&chunk->next, memory_order_relaxed);
        free(chunk);
        chunk = next;
    }
    queue->oldest = NULL;
    queue->newest = NULL;
}

// Producer only. Returns false if out of memory.
static inline bool PcmQueueWrite(PcmQueue *queue, const void *bytes, size_t length) {
    PcmChunk *current = atomic_load_explicit(&queue->current, memory_order_acquire);
    while (queue->oldest != current) {
        PcmChunk *next = atomic_load_explicit(&queue->oldest->next, memory_order_relaxed);
        free(queue->oldest);
        queue->oldest = next;
    }

    if (length == 0) {return true;}
    PcmChunk *chunk = PcmChunkCreate(bytes, length);
    if (chunk == NULL) {return false;}

    // Counted before it is readable, so that read can never exceed written.
    atomic_fetch_add_explicit(&queue->written, length, memory_order_relaxed);
    atomic_store_explicit(&queue->newest->next, chunk, memory_order_release);
    queue->newest = chunk;
    return true;
}

// Consumer only. Returns the number of bytes copied.
static inline size_t PcmQueueRead(PcmQueue *queue, void *bytes, size_t length) {
    PcmChunk *chunk = atomic_load_explicit(&queue->current, memory_order_relaxed);
    size_t copied = 0;
    while (copied < length) {
        size_t available = chunk->length - queue->offset;
        if (available == 0) {
            PcmChunk *next = atomic_load_explicit(&chunk->next, memory_order_acquire);
            if (next == NULL) {break;}
            chunk = next;
            queue->offset = 0;
            atomic_store_explicit(&queue->current, chunk, memory_order_release);
            continue;
        }
        size_t count = length - copied < available ? length - copied : available;
        memcpy((uint8_t *)bytes + copied, chunk->bytes + queue->offset, count);
        queue->offset += count;
        copied += count;
    }
    atomic_fetch_add_explicit(&queue->read, copied, memory_order_release);
    return copied;
}

// Discards everything unread. Neither thread may be using the queue.
static inline void PcmQueueClear(PcmQueue *queue) {
    atomic_store_explicit(&queue->current, queue->newest, memory_order_relaxed);
    queue->offset = queue->newest->length;
    atomic_store_explicit(&queue->read, atomic_load_explicit(&queue->written, memory_order_relaxed),
                          memory_order_relaxed);
}

// The total number of bytes ever written.
static inline uint64_t PcmQueueWritten(PcmQueue *queue) {
    return atomic_load_explicit(&queue->written, memory_order_relaxed);
}

static inline uint64_t PcmQueueLength(PcmQueue *queue) {
    uint64_t read = atomic_load_explicit(&queue->read, memory_order_acquire);
    return PcmQueueWritten(queue) - read;
}

#endif
