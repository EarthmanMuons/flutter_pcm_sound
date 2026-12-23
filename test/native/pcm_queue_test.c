#include "PcmQueue.h"

#include <pthread.h>
#include <stdio.h>

#define CHECK(condition) \
    do { \
        if (!(condition)) { \
            fprintf(stderr, "%s:%d: %s\n", __FILE__, __LINE__, #condition); \
            exit(1); \
        } \
    } while (0)

static void testReadsAcrossChunks(void) {
    PcmQueue queue;
    CHECK(PcmQueueInit(&queue));
    uint8_t out[8] = {0};
    CHECK(PcmQueueRead(&queue, out, 8) == 0);

    CHECK(PcmQueueWrite(&queue, "abc", 3));
    CHECK(PcmQueueWrite(&queue, "", 0));
    CHECK(PcmQueueWrite(&queue, "defg", 4));
    CHECK(PcmQueueLength(&queue) == 7);

    CHECK(PcmQueueRead(&queue, out, 5) == 5);
    CHECK(memcmp(out, "abcde", 5) == 0);
    CHECK(PcmQueueLength(&queue) == 2);

    CHECK(PcmQueueRead(&queue, out, 8) == 2);
    CHECK(memcmp(out, "fg", 2) == 0);
    CHECK(PcmQueueLength(&queue) == 0);
    CHECK(PcmQueueWritten(&queue) == 7);

    CHECK(PcmQueueWrite(&queue, "h", 1));
    CHECK(PcmQueueRead(&queue, out, 8) == 1);
    CHECK(out[0] == 'h');
    PcmQueueDispose(&queue);
}

static void testClearDiscardsUnreadBytes(void) {
    PcmQueue queue;
    CHECK(PcmQueueInit(&queue));
    PcmQueueClear(&queue);
    CHECK(PcmQueueLength(&queue) == 0);

    uint8_t out[8] = {0};
    CHECK(PcmQueueWrite(&queue, "abc", 3));
    CHECK(PcmQueueWrite(&queue, "def", 3));
    CHECK(PcmQueueRead(&queue, out, 1) == 1);
    PcmQueueClear(&queue);
    CHECK(PcmQueueLength(&queue) == 0);
    CHECK(PcmQueueRead(&queue, out, 8) == 0);

    CHECK(PcmQueueWrite(&queue, "gh", 2));
    CHECK(PcmQueueLength(&queue) == 2);
    CHECK(PcmQueueRead(&queue, out, 8) == 2);
    CHECK(memcmp(out, "gh", 2) == 0);
    PcmQueueDispose(&queue);
}

enum { kTotalBytes = 4 * 1024 * 1024 };

static void *produce(void *context) {
    uint8_t chunk[1500];
    size_t sent = 0;
    for (size_t size = 1; sent < kTotalBytes; size = size * 7 % 1499 + 1) {
        size_t count = size < kTotalBytes - sent ? size : kTotalBytes - sent;
        for (size_t i = 0; i < count; i++) {chunk[i] = (uint8_t)((sent + i) % 251);}
        CHECK(PcmQueueWrite(context, chunk, count));
        sent += count;
    }
    return NULL;
}

static void testKeepsOrderAcrossThreads(void) {
    PcmQueue queue;
    CHECK(PcmQueueInit(&queue));
    pthread_t producer;
    CHECK(pthread_create(&producer, NULL, produce, &queue) == 0);

    uint8_t out[1024];
    size_t received = 0;
    while (received < kTotalBytes) {
        size_t count = PcmQueueRead(&queue, out, sizeof(out));
        for (size_t i = 0; i < count; i++) {CHECK(out[i] == (received + i) % 251);}
        received += count;
        CHECK(PcmQueueLength(&queue) <= kTotalBytes - received);
    }

    CHECK(pthread_join(producer, NULL) == 0);
    CHECK(PcmQueueLength(&queue) == 0);
    PcmQueueDispose(&queue);
}

int main(void) {
    testReadsAcrossChunks();
    testClearDiscardsUnreadBytes();
    testKeepsOrderAcrossThreads();
    return 0;
}
