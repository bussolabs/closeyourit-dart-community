import 'dart:convert';
import 'dart:io';

import 'offline_retry_policy.dart';
import 'offline_store.dart';
import 'scrubber.dart';
import 'stats.dart';

/// Filesystem [OfflineStore]: one JSON file per event in [_directory].
///
/// One file per event (instead of a single rewritten queue file) makes
/// persistence robust: the synchronous write of one record cannot corrupt
/// the others, and a single malformed file is dropped without sinking the
/// queue. Not available on web (no filesystem): there persistence is
/// missing and the client stays fully functional in memory.
///
/// Every record carries expiry and retry state ([OfflineRetryPolicy]):
/// `stored_at` (age, for TTL and ordering), `attempt_count` and `next_attempt_at`
/// (backoff). So a backlog neither retries everything on each start nor grows/persists
/// without limit. Records written by earlier versions (without these fields)
/// are migrated on read with safe defaults (0 attempts, due right away).
class FileOfflineStore implements OfflineStore {
  FileOfflineStore(
    this._directory, {
    this.maxEvents = 50,
    OfflineRetryPolicy retryPolicy = const OfflineRetryPolicy(),
    Uri? endpoint,
    DateTime Function()? clock,
    void Function(DropReason reason)? onDrop,
    KeyFilter filter = KeyFilter.none,
  })  : _policy = retryPolicy,
        _endpoint = endpoint,
        _clock = clock ?? _defaultClock,
        _onDrop = onDrop,
        _filter = filter;

  /// Schema version of the on-disk record. `1` = legacy (only
  /// `uri`/`payload`/`stored_at`, no retry state); `2` adds
  /// `attempt_count`/`next_attempt_at`. On read, records without `v` (or `v < 2`)
  /// are treated as legacy and migrated with defaults.
  static const int _schemaVersion = 2;

  final Directory _directory;

  /// Cap on persisted records: beyond it, [add] evicts the oldest (by
  /// `stored_at`). Avoids unbounded disk growth during long offline periods,
  /// preferring to keep the most recent crashes.
  final int maxEvents;

  /// Expiry, attempt cap and backoff applied on read/retry.
  final OfflineRetryPolicy _policy;

  /// Expected queue endpoint (reference authority). If set, a
  /// record whose `uri` points to a different host is **dropped** instead of
  /// being (re)sent: a tampered file on disk cannot redirect
  /// telemetry to an arbitrary host (defense in depth, exfiltration).
  /// `null` (tests/standalone store) → no constraint.
  final Uri? _endpoint;

  /// Time source (injectable for tests). Always UTC.
  final DateTime Function() _clock;

  /// Optional diagnostic sink: reports the store's **internal** drops
  /// (expired by TTL, evicted for capacity, corrupted records or bound for a
  /// disallowed host) that would otherwise be silent. The client wires
  /// `Stats.recordDrop` to it so diagnostics also cover the offline store (CYDA-13).
  /// `null` = no notification (unchanged behaviour).
  final void Function(DropReason reason)? _onDrop;

  /// The app's extra sensitive keys (`CloseYourItOptions.filterParameters`),
  /// redacted together with the built-in list before writing.
  final KeyFilter _filter;

  static DateTime _defaultClock() => DateTime.now().toUtc();

  /// In-memory index of the pending records: id → `stored_at` (CYDA-31).
  ///
  /// Lets [add] enforce [maxEvents] without opening and decoding every other
  /// pending file on each capture (the cost that made a full queue janky).
  /// Built lazily once from the directory listing and the files' modification
  /// time (no read, no decode), then kept up to date by [add], [remove] and
  /// [recordFailure]. Every full read ([readAll]) realigns it with the files
  /// actually present and their real `stored_at`. `null` = not built yet.
  Map<String, DateTime>? _index;

  /// Reports [reason] to the diagnostic sink (best-effort: never throws).
  void _reportDrop(DropReason reason) {
    final sink = _onDrop;
    if (sink == null) return;
    try {
      sink(reason);
    } on Object {
      // Diagnostics must never interfere with persistence.
    }
  }

  /// Throws when the record could not be written — directory not creatable,
  /// disk full or not writable (CYDA-32). A partial file is deleted first, so
  /// the next [readAll] neither replays nor reports it as corrupted.
  @override
  void add(String id,
      {required Uri uri, required Map<String, Object?> payload}) {
    _directory.createSync(recursive: true);
    final index = _ensureIndex();
    _evictIfNeeded(index);
    final now = _clock();
    final record = <String, Object?>{
      'v': _schemaVersion,
      'uri': uri.toString(),
      // Scrub before writing: no plaintext secret on disk (defense in
      // depth, independent of the upstream scope/event scrubbing).
      'payload': Scrubber.scrubMap(payload, filter: _filter),
      'stored_at': now.toIso8601String(),
      // New event: 0 attempts, sendable right away (the first send starts now;
      // backoff only spaces retries after a failure).
      'attempt_count': 0,
      'next_attempt_at': now.toIso8601String(),
    };
    final file = _fileFor(id);
    try {
      // flush: true → the bytes reach the disk before returning (durability
      // even if the process dies right after).
      file.writeAsStringSync(jsonEncode(record), flush: true);
    } on Object {
      _deleteQuietly(file);
      rethrow;
    }
    index[id] = now;
  }

  @override
  bool remove(String id) {
    try {
      final file = _fileFor(id);
      if (file.existsSync()) file.deleteSync();
      _index?.remove(id);
      return true; // removed or already missing: no longer pending
    } on Object {
      return false; // best-effort failed: the record stays on disk
    }
  }

  @override
  bool recordFailure(String id) {
    try {
      final file = _fileFor(id);
      if (!file.existsSync()) {
        _index?.remove(id);
        return false; // nothing to reschedule/drop
      }
      final decoded = jsonDecode(file.readAsStringSync());
      if (decoded is! Map) {
        // unreadable record: do not retry it forever
        if (_deleteQuietly(file)) {
          _index?.remove(id);
          _reportDrop(DropReason.storeCorrupted);
        }
        return false;
      }
      final attempt = _attemptOf(decoded) + 1;
      // Attempts exhausted: drop. Retrying beyond the cap does not make it
      // deliverable and would keep the queue busy forever.
      if (attempt >= _policy.maxAttempts) {
        if (_deleteQuietly(file)) _index?.remove(id);
        return true;
      }
      // Reschedule with backoff: the next attempt is not due before
      // `now + backoffFor(attempt)`, so the event does not restart on every start.
      final next = _clock().add(_policy.backoffFor(id, attempt));
      final updated = <String, Object?>{
        ...decoded.cast<String, Object?>(),
        'v': _schemaVersion,
        'attempt_count': attempt,
        'next_attempt_at': next.toIso8601String(),
      };
      file.writeAsStringSync(jsonEncode(updated), flush: true);
      return false; // rescheduled, stays pending
    } on Object {
      return false; // best-effort: on error the event stays as it is
    }
  }

  @override
  List<PendingEvent> readAll() {
    try {
      if (!_directory.existsSync()) return const [];
      final now = _clock();
      final due = <_Entry>[];
      // Full read: realign the index with the files actually present and their
      // real `stored_at` (replaces the modification times it was built from).
      final index = <String, DateTime>{};
      for (final entry in _entries()) {
        // TTL: too old → drop (it will not become deliverable by retrying).
        if (now.difference(entry.storedAt) > _policy.ttl) {
          if (_deleteQuietly(entry.file)) {
            _reportDrop(DropReason.expired);
          } else {
            index[entry.event.id] = entry.storedAt; // still on disk
          }
          continue;
        }
        index[entry.event.id] = entry.storedAt;
        // Backoff in progress: not due yet → skip, it stays on disk for a
        // later start (this is what avoids the burst on every start).
        if (entry.nextAttemptAt.isAfter(now)) continue;
        due.add(entry);
      }
      _index = index;
      due.sort((a, b) => a.storedAt.compareTo(b.storedAt));
      return due.map((e) => e.event).toList();
    } on Object {
      return const [];
    }
  }

  /// Current `*.json` files in the directory (best-effort).
  List<File> _pendingFiles() {
    if (!_directory.existsSync()) return const [];
    return _directory
        .listSync()
        .whereType<File>()
        .where((f) => f.path.endsWith('.json'))
        .toList();
  }

  /// Parses the pending files into valid [_Entry]s; corrupted/unreadable ones and
  /// those bound for a disallowed host are dropped and deleted (not retried
  /// forever). Legacy records (without retry state) are migrated
  /// with defaults: 0 attempts, due right away (`next_attempt_at = stored_at`).
  List<_Entry> _entries() {
    final result = <_Entry>[];
    for (final file in _pendingFiles()) {
      try {
        final decoded = jsonDecode(file.readAsStringSync());
        final uriStr = decoded is Map ? decoded['uri'] : null;
        final payload = decoded is Map ? decoded['payload'] : null;
        final uri = uriStr is String ? Uri.tryParse(uriStr) : null;
        if (uri == null || payload is! Map) {
          if (_deleteQuietly(file)) _reportDrop(DropReason.storeCorrupted);
          continue;
        }
        // Security: a persisted uri bound for an unexpected host (tampered file)
        // must not redirect telemetry → drop.
        if (!_authorityAllowed(uri)) {
          if (_deleteQuietly(file)) _reportDrop(DropReason.storeCorrupted);
          continue;
        }
        final storedAt =
            DateTime.tryParse((decoded['stored_at'] ?? '').toString()) ??
                DateTime.fromMillisecondsSinceEpoch(0, isUtc: true);
        // Legacy migration: missing `next_attempt_at` → due right away.
        final nextAttemptAt =
            DateTime.tryParse((decoded['next_attempt_at'] ?? '').toString()) ??
                storedAt;
        result.add(_Entry(
          file: file,
          storedAt: storedAt,
          nextAttemptAt: nextAttemptAt,
          event: PendingEvent(
            id: _idOf(file),
            uri: uri,
            payload: payload.cast<String, Object?>(),
          ),
        ));
      } on Object {
        if (_deleteQuietly(file)) _reportDrop(DropReason.storeCorrupted);
      }
    }
    return result;
  }

  /// `true` if [uri] targets the expected endpoint (or no endpoint is enforced).
  /// Compares the authority (`www.`-normalized host, plus the port) and forbids the
  /// `https→http` downgrade: parity with the transport's redirect precautions.
  bool _authorityAllowed(Uri uri) {
    final endpoint = _endpoint;
    if (endpoint == null) return true; // no constraint
    String bareHost(String host) =>
        host.startsWith('www.') ? host.substring(4) : host;
    if (bareHost(uri.host) != bareHost(endpoint.host)) return false;
    if (uri.port != endpoint.port) return false;
    if (endpoint.scheme == 'https' && uri.scheme != 'https') return false;
    return true;
  }

  /// Record attempt counter, tolerant of types (`int`/`num`/string) and
  /// of legacy records (missing → 0).
  int _attemptOf(Map<dynamic, dynamic> decoded) {
    final raw = decoded['attempt_count'];
    if (raw is int) return raw;
    if (raw is num) return raw.toInt();
    return int.tryParse('${raw ?? ''}') ?? 0;
  }

  /// Returns the in-memory index, building it on first use from the directory
  /// listing and each file's modification time: no pending file is opened or
  /// decoded. The next [readAll] replaces those times with the real `stored_at`.
  Map<String, DateTime> _ensureIndex() {
    final existing = _index;
    if (existing != null) return existing;
    final index = <String, DateTime>{};
    for (final file in _pendingFiles()) {
      try {
        index[_idOf(file)] = file.lastModifiedSync().toUtc();
      } on Object {
        // Vanished meanwhile: the next full read realigns the index.
      }
    }
    return _index = index;
  }

  /// If at the cap, deletes the oldest records (by `stored_at`) to make room,
  /// looking only at the in-memory [index]: no other pending file is read.
  void _evictIfNeeded(Map<String, DateTime> index) {
    if (index.length < maxEvents) return;
    // Oldest first; the id breaks ties so the choice is deterministic.
    final oldest = index.entries.toList();
    oldest.sort((a, b) {
      final byDate = a.value.compareTo(b.value);
      return byDate != 0 ? byDate : a.key.compareTo(b.key);
    });
    final toRemove = oldest.length - maxEvents + 1;
    for (var i = 0; i < toRemove && i < oldest.length; i++) {
      final id = oldest[i].key;
      if (_deleteQuietly(_fileFor(id))) {
        index.remove(id);
        _reportDrop(DropReason.evicted);
      }
    }
  }

  File _fileFor(String id) => File('${_directory.path}/$id.json');

  String _idOf(File file) {
    final name = file.uri.pathSegments.last;
    return name.endsWith('.json')
        ? name.substring(0, name.length - '.json'.length)
        : name;
  }

  /// Deletes [file] best-effort. Returns `true` if after the call the file is no
  /// longer present (removed or already missing), `false` if the deletion failed and
  /// the file stays: the caller reports the drop **only** on `true`, so a
  /// record that survives the delete is not counted again on every read.
  bool _deleteQuietly(File file) {
    try {
      if (file.existsSync()) file.deleteSync();
      return true;
    } on Object {
      return false;
    }
  }
}

/// Parsed record with its logical age (`stored_at`) and the schedule of the
/// next attempt (`next_attempt_at`), for TTL, ordering and backoff.
class _Entry {
  _Entry({
    required this.file,
    required this.storedAt,
    required this.nextAttemptAt,
    required this.event,
  });

  final File file;
  final DateTime storedAt;
  final DateTime nextAttemptAt;
  final PendingEvent event;
}
