package com.lib.flutter_pcm_sound;

import java.nio.ByteBuffer;
import java.util.function.BooleanSupplier;

/**
 * Writes whole buffers to a device that may accept only part of one at a time.
 */
final class PcmWriter {
    /** Accepts some of the data, advancing its position, or returns a negative error code. */
    interface Device {
        int write(ByteBuffer data);
    }

    /** Returned when the device keeps accepting nothing. Distinct from AudioTrack's error codes. */
    static final int ERROR_STALLED = -1000;

    private static final int MAX_STALLED_WRITES = 200;

    private final Device mDevice;
    private final BooleanSupplier mShouldStop;
    private final long mStallDelayMs;

    PcmWriter(Device device, BooleanSupplier shouldStop, long stallDelayMs) {
        mDevice = device;
        mShouldStop = shouldStop;
        mStallDelayMs = stallDelayMs;
    }

    /** Returns zero once everything is written or writing should stop, or a negative error code. */
    int write(ByteBuffer data) throws InterruptedException {
        int stalledWrites = 0;
        while (data.hasRemaining() && !mShouldStop.getAsBoolean()) {
            int written = mDevice.write(data);
            if (written < 0) {return written;}
            if (written > 0) {
                stalledWrites = 0;
                continue;
            }
            if (++stalledWrites >= MAX_STALLED_WRITES) {return ERROR_STALLED;}
            Thread.sleep(mStallDelayMs);
        }
        return 0;
    }
}
