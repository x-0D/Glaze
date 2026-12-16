import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';

import '../converters/openrouter_messages.dart';
import '../converters/cache_breakpoint_marker.dart';
import 'chat_transport.dart';
import 'chat_transport_request.dart';
import 'llm_protocol.dart';
import 'openai_chat_transport.dart';

/// OpenRouter transport — a subclass of [OpenAiChatTransport].
///
/// OR speaks the OpenAI Chat Completions wire format, so everything the base
/// does is inherited verbatim: body building (sampling parameters, stop,
/// tools, `response_format`), SSE parsing (reasoning deltas, tool-call
/// assembly, the trailing usage chunk), the 408 retry, and error decoding.
/// This class only layers OR-specific behaviour on top, per the OR docs
/// (openrouter.ai/docs/api-reference):
///
/// - URL: always `https://openrouter.ai/api/v1/chat/completions` — any
///   endpoint passed in [ChatTransportRequest] is ignored.
/// - Headers: `HTTP-Referer` and `X-Title` app attribution, merged into every
///   request by the inherited header block.
/// - Sticky routing: `session_id` is sent when the caller enables it
///   (`shouldSendOpenAiSessionId` matches on the openrouter.ai host).
/// - Prompt caching: for Claude-via-OR models applies
///   `cachingSystemPromptForOpenRouter` plus `cachingAtDepthForOpenRouterClaude`
///   or stable-prefix markers when [ChatTransportRequest.cacheControlTtl] is
///   on (top-level `cache_control` stays off — the markers live on the message
///   parts). Other models rely on OR's automatic prompt caching.
/// - Reasoning: `reasoning_effort` (the documented shorthand for
///   `reasoning.effort`) is emitted by the inherited body builder with
///   protocol-aware values from `resolveReasoningEffort`.
/// - Every remaining OR request extension (`provider` routing preferences,
///   `models` fallbacks, `plugins`, `metadata`, `min_p`, `top_a`,
///   `repetition_penalty`, `verbosity`, `web_search_options`, `logit_bias`,
///   `logprobs`, `seed`, `service_tier`, …) flows through the body via
///   [ChatTransportRequest.extraRequestParameters] — the inherited builder
///   merges those last, so they override the native fields.
///
/// Response-side OR extras are handled by the inherited parser too: the
/// terminal usage chunk keeps its `usage` object in the aggregated raw
/// response, `native_finish_reason` survives on the choice, SSE keep-alive
/// comments are skipped, and mid-stream error frames (`{error: …}` events and
/// `choices[i].error` next to partial content) surface as transport errors
/// instead of being read as a normal completion.
class OpenRouterChatTransport extends OpenAiChatTransport {
  static const String baseUrl = 'https://openrouter.ai/api/v1/chat/completions';
  static const String modelsUrl = 'https://openrouter.ai/api/v1/models';
  static const String referer = 'https://github.com/hydall/Glaze';
  static const String title = 'Glaze';

  /// Cache depth used when the user enables `cacheControlTtl`.
  static const int _cacheDepth = 2;

  OpenRouterChatTransport({super.dio})
    : super(protocol: LlmProtocol.openrouter, extraHeaders: extraHeaders);

  /// Pure: maps a neutral request to the OR-shaped request that the inherited
  /// [OpenAiChatTransport.stream] will execute (URL forced, cache_control
  /// applied where applicable). Exposed for unit testing.
  static ChatTransportRequest buildRouterRequest(ChatTransportRequest input) {
    final ttl = _resolveTtl(input.cacheControlTtl);

    var messages = input.messages;
    if (ttl != null && isClaudeModelOnOpenRouter(input.model)) {
      messages = cachingSystemPromptForOpenRouter(messages, ttl: ttl);
      if (input.cacheBreakpointMode == cacheBreakpointModeStablePrefix) {
        final previousMessages = input.previousMessages == null
            ? null
            : cachingSystemPromptForOpenRouter(
                input.previousMessages!,
                ttl: ttl,
              );
        messages = markStablePrefixCacheControl(
          messages,
          previousMessages,
          ttl: ttl,
        );
      } else {
        messages = cachingAtDepthForOpenRouterClaude(
          messages,
          _cacheDepth,
          ttl,
        );
      }
    } else if (ttl == null && isClaudeModelOnOpenRouter(input.model)) {
      debugPrint(
        '[openrouter] Claude model "${input.model}" — cacheControlTtl is off; '
        'cache breakpoints not applied',
      );
    }

    // Endpoint is hardcoded — OR's base URL is the only legal one. We
    // overwrite whatever the caller passed (Phase 1 UI already hides the
    // endpoint field for OR, but this is defence-in-depth).
    return ChatTransportRequest(
      endpoint: baseUrl,
      apiKey: input.apiKey,
      model: input.model,
      messages: messages,
      maxTokens: input.maxTokens,
      temperature: input.temperature,
      topP: input.topP,
      topK: input.topK,
      frequencyPenalty: input.frequencyPenalty,
      presencePenalty: input.presencePenalty,
      stream: input.stream,
      requestReasoning: input.requestReasoning,
      reasoningEffort: input.reasoningEffort,
      omitTemperature: input.omitTemperature,
      omitTopP: input.omitTopP,
      omitTopK: input.omitTopK,
      omitFrequencyPenalty: input.omitFrequencyPenalty,
      omitPresencePenalty: input.omitPresencePenalty,
      omitReasoning: input.omitReasoning,
      omitReasoningEffort: input.omitReasoningEffort,
      showNativeReasoning: input.showNativeReasoning,
      receiveTimeoutMs: input.receiveTimeoutMs,
      sessionId: input.sessionId,
      previousMessages: input.previousMessages,
      sessionIdMode: input.sessionIdMode,
      // OR doesn't take cache_control on the body level the same way the
      // OpenAI builder expects — strip it so the body doesn't grow a stray
      // top-level `cache_control` field. Cache markers are now on the
      // message parts via the helpers above.
      cacheControlTtl: 'off',
      charName: input.charName,
      userName: input.userName,
      stop: input.stop,
      responseJsonSchema: input.responseJsonSchema,
      extraRequestParameters: input.extraRequestParameters,
      captureContext: input.captureContext,
    );
  }

  @override
  Future<void> stream({
    required ChatTransportRequest request,
    CancelToken? cancelToken,
    ChatTransportOnUpdate? onUpdate,
    ChatTransportOnComplete? onComplete,
    ChatTransportOnError? onError,
  }) {
    final routed = buildRouterRequest(request);
    return super.stream(
      request: routed,
      cancelToken: cancelToken,
      onUpdate: onUpdate,
      onComplete: onComplete,
      onError: onError,
    );
  }

  @override
  Future<List<Map<String, dynamic>>> fetchModels({
    required String endpoint,
    required String apiKey,
  }) {
    // OR's models list lives at the hardcoded base regardless of what the
    // caller passes.
    return super.fetchModels(endpoint: modelsUrl, apiKey: apiKey);
  }

  /// Attribution headers OR asks every app to send. Exposed for tests that
  /// want to verify presence.
  static Map<String, String> get extraHeaders => const {
    'HTTP-Referer': referer,
    'X-Title': title,
  };

  static String? _resolveTtl(String cacheControlTtl) {
    switch (cacheControlTtl) {
      case '5min':
        return '5m';
      case '1h':
        return '1h';
      default:
        return null;
    }
  }
}
