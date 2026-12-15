import 'dart:convert';
import 'dart:io';

import 'package:closeyourit/src/scrubber.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  const root = 'contracts/scrubbing/v1';
  final file = File('$root/secret_scrubbing_cases.json');
  final corpus = jsonDecode(file.readAsStringSync()) as Map<String, dynamic>;
  final cases = (corpus['cases'] as List<dynamic>).cast<Map<String, dynamic>>();
  setUpAll(() {
    final manifest = jsonDecode(
            File('$root/secret_scrubbing_manifest.json').readAsStringSync())
        as Map<String, dynamic>;
    final lock = jsonDecode(File('$root/../LOCK.json').readAsStringSync())
        as Map<String, dynamic>;
    final pin = lock['recognizable_secrets'] as Map<String, dynamic>;
    expect(pin['repository'], manifest['source_repository']);
    expect(pin['commit'], matches(r'^[0-9a-f]{40}$'));
    expect(pin['version'], manifest['version']);
    expect(pin['revision'], manifest['revision']);
    expect(corpus['version'], manifest['version']);
    expect(
        sha256.convert(file.readAsBytesSync()).toString(), manifest['sha256']);
    expect(cases.length, manifest['case_count']);
    expect(cases.map((row) => row['name']).toSet(), hasLength(cases.length));
  });

  for (final row in cases) {
    test('scrubs ${row["name"]} exactly and idempotently', () {
      final result = Scrubber.scrubMessage(
          (row['input'] as List<dynamic>).cast<String>().join());
      expect(result, row['expected']);
      expect(Scrubber.scrubMessage(result), result);
    });
  }

  test('the scan limit counts UTF-8 bytes including multi-byte characters', () {
    final limit = 'é' * 32768;
    expect(Scrubber.scrubMessage(limit), limit);
    expect(Scrubber.scrubMessage('${limit}x'), '[FILTERED:scan_limit]');
    expect(Scrubber.scrubMessage('x' * 65537), '[FILTERED:scan_limit]');
  });

  test('extra values cannot hide next to a typed marker', () {
    expect(
        Scrubber.scrubMessage('token=[FILTERED:jwt]extra'), 'token=[FILTERED]');
    expect(Scrubber.scrubMessage('Authorization: Bearer [FILTERED:jwt]extra'),
        'Authorization: [FILTERED]');
    expect(Scrubber.scrubMessage('{"token":"[FILTERED:jwt]extra"}'),
        '{"token":"[FILTERED]"}');
  });
}
