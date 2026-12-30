/// Permission for one download to store its result.
final class WriteTicket {
  WriteTicket._(this.key);

  /// The key being downloaded.
  final String key;

  bool _isValid = true;

  /// False once the key was invalidated after this ticket was issued.
  bool get isValid => _isValid;
}

/// Stops a download that started before a removal from undoing it.
///
/// Take a ticket before downloading, check it when committing, and release it
/// afterwards. Only open tickets are held, so memory does not grow with the
/// number of keys ever removed.
///
/// Checking a ticket is not enough on its own: the check, the commit and any
/// removal of the same key must not interleave.
final class InvalidationTracker {
  final Map<String, Set<WriteTicket>> _open = {};

  /// Issues a ticket for [key].
  WriteTicket begin(String key) {
    final ticket = WriteTicket._(key);
    (_open[key] ??= {}).add(ticket);
    return ticket;
  }

  /// Voids every open ticket for [key].
  void invalidate(String key) {
    for (final ticket in _open.remove(key) ?? const <WriteTicket>{}) {
      ticket._isValid = false;
    }
  }

  /// Voids every open ticket.
  void invalidateAll() {
    for (final key in _open.keys.toList()) {
      invalidate(key);
    }
  }

  /// Forgets [ticket]. Safe to call twice.
  void release(WriteTicket ticket) {
    final tickets = _open[ticket.key];
    if (tickets == null) return;
    tickets.remove(ticket);
    if (tickets.isEmpty) _open.remove(ticket.key);
  }

  /// Number of tickets not yet released or voided.
  int get openCount =>
      _open.values.fold(0, (total, tickets) => total + tickets.length);
}
