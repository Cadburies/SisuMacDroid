package com.frikolivier.sisumacdroid.companion;

import java.io.DataInputStream;
import java.io.IOException;
import java.io.InputStream;
import java.nio.ByteBuffer;
import java.nio.charset.CharacterCodingException;
import java.nio.charset.CodingErrorAction;
import java.nio.charset.StandardCharsets;

/**
 * One clipboard message from the Mac: "SMDC", version byte 1, big-endian
 * u32 length, then that many bytes of UTF-8 text. The reply is one ASCII
 * line: "OK" or "ERR <code>". Pure Java so it is tested on the Mac.
 */
public final class ClipFrame {
    public static final byte[] MAGIC = {'S', 'M', 'D', 'C'};
    public static final int VERSION = 1;
    /** Matches the Mac side's limit; larger text is truncated there. */
    public static final int MAX_BYTES = 1 << 20;

    public static final class BadFrame extends Exception {
        public final String code;

        BadFrame(String code) {
            super(code);
            this.code = code;
        }
    }

    private ClipFrame() {}

    /** Reads one frame. Throws BadFrame for a protocol violation, IOException for a dead stream. */
    public static String read(InputStream stream) throws IOException, BadFrame {
        DataInputStream in = new DataInputStream(stream);
        byte[] magic = new byte[4];
        in.readFully(magic);
        for (int i = 0; i < 4; i++) {
            if (magic[i] != MAGIC[i]) throw new BadFrame("bad-frame");
        }
        if (in.readUnsignedByte() != VERSION) throw new BadFrame("bad-version");
        long length = in.readInt() & 0xFFFFFFFFL;
        if (length > MAX_BYTES) throw new BadFrame("too-big");
        byte[] text = new byte[(int) length];
        in.readFully(text);
        try {
            return StandardCharsets.UTF_8.newDecoder()
                .onMalformedInput(CodingErrorAction.REPORT)
                .onUnmappableCharacter(CodingErrorAction.REPORT)
                .decode(ByteBuffer.wrap(text))
                .toString();
        } catch (CharacterCodingException e) {
            throw new BadFrame("bad-utf8");
        }
    }

    public static byte[] encode(String text) {
        byte[] body = text.getBytes(StandardCharsets.UTF_8);
        ByteBuffer frame = ByteBuffer.allocate(9 + body.length);
        frame.put(MAGIC).put((byte) VERSION).putInt(body.length).put(body);
        return frame.array();
    }

    public static byte[] reply(String codeOrNull) {
        String line = codeOrNull == null ? "OK\n" : "ERR " + codeOrNull + "\n";
        return line.getBytes(StandardCharsets.US_ASCII);
    }
}
