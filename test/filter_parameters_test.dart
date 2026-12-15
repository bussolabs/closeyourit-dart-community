import 'dart:convert';
import 'dart:io';

import 'package:closeyourit/closeyourit.dart';
import 'package:closeyourit/src/background_worker.dart';
import 'package:closeyourit/src/file_offline_store.dart';
import 'package:closeyourit/src/scrubber.dart';
import 'package:closeyourit/src/stats.dart';
import 'package:closeyourit/src/transport.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

/// Extra sensitive keys declared by the app (CYDA-37): every structured
/// payload the client builds — error scope, breadcrumbs, logs and the copy
/// persisted offline — redacts them like the built-in ones.
CloseYourItOptions _options({List<Pattern> filterParameters = const []}) {
  return CloseYourItOptions(
    endpointUrl: 'https://www.closeyour.it',
    token: 'cyi_t',
    projectId: 'p1',
    logsMinLevel: LogLevel.debug,
    filterParameters: filterParameters,
  );
}

const _customerCode = <Pattern>['customer_code'];

class _Harness {
  _Harness(CloseYourItOptions options, {FileOfflineStore? store}) {
    final stats = Stats();
    final transport = Transport(
      token: options.token,
      stats: stats,
      client: MockClient((req) async {
        bodies.add(jsonDecode(req.body));
        if (offline) throw Exception('offline');
        return http.Response('{"data":{}}', 202);
      }),
    );
    client = CloseYourItClient(
      options,
      transport: transport,
      stats: stats,
      worker: BackgroundWorker(stats: stats),
      store: store,
    );
  }

  final List<dynamic> bodies = [];
  bool offline = false;
  late final CloseYourItClient client;

  /// Everything sent, as one JSON text.
  String get wire => jsonEncode(bodies);

  void setExtra(String key, Object? value) {
    client.configureScope((scope) => scope.setExtra(key, value));
  }

  void captureError() {
    client.captureException(const FormatException('boom'));
  }
}

void main() {
  group('CloseYourItOptions.filterParameters', () {
    test('is empty by default', () {
      final options = _options();
      expect(options.filterParameters, isEmpty);
      expect(options.keyFilter.isEmpty, isTrue);
    });

    test('keeps the configured terms and patterns', () {
      final pattern = RegExp(r'^internal_');
      final entries = <Pattern>['customer_code', pattern];
      final options = _options(filterParameters: entries);
      expect(options.filterParameters, entries);
      expect(options.keyFilter.matches('CustomerCode'), isTrue);
      expect(options.keyFilter.matches('internal_ref'), isTrue);
      expect(options.keyFilter.matches('order_id'), isFalse);
    });
  });

  group('client payloads with filterParameters', () {
    test('error, log and breadcrumb redact the app keys', () async {
      final h = _Harness(_options(filterParameters: _customerCode));
      h.setExtra('customerCode', 'C-EXTRA');
      h.client.addBreadcrumb(
        message: 'checkout',
        data: {'customer-code': 'C-CRUMB', 'step': 2},
      );
      h.client.log(
        LogLevel.info,
        'paid',
        attributes: {'Customer_Code': 'C-LOG', 'amount': 10},
      );
      h.captureError();
      await h.client.flush();

      expect(h.wire, isNot(contains('C-EXTRA')));
      expect(h.wire, isNot(contains('C-CRUMB')));
      expect(h.wire, isNot(contains('C-LOG')));

      final event = h.bodies.whereType<Map<String, dynamic>>().single;
      final extra = event['extra'] as Map;
      expect(extra['customerCode'], '[FILTERED]');
      final crumbs = (event['breadcrumbs'] as Map)['values'] as List;
      final crumbData = (crumbs.single as Map)['data'] as Map;
      expect(crumbData['customer-code'], '[FILTERED]');
      expect(crumbData['step'], 2);

      final batch = h.bodies.whereType<List<dynamic>>().single;
      final attributes = (batch.single as Map)['attributes'] as Map;
      expect(attributes['Customer_Code'], '[FILTERED]');
      expect(attributes['amount'], 10);
    });

    test('without filterParameters the fields are sent as today', () async {
      final h = _Harness(_options());
      h.setExtra('customerCode', 'C-EXTRA');
      h.client.log(
        LogLevel.info,
        'paid',
        attributes: {'customer_code': 'C-LOG'},
      );
      h.captureError();
      await h.client.flush();

      expect(h.wire, contains('C-EXTRA'));
      expect(h.wire, contains('C-LOG'));
    });

    test('two clients in the same process keep their own list', () async {
      final filtered = _Harness(_options(filterParameters: _customerCode));
      final plain = _Harness(_options());
      for (final h in [filtered, plain]) {
        h.setExtra('customer_code', 'C-1');
        h.captureError();
        await h.client.flush();
      }
      expect(filtered.wire, isNot(contains('C-1')));
      expect(plain.wire, contains('C-1'));
    });
  });

  group('offline copy with filterParameters', () {
    late Directory dir;

    setUp(() => dir = Directory.systemTemp.createTempSync('cyi_filter_'));
    tearDown(() {
      if (dir.existsSync()) dir.deleteSync(recursive: true);
    });

    String filesOnDisk() {
      final files = dir.listSync().whereType<File>();
      return files.map((file) => file.readAsStringSync()).join('\n');
    }

    test('an error saved while offline keeps no value on disk', () async {
      final h = _Harness(
        _options(filterParameters: _customerCode),
        store: FileOfflineStore(dir),
      );
      h.offline = true;
      h.setExtra('customer_code', 'C-DISK');
      h.captureError();
      await h.client.flush();

      final disk = filesOnDisk();
      expect(disk, contains('[FILTERED]'));
      expect(disk, isNot(contains('C-DISK')));
    });

    test('the store redacts the filter keys of any payload', () {
      final uri = Uri.parse('https://www.closeyour.it/api/v1/projects/p');
      final filter = KeyFilter(_customerCode);
      final store = FileOfflineStore(dir, filter: filter);
      store.add('e1', uri: uri, payload: {
        'extra': {'CUSTOMER-CODE': 'C-STORE', 'order_id': 7},
      });

      expect(filesOnDisk(), isNot(contains('C-STORE')));
      final payload = store.readAll().single.payload;
      final extra = payload['extra'] as Map;
      expect(extra['CUSTOMER-CODE'], '[FILTERED]');
      expect(extra['order_id'], 7);
    });
  });
}
