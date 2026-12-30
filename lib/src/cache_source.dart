/// Where content came from.
///
/// Values may be added in later versions, so keep a fallback case.
enum CacheSource {
  /// Held in memory.
  memory,

  /// Read from disk.
  disk,

  /// Downloaded for this request.
  network,
}
