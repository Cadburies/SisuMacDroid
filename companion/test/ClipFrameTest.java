import com.frikolivier.sisumacdroid.companion.ClipFrame;
import java.io.ByteArrayInputStream;
import java.io.EOFException;
import java.nio.charset.StandardCharsets;

/** Plain-Java tests for the wire format; run by companion/build.sh test. */
public final class ClipFrameTest {
    private static int failures = 0;

    public static void main(String[] args) throws Exception {
        roundTrip("hello");
        roundTrip("");
        roundTrip("naïve café 日本語 😀\nline two\0nul");
        rejects(withMagic("XMDC", 1, "x".getBytes(StandardCharsets.UTF_8)), "bad-frame");
        rejects(withMagic("SMDC", 2, "x".getBytes(StandardCharsets.UTF_8)), "bad-version");
        rejects(header(ClipFrame.MAX_BYTES + 1), "too-big");
        rejects(withMagic("SMDC", 1, new byte[] {(byte) 0xC3, (byte) 0x28}), "bad-utf8");
        truncatedStreamFails();
        check("OK\n".equals(new String(ClipFrame.reply(null), StandardCharsets.US_ASCII)), "ok reply");
        check("ERR too-big\n".equals(new String(ClipFrame.reply("too-big"), StandardCharsets.US_ASCII)), "err reply");
        if (failures > 0) {
            System.err.println("ClipFrameTest: " + failures + " failure(s)");
            System.exit(1);
        }
        System.out.println("ClipFrameTest: ok");
    }

    private static void roundTrip(String text) throws Exception {
        String back = ClipFrame.read(new ByteArrayInputStream(ClipFrame.encode(text)));
        check(text.equals(back), "round trip: " + text.length() + " chars");
    }

    private static void rejects(byte[] frame, String code) throws Exception {
        try {
            ClipFrame.read(new ByteArrayInputStream(frame));
            check(false, "expected " + code);
        } catch (ClipFrame.BadFrame bad) {
            check(code.equals(bad.code), "expected " + code + ", got " + bad.code);
        }
    }

    private static void truncatedStreamFails() throws Exception {
        byte[] full = ClipFrame.encode("truncated");
        byte[] cut = java.util.Arrays.copyOf(full, full.length - 2);
        try {
            ClipFrame.read(new ByteArrayInputStream(cut));
            check(false, "truncated frame accepted");
        } catch (EOFException expected) {
            // A dead stream is an IOException, not a protocol error.
        }
    }

    private static byte[] withMagic(String magic, int version, byte[] body) {
        byte[] frame = new byte[9 + body.length];
        System.arraycopy(magic.getBytes(StandardCharsets.US_ASCII), 0, frame, 0, 4);
        frame[4] = (byte) version;
        frame[5] = (byte) (body.length >>> 24);
        frame[6] = (byte) (body.length >>> 16);
        frame[7] = (byte) (body.length >>> 8);
        frame[8] = (byte) body.length;
        System.arraycopy(body, 0, frame, 9, body.length);
        return frame;
    }

    private static byte[] header(int length) {
        byte[] frame = withMagic("SMDC", 1, new byte[0]);
        frame[5] = (byte) (length >>> 24);
        frame[6] = (byte) (length >>> 16);
        frame[7] = (byte) (length >>> 8);
        frame[8] = (byte) length;
        return frame;
    }

    private static void check(boolean condition, String what) {
        if (!condition) {
            failures++;
            System.err.println("FAIL: " + what);
        }
    }
}
