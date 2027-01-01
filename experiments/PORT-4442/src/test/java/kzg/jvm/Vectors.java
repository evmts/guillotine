package kzg.jvm;

import java.io.IOException;
import java.nio.file.Files;
import java.nio.file.Path;
import java.util.ArrayList;
import java.util.Arrays;
import java.util.List;
import java.util.Map;
import java.util.TreeMap;
import java.util.stream.Collectors;
import java.util.stream.Stream;

/** Runs the published consensus vectors against any {@link Kzg}. */
final class Vectors {
  /** Expected result of a fixture whose input the library must reject. */
  private static final Object REJECTED =
      new Object() {
        @Override
        public String toString() {
          return "rejected";
        }
      };

  static final class Report {
    final Map<String, int[]> perOperation = new TreeMap<>(); // {passed, total}
    final List<String> failures = new ArrayList<>();
    int passed;
    int rejections;

    void print(String title) {
      System.out.println(title);
      perOperation.forEach((k, v) -> System.out.printf("  %-32s %3d / %d%n", k, v[0], v[1]));
      System.out.printf(
          "  passed %d, failed %d, of which must-reject vectors %d%n",
          passed, failures.size(), rejections);
      failures.stream().limit(5).forEach(f -> System.out.println("  FAILED " + f));
    }
  }

  static List<Fixture> load(Path root) throws IOException {
    List<Path> files;
    try (Stream<Path> walk = Files.walk(root)) {
      files =
          walk.filter(p -> p.getFileName().toString().equals("data.yaml"))
              // The challenge functions are internal to c-kzg and not part of the Java binding.
              .filter(p -> !p.toString().contains("challenge"))
              .sorted()
              .collect(Collectors.toList());
    }
    if (files.isEmpty()) throw new IOException("No vectors under " + root);
    List<Fixture> out = new ArrayList<>();
    for (Path p : files) out.add(Fixture.read(p));
    return out;
  }

  static Report run(Kzg kzg, List<Fixture> fixtures) {
    Report report = new Report();
    for (Fixture f : fixtures) {
      Object expected = f.output == null ? REJECTED : normalize(f);
      if (expected == REJECTED) report.rejections++;
      Object actual;
      try {
        actual = apply(kzg, f);
        if (actual == null) actual = REJECTED;
      } catch (KzgException e) {
        actual = e.reason() == KzgException.Reason.BAD_ARGUMENTS ? REJECTED : e;
      } catch (RuntimeException e) {
        actual = e;
      }
      int[] count = report.perOperation.computeIfAbsent(f.operation, k -> new int[2]);
      count[1]++;
      if (same(expected, actual)) {
        count[0]++;
        report.passed++;
      } else {
        report.failures.add(
            f.path.getParent().getFileName() + ": expected " + show(expected) + ", got " + show(actual));
      }
    }
    return report;
  }

  private static boolean same(Object a, Object b) {
    if (a instanceof byte[] && b instanceof byte[]) return Arrays.equals((byte[]) a, (byte[]) b);
    if (a instanceof byte[][] && b instanceof byte[][]) return Arrays.deepEquals((byte[][]) a, (byte[][]) b);
    return a.equals(b);
  }

  private static String show(Object o) {
    if (o instanceof byte[]) return "bytes#" + Arrays.hashCode((byte[]) o);
    if (o instanceof byte[][]) return "bytes#" + Arrays.deepHashCode((byte[][]) o);
    return o.toString();
  }

  private static Object normalize(Fixture f) {
    if (!(f.output instanceof List)) return f.output;
    List<?> list = (List<?>) f.output;
    switch (f.operation) {
      case "compute_kzg_proof":
        return new byte[][] {(byte[]) list.get(0), (byte[]) list.get(1)};
      case "compute_cells":
        return Fixture.join(list, Kzg.BYTES_PER_CELL);
      default:
        return new byte[][] {
          Fixture.join((List<?>) list.get(0), Kzg.BYTES_PER_CELL),
          Fixture.join((List<?>) list.get(1), Kzg.BYTES_PER_POINT)
        };
    }
  }

  /** Returns null when an item has a size that flat arrays cannot express, which is a rejection. */
  private static Object apply(Kzg kzg, Fixture f) {
    switch (f.operation) {
      case "blob_to_kzg_commitment":
        return kzg.blobToCommitment(f.bytes("blob"));
      case "compute_kzg_proof":
        return kzg.computeProof(f.bytes("blob"), f.bytes("z"));
      case "compute_blob_kzg_proof":
        return kzg.computeBlobProof(f.bytes("blob"), f.bytes("commitment"));
      case "verify_kzg_proof":
        return kzg.verifyProof(f.bytes("commitment"), f.bytes("z"), f.bytes("y"), f.bytes("proof"));
      case "verify_blob_kzg_proof":
        return kzg.verifyBlobProof(f.bytes("blob"), f.bytes("commitment"), f.bytes("proof"));
      case "verify_blob_kzg_proof_batch":
        {
          byte[] blobs = f.joined("blobs", Kzg.BYTES_PER_BLOB);
          byte[] commitments = f.joined("commitments", Kzg.BYTES_PER_POINT);
          byte[] proofs = f.joined("proofs", Kzg.BYTES_PER_POINT);
          if (blobs == null || commitments == null || proofs == null) return null;
          return kzg.verifyBlobProofBatch(blobs, commitments, proofs, f.count("blobs"));
        }
      case "compute_cells":
        return kzg.computeCells(f.bytes("blob"));
      case "compute_cells_and_kzg_proofs":
        return kzg.computeCellsAndProofs(f.bytes("blob"));
      case "recover_cells_and_kzg_proofs":
        {
          byte[] cells = f.joined("cells", Kzg.BYTES_PER_CELL);
          return cells == null ? null : kzg.recoverCellsAndProofs(f.longs("cell_indices"), cells);
        }
      case "verify_cell_kzg_proof_batch":
        {
          byte[] commitments = f.joined("commitments", Kzg.BYTES_PER_POINT);
          byte[] cells = f.joined("cells", Kzg.BYTES_PER_CELL);
          byte[] proofs = f.joined("proofs", Kzg.BYTES_PER_POINT);
          if (commitments == null || cells == null || proofs == null) return null;
          return kzg.verifyCellProofBatch(commitments, f.longs("cell_indices"), cells, proofs);
        }
      default:
        throw new IllegalStateException("Unknown operation " + f.operation);
    }
  }
}
