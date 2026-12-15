import 'dart:convert';

import 'log_buffer.dart';

/// A reduction step: shrinks a payload of `total` bytes towards `budget` and
/// returns its new size.
typedef _Reducer = int Function(Map<String, Object?>, int, int);

/// Byte budget and payload truncation before sending (CYDA-40).
///
/// The backend rejects oversized payloads (413) and a rejected event is lost
/// ENTIRELY: exactly the signal that was needed. Here the least important
/// content goes FIRST — identity and the main error are preserved — and the
/// payload is marked with `truncated: true`. Port of the JS client's
/// `budget.ts` (CYJS-10), so both clients reduce the same parts in the same
/// order.
///
/// Sizes are UTF-8 BYTES after `jsonEncode`, NOT characters: an emoji is one
/// code point but 4 bytes, and the byte size is what the server compares.
///
/// Strategy per channel:
/// - events (error/message) → [capEvent]: drops, in this order, breadcrumbs
///   (the oldest), request, custom contexts (keeps runtime/os/app/device/
///   replay), extra, tags, stacktrace frames far from the crash (the
///   [keptCrashFrames] closest to it always stay); then it truncates the
///   error value / formatted message. It never removes event_id/level/
///   timestamp/exception type.
/// - logs (batch) → [chunkLogBatch]: truncates the single oversized log
///   (attributes, then message) and splits the batch into several requests,
///   each under budget and under the count cap, without losing any log.
/// - metrics/performance issues/usage → [capGeneric]: a generic net that
///   truncates or removes the non-identity fields.
///
/// Every cap ends with a last-resort pass that shortens any string left in the
/// payload (largest first) and then removes what is still not identity, so the
/// budget holds even when the bulk sits in fields the channel strategy keeps
/// (`user`, the core contexts, `sdk`, fields injected by `beforeSend`). Only
/// the short identity the SDK generates ([_identity]) is never touched.
///
/// Payloads under the budget are returned untouched (same instance, no flag):
/// the common case costs a single measure. Over the budget the payload is
/// encoded and decoded once, every step updates a running byte count instead
/// of encoding the payload again, and the result is measured once more to
/// confirm it: a large report is not serialized over and over on the caller's
/// thread.
class PayloadBudget {
  PayloadBudget._();

  /// Conservative budget per single HTTP request, in UTF-8 bytes of the JSON
  /// body (the transport does not compress). Shared with the JS client: well
  /// below the server's 5 MB, so a healthy event never comes close.
  static const int maxPayloadBytes = 512 * 1024;

  /// Stack frames closest to the crash that frame trimming never removes, per
  /// exception value: the frame that threw and its nearest callers stay even
  /// when the error text is what makes the report too big.
  static const int keptCrashFrames = 10;

  /// Bytes of the error text (or log message) its own step always keeps: when
  /// the bulk is elsewhere (a huge `user`, say), the last resort shrinks that
  /// first instead of emptying the message.
  static const int _textFloor = 1024;

  /// Byte overhead of a JSON array's square brackets (`[` + `]`).
  static const int _arrayBrackets = 2;

  /// Identity/diagnostic contexts kept when trimming custom contexts.
  static const Set<String> _coreContexts = {
    'runtime',
    'os',
    'app',
    'device',
    'replay',
  };

  /// Keys of an event the non-identity sweep (step 7) leaves to the last
  /// resort.
  static const Set<String> _eventKeep = {
    'event_id',
    'timestamp',
    'platform',
    'level',
    'environment',
    'release',
    'server_name',
    'sdk',
    'trace_id',
    'exception',
    'message',
    'contexts',
    'user',
    'truncated',
  };

  /// Keys of a single log the non-identity sweep leaves to the last resort.
  static const Set<String> _logKeep = {
    'event_id',
    'timestamp',
    'level',
    'message',
    'trace_id',
    'sdk',
    'truncated',
  };

  /// Minimal identity of the free-form channels (metrics, performance issues,
  /// usage windows). Labels, routes, URLs and custom values are reducible.
  static const Set<String> _genericKeep = {
    'kind',
    'subtype',
    'name',
    'event_id',
    'sample_id',
    'environment',
    'trace_id',
    'timestamp',
    'occurred_at',
    'duration_ms',
    'window_started_at',
    'window_ended_at',
    'sdk',
    'truncated',
  };

  /// Top-level keys no step ever shortens or removes, on any channel: short
  /// values the SDK generates itself.
  static const Set<String> _identity = {
    'event_id',
    'sample_id',
    'kind',
    'level',
    'timestamp',
    'platform',
    'truncated',
  };

  /// What the event last resort never removes: identity, the error and the
  /// message.
  static const Set<String> _eventCore = {..._identity, 'exception', 'message'};

  // ------------------------------------------------------------- measuring

  /// UTF-8 bytes of [value] (not characters), counted like `utf8.encode`
  /// would: a lone surrogate becomes U+FFFD (3 bytes).
  static int utf8Bytes(String value) {
    var bytes = 0;
    final length = value.length;
    for (var i = 0; i < length; i++) {
      final unit = value.codeUnitAt(i);
      if (unit < 0x80) {
        bytes += 1;
      } else if (unit < 0x800) {
        bytes += 2;
      } else if (_isHighSurrogate(unit) &&
          i + 1 < length &&
          _isLowSurrogate(value.codeUnitAt(i + 1))) {
        bytes += 4;
        i++;
      } else {
        bytes += 3;
      }
    }
    return bytes;
  }

  /// UTF-8 bytes of [payload] serialized as JSON: what goes on the wire.
  static int payloadBytes(Object? payload) => utf8Bytes(jsonEncode(payload));

  /// Truncates [value] so that its JSON contribution (bytes after escaping,
  /// without the outer quotes) is ≤ [maxEscapedBytes], without splitting a
  /// code point: surrogate pairs stay whole.
  static String truncateUtf8Json(String value, int maxEscapedBytes) {
    if (maxEscapedBytes <= 0) return '';
    if (_jsonEscapedBytes(value) <= maxEscapedBytes) return value;
    return _cut(value, maxEscapedBytes);
  }

  /// The longest prefix of [value] whose escaped JSON bytes are ≤
  /// [maxEscapedBytes], cut between whole code points.
  static String _cut(String value, int maxEscapedBytes) {
    if (maxEscapedBytes <= 0) return '';
    final out = StringBuffer();
    var used = 0;
    for (final rune in value.runes) {
      final cost = _runeJsonBytes(rune);
      if (used + cost > maxEscapedBytes) break;
      out.writeCharCode(rune);
      used += cost;
    }
    return out.toString();
  }

  static int _jsonEscapedBytes(String value) =>
      utf8Bytes(jsonEncode(value)) - 2;

  /// Bytes one code point adds inside a JSON string, escaping included.
  static int _runeJsonBytes(int rune) {
    if (rune > 0xffff) return 4;
    final plain = rune >= 0x20 && rune != 0x22 && rune != 0x5c;
    if (plain && (rune < 0xd800 || rune > 0xdfff)) {
      return rune < 0x80 ? 1 : (rune < 0x800 ? 2 : 3);
    }
    // Quotes, backslashes, control characters and lone surrogates: let the
    // encoder decide how they are escaped.
    return _jsonEscapedBytes(String.fromCharCode(rune));
  }

  static bool _isHighSurrogate(int unit) => unit >= 0xd800 && unit <= 0xdbff;

  static bool _isLowSurrogate(int unit) => unit >= 0xdc00 && unit <= 0xdfff;

  // ------------------------------------------------------------- channels

  /// Reduces an error/message event until it fits in [budget] bytes,
  /// preserving identity and the main error. Returns [input] itself when it is
  /// already under budget; otherwise a reduced copy with `truncated: true`.
  static Map<String, Object?> capEvent(Map<String, Object?> input,
      {int budget = maxPayloadBytes}) {
    final copy = _overBudgetCopy(input, budget);
    if (copy == null) return input;
    final (payload, size) = copy;

    // 1. Breadcrumbs: the oldest first (the least relevant to the crash).
    var total = _dropOldestBreadcrumbs(payload, size, budget);

    // 2. Request context: useful but not identity.
    if (total > budget) total -= _removeEntry(payload, 'request');

    // 3. Custom contexts: only the core ones stay.
    if (total > budget) total -= _pruneContexts(payload);

    // 4-5. Extra and tags: enrichment, they do not affect grouping.
    if (total > budget) total -= _removeEntry(payload, 'extra');
    if (total > budget) total -= _removeEntry(payload, 'tags');

    // 6. Stack frames far from the crash; the closest ones always stay.
    if (total > budget) total = _trimStackFrames(payload, total, budget);

    // 7. Non-identity leftovers steps 1-6 do not touch (fields injected by
    //    `beforeSend`): they go before the error text.
    if (total > budget) {
      total = _enforceBudget(payload, total, budget, _eventKeep);
    }

    // 8. The error values and the formatted message, down to what fits but
    //    never below [_textFloor].
    if (total > budget) {
      total = _truncatePrimaryMessage(payload, total, budget);
    }

    // 9. Last resort: the bulk is in fields the steps above keep.
    if (total > budget) _lastResortEvent(payload, total, budget);

    _confirm(payload, budget, _lastResortEvent);
    return payload;
  }

  /// Reduces a single log until it fits in [budget]: first it removes the
  /// `attributes`, then truncates the `message`, then (safety net) trims the
  /// remaining non-identity fields.
  static Map<String, Object?> capLogEvent(Map<String, Object?> input,
      {int budget = maxPayloadBytes}) {
    return _capLogMeasured(input, budget).$1;
  }

  /// [capLogEvent] plus the wire size of the result (0 when it cannot be
  /// encoded), so [chunkLogBatch] measures every log only once.
  static (Map<String, Object?>, int) _capLogMeasured(
      Map<String, Object?> input, int budget) {
    final encoded = _encodeOrNull(input);
    if (encoded == null) return (input, 0);
    final bytes = utf8Bytes(encoded);
    if (bytes <= budget) return (input, bytes);
    final (payload, size) = _flaggedCopy(encoded, bytes);

    var total = size - _removeEntry(payload, 'attributes');
    final message = _stringAt(payload, 'message');
    if (total > budget && message != null) {
      total = _shorten(message, total, budget, floor: _textFloor);
    }
    if (total > budget) {
      total = _enforceBudget(payload, total, budget, _logKeep);
    }
    if (total > budget) _lastResortFlat(payload, total, budget);

    return (payload, _confirm(payload, budget, _lastResortFlat));
  }

  /// Splits a log batch into several requests, each under [budget] bytes and
  /// under [maxCount] logs (the backend's [logsMaxBatch]), without losing any
  /// log. Single oversized logs are first reduced by [capLogEvent]. An empty
  /// batch yields no chunk.
  static List<List<Map<String, Object?>>> chunkLogBatch(
    List<Map<String, Object?>> batch, {
    int maxCount = logsMaxBatch,
    int budget = maxPayloadBytes,
  }) {
    final chunks = <List<Map<String, Object?>>>[];
    var current = <Map<String, Object?>>[];
    var currentBytes = _arrayBrackets;

    for (final raw in batch) {
      // Every log must fit alone in a chunk, brackets included.
      final (log, bytes) = _capLogMeasured(raw, budget - _arrayBrackets);
      // The JSON of an array is `[` + join(',') + `]`: the count is exact.
      final add = bytes + (current.isEmpty ? 0 : 1);
      final overBytes = currentBytes + add > budget;
      final overCount = current.length >= maxCount;
      if (current.isNotEmpty && (overBytes || overCount)) {
        chunks.add(current);
        current = <Map<String, Object?>>[];
        currentBytes = _arrayBrackets;
      }
      currentBytes += bytes + (current.isEmpty ? 0 : 1);
      current.add(log);
    }
    if (current.isNotEmpty) chunks.add(current);
    return chunks;
  }

  /// Generic cap for free-form channels (metrics, performance issues, usage):
  /// over [budget], truncates the non-identity strings and removes the custom
  /// values, marking `truncated`.
  static Map<String, Object?> capGeneric(Map<String, Object?> input,
      {int budget = maxPayloadBytes}) {
    final copy = _overBudgetCopy(input, budget);
    if (copy == null) return input;
    final (payload, size) = copy;
    final total = _enforceBudget(payload, size, budget, _genericKeep);
    if (total > budget) _lastResortFlat(payload, total, budget);
    _confirm(payload, budget, _lastResortFlat);
    return payload;
  }

  // -------------------------------------------------------------- helpers

  /// The JSON of [input], or `null` when it cannot be encoded (a value
  /// injected by `beforeSend`): it still travels, and the transport reports
  /// the failure as before instead of the budget throwing into the host.
  static String? _encodeOrNull(Object? input) {
    try {
      return jsonEncode(input);
    } on Object {
      return null;
    }
  }

  /// `null` when [input] fits [budget] (or cannot be measured: the transport
  /// then behaves as before); otherwise a deep copy already flagged
  /// `truncated`, with its wire size.
  static (Map<String, Object?>, int)? _overBudgetCopy(
      Map<String, Object?> input, int budget) {
    final encoded = _encodeOrNull(input);
    if (encoded == null) return null;
    final bytes = utf8Bytes(encoded);
    if (bytes <= budget) return null;
    return _flaggedCopy(encoded, bytes);
  }

  /// Deep copy of the JSON [encoded] ([bytes] long) flagged `truncated`, so
  /// the flag is counted in every later measure; returns it with its size.
  static (Map<String, Object?>, int) _flaggedCopy(String encoded, int bytes) {
    final copy = Map<String, Object?>.from(jsonDecode(encoded) as Map);
    var total = bytes - _removeEntry(copy, 'truncated');
    total += _entryBytes('truncated', true) + (copy.isEmpty ? 0 : 1);
    copy['truncated'] = true;
    return (copy, total);
  }

  /// Measures the reduced [payload] once, confirming the running count.
  /// Should it still be over [budget], [lastResort] runs on the real size.
  /// Returns the final wire size.
  static int _confirm(
      Map<String, Object?> payload, int budget, _Reducer lastResort) {
    final actual = payloadBytes(payload);
    if (actual <= budget) return actual;
    lastResort(payload, actual, budget);
    return payloadBytes(payload);
  }

  /// Wire bytes of the `"key":value` entry of a JSON object, without comma.
  static int _entryBytes(String key, Object? value) =>
      utf8Bytes(jsonEncode(key)) + 1 + payloadBytes(value);

  /// Removes [key] from [map] if present; returns the bytes saved, comma
  /// included (none for the last entry left). [entryBytes] skips measuring the
  /// value again when the caller already did.
  static int _removeEntry(Map<String, Object?> map, String key,
      {int? entryBytes}) {
    if (!map.containsKey(key)) return 0;
    final comma = map.length > 1 ? 1 : 0;
    final saved = (entryBytes ?? _entryBytes(key, map[key])) + comma;
    map.remove(key);
    return saved;
  }

  /// Drops the head of [list], leaving at least [keep] elements, until the
  /// payload, currently [total] bytes, fits [budget]; returns the new total.
  /// Each removal saves the element's bytes plus its comma (none for the last
  /// element left), so the payload is never encoded again.
  static int _shiftUntilFits(List<Object?> list, int total, int budget,
      {int keep = 0}) {
    var bytes = total;
    while (list.length > keep && bytes > budget) {
      bytes -= payloadBytes(list.first) + (list.length > 1 ? 1 : 0);
      list.removeAt(0);
    }
    return bytes;
  }

  /// The string at [slot] of [map], measured; `null` if it is not a string.
  static _Leaf? _stringAt(Map<String, Object?> map, String slot) {
    final text = map[slot];
    if (text is! String) return null;
    return _Leaf(map, slot, text, _jsonEscapedBytes(text));
  }

  /// Cuts [leaf] by the bytes the payload is over [budget] (down to empty, or
  /// to [floor] bytes); returns the new total.
  static int _shorten(_Leaf leaf, int total, int budget, {int floor = 0}) {
    var room = leaf.bytes - (total - budget);
    if (room < floor) room = floor;
    if (room >= leaf.bytes) return total;
    final next = _cut(leaf.text, room);
    leaf.write(next);
    return total - leaf.bytes + _jsonEscapedBytes(next);
  }

  /// Brings the non-[keep] top-level fields under [budget]: first it truncates
  /// the strings (largest first), then removes the other values (largest
  /// first). Returns the new total.
  static int _enforceBudget(
      Map<String, Object?> payload, int total, int budget, Set<String> keep) {
    final strings = <_Leaf>[];
    for (final entry in payload.entries) {
      final value = entry.value;
      if (keep.contains(entry.key) || value is! String) continue;
      strings.add(_Leaf(payload, entry.key, value, _jsonEscapedBytes(value)));
    }
    strings.sort(_largestFirst);
    var bytes = total;
    for (final leaf in strings) {
      if (bytes <= budget) return bytes;
      bytes = _shorten(leaf, bytes, budget);
    }
    // The strings are as short as they usefully get: the other values go.
    final shortened = {for (final leaf in strings) leaf.slot as String};
    return _removeLargest(payload, bytes, budget, {...keep, ...shortened});
  }

  /// Removes the top-level keys not in [keep], largest first, until the
  /// payload fits [budget]. Returns the new total.
  static int _removeLargest(
      Map<String, Object?> payload, int total, int budget, Set<String> keep) {
    if (total <= budget) return total;
    final sizes = <String, int>{};
    for (final entry in payload.entries) {
      if (keep.contains(entry.key)) continue;
      sizes[entry.key] = _entryBytes(entry.key, entry.value);
    }
    final keys = sizes.keys.toList();
    keys.sort((a, b) => sizes[b]!.compareTo(sizes[a]!));
    var bytes = total;
    for (final key in keys) {
      if (bytes <= budget) break;
      bytes -= _removeEntry(payload, key, entryBytes: sizes[key]);
    }
    return bytes;
  }

  /// Drops the oldest breadcrumbs (head of the list) until the payload fits
  /// [budget]; with none left, removes the key entirely.
  static int _dropOldestBreadcrumbs(
      Map<String, Object?> payload, int total, int budget) {
    final container = payload['breadcrumbs'];
    if (container is! Map<String, Object?>) return total;
    final values = container['values'];
    if (values is! List<Object?>) return total;
    var bytes = _shiftUntilFits(values, total, budget);
    if (values.isEmpty) bytes -= _removeEntry(payload, 'breadcrumbs');
    return bytes;
  }

  /// Removes the custom contexts; returns the bytes saved.
  static int _pruneContexts(Map<String, Object?> payload) {
    final contexts = payload['contexts'];
    if (contexts is! Map<String, Object?>) return 0;
    final custom = [
      for (final key in contexts.keys)
        if (!_coreContexts.contains(key)) key,
    ];
    var saved = 0;
    for (final key in custom) {
      saved += _removeEntry(contexts, key);
    }
    if (contexts.isEmpty) saved += _removeEntry(payload, 'contexts');
    return saved;
  }

  /// Drops the outermost frames (head: frames are oldest-first, the crash is
  /// at the tail) until the payload fits [budget], always leaving the
  /// [keptCrashFrames] closest to the crash. Returns the new total.
  static int _trimStackFrames(
      Map<String, Object?> payload, int total, int budget) {
    var bytes = total;
    for (final value in _exceptionValues(payload)) {
      final frames = _stackFrames(value);
      if (frames == null) continue;
      bytes = _shiftUntilFits(frames, bytes, budget, keep: keptCrashFrames);
    }
    return bytes;
  }

  /// Truncates the error values, oversized exception types, then
  /// `message.formatted`, just enough to fit [budget] but keeping
  /// [_textFloor] bytes of each. Returns the new total.
  static int _truncatePrimaryMessage(
      Map<String, Object?> payload, int total, int budget) {
    var bytes = total;
    for (final value in _exceptionValues(payload)) {
      if (bytes <= budget) return bytes;
      if (value is! Map<String, Object?>) continue;
      // A type can exceed the entire budget. Keep a prefix before the
      // fallback has to sacrifice even a short diagnostic message.
      for (final slot in const ['value', 'type']) {
        if (bytes <= budget) return bytes;
        final leaf = _stringAt(value, slot);
        if (leaf == null) continue;
        bytes = _shorten(leaf, bytes, budget, floor: _textFloor);
      }
    }
    final message = payload['message'];
    if (bytes > budget && message is Map<String, Object?>) {
      final leaf = _stringAt(message, 'formatted');
      if (leaf != null) {
        bytes = _shorten(leaf, bytes, budget, floor: _textFloor);
      }
    }
    return bytes;
  }

  /// Last resort for an event whose bulk is in kept fields (`user`, the core
  /// contexts, `sdk`, the mechanism, extra fields of `message`, oversized
  /// frames): shortens every string, largest first (the main text and the
  /// error type last);
  /// then removes the kept top-level fields; then reduces each exception value
  /// to type, value and stack and the message to its text; only then drops
  /// the frames left. Exception, message and [_identity] always stay.
  static int _lastResortEvent(
      Map<String, Object?> payload, int total, int budget) {
    var bytes = _shortenStrings(payload, total, budget);
    bytes = _removeLargest(payload, bytes, budget, _eventCore);
    final values = [
      for (final value in _exceptionValues(payload))
        if (value is Map<String, Object?>) value,
    ];
    for (final value in values) {
      for (final key in [...value.keys]) {
        if (bytes <= budget) return bytes;
        if (key == 'type' || key == 'value' || key == 'stacktrace') continue;
        bytes -= _removeEntry(value, key);
      }
    }
    final message = payload['message'];
    if (message is Map<String, Object?>) {
      for (final key in [...message.keys]) {
        if (bytes <= budget) return bytes;
        if (key != 'formatted') bytes -= _removeEntry(message, key);
      }
    }
    for (final value in values) {
      if (bytes <= budget) return bytes;
      bytes -= _removeEntry(value, 'stacktrace');
    }
    return bytes;
  }

  /// Last resort for logs and the free-form channels: shortens every string,
  /// then removes whatever is not [_identity], largest first.
  static int _lastResortFlat(
      Map<String, Object?> payload, int total, int budget) {
    final bytes = _shortenStrings(payload, total, budget);
    return _removeLargest(payload, bytes, budget, _identity);
  }

  /// Shortens the strings anywhere in [payload] outside [_identity], largest
  /// first, until it fits [budget]; the main text (error values, formatted
  /// message, log message) goes after every other string and the error types
  /// last of all. Every string is measured once. Returns the new total.
  static int _shortenStrings(
      Map<String, Object?> payload, int total, int budget) {
    if (total <= budget) return total;
    final errors = Set<Object>.identity();
    for (final value in _exceptionValues(payload)) {
      if (value != null) errors.add(value);
    }
    final message = payload['message'];
    final leaves = <_Leaf>[];
    final texts = <_Leaf>[];
    final types = <_Leaf>[];
    List<_Leaf> bucket(Object container, Object slot) {
      if (errors.contains(container)) {
        if (slot == 'type') return types;
        if (slot == 'value') return texts;
      }
      if (identical(container, message) && slot == 'formatted') return texts;
      if (identical(container, payload) && slot == 'message') return texts;
      return leaves;
    }

    void visit(Object container, Object slot, Object? value) {
      if (value is String) {
        final leaf = _Leaf(container, slot, value, _jsonEscapedBytes(value));
        bucket(container, slot).add(leaf);
      } else if (value is Map<String, Object?>) {
        value.forEach((key, item) => visit(value, key, item));
      } else if (value is List<Object?>) {
        for (var i = 0; i < value.length; i++) {
          visit(value, i, value[i]);
        }
      }
    }

    payload.forEach((key, value) {
      if (!_identity.contains(key)) visit(payload, key, value);
    });
    leaves.sort(_largestFirst);
    texts.sort(_largestFirst);
    types.sort(_largestFirst);
    var bytes = total;
    for (final leaf in [...leaves, ...texts, ...types]) {
      if (bytes <= budget) break;
      bytes = _shorten(leaf, bytes, budget);
    }
    return bytes;
  }

  static int _largestFirst(_Leaf a, _Leaf b) => b.bytes.compareTo(a.bytes);

  static List<Object?> _exceptionValues(Map<String, Object?> payload) {
    final exception = payload['exception'];
    if (exception is! Map<String, Object?>) return const [];
    final values = exception['values'];
    return values is List<Object?> ? values : const [];
  }

  static List<Object?>? _stackFrames(Object? value) {
    if (value is! Map<String, Object?>) return null;
    final stacktrace = value['stacktrace'];
    if (stacktrace is! Map<String, Object?>) return null;
    final frames = stacktrace['frames'];
    return frames is List<Object?> ? frames : null;
  }
}

/// A string inside the payload: where it sits ([container] at [slot], a map
/// key or a list index) and its escaped JSON size, measured once.
class _Leaf {
  _Leaf(this.container, this.slot, this.text, this.bytes);

  final Object container;
  final Object slot;
  final String text;
  final int bytes;

  void write(String value) {
    final target = container;
    if (target is Map<String, Object?>) {
      target[slot as String] = value;
    } else if (target is List<Object?>) {
      target[slot as int] = value;
    }
  }
}
