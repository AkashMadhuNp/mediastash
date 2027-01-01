import 'dart:io';
import 'dart:typed_data';

/// What tells one version of a resource from another.
///
/// Only strong validators are used: with them, a range of a later response can
/// be joined to the bytes of an earlier one.
final class Validators {
  /// Creates a set. At least one of the two is expected.
  const Validators({this.etag, this.lastModified});

  /// The longest value that is used or stored.
  static const maxLength = 1024;

  /// How much older than the response a date must be to count as strong.
  static const _dateMargin = Duration(seconds: 60);

  static final _strongTag = RegExp(r'^"[\x21\x23-\x7e]*"$');
  static final _text = RegExp(r'^[\x20-\x7e]+$');

  /// The entity tag, quotes included.
  final String? etag;

  /// The `Last-Modified` header as sent.
  final String? lastModified;

  /// What goes into `If-Range`.
  String get ifRange => etag ?? lastModified!;

  /// Whether [value] is a strong entity tag that can be sent back.
  static bool isStrongTag(String value) =>
      value.length <= maxLength && _strongTag.hasMatch(value);

  /// Whether [value] can be stored and sent back as a date.
  static bool isDate(String value) =>
      value.length <= maxLength &&
      _text.hasMatch(value) &&
      _parseDate(value) != null;

  /// The validators of a response with these headers, or null if it has no
  /// strong one.
  static Validators? of(HttpHeaders headers) {
    final etag = _single(headers, HttpHeaders.etagHeader);
    final modified = _single(headers, HttpHeaders.lastModifiedHeader);
    final strongTag = etag != null && isStrongTag(etag) ? etag : null;
    String? strongDate;
    // A client with any entity tag must not put a date in `If-Range`.
    if (headers[HttpHeaders.etagHeader] == null &&
        modified != null &&
        isDate(modified)) {
      final date = _single(headers, HttpHeaders.dateHeader);
      final sent = date == null ? null : _parseDate(date);
      if (sent != null &&
          sent.difference(_parseDate(modified)!) >= _dateMargin) {
        strongDate = modified;
      }
    }
    if (strongTag == null && strongDate == null) return null;
    return Validators(etag: strongTag, lastModified: strongDate);
  }

  /// Whether a response with [headers] is of the version these describe.
  ///
  /// The one sent in `If-Range` must come back unchanged, and the other one
  /// must not differ if it is there. A date alone was taken from a response
  /// without an entity tag, so one with a tag is not the same.
  bool matches(HttpHeaders headers) {
    final tag = _single(headers, HttpHeaders.etagHeader);
    final modified = _single(headers, HttpHeaders.lastModifiedHeader);
    if (etag != null) {
      return tag == etag &&
          (lastModified == null ||
              modified == null ||
              modified == lastModified);
    }
    return headers[HttpHeaders.etagHeader] == null && modified == lastModified;
  }

  /// The header [name] if it is there exactly once.
  static String? _single(HttpHeaders headers, String name) {
    final values = headers[name];
    return values != null && values.length == 1 ? values.single.trim() : null;
  }

  static DateTime? _parseDate(String value) {
    try {
      return HttpDate.parse(value);
    } on Exception {
      return null;
    }
  }
}

/// A `Content-Range` header: `bytes first-last/total` or `bytes */total`.
final class ContentRange {
  const ContentRange._(this.first, this.last, this.total);

  static final _range =
      RegExp(r'^bytes (?:(\d{1,15})-(\d{1,15})|\*)/(\d{1,15})$');

  /// The first byte sent, or null for an unsatisfied range.
  final int? first;

  /// The last byte sent, or null for an unsatisfied range.
  final int? last;

  /// The size of the whole resource.
  final int total;

  /// The header of [headers], or null if it is missing, repeated, has no total
  /// or makes no sense.
  static ContentRange? of(HttpHeaders headers) {
    final values = headers[HttpHeaders.contentRangeHeader];
    if (values == null || values.length != 1) return null;
    final match = _range.firstMatch(values.single.trim());
    if (match == null) return null;
    final total = int.parse(match.group(3)!);
    if (match.group(1) == null) return ContentRange._(null, null, total);
    final first = int.parse(match.group(1)!);
    final last = int.parse(match.group(2)!);
    if (first > last || last >= total) return null;
    return ContentRange._(first, last, total);
  }
}

/// The kept bytes of one unfinished download, held by one download at a time.
///
/// Keeping is best effort: nothing here throws. When bytes cannot be kept,
/// [length] stays zero or stops growing.
abstract interface class PartialBody {
  /// Which version the kept bytes belong to, or null if there are none.
  Validators? get validators;

  /// The size of the whole content, if it is known.
  int? get total;

  /// Kept bytes a later request can start from. It trails [add] until
  /// [settle].
  int get length;

  /// Waits until everything added so far is on disk, or given up.
  Future<void> settle();

  /// The kept bytes, or null if they cannot be read back.
  Future<Uint8List?> read();

  /// Drops what is kept and starts over for a new version.
  Future<void> begin(Validators validators, int? total);

  /// Goes on with the kept bytes, of a content [total] long, if that is known.
  Future<void> resume(int? total);

  /// Keeps [chunk], which follows what was added before. It does not wait for
  /// the disk.
  void add(List<int> chunk);

  /// Drops what is kept.
  Future<void> discard();

  /// Gives up the hold, leaving what is kept for a later download.
  Future<void> release();
}
