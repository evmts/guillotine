package kzg.jvm;

/** The library rejected the input or ran out of memory. */
public final class KzgException extends RuntimeException {
  private static final long serialVersionUID = 1L;

  public enum Reason {
    BAD_ARGUMENTS,
    INTERNAL,
    OUT_OF_MEMORY
  }

  private final Reason reason;

  public KzgException(Reason reason, String message) {
    super(message);
    this.reason = reason;
  }

  public Reason reason() {
    return reason;
  }

  static KzgException ofCode(int code) {
    switch (code) {
      case 1:
        return new KzgException(Reason.BAD_ARGUMENTS, "c-kzg rejected the input (C_KZG_BADARGS)");
      case 3:
        return new KzgException(Reason.OUT_OF_MEMORY, "c-kzg ran out of memory (C_KZG_MALLOC)");
      default:
        return new KzgException(Reason.INTERNAL, "c-kzg failed with code " + code);
    }
  }
}
