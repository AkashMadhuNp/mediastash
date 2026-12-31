/// How a write ended.
///
/// Values may be added in later versions, so keep a fallback case.
enum WriteOutcome {
  /// The content is stored.
  stored,

  /// The write was overtaken, for example by a removal of its key or by a newer
  /// write, so nothing was stored.
  discarded,

  /// There was no content. Any older entry was removed.
  empty,

  /// The length did not match the expected one. Any older entry is kept.
  incomplete,

  /// The content alone exceeds the capacity. Any older entry is kept.
  tooLarge,

  /// Room for the content could not be made, for instance because the rest is
  /// leased. Any older entry is kept. Where a file could not be deleted or was
  /// leased meanwhile, other entries may already have been evicted.
  full,
}
