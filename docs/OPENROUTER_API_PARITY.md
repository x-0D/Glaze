# OPENROUTER API PARITY

Scope of the comparison: the OpenRouter Chat Completions API
(`/api/v1/chat/completions`) as documented by OpenRouter
([openrouter.ai/docs](https://openrouter.ai/docs), source:
[OpenRouterTeam/docs](https://github.com/OpenRouterTeam/docs), checked against
`api_reference/overview.mdx`, `api_reference/parameters.mdx`,
`api_reference/streaming.mdx`, `api_reference/errors-and-debugging.mdx`,
`api_reference/authentication.mdx`, `guides/features/usage-accounting.mdx`,
`guides/best-practices/prompt-caching.mdx`, `guides/routing/provider-selection.mdx`
and the `openapi/openapi.yaml` `ChatRequest` schema) versus the app's
`OpenRouterChatTransport`.

Implementation home: `lib/core/llm/transport/openrouter_chat_transport.dart`.

## Architecture

`OpenRouterChatTransport` **extends `OpenAiChatTransport`** — OpenRouter
speaks the OpenAI Chat Completions wire format, so the subclass inherits the
body builder, SSE parser, tool-call assembly, reasoning-delta handling, the
HTTP 408 retry, and error decoding verbatim, and only layers OR-specific
behaviour on top:

- hardcoded base URL (`https://openrouter.ai/api/v1/chat/completions`) and
  models URL (`https://openrouter.ai/api/v1/models`);
- OR attribution headers (`HTTP-Referer`, `X-Title`);
- sticky-routing `session_id` handling;
- Claude-via-OR prompt-cache markers;
- protocol-aware `reasoning_effort` values.

## Request-side features

| OpenRouter feature | Docs reference | Status in Glaze |
| --- | --- | --- |
| `model`, `messages`, `stream` | `ChatRequest` schema | Native (inherited builder) |
| `temperature`, `top_p`, `frequency_penalty`, `presence_penalty` | `parameters.mdx` | Native, with per-parameter omit switches |
| `top_k` | `parameters.mdx` | Native (`0` means unset) |
| `max_tokens` | `ChatRequest` schema | Native when > 0. `max_completion_tokens` (the documented replacement) can be sent via extra parameters |
| `stop` | `ChatRequest` schema | Native |
| `tools`, `tool_choice` | `tool-calling.mdx` | Native; streamed `delta.tool_calls` fragments assembled by `StreamedToolCalls` |
| `response_format` (`json_schema`) | `structured-outputs.mdx` | Native (`responseJsonSchema`), one-shot + unwrap |
| `reasoning_effort` / `reasoning.effort` | `reasoning-tokens.mdx`, `ChatRequest` schema | Native — documented shorthand sent with protocol-aware values (`resolveReasoningEffort`); other values (e.g. `xhigh`) via extra parameters |
| `session_id` (sticky routing) | `ChatRequest` schema | Native — sent when enabled and the endpoint is openrouter.ai |
| Prompt caching (Anthropic via OR) | `prompt-caching.mdx` | Native — `cache_control` markers on message parts (`cachingSystemPromptForOpenRouter` + depth / stable-prefix modes) when `cacheControlTtl` is on; other models rely on OR's automatic caching |
| `provider` (routing preferences: `sort`, `order`, `only`, `ignore`, `quantizations`, `require_parameters`, …) | `provider-selection.mdx` | Via extra request parameters (JSON object passes through verbatim) |
| `models` (fallback model list) | `model-fallbacks.mdx` | Via extra request parameters |
| `min_p`, `top_a`, `repetition_penalty`, `seed`, `logit_bias`, `logprobs`, `top_logprobs`, `verbosity`, `web_search_options`, `service_tier`, `metadata`, `plugins`, `modalities`, `image_config`, `prediction`, `prompt_cache_key`, `prompt_cache_options`, `parallel_tool_calls`, `user`, `trace`, `debug`, `deferred_tools` | `ChatRequest` schema, `parameters.mdx` | Via extra request parameters — the app's generic mechanism for provider-specific keys; merged last, so they override natively built fields (core keys `model`/`messages`/`stream`/`tools` are reserved and cannot be clobbered) |
| `usage: {include: true}`, `stream_options.include_usage` | `usage-accounting.mdx` | Not sent — the docs mark both **deprecated and without effect** on Chat Completions; usage is always returned now (see response side) |
| `Authorization: Bearer` | `authentication.mdx` | Native |
| `HTTP-Referer`, `X-Title` app attribution | `overview.mdx` §headers | Native — merged into every request by the transport |
| `GET /api/v1/models` | `models.mdx` | Native — hardcoded URL regardless of the configured endpoint |

## Response-side features

| OpenRouter behaviour | Docs reference | Status in Glaze |
| --- | --- | --- |
| OpenAI-compatible SSE chunks | `streaming.mdx` | Inherited parser |
| `: OPENROUTER PROCESSING` keep-alive comments | `streaming.mdx` | Ignored (comment lines never match the `data:` filter) |
| `delta.reasoning` / `delta.reasoning_content` | `reasoning-tokens.mdx` | Inherited — accumulated into the separate reasoning block |
| Trailing usage chunk (empty delta repeating `finish_reason`, `usage` object) | `streaming.mdx` §"The final usage chunk" | Consumed once — the repeated empty delta adds no duplicate text, and `usage` (tokens + cost) is preserved in the aggregated raw response |
| `native_finish_reason` | `streaming.mdx` | Preserved on the choice in the aggregated raw response |
| Mid-stream failure: `{error: …}` SSE frame | `errors-and-debugging.mdx`, `streaming.mdx` | Surfaced as a transport error (message = provider message + `(HTTP <code>)` + short `metadata` hint); the stream no longer "completes" with truncated text |
| Mid-stream failure: error object on `choices[i].error` next to partial content | `errors-and-debugging.mdx` | Same handling |
| Non-streaming 200 body with a top-level `error` | `errors-and-debugging.mdx` ("errors during generation … appear in the body of a 200 response") | Surfaced as a transport error instead of an empty completion |
| `error.metadata` (`remedy_hint`, `reason`, moderation info) | `errors-and-debugging.mdx`, `limits.mdx` | Short metadata hints are appended to the user-facing message |
| `Retry-After` header on 429/503/in-flight-budget 402 | `errors-and-debugging.mdx` | Deliberate gap: not auto-retried (only HTTP 408 auto-retries, once). The error is surfaced to the user, who can retry; automatic retry on 429 would also re-send billed requests on providers where the first attempt was processed |

## Tests

`test/llm/transport/openrouter_chat_transport_test.dart` covers: the subtype
relationship, the forced base URL + attribution headers + sticky `session_id`
on the wire, usage-chunk aggregation, the three error-frame shapes above,
`error: null` tolerance, and the extra-parameters pass-through / override
semantics. The base-parser error handling lives in
`lib/core/llm/transport/openai_chat_transport.dart` (`_providerErrorFrame`)
and is shared by every OpenAI-compatible protocol.
