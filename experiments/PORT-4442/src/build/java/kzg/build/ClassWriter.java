package kzg.build;

import java.io.ByteArrayOutputStream;
import java.io.DataOutputStream;
import java.io.IOException;
import java.nio.charset.StandardCharsets;
import java.util.ArrayList;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;

/** Writes one class file (version 55, Java 11) of static methods. Only what the translator needs. */
final class ClassWriter {
  private final ByteArrayOutputStream poolBytes = new ByteArrayOutputStream();
  private final DataOutputStream pool = new DataOutputStream(poolBytes);
  private final Map<String, Integer> index = new LinkedHashMap<>();
  private int poolCount = 1;
  private final List<byte[]> methods = new ArrayList<>();
  final String name;

  ClassWriter(String name) {
    this.name = name;
  }

  private interface Body {
    void write() throws IOException;
  }

  private int entry(String key, int slots, Body body) {
    Integer known = index.get(key);
    if (known != null) return known;
    try {
      body.write();
    } catch (IOException e) {
      throw new IllegalStateException(e);
    }
    int at = poolCount;
    poolCount += slots;
    if (poolCount > 65535) throw new IllegalStateException("constant pool is full");
    index.put(key, at);
    return at;
  }

  int utf8(String s) {
    return entry(
        "u" + s,
        1,
        () -> {
          byte[] b = s.getBytes(StandardCharsets.UTF_8);
          pool.writeByte(1);
          pool.writeShort(b.length);
          pool.write(b);
        });
  }

  int classRef(String s) {
    int n = utf8(s);
    return entry(
        "c" + s,
        1,
        () -> {
          pool.writeByte(7);
          pool.writeShort(n);
        });
  }

  int intConst(int v) {
    return entry(
        "i" + v,
        1,
        () -> {
          pool.writeByte(3);
          pool.writeInt(v);
        });
  }

  int longConst(long v) {
    return entry(
        "l" + v,
        2,
        () -> {
          pool.writeByte(5);
          pool.writeLong(v);
        });
  }

  private int member(int tag, String owner, String member, String type) {
    int c = classRef(owner);
    int n = utf8(member);
    int t = utf8(type);
    int nt =
        entry(
            "n" + member + ":" + type,
            1,
            () -> {
              pool.writeByte(12);
              pool.writeShort(n);
              pool.writeShort(t);
            });
    return entry(
        "m" + tag + owner + "." + member + ":" + type,
        1,
        () -> {
          pool.writeByte(tag);
          pool.writeShort(c);
          pool.writeShort(nt);
        });
  }

  int fieldRef(String owner, String member, String type) {
    return member(9, owner, member, type);
  }

  int methodRef(String owner, String member, String type) {
    return member(10, owner, member, type);
  }

  void method(String member, String type, int maxStack, int maxLocals, byte[] code, byte[] frames, int frameCount) {
    try {
      ByteArrayOutputStream bytes = new ByteArrayOutputStream();
      DataOutputStream out = new DataOutputStream(bytes);
      out.writeShort(0x0008); // static, package private
      out.writeShort(utf8(member));
      out.writeShort(utf8(type));
      out.writeShort(1);
      out.writeShort(utf8("Code"));
      int frameAttribute = frameCount == 0 ? 0 : 6 + 2 + frames.length;
      out.writeInt(2 + 2 + 4 + code.length + 2 + 2 + frameAttribute);
      out.writeShort(maxStack);
      out.writeShort(maxLocals);
      out.writeInt(code.length);
      out.write(code);
      out.writeShort(0);
      out.writeShort(frameCount == 0 ? 0 : 1);
      if (frameCount != 0) {
        out.writeShort(utf8("StackMapTable"));
        out.writeInt(2 + frames.length);
        out.writeShort(frameCount);
        out.write(frames);
      }
      methods.add(bytes.toByteArray());
    } catch (IOException e) {
      throw new IllegalStateException(e);
    }
  }

  byte[] toBytes() {
    try {
      int self = classRef(name);
      int parent = classRef("java/lang/Object");
      ByteArrayOutputStream bytes = new ByteArrayOutputStream();
      DataOutputStream out = new DataOutputStream(bytes);
      out.writeInt(0xCAFEBABE);
      out.writeShort(0);
      out.writeShort(55);
      out.writeShort(poolCount);
      out.write(poolBytes.toByteArray());
      out.writeShort(0x0030); // final, super
      out.writeShort(self);
      out.writeShort(parent);
      out.writeShort(0);
      out.writeShort(0);
      out.writeShort(methods.size());
      for (byte[] m : methods) out.write(m);
      out.writeShort(0);
      return bytes.toByteArray();
    } catch (IOException e) {
      throw new IllegalStateException(e);
    }
  }
}
