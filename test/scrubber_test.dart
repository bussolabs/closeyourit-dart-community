import 'dart:convert';

import 'package:closeyourit/src/scrubber.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('Scrubber.scrubMap', () {
    test('redacts sensitive keys at the top level', () {
      final out = Scrubber.scrubMap({
        'password': 'hunter2',
        'api_key': 'abc',
        'authorization': 'Bearer x',
        'order_id': 42,
      });
      expect(out['password'], '[FILTERED]');
      expect(out['api_key'], '[FILTERED]');
      expect(out['authorization'], '[FILTERED]');
      expect(out['order_id'], 42);
    });

    test('partial, case-insensitive match on the key name', () {
      final out = Scrubber.scrubMap({
        'userPassword': 'x',
        'CardNumber': '4111',
        'iban': 'IT60X',
        'csrfToken': 't',
      });
      expect(out['userPassword'], '[FILTERED]');
      expect(out['CardNumber'], '[FILTERED]');
      expect(out['iban'], '[FILTERED]');
      expect(out['csrfToken'], '[FILTERED]');
    });

    test('recursively redacts nested maps', () {
      final out = Scrubber.scrubMap({
        'user': {'id': 1, 'token': 'secret-jwt'},
      });
      final user = out['user']! as Map<String, Object?>;
      expect(user['id'], 1);
      expect(user['token'], '[FILTERED]');
    });

    test('traverses lists of maps', () {
      final out = Scrubber.scrubMap({
        'items': [
          {'name': 'a', 'secret': 's1'},
          {'name': 'b', 'cvv': '123'},
        ],
      });
      final items = out['items']! as List<Object?>;
      expect((items[0]! as Map)['name'], 'a');
      expect((items[0]! as Map)['secret'], '[FILTERED]');
      expect((items[1]! as Map)['cvv'], '[FILTERED]');
    });

    test('a sensitive key redacts the whole value (even a map)', () {
      final out = Scrubber.scrubMap({
        'credit_card': {'number': '4111', 'cvv': '123'},
      });
      expect(out['credit_card'], '[FILTERED]');
    });

    test('does not mutate the input map', () {
      final input = <String, Object?>{'token': 'x'};
      Scrubber.scrubMap(input);
      expect(input['token'], 'x');
    });

    test('non-sensitive values pass unchanged', () {
      final out =
          Scrubber.scrubMap({'count': 3, 'name': 'mario', 'active': true});
      expect(out, {'count': 3, 'name': 'mario', 'active': true});
    });
  });

  group('Scrubber.scrubMap — values that contain themselves (CYDA-39)', () {
    test('a map that contains itself: the reference becomes [Circular]', () {
      final input = <String, Object?>{'name': 'a'};
      input['self'] = input;
      final out = Scrubber.scrubMap(input);
      expect(out, {'name': 'a', 'self': '[Circular]'});
    });

    test('a list that contains itself: the reference becomes [Circular]', () {
      final list = <Object?>[1];
      list.add(list);
      final out = Scrubber.scrubMap({'items': list});
      expect(out['items'], [1, '[Circular]']);
    });

    test('a cycle across 2 maps: the second reference becomes [Circular]', () {
      final a = <String, Object?>{'name': 'a'};
      final b = <String, Object?>{'name': 'b', 'back': a};
      a['next'] = b;
      final out = Scrubber.scrubMap(a);
      expect(out, {
        'name': 'a',
        'next': {'name': 'b', 'back': '[Circular]'},
      });
    });

    test('a value repeated without a cycle is copied in full in each place',
        () {
      final shared = <String, Object?>{
        'id': 7,
        'tags': <Object?>['x'],
      };
      final out = Scrubber.scrubMap({
        'first': shared,
        'second': shared,
        'list': <Object?>[shared, shared],
      });
      final full = {
        'id': 7,
        'tags': ['x'],
      };
      expect(out['first'], full);
      expect(out['second'], full);
      expect(out['list'], [full, full]);
    });

    test('sensitive values stay redacted inside a cyclic structure', () {
      final input = <String, Object?>{'password': 'hunter2', 'id': 1};
      input['self'] = input;
      input['nested'] = <String, Object?>{'token': 'jwt', 'parent': input};
      final out = Scrubber.scrubMap(input);
      expect(out, {
        'password': '[FILTERED]',
        'id': 1,
        'self': '[Circular]',
        'nested': {'token': '[FILTERED]', 'parent': '[Circular]'},
      });
    });

    test('the placeholder is exposed as Scrubber.circular', () {
      expect(Scrubber.circular, '[Circular]');
    });
  });

  group('Scrubber.scrubMessage', () {
    test('redacts the value of a sensitive key=value, the key stays', () {
      _expectScrubbed({
        'login failed password=hunter2': 'login failed password=[FILTERED]',
        'token=abc123': 'token=[FILTERED]',
      });
    });

    test('also redacts with a ":" separator and spaces', () {
      // Not a backend form: kept so the SDK never hides less than before.
      _expectScrubbed({
        'api_key = sk_live_42': 'api_key = [FILTERED]',
        'password: hunter2': 'password: [FILTERED]',
        'Authorization: Bearer_xyz': 'Authorization: [FILTERED]',
      });
    });

    test(
        'the generic value is redacted entirely, punctuation included '
        '(the password can be made of symbols only)', () {
      _expectScrubbed({
        'password=hunter2!': 'password=[FILTERED]',
        r'password=!!!': 'password=[FILTERED]',
        'token={"a":"hunter2"}': 'token=[FILTERED]',
      });
    });

    test('a value cut by ?, # or a lone & stays hidden whole (CYDA-35)', () {
      // The backend stops there: the SDK never hides less than before.
      for (final text in <String>[
        'password=abc?def',
        'password=abc#def',
        'password=abc&def',
        'password=&def',
      ]) {
        final out = Scrubber.scrubMessage(text);
        expect(out, 'password=[FILTERED]', reason: text);
      }
    });

    test('an & before a new name=value ends the value', () {
      _expectScrubbed({
        'token=abc&plan=pro': 'token=[FILTERED]&plan=pro',
      });
    });

    test('scrubbing twice gives the same text', () {
      for (final text in <String>[
        'GET /pay?token=SECRET&plan=pro',
        'Authorization: Bearer SECRET',
        '{"token": {"value": "SECRET"}, "user": "mario"}',
        'password: hunter2 for mario@example.com',
      ]) {
        final once = Scrubber.scrubMessage(text);
        expect(Scrubber.scrubMessage(once), once, reason: text);
      }
    });

    test('a message containing an oversized quoted block is redacted in full',
        () {
      final filler = 'x' * (64 * 1024 + 10);
      final huge = '{"token":{"v":"$filler"},"user":"mario"}';
      expect(Scrubber.scrubMessage(huge), '[FILTERED:scan_limit]');
    });

    test('a long quoted text without a sensitive key stays linear', () {
      final longMessage = '{"note":"${'a' * 64000}"}';
      final stopwatch = Stopwatch()..start();
      final out = Scrubber.scrubMessage(longMessage);
      stopwatch.stop();
      expect(out, longMessage);
      expect(stopwatch.elapsed, lessThan(const Duration(seconds: 2)));
    });

    test('a long run of backslashes or of dotted words stays linear', () {
      // Each one used to be read again from every position: quadratic, about
      // half a second for 16 000 backslashes.
      for (final text in <String>[
        '\\' * 64000,
        '"a${'\\' * 64000}',
        'a.' * 32000,
        'a+' * 32000,
      ]) {
        final stopwatch = Stopwatch()..start();
        final out = Scrubber.scrubMessage(text);
        stopwatch.stop();
        expect(out, text);
        expect(stopwatch.elapsed, lessThan(const Duration(seconds: 2)));
      }
    });

    test('a quoted key needs the backslashes of its closing quote', () {
      // One more backslash in front is the text around the key, not its level.
      // One fewer: not a key, and the reading resumes at the next quote.
      _expectScrubbed({
        r'x\\"token\": \"abc\"': r'x\\"token\": \"[FILTERED]\"',
        r'"a\":"token":"abc"': r'"a\":"token":"[FILTERED]"',
      });
    });

    test('an email address starts at the first letter of its run', () {
      _expectScrubbed({
        'from .mario@example.com today': 'from .[FILTERED] today',
        'from x.mario+1@example.com today': 'from [FILTERED] today',
      });
    });

    test('does not touch text without sensitive assignments', () {
      expect(Scrubber.scrubMessage('order 42 created'), 'order 42 created');
      expect(Scrubber.scrubMessage('password reset requested'),
          'password reset requested');
    });
  });

  group('Scrubber — backend PII denylist parity (CYDA-4)', () {
    // The backend PII tokens (SENSITIVE_KEY) missing from the Dart denylist:
    // email phone telephone mobile dob birth passport bearer session pin pan.
    const piiKeys = <String>[
      'email',
      'phone',
      'telephone',
      'mobile',
      'dob',
      'birth',
      'passport',
      'bearer',
      'session',
      'pin',
      'pan',
    ];

    test('redacts all 11 backend PII keys', () {
      final out = Scrubber.scrubMap({
        for (final k in piiKeys) k: 'value-$k',
      });
      for (final k in piiKeys) {
        expect(out[k], '[FILTERED]', reason: 'the key "$k" must be redacted');
      }
    });

    test('redacts realistic columns via partial match', () {
      final out = Scrubber.scrubMap({
        'user_email': 'a@b.com',
        'phone_number': '+391234567',
        'date_of_birth': '1990-01-01',
        'session_id': 'sess_abc',
        'pin_code': '1234',
        'card_pan': '4111111111111111',
        'mobile_number': '3331234567',
        'passport_number': 'YA1234567',
        'bearer_token': 'eyJhbGci',
      });
      out.forEach((key, value) {
        expect(value, '[FILTERED]',
            reason: 'the column "$key" must be redacted');
      });
    });

    test('slow query bind with an email/phone/dob key is redacted (Scenario 1)',
        () {
      final out = Scrubber.scrubMap({
        'email': 'a@b.com',
        'phone': '+391234567',
        'dob': '1990-01-01',
        'order_id': 42,
      });
      expect(out['email'], '[FILTERED]');
      expect(out['phone'], '[FILTERED]');
      expect(out['dob'], '[FILTERED]');
      expect(out['order_id'], 42,
          reason: 'the benign bind must not be touched');
    });

    test('benign keys without tokens stay unchanged', () {
      final out = Scrubber.scrubMap({
        'count': 1,
        'name': 'mario',
        'status': 'ok',
        'title': 'event',
        'active': true,
      });
      expect(out, {
        'count': 1,
        'name': 'mario',
        'status': 'ok',
        'title': 'event',
        'active': true,
      });
    });

    test('scrubMessage redacts assignments with an extended PII key', () {
      _expectScrubbed({
        'login user email=a@b.com': 'login user email=[FILTERED]',
        'dob=1990-01-01': 'dob=[FILTERED]',
        'session: sess_abc': 'session: [FILTERED]',
        'e-mail=a@b.com': 'e-mail=[FILTERED]',
      });
    });
  });

  group('Scrubber.scrubMessage — authentication schemes (CYDA-26)', () {
    // Placeholders, never real credentials: the value is recognisable in the text
    // precisely because it must NOT appear in the transmitted message.
    const bearerValue = 'EXAMPLE_NOT_A_CREDENTIAL';
    const jwtLike = 'eyJhbGciOiJIUzI1NiJ9.EXAMPLE_PAYLOAD.EXAMPLE_SIGNATURE';

    test(
        'access header in textual form: also redacts the value after '
        'Bearer (Scenario 1)', () {
      final out = Scrubber.scrubMessage('Authorization: Bearer $bearerValue');
      expect(out, 'Authorization: [FILTERED]');
      expect(out.contains(bearerValue), isFalse);
    });

    test('redacts the scheme whatever the letter case', () {
      _expectScrubbed({
        'authorization: bearer $bearerValue': 'authorization: [FILTERED]',
        'AUTHORIZATION: BEARER $bearerValue': 'AUTHORIZATION: [FILTERED]',
        'Authorization: BeArEr $bearerValue': 'Authorization: [FILTERED]',
      });
    });

    test('tolerates multiple spaces between key, scheme and credential', () {
      final out = Scrubber.scrubMessage('Authorization:   Bearer   $jwtLike');
      expect(out, 'Authorization:   [FILTERED]');
    });

    test('also covers the Basic scheme', () {
      const basicValue = 'QWxhZGRpbjpFWEFNUExF==';
      final header = Scrubber.scrubMessage('Authorization: Basic $basicValue');
      expect(header, 'Authorization: [FILTERED]');
      expect(Scrubber.scrubMessage('rejected with Basic $basicValue here'),
          'rejected with [FILTERED] here');
    });

    test('redacts the scheme even without a sensitive key in front', () {
      final out =
          Scrubber.scrubMessage('request rejected with Bearer $jwtLike');
      expect(out, 'request rejected with [FILTERED]');
      expect(out.contains('EXAMPLE_PAYLOAD'), isFalse);
    });

    test('an auth header unknown to the backend: the value goes away', () {
      final out = Scrubber.scrubMessage('X-Auth: Bearer $bearerValue');
      expect(out, 'X-Auth: [FILTERED]');
      expect(out.contains(bearerValue), isFalse);
    });

    test('an auth header written with = loses the whole credential', () {
      // The backend only knows `Authorization:`; with `=` its key=value form
      // would stop at the space and leave the credential in clear text.
      final out = Scrubber.scrubMessage('Authorization=Bearer $bearerValue');
      expect(out, 'Authorization=[FILTERED]');
    });

    test(
        'a letters-only Basic credential (base64 without digits) does not pass',
        () {
      // Base64 of `abc:def`: no digits, no symbols. It is the
      // `auth-key: scheme` context that makes it recognisable, not its shape.
      final out = Scrubber.scrubMessage('X-Auth: Basic YWJjOmRlZg');
      expect(out, 'X-Auth: [FILTERED]');
      expect(out.contains('YWJjOmRlZg'), isFalse);
    });

    test('Digest: the credential continues past the first space', () {
      final out = Scrubber.scrubMessage(
        'Authorization: Digest username="alice", realm="example", '
        'nonce="EXAMPLE_NONCE_1", response="EXAMPLE_RESPONSE_1"',
      );
      expect(out, 'Authorization: [FILTERED]');
      expect(out.contains('EXAMPLE_NONCE_1'), isFalse);
      expect(out.contains('EXAMPLE_RESPONSE_1'), isFalse);
    });

    test('any key is not enough: the prose after the scheme stays', () {
      expect(Scrubber.scrubMessage('error: Basic authentication failed'),
          'error: Basic authentication failed');
    });

    test('a scheme followed by a word with a full stop is not a credential',
        () {
      expect(Scrubber.scrubMessage('serve Basic required.'),
          'serve Basic required.');
    });

    test('text before the header stays, the header runs to end of line', () {
      final out = Scrubber.scrubMessage(
          'POST /orders failed (Authorization: Bearer $jwtLike) with status 401');
      expect(out, 'POST /orders failed (Authorization: [FILTERED]');
    });

    test('multi-line message: redacts only the header line', () {
      final out = Scrubber.scrubMessage(
        'request failed\n'
        'Authorization: Bearer $bearerValue\n'
        'Accept: application/json\n'
        'order 42 not created',
      );
      expect(out.contains(bearerValue), isFalse);
      expect(out, contains('Authorization: [FILTERED]\n'));
      expect(out, contains('request failed'));
      expect(out, contains('Accept: application/json'));
      expect(out, contains('order 42 not created'));
    });

    test('a scheme at the end of a line does not swallow the next line', () {
      final out =
          Scrubber.scrubMessage('expected scheme Bearer\nmario is here');
      expect(out, contains('mario is here'));
    });

    test('normal prose with the same words stays unchanged', () {
      for (final text in <String>[
        'bearer of bad news',
        'Basic auth required',
        'digest computed for the payload',
        'use the basic method to start',
      ]) {
        expect(Scrubber.scrubMessage(text), text, reason: text);
      }
    });

    test('a long message without credentials costs linear, not quadratic time',
        () {
      // 64 KB without `auth` in it: with unbounded quantifiers around
      // `auth` this backtracking blocked the thread reporting the error for
      // tens of seconds. Generous budget: it measures the order of magnitude,
      // not the speed of the machine.
      final longMessage = 'Bearer ${'a' * 64000}';
      final stopwatch = Stopwatch()..start();
      final out = Scrubber.scrubMessage(longMessage);
      stopwatch.stop();
      expect(out, longMessage, reason: 'no credential: text unchanged');
      expect(stopwatch.elapsed, lessThan(const Duration(seconds: 2)));
    });

    test('same redacted form as the backend: the name and one [FILTERED]', () {
      final out = Scrubber.scrubMessage('Authorization: Bearer $bearerValue');
      expect(out, 'Authorization: ${Scrubber.filtered}');
      expect('[FILTERED]'.allMatches(out).length, 1,
          reason: 'scheme and credential collapse into a single placeholder');
    });
  });

  group('Scrubber.sanitizeUri (CYDA-8)', () {
    test('default (sendPii false): removes the query entirely', () {
      final uri = Uri.parse(
          'https://api.x.it/orders?token=abc&email=a@b.it&code=123456');
      expect(Scrubber.sanitizeUri(uri), 'https://api.x.it/orders');
    });

    test('default: password and one-time code do not leak', () {
      final uri =
          Uri.parse('https://api.x.it/login?password=hunter2&otp_code=987654');
      final out = Scrubber.sanitizeUri(uri);
      expect(out, 'https://api.x.it/login');
      expect(out.contains('hunter2'), isFalse);
      expect(out.contains('987654'), isFalse);
    });

    test('sendPii true: keeps benign parameters, redacts sensitive ones', () {
      final uri =
          Uri.parse('https://api.x.it/orders?token=abc&page=2&sort=asc');
      final out = Scrubber.sanitizeUri(uri, sendPii: true);
      expect(out, 'https://api.x.it/orders?token=[FILTERED]&page=2&sort=asc');
    });

    test('sendPii true: redacts email/bearer/session via partial match', () {
      final uri = Uri.parse(
          'https://api.x.it/u?user_email=a@b.it&bearer_token=x&session_id=s&q=hi');
      final out = Scrubber.sanitizeUri(uri, sendPii: true);
      expect(out, contains('user_email=[FILTERED]'));
      expect(out, contains('bearer_token=[FILTERED]'));
      expect(out, contains('session_id=[FILTERED]'));
      expect(out, contains('q=hi'));
      expect(out.contains('a@b.it'), isFalse);
    });

    test('sendPii true: redacts every occurrence of a repeated sensitive key',
        () {
      final uri = Uri.parse('https://api.x.it/x?token=a&token=b&page=1');
      final out = Scrubber.sanitizeUri(uri, sendPii: true);
      expect(out, 'https://api.x.it/x?token=[FILTERED]&page=1');
    });

    test('sendPii true without a query: no dangling question mark', () {
      final uri = Uri.parse('https://api.x.it/health');
      expect(
          Scrubber.sanitizeUri(uri, sendPii: true), 'https://api.x.it/health');
    });

    test('always excludes userInfo and fragment (credentials in the URL)', () {
      final uri = Uri.parse('https://user:secretpass@api.x.it/x?a=1#frag');
      expect(Scrubber.sanitizeUri(uri), 'https://api.x.it/x');
      final withPii = Scrubber.sanitizeUri(uri, sendPii: true);
      expect(withPii, 'https://api.x.it/x?a=1');
      expect(withPii.contains('secretpass'), isFalse);
      expect(withPii.contains('frag'), isFalse);
    });

    test('relative/malformed URI: keeps only the path', () {
      expect(Scrubber.sanitizeUri(Uri.parse('/local/path?token=x')),
          '/local/path');
      expect(
          Scrubber.sanitizeUri(Uri.parse('/local/path?token=x'), sendPii: true),
          '/local/path?token=[FILTERED]');
    });

    test('keeps the non-standard port in the origin', () {
      final uri = Uri.parse('https://api.x.it:8443/orders?token=x');
      expect(Scrubber.sanitizeUri(uri), 'https://api.x.it:8443/orders');
      expect(Scrubber.sanitizeUri(uri, sendPii: true),
          'https://api.x.it:8443/orders?token=[FILTERED]');
    });

    test('omits the scheme default port', () {
      expect(Scrubber.sanitizeUri(Uri.parse('https://api.x.it:443/x')),
          'https://api.x.it/x');
      expect(Scrubber.sanitizeUri(Uri.parse('http://api.x.it:80/x')),
          'http://api.x.it/x');
    });

    test(
        'sendPii true: benign values with special characters are re-encoded '
        '(no spurious parameters)', () {
      final uri =
          Uri.parse('https://api.x.it/s?q=a%26b%3Dc&next=%2Fhome%3Fx%3D1');
      final out = Scrubber.sanitizeUri(uri, sendPii: true);
      final reparsed = Uri.parse(out);
      expect(reparsed.queryParameters['q'], 'a&b=c');
      expect(reparsed.queryParameters['next'], '/home?x=1');
      expect(reparsed.queryParametersAll.keys.toList(), ['q', 'next']);
    });
  });

  group('Scrubber.scrubMap safe conversion (CYDA-32)', () {
    test('a DateTime becomes its ISO 8601 text', () {
      final when = DateTime.utc(2026, 11, 13, 9, 30);
      final out = Scrubber.scrubMap({'when': when});
      expect(out['when'], '2026-11-13T09:30:00.000Z');
      expect(() => jsonEncode(out), returnsNormally);
    });

    test('a Set becomes a list, with its maps scrubbed', () {
      final out = Scrubber.scrubMap({
        'accounts': {
          {'user': 'ada', 'password': 'hunter2'},
        },
      });
      expect(out['accounts'], [
        {'user': 'ada', 'password': '[FILTERED]'},
      ]);
      expect(jsonEncode(out), isNot(contains('hunter2')));
    });

    test('an enum becomes its name, a Duration its microseconds', () {
      final out = Scrubber.scrubMap({
        'level': _Level.warning,
        'elapsed': const Duration(milliseconds: 3),
      });
      expect(out['level'], 'warning');
      expect(out['elapsed'], 3000);
    });

    test('a Uri loses credentials, query and fragment', () {
      final out = Scrubber.scrubMap({
        'link': Uri.parse('https://ada:s3cret@api.x.it/a/b?token=abc&q=1#frag'),
      });
      expect(out['link'], 'https://api.x.it/a/b');
      final json = jsonEncode(out);
      expect(json, isNot(contains('s3cret')));
      expect(json, isNot(contains('abc')));
    });

    test('NaN and infinity become text instead of breaking the encoding', () {
      final out = Scrubber.scrubMap({'a': double.nan, 'b': double.infinity});
      expect(out['a'], 'NaN');
      expect(out['b'], 'Infinity');
      expect(() => jsonEncode(out), returnsNormally);
    });

    test('an unknown object becomes only its type name, never its toString',
        () {
      final out = Scrubber.scrubMap({'conn': _Opaque('hunter2')});
      expect(out['conn'], '_Opaque');
      expect(jsonEncode(out), isNot(contains('hunter2')));
    });

    test('an object with toJson is scrubbed through its structured form', () {
      final out = Scrubber.scrubMap({
        'state': const _Described({'user': 'ada', 'token': 'abc123'}),
      });
      expect(out['state'], {'user': 'ada', 'token': '[FILTERED]'});
    });

    test('toJson that returns free text leaves only the type name', () {
      final out = Scrubber.scrubMap({'x': const _Described('password=x')});
      expect(out['x'], '_Described');
    });

    test('toJson that throws leaves only the type name', () {
      final out = Scrubber.scrubMap({'x': _Failing()});
      expect(out['x'], '_Failing');
    });

    test('toJson that returns itself is a cycle, not a crash', () {
      final self = _SelfDescribed();
      final out = Scrubber.scrubMap({'x': self});
      expect(out['x'], {'self': '[Circular]'});
    });

    test('toJson that nests new objects forever stops at the depth limit', () {
      final out = Scrubber.scrubMap({'x': _Endless()});
      expect(() => jsonEncode(out), returnsNormally);
      var level = out['x'];
      var depth = 0;
      while (level is Map) {
        level = level['next'];
        depth++;
      }
      expect(depth, Scrubber.maxToJsonDepth);
      expect(level, '_Endless');
    });

    test('non-String keys are converted safely; the first duplicate wins', () {
      final out = Scrubber.scrubMap(<String, Object?>{
        'nested': <Object?, Object?>{
          1: 'one',
          _Level.info: 'level',
          DateTime.utc(2026): 'year',
          _Opaque('hunter2'): 'first',
          _Opaque('other'): 'second',
        },
      });
      expect(out['nested'], {
        '1': 'one',
        'info': 'level',
        '2026-01-01T00:00:00.000Z': 'year',
        '_Opaque': 'first',
      });
      expect(jsonEncode(out), isNot(contains('hunter2')));
    });

    test('a sensitive key still redacts a converted value', () {
      final out = Scrubber.scrubMap({
        'password': _Opaque('x'),
        'token': {1}
      });
      expect(out['password'], '[FILTERED]');
      expect(out['token'], '[FILTERED]');
    });
  });

  group('Scrubber with the app filter (filterParameters, CYDA-37)', () {
    test('without a filter only the built-in list is redacted', () {
      final out = Scrubber.scrubMap({
        'customer_code': 'C-42',
        'password': 'x',
      });
      expect(out['customer_code'], 'C-42');
      expect(out['password'], '[FILTERED]');
      expect(KeyFilter.none.isEmpty, isTrue);
      expect(KeyFilter.none.matches('customer_code'), isFalse);
    });

    test('a term ignores case and symbols, like the Ruby and Python SDKs', () {
      final filter = KeyFilter(const ['customer_code']);
      final out = Scrubber.scrubMap({
        'customer_code': 'a',
        'CustomerCode': 'b',
        'customer-code': 'c',
        'X-CUSTOMER-CODE': 'd',
        'customer code ref': 'e',
        'customer': 'kept',
        'code': 'kept',
      }, filter: filter);
      expect(out['customer_code'], '[FILTERED]');
      expect(out['CustomerCode'], '[FILTERED]');
      expect(out['customer-code'], '[FILTERED]');
      expect(out['X-CUSTOMER-CODE'], '[FILTERED]');
      expect(out['customer code ref'], '[FILTERED]');
      expect(out['customer'], 'kept');
      expect(out['code'], 'kept');
    });

    test('the filter reaches nested maps, lists and toJson() objects', () {
      final filter = KeyFilter(const ['customerCode']);
      final out = Scrubber.scrubMap({
        'order': {
          'customer_code': 'C-1',
          'items': [
            {'customer_code': 'C-2', 'sku': 'A'},
          ],
        },
        'described': const _Described({'customer_code': 'C-3'}),
      }, filter: filter);
      expect(jsonEncode(out), isNot(contains('C-')));
      final order = out['order']! as Map<String, Object?>;
      final item = (order['items']! as List).single as Map<String, Object?>;
      expect(item['sku'], 'A');
    });

    test('a RegExp is applied to the key as written', () {
      final filter = KeyFilter([RegExp(r'^internal_')]);
      final out = Scrubber.scrubMap({
        'internal_ref': 'a',
        'INTERNAL_REF': 'b',
        'my_internal_ref': 'c',
      }, filter: filter);
      expect(out['internal_ref'], '[FILTERED]');
      expect(out['INTERNAL_REF'], 'b');
      expect(out['my_internal_ref'], 'c');
    });

    test('the built-in list keeps working next to the filter', () {
      final out = Scrubber.scrubMap(
        {'token': 't', 'customer_code': 'c', 'order_id': 1},
        filter: KeyFilter(const ['customer_code']),
      );
      expect(out['token'], '[FILTERED]');
      expect(out['customer_code'], '[FILTERED]');
      expect(out['order_id'], 1);
    });

    test('empty or symbol-only terms are ignored instead of redacting all', () {
      final filter = KeyFilter(const ['', '  ', '--_']);
      expect(filter.isEmpty, isTrue);
      final out = Scrubber.scrubMap({'order_id': 1}, filter: filter);
      expect(out['order_id'], 1);
    });

    test('a pattern that throws is dropped and never breaks the scrub', () {
      final filter = KeyFilter([_ThrowingPattern(), 'customer_code']);
      expect(filter.matches('customer_code'), isTrue);
      expect(
        () => Scrubber.scrubMap({'order_id': 1}, filter: filter),
        returnsNormally,
      );
    });

    test('a pattern that throws on one key leaves that key alone', () {
      final filter = KeyFilter([_ThrowsOn('boom')]);
      final out = Scrubber.scrubMap({'boom': 1, 'ok': 2}, filter: filter);
      expect(out, {'boom': 1, 'ok': 2});
    });

    test('isSensitiveKey combines the built-in list and the filter', () {
      final filter = KeyFilter(const ['customer_code']);
      expect(Scrubber.isSensitiveKey('password'), isTrue);
      expect(Scrubber.isSensitiveKey('customer_code'), isFalse);
      expect(Scrubber.isSensitiveKey('customer_code', filter: filter), isTrue);
    });

    test('two filters do not share state', () {
      final a = KeyFilter(const ['customer_code']);
      final b = KeyFilter(const ['tenant']);
      expect(a.matches('customer_code'), isTrue);
      expect(a.matches('tenant'), isFalse);
      expect(b.matches('tenant'), isTrue);
      expect(b.matches('customer_code'), isFalse);
    });

    test('sanitizeUri redacts query parameters named by the filter', () {
      final uri = Uri.parse('https://api.x.it/orders?customerCode=C-42&page=2');
      expect(
        Scrubber.sanitizeUri(uri,
            sendPii: true, filter: KeyFilter(const ['customer_code'])),
        'https://api.x.it/orders?customerCode=[FILTERED]&page=2',
      );
      expect(Scrubber.sanitizeUri(uri, sendPii: true),
          'https://api.x.it/orders?customerCode=C-42&page=2');
    });

    test('free text keeps the built-in rule only', () {
      // Like Ruby, the filter covers structured keys, not prose.
      expect(Scrubber.scrubMessage('customer_code=C-42 rejected'),
          'customer_code=C-42 rejected');
    });
  });
}

/// Checks each free text against the form it must take once scrubbed.
void _expectScrubbed(Map<String, String> expected) {
  expected.forEach((text, redacted) {
    expect(Scrubber.scrubMessage(text), redacted, reason: text);
  });
}

class _ThrowingPattern implements Pattern {
  @override
  Iterable<Match> allMatches(String string, [int start = 0]) =>
      throw StateError('broken pattern');

  @override
  Match? matchAsPrefix(String string, [int start = 0]) =>
      throw StateError('broken pattern');
}

class _ThrowsOn implements Pattern {
  _ThrowsOn(this.key);

  final String key;

  @override
  Iterable<Match> allMatches(String string, [int start = 0]) {
    if (string == key) throw StateError('broken on $key');
    return const <Match>[];
  }

  @override
  Match? matchAsPrefix(String string, [int start = 0]) => null;
}

enum _Level { info, warning }

/// Free-form toString() that carries a secret.
class _Opaque {
  _Opaque(this.secret);

  final String secret;

  @override
  String toString() => '_Opaque(password=$secret)';
}

class _Described {
  const _Described(this.json);

  final Object json;

  Object toJson() => json;
}

class _Failing {
  Object toJson() => throw StateError('broken toJson');
}

class _SelfDescribed {
  Map<String, Object?> toJson() => {'self': this};
}

class _Endless {
  Map<String, Object?> toJson() => {'next': _Endless()};
}
