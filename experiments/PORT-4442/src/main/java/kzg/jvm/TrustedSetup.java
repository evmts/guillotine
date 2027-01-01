package kzg.jvm;

import java.io.IOException;
import java.nio.file.Files;
import java.nio.file.Path;
import java.security.MessageDigest;
import java.security.NoSuchAlgorithmException;

/** The points of a {@code trusted_setup.txt}. Checking them is left to c-kzg. */
final class TrustedSetup {
  private static final int G1_POINTS = 4096;
  private static final int G2_POINTS = 65;

  final byte[] g1Lagrange;
  final byte[] g2Monomial;
  final byte[] g1Monomial;

  private TrustedSetup(String[] words) throws IOException {
    if (words.length != 2 + 2 * G1_POINTS + G2_POINTS
        || !words[0].equals("" + G1_POINTS)
        || !words[1].equals("" + G2_POINTS)) {
      throw new IOException("Unexpected trusted setup dimensions");
    }
    g1Lagrange = points(words, 2, G1_POINTS, 48);
    g2Monomial = points(words, 2 + G1_POINTS, G2_POINTS, 96);
    g1Monomial = points(words, 2 + G1_POINTS + G2_POINTS, G1_POINTS, 48);
  }

  static TrustedSetup read(Path file) throws IOException {
    return new TrustedSetup(Files.readString(file).trim().split("\\s+"));
  }

  /** SHA-256 of the points. Does not depend on white space or letter case in the file. */
  byte[] digest() {
    try {
      MessageDigest d = MessageDigest.getInstance("SHA-256");
      d.update(g1Lagrange);
      d.update(g2Monomial);
      return d.digest(g1Monomial);
    } catch (NoSuchAlgorithmException e) {
      throw new IllegalStateException(e);
    }
  }

  private static byte[] points(String[] words, int first, int count, int size) throws IOException {
    byte[] out = new byte[count * size];
    for (int i = 0; i < count; i++) {
      String w = words[first + i];
      if (w.length() != 2 * size) throw new IOException("Malformed point " + i);
      for (int j = 0; j < 2 * size; j++) {
        int digit = Character.digit(w.charAt(j), 16);
        if (digit < 0) throw new IOException("Malformed point " + i);
        out[i * size + j / 2] = (byte) (out[i * size + j / 2] << 4 | digit);
      }
    }
    return out;
  }
}
