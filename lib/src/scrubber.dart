import 'dart:convert';
import 'dart:math' as math;

/// Client-side PII redaction, before sending.
///
/// Mirrors `CloseYourIt::Scrubber` (gem): recursively redacts the values whose
/// **key** matches the denylist of sensitive fields. Same list as the
/// backend (`Ingest::PiiScrubbing::SENSITIVE_KEY`) → defense in depth.
///
/// The backend re-scrubs anyway: this only reduces exposure in transit.
abstract final class Scrubber {
  // Rails Ingest::PiiScrubbing.sensitive_name? treats short words separately:
  // "pan" must not hide a span ID and "pin" must not hide shipping details.
  static final _longTokens = RegExp(
    r'pass|secret|token|bearer|api[_-]?key|apikey|authorization|cookie|csrf|'
    r'session|credit|iban|e[_-]?mail|phone|telephone|mobile|birth|passport|'
    r'credential|private[_-]?key|access[_-]?key|jwt|card(?:holder|number|num|no)|'
    r'pin(?:code|number)|userpin',
    caseSensitive: false,
  );
  static const _shortWords = {
    'pin',
    'pan',
    'card',
    'cvv',
    'dob',
    'ssn',
    'mail',
    'auth',
    'otp',
  };
  static final _camelBoundary =
      RegExp(r'([a-z\d])([A-Z])|([A-Z])([A-Z])(?=[a-z])');
  static final _separator = RegExp('[^a-z]+');

  /// HTTP authentication schemes (RFC 7235) recognised in a free-form
  /// message. The value that follows is the credential: it must be redacted
  /// together with the scheme, not after it (CYDA-26).
  static const String _authSchemes = r'bearer|basic|digest|negotiate|ntlm';

  /// Characters of a `token68` credential (RFC 7235) plus the `.` that separates
  /// the three parts of a JWT.
  static const String _credentialChar = r'[A-Za-z0-9\-._~+/=]';

  /// Non-alphabetic character that tells a credential apart from prose when
  /// the context of a header ([_authHeader]) is missing. The `.` is excluded on
  /// purpose: it is also a sentence full stop, and on its own it would make
  /// "serve Basic required." look like a credential.
  static const String _credentialSymbol = r'[0-9\-_~+/=]';

  /// Comma-separated list of `key="value"` auth-params: the `Digest` credential
  /// (RFC 7616) is not a single token and extends well past the
  /// first space — stopping there would leave `nonce` and `response` in clear text.
  static const String _authParams = r'[\w-]+\s*=\s*(?:"[^"\n]*"|[^\s,]*)'
      r'(?:\s*,\s*[\w-]+\s*=\s*(?:"[^"\n]*"|[^\s,]*))*';

  /// Headers whose value is always redacted when written in a free-form
  /// message, 1:1 and in the same order as
  /// `Ingest::PiiScrubbing::SENSITIVE_HEADER_NAMES` of the backend.
  static const List<String> _sensitiveHeaderNames = <String>[
    'authorization',
    'proxy-authorization',
    'cookie',
    'set-cookie',
    'x-api-key',
    'x-auth-token',
    'x-forwarded-for',
    'x-real-ip',
    'true-client-ip',
    'forwarded',
  ];

  /// Backend form 2 (`HEADER_IN_TEXT`): a header written with the colon
  /// (`Authorization: Bearer …`, `Cookie: a=1; sid=…`). The value runs to the
  /// end of the LINE: a scheme is two words and a cookie several pairs, so
  /// stopping at the first space would leave the secret in clear text. The
  /// name and the spacing stay, only the value becomes [filtered].
  static final RegExp _headerInText = RegExp(
    '\\b(${_sensitiveHeaderNames.join('|')}):([ \\t]*)([^\\r\\n]*)',
    caseSensitive: false,
  );

  /// Authentication header in textual form that is not one of
  /// [_sensitiveHeaderNames], or that uses `=`: a key containing `auth`
  /// (`X-Auth`, `Authorization=`…), the separator, a scheme and its
  /// credential. The key and the separator stay, scheme and credential
  /// become [filtered]. Not a backend rule: it keeps a protection this SDK
  /// already had (CYDA-26) on texts the shared examples do not list.
  ///
  /// The "authentication key + scheme" context is already enough evidence:
  /// here the credential does not have to look like a secret, and even a
  /// letters-only base64 (`X-Auth: Basic YWJjOmRlZg`) is redacted.
  /// Constraining the key to `auth` is what keeps prose out: in
  /// `error: Basic authentication failed` the key is not an authentication one.
  ///
  /// The quantifiers around `auth` are bounded (`{0,32}`, beyond the length
  /// of any real header name): unbounded ones would cost quadratic
  /// backtracking on a long message without `auth` in it — 117 ms
  /// for 4 KB, growing quadratically, on the thread that is reporting the error.
  static final _authName = RegExp('auth', caseSensitive: false);
  static final RegExp _authHeader = RegExp(
    r'([\w-]{0,32}auth[\w-]{0,32})(\s*[=:]\s*)'
    '(?:$_authSchemes)'
    r'[ \t]+'
    '(?:$_authParams|$_credentialChar+)',
    caseSensitive: false,
  );

  /// Backend form 3 (`QUOTED_KEY`): the key of structured data quoted in the
  /// text (`"password": …`), with as many backslashes before its quotes as
  /// its closing one (`{\"password\":…}` is the same data quoted inside
  /// another text). The name may contain Unicode escapes ([_unicodeEscapes]).
  /// The value is read by [_quotedValueEnd]: a block or a list cannot be
  /// closed by a regular expression.
  ///
  /// The match starts at the opening quote and captures the backslashes of
  /// the closing one; [_nextQuotedKey] then checks that as many stand before
  /// the opening quote. Same keys as the backend's `(\\*)"…\1"`, but that
  /// leading `\\*` re-reads a run of backslashes from every position in it:
  /// quadratic on a message made of backslashes, on the thread that is
  /// reporting the error.
  static final RegExp _quotedKey = RegExp(
    r'"((?:[\w.\-]|\\+u[0-9a-fA-F]{4})+)(\\*)"(\s*:\s*)',
  );

  /// A run of Unicode escapes in a quoted key name, at any backslash level.
  static final RegExp _unicodeEscapes = RegExp(r'(?:\\+u[0-9a-fA-F]{4})+');
  static final RegExp _unicodeEscape = RegExp('u([0-9a-fA-F]{4})');

  /// How far the reading of a quoted value goes (`QUOTED_VALUE_SCAN_MAX_BYTES`
  /// of the backend, counted here in UTF-16 code units): past it the value is
  /// considered open and redacted to the end of the text. Keeps the cost
  /// linear on a huge message.
  static const int _quotedValueScanMax = 64 * 1024;

  static const int _quote = 0x22; // "
  static const int _backslash = 0x5C; // \
  static const Map<int, int> _blockDepth = <int, int>{
    0x7B: 1, // {
    0x5B: 1, // [
    0x7D: -1, // }
    0x5D: -1, // ]
  };

  /// Backend form 1 (`INLINE_ASSIGNMENT`): `key=value`. The value also stops
  /// at `?`: `url=https://x/a?token=…` is a benign key carrying a sensitive
  /// query, and the token must be matched on its own. Only a sensitive key
  /// loses its value; the key stays.
  ///
  /// The lookbehind starts a match only at the beginning of a key: same
  /// matches as the backend (a key is followed by `=` only at its end), but
  /// a long word without `=` is read once instead of once per character.
  static final RegExp _inlineAssignment =
      RegExp(r'(?<![\w.\-])([\w.\-]+)=([^\s&#?]+)');

  /// `sensitive_key=value` or `sensitive_key: value` inside a free-form
  /// message, with or without spaces around the separator. Not a backend
  /// rule: it keeps the protection this SDK already had on what
  /// [_inlineAssignment] does not see (`password: hunter2`,
  /// `api_key = sk_…`) or only partly hides (`password=a?b`). Same tokens
  /// as [isSensitiveKey]; the key and the separator stay, the value becomes
  /// [filtered]. The value runs to the first whitespace, punctuation
  /// included (a password can be made of symbols only); an `&` ends it only
  /// when a new `name=` follows, as in a query string. On a value that is
  /// already [filtered] it changes nothing.
  static final _sensitiveAssignment =
      RegExp(r'(?<![\w.\-])([\w.\-]+)\s*[=:]\s*');
  static final _assignmentValue = RegExp(r'(?:[^\s&]|&(?![\w.\-]+=))+');

  /// Instance units of systemd (`getty@tty1.service`) look like an email
  /// address: their suffix is never taken for a top-level domain.
  static const String _systemdUnitSuffix =
      'service|socket|mount|timer|target|device|swap|path|slice|scope|'
      'automount';

  /// Backend form 4 (`EMAIL_IN_TEXT`): an email address written in full. The
  /// top-level domain is alphabetic, so `root@10.0.0.9` (a machine, not a
  /// person) stays readable.
  ///
  /// The lookbehind lets an address start only at the first letter or digit
  /// of its run (`a.b+c`), where the backend's leftmost match starts anyway:
  /// same matches, but a long `a.a.a…` without `@` is read once instead of
  /// once per word.
  static final RegExp _emailInText = RegExp(
    r'\b(?<!\w[.+\-]*)[\w.+\-]+@[\w\-]+(?:\.[\w\-]+)*\.'
    '(?!(?:$_systemdUnitSuffix)\\b)'
    r'[a-z]{2,24}\b',
    caseSensitive: false,
  );

  /// Authentication scheme quoted in prose, without a header key in front
  /// (`request rejected with Bearer eyJ…`): scheme and credential become a
  /// single [filtered]. Not a backend rule, kept from CYDA-26.
  /// Without the context of a header key the
  /// credential must be recognised by its shape: at least 8 `token68` characters
  /// and at least one [_credentialSymbol], so "bearer of bad news" stays readable.
  /// Only horizontal whitespace is allowed between scheme and credential: a scheme
  /// at the end of a line must not swallow the next line of a multi-line message.
  static final RegExp _authCredential = RegExp(
    '\\b(?:$_authSchemes)[ \\t]+'
    '(?=$_credentialChar{8,})'
    '$_credentialChar*$_credentialSymbol$_credentialChar*',
    caseSensitive: false,
  );

  /// Replacement value for redacted fields.
  static const String filtered = '[FILTERED]';

  /// Replacement for a Map or List that contains itself, directly or through
  /// other values (CYDA-39). Same marker as the JS and Python SDKs.
  static const String circular = '[Circular]';

  /// How many `toJson()` results may be nested inside one another before the
  /// next object is reduced to its type name (CYDA-32). A `toJson()` that
  /// builds a new object containing itself is not caught by [circular] (every
  /// call returns a fresh value): this bound stops it.
  static const int maxToJsonDepth = 8;

  /// Returns a deep copy of [input] with sensitive values redacted, made only
  /// of values `jsonEncode` accepts.
  ///
  /// A key matching [isSensitiveKey] redacts the whole value
  /// (even if it is a map/list). Nested Maps and Lists are traversed.
  /// A Map or List already open on the current path becomes [circular]
  /// instead of recursing forever; the same value repeated elsewhere,
  /// without a cycle, is copied in full.
  ///
  /// Values JSON cannot encode are converted safely (CYDA-32): a [DateTime]
  /// becomes its ISO 8601 text, a [Set] a scrubbed list, an [Enum] its name,
  /// a [Duration] its microseconds, a [Uri] its [sanitizeUri] form (no
  /// credentials, query or fragment). An object with a `toJson()` is scrubbed
  /// again through what that method returns, so its sensitive keys stay
  /// redacted. Any other object becomes **only its type name**: its
  /// `toString()` is free text that cannot be scrubbed reliably, so it is
  /// never used. Non-String keys follow the same conversion; when two keys
  /// end up with the same text, the first one is kept.
  ///
  /// [filter] adds the keys the app declared sensitive
  /// (`CloseYourItOptions.filterParameters`) to the built-in [isSensitiveKey]
  /// list; without it only the built-in list applies.
  static Map<String, Object?> scrubMap(
    Map<String, Object?> input, {
    KeyFilter filter = KeyFilter.none,
  }) =>
      _scrubMap(input, Set<Object>.identity(), 0, filter);

  /// App filters may add fields but cannot override the built-in rules.
  static bool isSensitiveKey(String key, {KeyFilter filter = KeyFilter.none}) {
    if (_longTokens.hasMatch(key) || filter.matches(key)) return true;
    final words = key.replaceAllMapped(
      _camelBoundary,
      (m) => '${m[1] ?? m[3]}_${m[2] ?? m[4]}',
    );
    return words.toLowerCase().split(_separator).any(_shortWords.contains);
  }

  /// [open] holds the **original** Maps, Lists, Sets and `toJson()` objects
  /// on the current path, by identity: the copies made while scrubbing are
  /// never the ones that loop. [depth] counts the `toJson()` results the
  /// current path went through ([maxToJsonDepth]).
  static Map<String, Object?> _scrubMap(
    Map<Object?, Object?> input,
    Set<Object> open,
    int depth,
    KeyFilter filter,
  ) {
    open.add(input);
    try {
      final result = <String, Object?>{};
      input.forEach((key, value) {
        final name = _keyName(key);
        if (result.containsKey(name)) return;
        final sensitive = isSensitiveKey(name, filter: filter);
        result[name] =
            sensitive ? filtered : _scrubValue(value, open, depth, filter);
      });
      return result;
    } finally {
      open.remove(input);
    }
  }

  static Object? _scrubValue(
    Object? value,
    Set<Object> open,
    int depth,
    KeyFilter filter,
  ) {
    if (value == null || value is String || value is bool) return value;
    if (value is num) return _number(value);
    if (open.contains(value)) return circular;
    if (value is Map) return _scrubMap(value, open, depth, filter);
    if (value is List || value is Set) {
      final items = value as Iterable<Object?>;
      open.add(items);
      try {
        return items
            .map((item) => _scrubValue(item, open, depth, filter))
            .toList();
      } finally {
        open.remove(items);
      }
    }
    if (value is DateTime) return value.toIso8601String();
    if (value is Enum) return value.name;
    if (value is Duration) return value.inMicroseconds;
    if (value is Uri) return sanitizeUri(value);
    return _scrubObject(value, open, depth, filter);
  }

  /// An object JSON does not know: scrubbed through its `toJson()` when it has
  /// one that returns structured data, otherwise reduced to its type name.
  /// A `toJson()` that throws, recurses or nests past [maxToJsonDepth] also
  /// leaves only the type name.
  static Object? _scrubObject(
    Object value,
    Set<Object> open,
    int depth,
    KeyFilter filter,
  ) {
    final typeName = value.runtimeType.toString();
    if (depth >= maxToJsonDepth) return typeName;
    final Object? json;
    try {
      json = (value as dynamic).toJson();
    } on Object {
      // No toJson(), or a toJson() that failed (StackOverflowError included).
      return typeName;
    }
    if (json is! Map && json is! List && json is! Set) {
      // Not a structured description: a String could be free text.
      final scalar = json == null || json is bool || json is num;
      return scalar ? _scrubValue(json, open, depth, filter) : typeName;
    }
    open.add(value);
    try {
      return _scrubValue(json, open, depth + 1, filter);
    } on Object {
      return typeName;
    } finally {
      open.remove(value);
    }
  }

  /// JSON has no NaN nor infinity: those become their name instead of making
  /// the whole payload unencodable.
  static Object _number(num n) => n.isFinite ? n : n.toString();

  /// Text of a map key, converted like a value ([_scrubValue]) so a key never
  /// carries an object's free-form `toString()` either.
  static String _keyName(Object? key) {
    if (key is String) return key;
    if (key == null || key is num || key is bool) return '$key';
    if (key is DateTime) return key.toIso8601String();
    if (key is Enum) return key.name;
    if (key is Uri) return sanitizeUri(key);
    return key.runtimeType.toString();
  }

  // The Rails contract pins the patterns and their order. A truncated private
  // key consumes the remaining text so its body cannot escape the scanner.
  static const _scanLimit = 65536;
  static const scanLimitMarker = '[FILTERED:scan_limit]';
  static final _secretShapes = <String, RegExp>{
    'private_key': RegExp(
        r'-----BEGIN ((?:[A-Z0-9]+ )*)PRIVATE KEY-----.*?(?:-----END \1PRIVATE KEY-----|$)',
        dotAll: true),
    'github_token': RegExp(
        r'\b(?:gh[pousr]_[A-Za-z0-9]{36,255}|github_pat_[A-Za-z0-9_]{22,255})\b'),
    'slack_token':
        RegExp(r'\bxox[abposr]-[A-Za-z0-9][A-Za-z0-9-]{8,}[A-Za-z0-9]'),
    'slack_webhook': RegExp(
        r'\bhttps://hooks\.slack\.com/services/[A-Za-z0-9]+/[A-Za-z0-9]+/[A-Za-z0-9]+'),
    'aws_access_key': RegExp(r'\b(?:AKIA|ASIA)[A-Z0-9]{16}\b'),
    'google_api_key': RegExp(r'\bAIza[A-Za-z0-9_\-]{35}(?![A-Za-z0-9_\-])'),
    'anthropic_key': RegExp(r'\bsk-ant-[A-Za-z0-9_\-]{20,}'),
    'openai_key': RegExp(
        r'\bsk-(?:(?:proj|svcacct|admin)-[A-Za-z0-9_\-]{20,}|[A-Za-z0-9]{32,}\b)'),
    'closeyourit_token': RegExp(r'\bcyi_(?:[a-z]{1,2}_)?[A-Za-z0-9]{40}\b'),
    'jwt': RegExp(
        r'\beyJ[A-Za-z0-9_\-]{8,}\.eyJ[A-Za-z0-9_\-]{8,}\.[A-Za-z0-9_\-]{8,}'),
  };

  // Try a URI scheme only once per word, including long dotted identifiers.
  static final _urlPassword = RegExp(
      r'(?<![\w+.\-])([a-z][a-z0-9+.\-]*://[^\s/:@]*:)[^\s/@]+(?=@)',
      caseSensitive: false);
  static final _homePath = RegExp(
      r'''(?:(?<=file://)|(?<![\w.~/\-]))/(?:Users|home)/(?!Shared/)[^/\s"'<>:()\[\]{},;]+(?=/)''');
  static const _typed = r'\[FILTERED:[a-z0-9_]+\]';
  static final _typedValue = RegExp('^$_typed' r'$');
  static final _typedHeader = RegExp(
      r'(?:(?:Bearer|Token|Basic|Bot)[ \t]+)?' '$_typed' r'[ \t]*(?=\r|\n|$)',
      caseSensitive: false);

  static String _scrubShapes(String input) {
    var text = input;
    for (final entry in _secretShapes.entries) {
      text = text.replaceAll(entry.value, '[FILTERED:${entry.key}]');
    }
    text = text.replaceAllMapped(
        _urlPassword, (m) => '${m[1]}[FILTERED:url_password]');
    return text.replaceAll(_homePath, '~');
  }

  /// Redacts the personal data inside a free-form text message (an exception
  /// message, a log line), before sending.
  ///
  /// **Same result as the backend** (`Ingest::PiiScrubbing#scrub_message`,
  /// the PII authority): only the **value** is redacted, the name stays and
  /// the sentence stays readable — `password=hunter2` becomes
  /// `password=[FILTERED]`, `Authorization: Bearer <credential>` becomes
  /// `Authorization: [FILTERED]`, an email address becomes [filtered]. The
  /// shared examples in `contracts/scrubbing/v1` lock that result.
  ///
  /// The backend's four forms run in its order — header to end of line,
  /// quoted data, `key=value`, email — because the header takes the whole
  /// line and must come before the narrower forms. Between them run the
  /// protections this SDK had before and the backend does not have
  /// ([_authHeader], [_sensitiveAssignment], [_authCredential]): on the
  /// listed examples they change nothing, elsewhere they only hide more.
  static String scrubMessage(String input) {
    // Avoid allocating an encoded copy of an already oversized message.
    if (input.length > _scanLimit || utf8.encode(input).length > _scanLimit) {
      return scanLimitMarker;
    }
    var text = _scrubShapes(input).replaceAllMapped(
      _headerInText,
      (m) => _typedHeader.matchAsPrefix(m[3]!) != null
          ? m[0]!
          : '${m[1]}:${m[2]}$filtered',
    );
    if (_authName.hasMatch(text)) {
      text =
          text.replaceAllMapped(_authHeader, (m) => '${m[1]}${m[2]}$filtered');
    }
    text = _scrubQuotedValues(text);
    text = text.replaceAllMapped(
      _inlineAssignment,
      (m) => isSensitiveKey(m[1]!) && !_typedValue.hasMatch(m[2]!)
          ? '${m[1]}=$filtered'
          : m[0]!,
    );
    text = _scrubAssignments(text);
    text = text.replaceAll(_authCredential, filtered);
    return text.replaceAll(_emailInText, filtered);
  }

  // Only consume values for sensitive names. A benign assignment can
  // contain another assignment inside a URL, and it must still be checked.
  static String _scrubAssignments(String text) {
    final out = StringBuffer();
    var copied = 0;
    for (final match in _sensitiveAssignment.allMatches(text)) {
      if (match.start < copied || !isSensitiveKey(match[1]!)) continue;
      final value = _assignmentValue.matchAsPrefix(text, match.end);
      if (value == null ||
          _typedValue.hasMatch(value[0]!) ||
          _typedHeader.matchAsPrefix(text, match.end) != null) {
        continue;
      }
      out
        ..write(text.substring(copied, match.end))
        ..write(filtered);
      copied = value.end;
    }
    if (copied == 0) return text;
    out.write(text.substring(copied));
    return out.toString();
  }

  /// Backend form 3: under a sensitive key the quoted value — text, block or
  /// list — becomes ONE [filtered] between the quotes of its level. Under a
  /// benign key the reading resumes right after the key, so the secrets
  /// inside its block fall one by one and the rest stays readable. Numbers,
  /// booleans and null stay as they are.
  static String _scrubQuotedValues(String text) {
    final out = StringBuffer();
    var position = 0;
    while (true) {
      final key = _nextQuotedKey(text, position);
      if (key == null) break;
      out.write(text.substring(position, key.end));
      position = key.end;
      if (!isSensitiveKey(_quotedKeyName(key.name))) continue;

      final valueEnd = _quotedValueEnd(text, position, key.level);
      if (valueEnd == null) continue;

      final quote = '${'\\' * key.level}"';
      final innerEnd = valueEnd - quote.length;
      final innerStart = position + quote.length;
      if (innerEnd > innerStart &&
          text.startsWith(quote, position) &&
          text.startsWith(quote, innerEnd) &&
          _typedValue.hasMatch(text.substring(innerStart, innerEnd))) {
        continue;
      }
      out.write('$quote$filtered$quote');
      position = valueEnd;
    }
    out.write(text.substring(position));
    return out.toString();
  }

  /// First quoted key at or after [from]: its raw `name`, the `level` of its
  /// quotes (backslashes in front of each) and the `end` of the key and its
  /// separator. A candidate whose opening quote lacks the backslashes of its
  /// closing one is not a key: the search resumes right after that quote,
  /// which may itself open the next key. Every character is read a bounded
  /// number of times, so the cost stays linear.
  static ({String name, int level, int end})? _nextQuotedKey(
    String text,
    int from,
  ) {
    var searchFrom = from;
    while (true) {
      final matches = _quotedKey.allMatches(text, searchFrom).iterator;
      if (!matches.moveNext()) return null;
      final match = matches.current;
      final level = match[2]!.length;
      if (_backslashesBefore(text, match.start, level, from)) {
        return (name: match[1]!, level: level, end: match.end);
      }
      searchFrom = match.start + 1;
    }
  }

  /// `true` if the [count] characters before [index] are all backslashes and
  /// none of them comes before [from].
  static bool _backslashesBefore(String text, int index, int count, int from) {
    if (index - count < from) return false;
    for (var i = index - count; i < index; i++) {
      if (text.codeUnitAt(i) != _backslash) return false;
    }
    return true;
  }

  /// The key name as whoever decodes the data reads it: a run of Unicode
  /// escapes is decoded as UTF-16, so a character outside the basic plane is
  /// a pair of escapes. A malformed escape stays a lone code unit, which no
  /// denylist token matches — never an error that would stop the report.
  static String _quotedKeyName(String raw) {
    return raw.replaceAllMapped(_unicodeEscapes, (escapes) {
      final units = <int>[];
      for (final unit in _unicodeEscape.allMatches(escapes[0]!)) {
        units.add(int.parse(unit[1]!, radix: 16));
      }
      return String.fromCharCodes(units);
    });
  }

  /// End of the quoted value starting at [start], or `null` when no text,
  /// block or list starts there. A value that never closes — the text was
  /// cut before the scrub — or that runs past [_quotedValueScanMax] ends at
  /// the end of the text: a secret never leaks half-way.
  ///
  /// The quotes of this level have [level] backslashes in front (0 in plain
  /// data, 1 when quoted inside a text, 3 one level below).
  static int? _quotedValueEnd(String text, int start, int level) {
    final quote = '${'\\' * level}"';
    final inString = text.startsWith(quote, start);
    final opensBlock =
        start < text.length && _blockDepth[text.codeUnitAt(start)] == 1;
    if (!inString && !opensBlock) return null;
    final from = inString ? start + quote.length : start;
    return _scanQuotedValue(text, from, level, inString) ?? text.length;
  }

  /// Reads the value: brackets count only outside strings, because a brace
  /// inside a text closes nothing. At each level every backslash doubles and
  /// one is added, so a delimiter has [level] backslashes plus a multiple of
  /// that doubling in front; any other count is a quote of the content.
  static int? _scanQuotedValue(
    String text,
    int from,
    int level,
    bool inString,
  ) {
    final period = 2 * (level + 1);
    final end = math.min(text.length, from + _quotedValueScanMax);
    var open = inString;
    var depth = 0;
    var backslashes = 0;
    for (var index = from; index < end; index++) {
      final unit = text.codeUnitAt(index);
      if (unit == _backslash) {
        backslashes++;
        continue;
      }
      if (unit == _quote && backslashes % period == level) {
        open = !open;
        if (!open && depth == 0) return index + 1;
      } else if (!open) {
        depth += _blockDepth[unit] ?? 0;
        if (depth == 0) return index + 1;
      }
      backslashes = 0;
    }
    return null;
  }

  /// Safe representation of [uri] for breadcrumbs, request context and error
  /// details (CYDA-8). The query of an HTTP request can carry passwords,
  /// tokens, emails or one-time codes: by **default** (`sendPii` false) it is
  /// removed entirely, leaving only `scheme://host/path` — a safe origin and
  /// path. With [sendPii] the query is included but parameters whose key
  /// matches the shared PII denylist ([isSensitiveKey]) are redacted to
  /// [filtered], reusing [scrubMap] (no duplicated denylist, CYDA-4); the
  /// app's [filter] entries redact their parameters too.
  ///
  /// `userInfo` (the `user:pass@` credentials) and `fragment` are **always**
  /// excluded. Robust on relative or malformed URIs too (missing scheme/host).
  static String sanitizeUri(
    Uri uri, {
    bool sendPii = false,
    KeyFilter filter = KeyFilter.none,
  }) {
    final origin = _origin(uri);
    if (!sendPii || uri.query.isEmpty) return origin;
    // queryParametersAll keeps repeated keys; scrubMap redacts the sensitive
    // ones (the whole list value → [filtered]) and traverses the others.
    final scrubbed = scrubMap(uri.queryParametersAll, filter: filter);
    final pairs = <String>[];
    scrubbed.forEach((key, value) {
      final safeKey = Uri.encodeQueryComponent(key);
      if (value is List) {
        // Benign parameter: re-encode every value, otherwise a value that
        // contains `&`/`=` would produce spurious parameters in the rebuilt URL.
        for (final item in value) {
          pairs.add('$safeKey=${Uri.encodeQueryComponent('$item')}');
        }
      } else {
        // Sensitive key: [value] is the [filtered] placeholder, keep it
        // readable (`[`/`]` do not break the split on `&`/`=`).
        pairs.add('$safeKey=$value');
      }
    });
    return pairs.isEmpty ? origin : '$origin?${pairs.join('&')}';
  }

  /// `scheme://host[:port]/path` of [uri], without query, fragment or userInfo.
  /// Rebuilt with [Uri] so a non-standard port is kept and the scheme's default
  /// one omitted; robust on relative/malformed URIs (missing authority
  /// → only the path remains).
  static String _origin(Uri uri) {
    return Uri(
      scheme: uri.scheme.isEmpty ? null : uri.scheme,
      host: uri.host.isEmpty ? null : uri.host,
      port: uri.port,
      path: uri.path,
    ).toString();
  }
}

/// Keys the app declared sensitive on top of the built-in list
/// (`CloseYourItOptions.filterParameters`), with the same rule as the Ruby
/// and Python SDKs:
///
/// - a [String] is a **term**: it redacts every key that contains it, ignoring
///   case and any character that is not a letter or a digit (`customer_code`
///   also covers `CustomerCode`, `customer-code` and `X-Customer-Code`);
/// - any other [Pattern] (typically a [RegExp]) is applied to the key as is.
///
/// Immutable and passed explicitly to every scrub: two clients in the same
/// process each keep their own list. Entries that could never work are
/// dropped when the filter is built, so matching never throws while an error
/// is being reported: an empty term (or one made only of symbols) would
/// redact every key, and a pattern that throws on a plain string is unusable.
final class KeyFilter {
  /// Builds the filter from the configured [entries].
  factory KeyFilter(Iterable<Pattern> entries) {
    final terms = <String>[];
    final patterns = <Pattern>[];
    for (final entry in entries) {
      if (entry is String) {
        final term = _normalize(entry);
        if (term.isNotEmpty) terms.add(term);
      } else if (_usable(entry)) {
        patterns.add(entry);
      }
    }
    return KeyFilter._(
      List<String>.unmodifiable(terms),
      List<Pattern>.unmodifiable(patterns),
    );
  }

  const KeyFilter._(this._terms, this._patterns);

  /// No extra key: only the built-in list applies.
  static const KeyFilter none = KeyFilter._(<String>[], <Pattern>[]);

  /// Normalized terms (lowercase letters and digits only).
  final List<String> _terms;

  /// Patterns applied to the key as written.
  final List<Pattern> _patterns;

  static final RegExp _notAlphanumeric = RegExp('[^a-z0-9]');

  /// `true` when no entry survived: the filter matches nothing.
  bool get isEmpty => _terms.isEmpty && _patterns.isEmpty;

  /// `true` if [key] contains one of the terms or matches one of the patterns.
  bool matches(String key) {
    if (isEmpty) return false;
    if (_terms.isNotEmpty) {
      final normalized = _normalize(key);
      for (final term in _terms) {
        if (normalized.contains(term)) return true;
      }
    }
    for (final pattern in _patterns) {
      if (_matchesPattern(pattern, key)) return true;
    }
    return false;
  }

  static String _normalize(String value) =>
      value.toLowerCase().replaceAll(_notAlphanumeric, '');

  /// A custom [Pattern] that throws on a plain string would throw on every
  /// key: it is dropped instead.
  static bool _usable(Pattern pattern) {
    try {
      pattern.allMatches('').iterator.moveNext();
      return true;
    } on Object {
      return false;
    }
  }

  /// A pattern that throws on one particular key does not redact it, but
  /// never stops the report.
  static bool _matchesPattern(Pattern pattern, String key) {
    try {
      return pattern.allMatches(key).isNotEmpty;
    } on Object {
      return false;
    }
  }
}
