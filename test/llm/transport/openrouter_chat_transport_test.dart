import 'dart:convert';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:glaze_flutter/core/llm/transport/chat_transport_request.dart';
import 'package:glaze_flutter/core/llm/transport/openai_chat_transport.dart';
import 'package:glaze_flutter/core/llm/transport/openrouter_chat_transport.dart';
import 'package:glaze_flutter/core/models/extra_request_parameter.dart';

import '_sse_adapter.dart';

ChatTransportRequest _req({
  String model = 'openai/gpt-4o',
  List<Map<String, dynamic>>? messages,
  String cacheControlTtl = 'off',
  String cacheBreakpointMode = 'depth',
  String sessionIdMode = 'openrouter',
  List<Map<String, dynamic>>? previousMessages,
  String endpoint = 'https://intentionally-ignored.example',
  int? receiveTimeoutMs,
  bool stream = true,
  List<ExtraRequestParameter> extraRequestParameters = const [],
}) {
  return ChatTransportRequest(
    endpoint: endpoint,
    apiKey: 'sk-or-test',
    model: model,
    messages:
        messages ??
        [
          {'role': 'system', 'content': 'sys'},
          {'role': 'user', 'content': 'hi'},
        ],
    maxTokens: 4000,
    temperature: 0.7,
    topP: 0.9,
    stream: stream,
    sessionId: 'sess-1',
    cacheControlTtl: cacheControlTtl,
    cacheBreakpointMode: cacheBreakpointMode,
    sessionIdMode: sessionIdMode,
    previousMessages: previousMessages,
    receiveTimeoutMs: receiveTimeoutMs,
    extraRequestParameters: extraRequestParameters,
  );
}

void main() {
  group('buildRouterRequest', () {
    test('endpoint is always overridden with OR base URL', () {
      final r = OpenRouterChatTransport.buildRouterRequest(_req());
      expect(r.endpoint, OpenRouterChatTransport.baseUrl);
    });

    test('preserves api key, model, messages, sampling params', () {
      final r = OpenRouterChatTransport.buildRouterRequest(
        _req(model: 'anthropic/claude-3-5-sonnet'),
      );
      expect(r.apiKey, 'sk-or-test');
      expect(r.model, 'anthropic/claude-3-5-sonnet');
      expect(r.temperature, 0.7);
      expect(r.topP, 0.9);
      expect(r.maxTokens, 4000);
    });

    test(
      'strips cacheControlTtl to off (markers applied to message parts)',
      () {
        final r = OpenRouterChatTransport.buildRouterRequest(
          _req(model: 'anthropic/claude-3-5-sonnet', cacheControlTtl: '5min'),
        );
        expect(r.cacheControlTtl, 'off');
      },
    );

    test('keeps session_id for OpenRouter sticky routing', () {
      final r = OpenRouterChatTransport.buildRouterRequest(
        _req(model: 'anthropic/claude-3-5-sonnet', cacheControlTtl: '5min'),
      );
      final body = OpenAiChatTransport.buildBody(r);

      expect(body['session_id'], 'sess-1');
    });

    test('preserves per-request receive timeout', () {
      final r = OpenRouterChatTransport.buildRouterRequest(
        _req(receiveTimeoutMs: 0),
      );

      expect(r.receiveTimeoutMs, 0);
    });

    test('preserves extra request parameters', () {
      final r = OpenRouterChatTransport.buildRouterRequest(
        _req(
          extraRequestParameters: const [
            ExtraRequestParameter(key: 'reasoning_effort', value: 'xhigh'),
          ],
        ),
      );

      expect(r.extraRequestParameters.single.key, 'reasoning_effort');
      expect(OpenAiChatTransport.buildBody(r)['reasoning_effort'], 'xhigh');
    });
  });

  group('cache_control on Claude-via-OR', () {
    test('5min on Claude adds ephemeral marker on system + deep message', () {
      final r = OpenRouterChatTransport.buildRouterRequest(
        _req(
          model: 'anthropic/claude-3-5-sonnet',
          cacheControlTtl: '5min',
          messages: [
            {'role': 'system', 'content': 'sys'},
            {'role': 'user', 'content': 'u1'},
            {'role': 'assistant', 'content': 'a1'},
            {'role': 'user', 'content': 'u2'},
            {'role': 'assistant', 'content': ''}, // prefill, skipped
          ],
        ),
      );
      // System message: content wrapped into a list with cache_control.
      final sys = r.messages.firstWhere((m) => m['role'] == 'system');
      expect(sys['content'], isA<List<dynamic>>());
      final parts = sys['content'] as List;
      expect(parts.last['cache_control']?['type'], 'ephemeral');

      // Deep user message also gets a cache_control marker.
      final users = r.messages.where((m) => m['role'] == 'user').toList();
      final marker = users
          .expand<dynamic>((u) {
            final c = u['content'];
            if (c is List) return c;
            return const [];
          })
          .any((p) => p is Map && p.containsKey('cache_control'));
      expect(marker, isTrue);
    });

    test('off on Claude leaves messages untouched', () {
      final r = OpenRouterChatTransport.buildRouterRequest(
        _req(model: 'anthropic/claude-3-5-sonnet', cacheControlTtl: 'off'),
      );
      final sys = r.messages.firstWhere((m) => m['role'] == 'system');
      // String content preserved — no wrapping.
      expect(sys['content'], isA<String>());
    });

    test('5min on non-Claude → no markers', () {
      final r = OpenRouterChatTransport.buildRouterRequest(
        _req(model: 'openai/gpt-4o', cacheControlTtl: '5min'),
      );
      final sys = r.messages.firstWhere((m) => m['role'] == 'system');
      // Non-Claude untouched.
      expect(sys['content'], isA<String>());
    });

    test('stable_prefix marks last matching content part', () {
      final r = OpenRouterChatTransport.buildRouterRequest(
        _req(
          model: 'anthropic/claude-3-5-sonnet',
          cacheControlTtl: '5min',
          cacheBreakpointMode: 'stable_prefix',
          previousMessages: [
            {'role': 'system', 'content': 'sys'},
            {'role': 'user', 'content': 'u1'},
            {'role': 'assistant', 'content': 'a1'},
            {'role': 'user', 'content': 'u2'},
            {'role': 'assistant', 'content': 'volatile-old'},
          ],
          messages: [
            {'role': 'system', 'content': 'sys'},
            {'role': 'user', 'content': 'u1'},
            {'role': 'assistant', 'content': 'a1'},
            {'role': 'user', 'content': 'u2'},
            {'role': 'assistant', 'content': 'volatile-new'},
            {'role': 'user', 'content': 'u3'},
          ],
        ),
      );

      final marked = r.messages
          .expand<dynamic>((m) {
            final c = m['content'];
            return c is List ? c : const [];
          })
          .where((p) => p is Map && p.containsKey('cache_control'));

      expect(marked, hasLength(2));
      expect(marked.last['text'], 'u2');
    });
  });

  group('extraHeaders metadata', () {
    test('exposes HTTP-Referer + X-Title', () {
      final h = OpenRouterChatTransport.extraHeaders;
      expect(h, containsPair('HTTP-Referer', OpenRouterChatTransport.referer));
      expect(h, containsPair('X-Title', OpenRouterChatTransport.title));
    });
  });

  group('inheritance from OpenAiChatTransport', () {
    test('is a subtype of the OpenAI-compatible transport', () {
      final transport = OpenRouterChatTransport();
      expect(transport, isA<OpenAiChatTransport>());
    });

    test(
      'stream forces the OR base URL and sends attribution headers',
      () async {
        final adapter = _RecordingSseAdapter(
          'data: {"choices":[{"index":0,"delta":{"content":"hey"}}]}\n'
          '\n'
          'data: [DONE]\n\n',
        );
        final transport = OpenRouterChatTransport(
          dio: Dio()..httpClientAdapter = adapter,
        );

        Object? error;
        String? text;
        await transport.stream(
          request: _req(endpoint: 'https://ignored.example'),
          onUpdate: (String delta, String? reasoning) {},
          onComplete: (String value, String? reasoning, {String? rawResponseJson}) {
            text = value;
          },
          onError: (Object e) => error = e,
        );

        expect(error, isNull);
        expect(text, 'hey');
        expect(adapter.options!.uri.toString(), OpenRouterChatTransport.baseUrl);

        final headers = adapter.options!.headers;
        expect(headers['HTTP-Referer'], OpenRouterChatTransport.referer);
        expect(headers['X-Title'], OpenRouterChatTransport.title);
        expect(headers['Authorization'], 'Bearer sk-or-test');

        final body = jsonDecode(utf8.decode(adapter.bodyBytes!))
            as Map<String, dynamic>;
        expect(body['model'], 'openai/gpt-4o');
        expect(body['stream'], isTrue);
        // Sticky routing rides on the routed OR endpoint.
        expect(body['session_id'], 'sess-1');
      },
    );
  });

  group('OR response-side features (inherited parser)', () {
    test(
      'terminal usage chunk is consumed once and keeps usage in the raw body',
      () async {
        final adapter = _RecordingSseAdapter(
          'data: {"id":"gen-1","choices":[{"index":0,"delta":{"content":"Hel'
          'lo"},"finish_reason":null}]}\n'
          '\n'
          'data: {"id":"gen-1","choices":[{"index":0,"delta":{"content":""},'
          '"finish_reason":"stop","native_finish_reason":"stop"}],"usage":{"p'
          'rompt_tokens":10,"completion_tokens":5,"total_tokens":15,"cost":0.'
          '0012}}\n'
          '\n'
          'data: [DONE]\n\n',
        );
        final transport = OpenRouterChatTransport(
          dio: Dio()..httpClientAdapter = adapter,
        );

        String? text;
        String? raw;
        Object? error;
        await transport.stream(
          request: _req(),
          onUpdate: (String delta, String? reasoning) {},
          onComplete: (String value, String? reasoning, {String? rawResponseJson}) {
            text = value;
            raw = rawResponseJson;
          },
          onError: (Object e) => error = e,
        );

        expect(error, isNull);
        // The usage chunk repeats an empty delta — no duplicated text.
        expect(text, 'Hello');
        final parsed = jsonDecode(raw!) as Map<String, dynamic>;
        expect(parsed['usage']['total_tokens'], 15);
        expect(parsed['usage']['cost'], closeTo(0.0012, 1e-9));
        expect(parsed['choices'][0]['finish_reason'], 'stop');
        expect(parsed['choices'][0]['native_finish_reason'], 'stop');
        expect(parsed['choices'][0]['message']['content'], 'Hello');
      },
    );

    test('top-level in-stream error frame surfaces as onError', () async {
      final adapter = _RecordingSseAdapter(
        'data: {"choices":[{"index":0,"delta":{"content":"partial"}}]}\n'
        '\n'
        'data: {"error":{"code":429,"message":"Rate-limited: too many reques'
        'ts","metadata":{"remedy_hint":"Wait 3 seconds"}}}\n'
        '\n',
      );
      final transport = OpenRouterChatTransport(
        dio: Dio()..httpClientAdapter = adapter,
      );

      Object? error;
      var completed = false;
      await transport.stream(
        request: _req(),
        onUpdate: (String delta, String? reasoning) {},
        onComplete: (String value, String? reasoning, {String? rawResponseJson}) => completed = true,
        onError: (Object e) => error = e,
      );

      expect(completed, isFalse);
      expect(error, isA<DioException>());
      final message = (error as DioException).message!;
      expect(message, contains('Rate-limited'));
      expect(message, contains('(HTTP 429)'));
      expect(message, contains('Wait 3 seconds'));
    });

    test('error object on a choice next to partial content surfaces', () async {
      final adapter = _RecordingSseAdapter(
        'data: {"choices":[{"index":0,"delta":{"content":"partial"},"error":'
        '{"code":502,"message":"Upstream provider error"}}]}\n'
        '\n',
      );
      final transport = OpenRouterChatTransport(
        dio: Dio()..httpClientAdapter = adapter,
      );

      Object? error;
      var completed = false;
      await transport.stream(
        request: _req(),
        onUpdate: (String delta, String? reasoning) {},
        onComplete: (String value, String? reasoning, {String? rawResponseJson}) => completed = true,
        onError: (Object e) => error = e,
      );

      expect(completed, isFalse);
      expect(error, isA<DioException>());
      expect((error as DioException).message, contains('Upstream provider'));
    });

    test('null error field in a chunk is not treated as a failure', () async {
      final adapter = _RecordingSseAdapter(
        'data: {"error":null,"choices":[{"index":0,"delta":{"content":"ok"}}]'
        '}\n'
        '\n'
        'data: [DONE]\n\n',
      );
      final transport = OpenRouterChatTransport(
        dio: Dio()..httpClientAdapter = adapter,
      );

      Object? error;
      String? text;
      await transport.stream(
        request: _req(),
        onUpdate: (String delta, String? reasoning) {},
        onComplete: (String value, String? reasoning, {String? rawResponseJson}) => text = value,
        onError: (Object e) => error = e,
      );

      expect(error, isNull);
      expect(text, 'ok');
    });

    test('non-streaming 200 body with a top-level error surfaces', () async {
      final adapter = _RecordingSseAdapter(
        '{"error":{"code":402,"message":"Insufficient credits"}}',
      );
      final transport = OpenRouterChatTransport(
        dio: Dio()..httpClientAdapter = adapter,
      );

      Object? error;
      var completed = false;
      await transport.stream(
        request: _req(stream: false),
        onUpdate: (String delta, String? reasoning) {},
        onComplete: (String value, String? reasoning, {String? rawResponseJson}) => completed = true,
        onError: (Object e) => error = e,
      );

      expect(completed, isFalse);
      expect(error, isA<DioException>());
      final message = (error as DioException).message!;
      expect(message, contains('Insufficient credits'));
      expect(message, contains('(HTTP 402)'));
    });
  });

  group('OR request extensions via extra request parameters', () {
    test('provider routing, model fallbacks and OR-only sampling params', () {
      final r = OpenRouterChatTransport.buildRouterRequest(
        _req(
          extraRequestParameters: const [
            ExtraRequestParameter(
              key: 'provider',
              value: '{"sort":{"by":"price"},"allow_fallbacks":false}',
            ),
            ExtraRequestParameter(key: 'models', value: '["openai/gpt-4o"]'),
            ExtraRequestParameter(key: 'min_p', value: '0.05'),
            ExtraRequestParameter(key: 'repetition_penalty', value: '1.1'),
          ],
        ),
      );
      final body = OpenAiChatTransport.buildBody(r);

      expect(body['provider'], {
        'sort': {'by': 'price'},
        'allow_fallbacks': false,
      });
      expect(body['models'], ['openai/gpt-4o']);
      expect(body['min_p'], 0.05);
      expect(body['repetition_penalty'], 1.1);
    });

    test('extra parameters override natively built fields', () {
      final r = OpenRouterChatTransport.buildRouterRequest(
        _req(
          extraRequestParameters: const [
            ExtraRequestParameter(key: 'top_p', value: '0.5'),
          ],
        ),
      );
      final body = OpenAiChatTransport.buildBody(r);
      expect(body['top_p'], 0.5);
    });
  });
}

/// [SseAdapter] that also records the request options and body bytes, so the
/// wire shape (URL, headers, JSON body) can be asserted.
class _RecordingSseAdapter extends SseAdapter {
  _RecordingSseAdapter(super.body);

  RequestOptions? options;
  List<int>? bodyBytes;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    this.options = options;
    final buffer = BytesBuilder();
    await for (final chunk in requestStream ?? const Stream<Uint8List>.empty()) {
      buffer.add(chunk);
    }
    bodyBytes = buffer.takeBytes();
    return super.fetch(options, requestStream, cancelFuture);
  }
}
