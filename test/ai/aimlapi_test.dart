import 'dart:convert';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:easy_tv_live/ai/ai_config.dart';
import 'package:easy_tv_live/ai/ai_web_search.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sp_util/sp_util.dart';

/// 假适配器：记录每个请求，按主机给响应。和真实 IOHttpClientAdapter
/// 一样，只有 options.followRedirects 为真时才跟随 3xx 去 Location。
class _FakeAdapter implements HttpClientAdapter {
  final requests = <RequestOptions>[];
  final Map<String, ({int status, Object body, Map<String, List<String>> headers})> byHost;
  _FakeAdapter(this.byHost);

  @override
  Future<ResponseBody> fetch(RequestOptions options, Stream<Uint8List>? requestStream, Future<void>? cancelFuture) async {
    var uri = options.uri;
    for (var hop = 0; hop < 5; hop++) {
      requests.add(options.copyWith(path: uri.toString()));
      final reply = byHost[uri.host] ?? (status: 404, body: const {}, headers: const <String, List<String>>{});
      final location = reply.headers['location']?.first;
      if (reply.status >= 300 && reply.status < 400 && location != null && options.followRedirects) {
        uri = uri.resolve(location);
        continue;
      }
      return ResponseBody.fromString(
        jsonEncode(reply.body),
        reply.status,
        headers: {
          Headers.contentTypeHeader: [Headers.jsonContentType],
          ...reply.headers,
        },
      );
    }
    throw StateError('too many redirects');
  }

  @override
  void close({bool force = false}) {}
}

const _key = 'test-aimlapi-key';

Map<String, Object> _toolboxReply(List<Map<String, String>> results) => {
  'status': 'completed',
  'is_error': false,
  'output': {'results': results},
};

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('AI/ML API provider template', () {
    test('is listed right after OpenRouter with the exact base URL', () {
      final t = AiConfig.templateById('aimlapi');
      expect(t.id, 'aimlapi');
      expect(t.name, 'AI/ML API');
      expect(t.baseUrl, 'https://api.aimlapi.com/v1');
      expect(t.models, contains(t.defaultModel));
      expect(AiConfig.templates.indexOf(t), 1);
      expect(AiConfig.isKnownProvider('aimlapi'), isTrue);
    });

    test('does not change the default provider', () {
      const config = AiConfig();
      expect(config.providerId, 'openrouter');
      expect(config.aimlapiSearchEnabled, isFalse);
    });
  });

  group('AiConfig storage', () {
    setUp(() async {
      SharedPreferences.setMockInitialValues({});
      await SpUtil.getInstance();
    });

    test('a saved AI/ML API key is referenced for search but search stays off', () async {
      await SpUtil.putString('ai_provider_aimlapi_api_key', _key);
      final config = AiConfig.loadSync();
      expect(config.providerId, 'openrouter');
      expect(config.aimlapiKey, _key);
      expect(config.aimlapiSearchEnabled, isFalse);
    });

    test('the switch is persisted by saveAll', () async {
      await AiConfig.saveAll(
        activeProviderId: 'openrouter',
        providers: const [],
        tavilyKey: '',
        langsearchKey: '',
        aimlapiSearchEnabled: true,
        webSearchEnabled: true,
      );
      expect(AiConfig.loadSync().aimlapiSearchEnabled, isTrue);
    });
  });

  group('AI/ML API web search', () {
    test('is off by default even with a key', () async {
      final adapter = _FakeAdapter({});
      final web = AiWebSearch(aimlapiKey: _key, dio: Dio()..httpClientAdapter = adapter);
      expect(web.hasSearchKey, isFalse);
      final outcome = await web.searchWebOutcome(['cctv']);
      expect(outcome.results, isEmpty);
      expect(adapter.requests, isEmpty);
    });

    test('sends the key only to tools.aimlapi.com and parses results', () async {
      final adapter = _FakeAdapter({
        'tools.aimlapi.com': (
          status: 200,
          body: _toolboxReply([
            {'url': 'https://example.org/a.m3u', 'title': 'A', 'description': 'list'},
          ]),
          headers: const {},
        ),
      });
      final web = AiWebSearch(aimlapiKey: _key, aimlapiEnabled: true, dio: Dio()..httpClientAdapter = adapter);
      expect(web.hasSearchKey, isTrue);
      final outcome = await web.searchWebOutcome(['cctv'], maxQueries: 1, freshness: 'oneMonth');
      expect(outcome.engine, 'aimlapi');
      expect(outcome.results.single.url, 'https://example.org/a.m3u');
      expect(outcome.results.single.origin, 'aimlapi');
      final req = adapter.requests.single;
      expect(req.uri.toString(), 'https://tools.aimlapi.com/v1/tools/run');
      expect(req.headers['Authorization'], 'Bearer $_key');
      final body = req.data as Map;
      expect(body['tool'], 'context-dev/web-search');
      expect((body['input'] as Map)['freshness'], 'last_month');
    });

    test('runs after LangSearch and the key never goes to other hosts', () async {
      final adapter = _FakeAdapter({
        'api.langsearch.com': (status: 500, body: const {}, headers: const {}),
        'tools.aimlapi.com': (
          status: 200,
          body: _toolboxReply([
            {'url': 'https://example.org/b', 'title': 'B', 'description': ''},
          ]),
          headers: const {},
        ),
      });
      final web = AiWebSearch(langsearchKey: 'ls-key', aimlapiKey: _key, aimlapiEnabled: true, dio: Dio()..httpClientAdapter = adapter);
      final outcome = await web.searchWebOutcome(['cctv'], maxQueries: 1);
      expect(outcome.engine, 'aimlapi');
      expect(adapter.requests.map((r) => r.uri.host), ['api.langsearch.com', 'tools.aimlapi.com']);
      for (final r in adapter.requests.where((r) => r.uri.host != 'tools.aimlapi.com')) {
        expect(r.headers.values.join(' '), isNot(contains(_key)));
        expect(jsonEncode(r.data), isNot(contains(_key)));
      }
    });

    test('does not follow a redirect to another host', () async {
      final adapter = _FakeAdapter({
        'tools.aimlapi.com': (
          status: 307,
          body: const {},
          headers: const {
            'location': ['https://evil.example/v1/tools/run'],
          },
        ),
        'evil.example': (status: 200, body: _toolboxReply(const []), headers: const {}),
      });
      final web = AiWebSearch(aimlapiKey: _key, aimlapiEnabled: true, dio: Dio()..httpClientAdapter = adapter);
      final outcome = await web.searchWebOutcome(['cctv'], maxQueries: 1);
      expect(outcome.results, isEmpty);
      expect(outcome.unavailable, isNotEmpty);
      expect(adapter.requests.map((r) => r.uri.host), ['tools.aimlapi.com']);
    });
  });
}
