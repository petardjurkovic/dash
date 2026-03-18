final class DashSyntaxException implements Exception {
  const DashSyntaxException(this.message, {this.offset});

  final String message;
  final int? offset;

  @override
  String toString() {
    if (offset == null) {
      return 'DashSyntaxException: $message';
    }

    return 'DashSyntaxException: $message at offset $offset';
  }
}

final class DashRuntimeException implements Exception {
  const DashRuntimeException(this.message);

  final String message;

  @override
  String toString() => 'DashRuntimeException: $message';
}
