/// The base type of every error thrown by the cache.
///
/// New subtypes may be added in later versions, so this type is deliberately
/// not `sealed`: keep a fallback case when matching on it.
///
/// [toString] leaves out URL query strings, fragments and user info, which
/// often carry access tokens.
abstract base class CacheException implements Exception {
  /// Creates an exception.
  const CacheException(this.message, {this.uri, this.cause});

  /// What went wrong. It never contains [uri] or [cause].
  final String message;

  /// The resource being fetched, if any. May contain secrets.
  final Uri? uri;

  /// The underlying error, if any. Its text may contain secrets.
  final Object? cause;

  /// The type name used by [toString].
  String get _name;

  @override
  String toString() {
    final buffer = StringBuffer('$_name: $message');
    final uri = this.uri;
    if (uri != null) buffer.write(' (${_redact(uri)})');
    final cause = this.cause;
    if (cause != null) buffer.write(' [cause: ${cause.runtimeType}]');
    return buffer.toString();
  }

  static String _redact(Uri uri) {
    // A data: URI holds the content itself in its path.
    if (!uri.hasAuthority) return '${uri.scheme}:<redacted>';
    return Uri(
      scheme: uri.scheme,
      host: uri.host,
      port: uri.hasPort ? uri.port : null,
      path: uri.path,
    ).toString();
  }
}

/// The server answered with a status that is not a success.
final class CacheHttpException extends CacheException {
  /// Creates an exception for [statusCode].
  const CacheHttpException(this.statusCode, {super.uri})
      : super('Request failed with status $statusCode');

  /// The HTTP status code.
  final int statusCode;

  @override
  String get _name => 'CacheHttpException';
}

/// The request could not be completed, for example because there is no
/// connection.
final class CacheNetworkException extends CacheException {
  /// Creates a network exception.
  const CacheNetworkException(super.message, {super.uri, super.cause});

  @override
  String get _name => 'CacheNetworkException';
}

/// A server did not respond, or stopped sending, within the configured time.
final class CacheTimeoutException extends CacheException {
  /// Creates a timeout exception for a wait of [timeout].
  const CacheTimeoutException(super.message,
      {required this.timeout, super.uri});

  /// The limit that was exceeded.
  final Duration timeout;

  @override
  String get _name => 'CacheTimeoutException';
}

/// A response was larger than the configured limit.
final class CacheTooLargeException extends CacheException {
  /// Creates an exception for a limit of [limit] bytes.
  const CacheTooLargeException({required this.limit, super.uri})
      : super('The response is larger than the limit');

  /// The limit that was exceeded, in bytes.
  final int limit;

  @override
  String get _name => 'CacheTooLargeException';
}

/// The cache could not read or write its files.
final class CacheStorageException extends CacheException {
  /// Creates a storage exception.
  const CacheStorageException(super.message, {super.uri, super.cause});

  @override
  String get _name => 'CacheStorageException';
}

/// The caller cancelled its request.
final class CacheCancelledException extends CacheException {
  /// Creates a cancellation exception.
  const CacheCancelledException({Uri? uri})
      : super('The request was cancelled', uri: uri);

  @override
  String get _name => 'CacheCancelledException';
}

/// The cache was closed before or during the call.
final class CacheClosedException extends CacheException {
  /// Creates a closed-cache exception.
  const CacheClosedException() : super('The cache is closed');

  @override
  String get _name => 'CacheClosedException';
}
