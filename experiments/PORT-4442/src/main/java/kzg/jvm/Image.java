package kzg.jvm;

import java.io.ByteArrayOutputStream;
import java.io.DataInputStream;
import java.io.DataOutputStream;
import java.io.IOException;
import java.io.InputStream;
import java.io.UncheckedIOException;
import java.security.MessageDigest;
import java.security.NoSuchAlgorithmException;
import java.util.Arrays;
import java.util.zip.Deflater;
import java.util.zip.DeflaterOutputStream;
import java.util.zip.InflaterInputStream;

/**
 * Linear memory of the module as it was right after the trusted setup had been loaded and checked.
 * Addresses in linear memory are relative, so the image is valid in any process and on any CPU.
 */
final class Image {
  private static final int MAGIC = 0x4b5a4731; // KZG1

  /** Data segments, trusted setup and derived tables. Shorter than the memory a call needs. */
  final byte[] memory;

  final int stackPointer;

  /** First free address: where the region of a call starts. */
  final int mark;

  /** {@link TrustedSetup#digest} of the setup in this image. */
  final byte[] setup;

  Image(byte[] memory, int stackPointer, int mark, byte[] setup) {
    this.memory = memory;
    this.stackPointer = stackPointer;
    this.mark = mark;
    this.setup = setup;
  }

  byte[] encode() {
    try {
      ByteArrayOutputStream bytes = new ByteArrayOutputStream();
      DataOutputStream out = new DataOutputStream(bytes);
      out.writeInt(MAGIC);
      out.writeInt(stackPointer);
      out.writeInt(mark);
      out.writeInt(memory.length);
      out.write(setup);
      out.write(sha256(memory, stackPointer, mark, setup));
      try (DeflaterOutputStream packed =
          new DeflaterOutputStream(out, new Deflater(Deflater.BEST_COMPRESSION))) {
        packed.write(memory);
      }
      return bytes.toByteArray();
    } catch (IOException e) {
      throw new UncheckedIOException(e);
    }
  }

  static Image decode(InputStream stream) throws IOException {
    DataInputStream in = new DataInputStream(stream);
    if (in.readInt() != MAGIC) throw new IOException("Not a KZG image");
    int stackPointer = in.readInt();
    int mark = in.readInt();
    int length = in.readInt();
    byte[] setup = new byte[32];
    in.readFully(setup);
    byte[] digest = new byte[32];
    in.readFully(digest);
    if (length < 0 || length > 1 << 28) throw new IOException("Implausible KZG image size");
    byte[] memory = new byte[length];
    new DataInputStream(new InflaterInputStream(in, new java.util.zip.Inflater(), 1 << 16))
        .readFully(memory);
    if (!MessageDigest.isEqual(digest, sha256(memory, stackPointer, mark, setup))) {
      throw new IOException("The KZG image is corrupt");
    }
    return new Image(memory, stackPointer, mark, setup);
  }

  static byte[] sha256(byte[] memory, int stackPointer, int mark, byte[] setup) {
    try {
      MessageDigest d = MessageDigest.getInstance("SHA-256");
      d.update((stackPointer + ":" + mark + ":" + memory.length + ";").getBytes("US-ASCII"));
      d.update(setup);
      return d.digest(memory);
    } catch (NoSuchAlgorithmException | IOException e) {
      throw new IllegalStateException(e);
    }
  }

  /** A fresh machine with this image and {@code workspace} further bytes for one call. */
  Cpu boot(int workspace) {
    return new Cpu(Arrays.copyOf(memory, Math.addExact(memory.length, workspace)), stackPointer);
  }
}
