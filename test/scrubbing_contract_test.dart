import 'dart:convert';
import 'dart:io';

import 'package:closeyourit/src/scrubber.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';

// CYDA-35 — the scrubbing examples shared by the backend and every SDK
// (contracts/scrubbing/v1). Each field name and each text is its own test, so
// a rule that drifts from the backend fails on the example it breaks, by name.

final contractRoot = Directory('contracts/scrubbing');
final contract = Directory('${contractRoot.path}/v1');

dynamic contractJson(String relative) {
  return jsonDecode(File('${contract.path}/$relative').readAsStringSync());
}

List<Map<String, dynamic>> contractCases(String relative) {
  final cases = contractJson(relative) as List<dynamic>;
  return cases.cast<Map<String, dynamic>>();
}

void main() {
  final manifest = contractJson('manifest.json') as Map<String, dynamic>;
  final keys = contractCases(manifest['keys'] as String);
  final messages = contractCases(manifest['messages'] as String);

  group('scrubbing contract v1', () {
    test('matches the locked snapshot and every checksum', () {
      final lock = contractJson('../LOCK.json') as Map<String, dynamic>;
      expect(lock['contract'], 'scrubbing/v1');
      final sumsFile = File('${contract.path}/SHA256SUMS');
      final sums = sumsFile.readAsStringSync();
      expect(sha256.convert(sumsFile.readAsBytesSync()).toString(),
          lock['sha256sums']);

      for (final line in sums.trim().split('\n')) {
        final parts = line.split('  ./');
        final relative = parts[1];
        final digest = sha256
            .convert(File('${contract.path}/$relative').readAsBytesSync())
            .toString();
        expect(digest, parts[0], reason: relative);
      }
    });

    test('every file of the contract is protected by a checksum', () {
      final sums = File('${contract.path}/SHA256SUMS').readAsStringSync();
      final listed = <String>{};
      for (final line in sums.trim().split('\n')) {
        listed.add(line.split('  ./')[1]);
      }
      final present = <String>{};
      for (final entity in contract.listSync(recursive: true)) {
        if (entity is! File || entity.path.endsWith('SHA256SUMS')) continue;
        present.add(entity.path.substring(contract.path.length + 1));
      }
      expect(present, listed);
    });

    test('declares the errors-and-logs rule and our placeholder', () {
      expect(manifest['rule'], 'errors-and-logs');
      expect(manifest['placeholder'], Scrubber.filtered);
    });

    test('lists names to hide and to keep, and texts, with unique ids', () {
      expect(keys.where((item) => item['sensitive'] == true), isNotEmpty);
      expect(keys.where((item) => item['sensitive'] == false), isNotEmpty);
      expect(keys, hasLength(106));
      expect(messages, hasLength(36));
      final ids = [...keys, ...messages].map((item) => item['id']).toList();
      expect(ids.toSet().length, ids.length);
    });
  });

  group('scrubbing contract v1 — field names', () {
    for (final item in keys) {
      final id = item['id'] as String;
      final key = item['key'] as String;
      final sensitive = item['sensitive'] as bool;
      final verdict = sensitive ? 'hidden' : 'kept';
      test('$id: "$key" is $verdict', () {
        expect(Scrubber.isSensitiveKey(key), sensitive);
        final scrubbed = Scrubber.scrubMap(<String, Object?>{key: 'value'});
        final expected = sensitive ? Scrubber.filtered : 'value';
        expect(scrubbed[key], expected);
        expect(Scrubber.scrubMessage('$key=value'), '$key=$expected');
        expect(Scrubber.scrubMessage('$key: value'), '$key: $expected');
        expect(
            Scrubber.scrubMessage('{"$key":"value"}'), '{"$key":"$expected"}');
      });
    }
  });

  group('scrubbing contract v1 — texts', () {
    for (final item in messages) {
      test(item['id'] as String, () {
        final input = item['input'] as String;
        final actual = Scrubber.scrubMessage(input);
        expect(actual, item['expected']);
        expect(Scrubber.scrubMessage(actual), actual);
      });
    }
  });
}
