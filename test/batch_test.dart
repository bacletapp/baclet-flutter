import 'dart:convert';

import 'package:baclet/baclet.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

const project = '11111111-1111-1111-1111-111111111111';

void main() {
  (BacletDatabase, List<Json>) bank(http.Response Function(int attempt) answer) {
    final sent = <Json>[];
    final client = BacletClient(
      apiUrl: 'api.baclet.app',
      publishableKey: 'pb_${project}_abcdef1234567890',
      store: MemorySessionStore(),
      httpClient: MockClient((request) async {
        expect(request.url.path, '/v1/projects/$project/database/batch');
        sent.add(jsonDecode(request.body) as Json);
        return answer(sent.length);
      }),
    );
    return (BacletDatabase(client), sent);
  }

  http.Response done({bool repeated = false}) =>
      http.Response(jsonEncode({'keys': ['a', 'b', 'c'], 'repeated': repeated}), 200, headers: {'content-type': 'application/json'});

  test('a batch sends every change in one request', () async {
    final (db, sent) = bank((_) => done());
    final batch = db.batch(requestId: 'send-1');
    final transfer = batch.add(db.table('transfers'), {'amount': 500});
    batch.update(db.table('accounts').row('ada'), {'balance': increment(-500, min: 0)});
    batch.delete(db.table('drafts').row('1'));
    final result = await batch.commit();
    expect(result.keys, ['a', 'b', 'c']);
    expect(sent.single, {
      'requestId': 'send-1',
      'writes': [
        {'op': 'add', 'path': 'transfers', 'key': transfer, 'value': {'amount': 500}},
        {'op': 'update', 'path': 'accounts', 'key': 'ada', 'value': {'balance': {'.sv': {'increment': -500, 'min': 0}}}},
        {'op': 'remove', 'path': 'drafts', 'key': '1'},
      ],
    });
  });

  test('no answer is asked again under the same request ID, and a refusal is not', () async {
    final (db, sent) = bank((attempt) => attempt == 1 ? throw http.ClientException('gone') : done(repeated: true));
    final result = await (db.batch()..update(db.table('a').row('1'), {'n': 1})).commit();
    expect(result.repeated, true);
    expect(jsonEncode(sent[0]), jsonEncode(sent[1]));

    final (poor, asked) = bank((_) => http.Response('{"detail":"not enough"}', 412, headers: {'content-type': 'application/json'}));
    await expectLater(poor.table('a').row('1').update({'n': increment(-1, min: 0)}), throwsA(isA<BacletException>().having((e) => e.status, 'status', 412)));
    expect(asked.length, 1);
    expect(asked.single['requestId'], isNotEmpty);
    expect(() => poor.table('a').row('1').set({'n': increment(1)}), throwsA(isA<BacletException>()));
  });
}
