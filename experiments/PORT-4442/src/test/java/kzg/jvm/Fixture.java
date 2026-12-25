package kzg.jvm;

import java.io.IOException;
import java.nio.file.Files;
import java.nio.file.Path;
import java.util.ArrayList;
import java.util.HashMap;
import java.util.List;
import java.util.Map;

/**
 * Reads the YAML subset of the consensus test vectors: string scalars, block lists, flow lists of
 * integers and one level of nested lists. Unknown syntax is an error, never silently skipped.
 */
final class Fixture {
  final Path path;
  final String operation;
  private final Map<String, Object> input = new HashMap<>();
  Object output;

  private Fixture(Path path) {
    this.path = path;
    this.operation = path.getParent().getParent().getParent().getFileName().toString();
  }

  static Fixture read(Path path) throws IOException {
    Fixture f = new Fixture(path);
    List<String> lines = Files.readAllLines(path);
    boolean inOutput = false;
    String key = null;
    for (int i = 0; i < lines.size(); i++) {
      String line = lines.get(i);
      String text = line.trim();
      if (text.isEmpty()) continue;
      if (line.startsWith("input:")) continue;
      if (line.startsWith("output:")) {
        inOutput = true;
        key = "output";
        text = text.substring(7).trim();
      } else if (!inOutput && line.startsWith("  ") && line.length() > 2 && Character.isLetter(line.charAt(2))) {
        int colon = text.indexOf(':');
        key = text.substring(0, colon);
        text = text.substring(colon + 1).trim();
      }
      if (text.startsWith("[")) {
        StringBuilder flow = new StringBuilder(text);
        while (flow.charAt(flow.length() - 1) != ']') flow.append(' ').append(lines.get(++i).trim());
        List<Object> values = new ArrayList<>();
        for (String v : flow.substring(1, flow.length() - 1).split(",")) {
          if (!v.trim().isEmpty()) values.add(scalar(v.trim()));
        }
        f.store(key, values);
      } else if (text.startsWith("- - ")) {
        List<Object> nested = new ArrayList<>();
        nested.add(scalar(text.substring(4)));
        f.list(key).add(nested);
      } else if (text.startsWith("- ")) {
        List<Object> list = f.list(key);
        Object last = list.isEmpty() ? null : list.get(list.size() - 1);
        if (last instanceof List && line.startsWith("  ")) {
          @SuppressWarnings("unchecked")
          List<Object> nested = (List<Object>) last;
          nested.add(scalar(text.substring(2)));
        } else {
          list.add(scalar(text.substring(2)));
        }
      } else if (!text.isEmpty()) {
        f.store(key, scalar(text));
      }
    }
    return f;
  }

  private void store(String key, Object value) {
    if (key.equals("output")) output = value;
    else input.put(key, value);
  }

  @SuppressWarnings("unchecked")
  private List<Object> list(String key) {
    Object current = key.equals("output") ? output : input.get(key);
    if (current == null) {
      current = new ArrayList<>();
      store(key, current);
    }
    return (List<Object>) current;
  }

  private static Object scalar(String s) {
    if (s.equals("null")) return null;
    if (s.equals("true")) return true;
    if (s.equals("false")) return false;
    if (s.startsWith("'") && s.endsWith("'")) return hex(s.substring(1, s.length() - 1));
    if (s.chars().allMatch(Character::isDigit)) return Long.parseUnsignedLong(s);
    throw new IllegalArgumentException("Unsupported fixture syntax: " + s);
  }

  static byte[] hex(String s) {
    if (!s.startsWith("0x") || s.length() % 2 != 0) throw new IllegalArgumentException("Not hex");
    byte[] out = new byte[s.length() / 2 - 1];
    for (int i = 0; i < out.length; i++) {
      out[i] =
          (byte)
              (Character.digit(s.charAt(2 * i + 2), 16) << 4 | Character.digit(s.charAt(2 * i + 3), 16));
    }
    return out;
  }

  byte[] bytes(String key) {
    if (!input.containsKey(key)) throw new IllegalArgumentException("No input " + key + " in " + path);
    return (byte[]) input.get(key);
  }

  int count(String key) {
    return ((List<?>) input.get(key)).size();
  }

  /** Items joined end to end, or null if one does not have the expected size. */
  byte[] joined(String key, int itemSize) {
    return join((List<?>) input.get(key), itemSize);
  }

  static byte[] join(List<?> items, int itemSize) {
    byte[] out = new byte[items.size() * itemSize];
    for (int i = 0; i < items.size(); i++) {
      byte[] item = (byte[]) items.get(i);
      if (item.length != itemSize) return null;
      System.arraycopy(item, 0, out, i * itemSize, itemSize);
    }
    return out;
  }

  long[] longs(String key) {
    return ((List<?>) input.get(key)).stream().mapToLong(v -> (Long) v).toArray();
  }
}
