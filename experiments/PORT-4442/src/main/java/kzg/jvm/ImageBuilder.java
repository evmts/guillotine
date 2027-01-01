package kzg.jvm;

import java.io.IOException;
import java.nio.file.Files;
import java.nio.file.Path;
import java.nio.file.Paths;
import java.util.Arrays;

/**
 * Build step 2: lets c-kzg load and check a trusted setup once, then stores the resulting memory.
 *
 * <p>Usage: {@code ImageBuilder <initial memory> <stack pointer> <trusted_setup.txt> <kzg.img>}
 */
public final class ImageBuilder {
  public static void main(String[] args) throws IOException {
    byte[] initial = Files.readAllBytes(Paths.get(args[0]));
    Image image = build(initial, Integer.parseInt(args[1]), Paths.get(args[2]));
    byte[] packed = image.encode();
    Files.write(Paths.get(args[3]), packed);
    System.out.println("image " + image.memory.length + " bytes, compressed " + packed.length);
  }

  static Image build(byte[] initial, int stackPointer, Path trustedSetup) throws IOException {
    TrustedSetup setup = TrustedSetup.read(trustedSetup);

    // The inputs sit at the far end of a large memory, so they do not become part of the image.
    byte[] memory = Arrays.copyOf(initial, 96 << 20);
    int lagrange = place(setup.g1Lagrange, memory, 95 << 20);
    int g2 = place(setup.g2Monomial, memory, 94 << 20);
    int monomial = place(setup.g1Monomial, memory, 93 << 20);
    Cpu cpu = new Cpu(memory, stackPointer);
    int code =
        KzgCode.load_setup(
            monomial, setup.g1Monomial.length, lagrange, setup.g1Lagrange.length,
            g2, setup.g2Monomial.length, 0, cpu);
    if (code != 0) throw KzgException.ofCode(code);
    int mark = KzgCode.region_mark(cpu);
    if (mark >= monomial) throw new IOException("The setup did not fit");
    byte[] image = Arrays.copyOf(memory, mark);
    Arrays.fill(image, 0, stackPointer, (byte) 0); // dead stack frames
    return new Image(image, stackPointer, mark, setup.digest());
  }

  private static int place(byte[] value, byte[] memory, int at) {
    System.arraycopy(value, 0, memory, at, value.length);
    return at;
  }
}
