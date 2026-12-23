package com.lib.flutter_pcm_sound;

import java.io.ByteArrayOutputStream;
import java.nio.ByteBuffer;
import java.util.Arrays;

final class PcmWriterTest {
    /** Accepts the scripted amounts in turn, then repeats the last one. */
    private static final class FakeDevice implements PcmWriter.Device {
        final ByteArrayOutputStream accepted = new ByteArrayOutputStream();
        final int[] script;
        int calls = 0;

        FakeDevice(int... script) {
            this.script = script;
        }

        @Override
        public int write(ByteBuffer data) {
            int result = script[Math.min(calls++, script.length - 1)];
            int count = Math.min(result, data.remaining());
            for (int i = 0; i < count; i++) {accepted.write(data.get());}
            return result < 0 ? result : count;
        }
    }

    private static final byte[] SAMPLES = {1, 2, 3, 4, 5, 6, 7, 8, 9, 10};

    private static int write(FakeDevice device) throws InterruptedException {
        return new PcmWriter(device, () -> false, 0).write(ByteBuffer.wrap(SAMPLES));
    }

    private static void check(boolean condition, String message) {
        if (!condition) {throw new AssertionError(message);}
    }

    public static void main(String[] args) throws InterruptedException {
        FakeDevice partial = new FakeDevice(4, 0, 2, 100);
        check(write(partial) == 0, "a partial write should be completed");
        check(Arrays.equals(partial.accepted.toByteArray(), SAMPLES), "every byte should be written once");

        FakeDevice failing = new FakeDevice(4, -6);
        check(write(failing) == -6, "an error after a partial write should be returned");

        FakeDevice stalled = new FakeDevice(0);
        check(write(stalled) == PcmWriter.ERROR_STALLED, "a stalled device should fail");

        FakeDevice stopped = new FakeDevice(4);
        PcmWriter writer = new PcmWriter(stopped, () -> stopped.calls == 1, 0);
        check(writer.write(ByteBuffer.wrap(SAMPLES)) == 0, "stopping is not an error");
        check(stopped.accepted.size() == 4, "nothing should be written after stopping");
    }
}
