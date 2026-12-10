#!/usr/bin/env perl
# ABSTRACT: Langertha::Error reads each wire family's error shape (code, type, request id) and classifies kind / is_retryable from data rules (karr k389)
use strict;
use warnings;
use FindBin (); use lib "$FindBin::Bin/lib"; use Test::ConfigIsolation;  # k464: not your engine configuration
use Test2::Bundle::More;
use HTTP::Response;
use JSON::MaybeXS;

use Langertha::Engine::Anthropic;
use Langertha::Engine::Gemini;
use Langertha::Engine::Groq;
use Langertha::Engine::LlamaCpp;
use Langertha::Engine::Mistral;
use Langertha::Engine::Ollama;
use Langertha::Engine::OpenAI;
use Langertha::Engine::OpenRouter;
use Langertha::Engine::vLLM;

# Why: langertha-holmgang (and any caller that backs off or gives up) has to
# tell a context overflow, a model without vision, a used-up quota and a
# passing overload apart. The machine-readable code sits in a different field
# per wire family, and a 429 is not always worth a retry (a quota or credit
# 429 keeps failing). k389 reads every family into one Langertha::Error and
# derives kind and is_retryable separately; "unknown" / 0 when unsure.
#
# The bodies below are DOCUMENTATION-SHAPED, not live captures: their shapes
# come from the llm-advisor's provider research on karr k389 (2026-12-09,
# documentation-derived, nothing live-verified) and the API references it
# cites. Message wordings are illustrative where the docs give none.

sub http {
  my ( $status, $body, @headers ) = @_;
  return HTTP::Response->new( $status, HTTP::Status::status_message($status) // 'Error',
    [ 'Content-Type' => 'application/json', @headers ], ref $body ? encode_json($body) : $body );
}

sub error_of {
  my ( $engine, $response ) = @_;
  local $@;
  return eval { $engine->parse_response($response); 1 } ? undef : $@;
}

sub check {
  my ( $name, $err, %want ) = @_;
  subtest $name => sub {
    is( ref $err, 'Langertha::Error', 'a Langertha::Error' );
    for my $field ( sort keys %want ) {
      if ( ref $want{$field} eq 'HASH' ) {
        is_deeply( $err->$field, $want{$field}, $field );
      }
      else {
        is( $err->$field, $want{$field}, $field );
      }
    }
  };
}

my $openai    = Langertha::Engine::OpenAI->new( api_key => 'k', model => 'gpt-x' );
my $anthropic = Langertha::Engine::Anthropic->new( api_key => 'k', model => 'claude-x' );
my $gemini    = Langertha::Engine::Gemini->new( api_key => 'k', model => 'gemini-x' );
my $mistral   = Langertha::Engine::Mistral->new( api_key => 'k', model => 'mistral-x' );
my $groq      = Langertha::Engine::Groq->new( api_key => 'k', model => 'groq-x' );
my $openrouter = Langertha::Engine::OpenRouter->new( api_key => 'k', model => 'a/b' );
my $llamacpp  = Langertha::Engine::LlamaCpp->new( url => 'http://x/v1' );
my $vllm      = Langertha::Engine::vLLM->new( url => 'http://x/v1', model => 'Qwen3-8B' );
my $ollama    = Langertha::Engine::Ollama->new( url => 'http://x', model => 'llama9' );

# --- OpenAI: error.code / type / param ------------------------------------

check( 'OpenAI context_length_exceeded',
  error_of( $openai, http( 400, { error => {
    message => "This model's maximum context length is 128000 tokens. However, your messages resulted in 130000 tokens.",
    type => 'invalid_request_error', param => 'messages', code => 'context_length_exceeded' } },
    'x-request-id' => 'req_oai_1' ) ),
  status => 400, code => 'context_length_exceeded', type => 'invalid_request_error', param => 'messages',
  request_id => 'req_oai_1', engine_class => 'Langertha::Engine::OpenAI', engine_model => 'gpt-x',
  kind => 'context_exceeded', is_retryable => 0 );

check( 'OpenAI insufficient_quota is a 429 that is not retryable',
  error_of( $openai, http( 429, { error => {
    message => 'You exceeded your current quota, please check your plan and billing details.',
    type => 'insufficient_quota', param => undef, code => 'insufficient_quota' } } ) ),
  status => 429, code => 'insufficient_quota', kind => 'quota', is_retryable => 0 );

check( 'OpenAI rate_limit_exceeded 429 is retryable, with the wait it asked for',
  error_of( $openai, http( 429, { error => {
    message => 'Rate limit reached for requests', type => 'requests', code => 'rate_limit_exceeded' } },
    'Retry-After' => '3', 'X-Request-ID' => 'req_oai_2' ) ),
  kind => 'rate_limit', is_retryable => 1, retry_after => 3, request_id => 'req_oai_2' );

check( 'OpenAI invalid_image is a bad image, not a model without vision',
  error_of( $openai, http( 400, { error => {
    # the prose would say no_vision; the machine-readable code wins
    message => 'Invalid image: image input is not supported in this encoding',
    type => 'invalid_request_error', param => undef, code => 'invalid_image' } } ) ),
  code => 'invalid_image', kind => 'unknown', is_retryable => 0 );

check( 'an unknown 400 stays unknown and is not retryable',
  error_of( $openai, http( 400, { error => {
    message => "Invalid value for 'frobnicate'.", type => 'invalid_request_error', param => 'frobnicate', code => undef } } ) ),
  status => 400, code => undef, kind => 'unknown', is_retryable => 0 );

check( 'a 500 without a body is unknown but retryable',
  error_of( $openai, http( 500, '' ) ),
  kind => 'unknown', is_retryable => 1, code => undef, body => '' );

# --- Anthropic: error.type, details.error_code, request-id, x-should-retry -

check( 'Anthropic overloaded_error 529',
  error_of( $anthropic, http( 529, { type => 'error',
    error => { type => 'overloaded_error', message => 'Overloaded' }, request_id => 'req_body' },
    'request-id' => 'req_ant_1' ) ),
  status => 529, type => 'overloaded_error', code => undef, request_id => 'req_ant_1',
  kind => 'overloaded', is_retryable => 1 );

check( 'Anthropic 429 with x-should-retry false',
  error_of( $anthropic, http( 429, { type => 'error',
    error => { type => 'rate_limit_error', message => 'Number of request tokens has exceeded your per-minute rate limit' } },
    'x-should-retry' => 'false', 'retry-after' => '20' ) ),
  type => 'rate_limit_error', should_retry => 'false', kind => 'rate_limit', is_retryable => 0, retry_after => 20 );

check( 'Anthropic x-should-retry true beats an unknown 400',
  error_of( $anthropic, http( 400, { type => 'error',
    error => { type => 'invalid_request_error', message => 'something transient' } }, 'x-should-retry' => 'true' ) ),
  kind => 'unknown', is_retryable => 1 );

check( 'Anthropic "prompt is too long" prose is context_exceeded',
  error_of( $anthropic, http( 400, { type => 'error',
    error => { type => 'invalid_request_error', message => 'prompt is too long: 210000 tokens > 200000 maximum' } } ) ),
  type => 'invalid_request_error', kind => 'context_exceeded', is_retryable => 0 );

check( 'Anthropic details.error_code is the code (spend limit: quota)',
  error_of( $anthropic, http( 429, { type => 'error',
    error => { type => 'rate_limit_error', message => 'Spend limit reached',
      details => { error_code => 'enforced_spend_limit_reached' } } } ) ),
  code => 'enforced_spend_limit_reached', type => 'rate_limit_error', kind => 'quota', is_retryable => 0 );

check( 'Anthropic request_id from the body when no header carries one',
  error_of( $anthropic, http( 500, { type => 'error',
    error => { type => 'api_error', message => 'Internal server error' }, request_id => 'req_body_only' } ) ),
  request_id => 'req_body_only', kind => 'unknown', is_retryable => 1 );

# --- Gemini: error.status is the code, error.code the number --------------

check( 'Gemini RESOURCE_EXHAUSTED',
  error_of( $gemini, http( 429, { error => {
    code => 429, message => 'Resource has been exhausted (e.g. check quota).', status => 'RESOURCE_EXHAUSTED' } } ) ),
  code => 'RESOURCE_EXHAUSTED', provider_message => 'Resource has been exhausted (e.g. check quota).',
  kind => 'rate_limit', is_retryable => 1 );

check( 'Gemini error inside a one-element array',
  error_of( $gemini, http( 404, [ { error => {
    code => 404, message => 'models/gemini-x is not found', status => 'NOT_FOUND' } } ] ) ),
  code => 'NOT_FOUND', kind => 'not_found', is_retryable => 0 );

# --- Mistral: top-level four-digit code -----------------------------------

check( 'Mistral 3059 is context_exceeded',
  error_of( $mistral, http( 400, { object => 'error',
    message => 'Prompt is larger than allowed for this model', type => 'invalid_request_prompt', param => undef, code => '3059' } ) ),
  code => '3059', type => 'invalid_request_prompt', kind => 'context_exceeded', is_retryable => 0 );

check( 'Mistral 3505 is retryable',
  error_of( $mistral, http( 400, { object => 'error',
    message => 'Service tier capacity exceeded', type => 'service_tier_capacity_exceeded', param => undef, code => '3505' } ) ),
  code => '3505', kind => 'unknown', is_retryable => 1 );

# --- Groq: error.type ------------------------------------------------------

check( 'Groq 429',
  error_of( $groq, http( 429, { error => {
    message => 'Rate limit reached for model', type => 'tokens', code => 'rate_limit_exceeded' } } ) ),
  type => 'tokens', kind => 'rate_limit', is_retryable => 1 );

# --- OpenRouter: code = status, metadata -----------------------------------

check( 'OpenRouter error with metadata',
  error_of( $openrouter, http( 502, { error => {
    code => 502, message => 'Provider returned error',
    metadata => { provider_name => 'Example', raw => 'upstream said no' } } } ) ),
  code => '502', metadata => { provider_name => 'Example', raw => 'upstream said no' },
  kind => 'unknown', is_retryable => 1 );

# --- llama.cpp: error.type -------------------------------------------------

check( 'llama.cpp exceed_context_size_error',
  error_of( $llamacpp, http( 400, { error => {
    code => 400, message => 'the request exceeds the available context size, try increasing it',
    type => 'exceed_context_size_error', n_prompt_tokens => 5000, n_ctx => 4096 } } ) ),
  type => 'exceed_context_size_error', code => '400', kind => 'context_exceeded', is_retryable => 0 );

check( 'llama.cpp without an mmproj is no_vision, not a retryable 500',
  error_of( $llamacpp, http( 500, { error => {
    code => 500, message => 'image input is not supported - hint: if this is unexpected, you may need to provide the mmproj',
    type => 'server_error' } } ) ),
  status => 500, kind => 'no_vision', is_retryable => 0 );

# --- vLLM: BadRequestError, the prose decides -----------------------------

check( 'vLLM "is not a multimodal model" is no_vision',
  error_of( $vllm, http( 400, { error => {
    message => 'Qwen3-8B is not a multimodal model', type => 'BadRequestError', param => undef, code => 400 } } ) ),
  type => 'BadRequestError', kind => 'no_vision', is_retryable => 0 );

check( 'vLLM maximum context length is context_exceeded',
  error_of( $vllm, http( 400, { error => {
    message => "This model's maximum context length is 32768 tokens. However, you requested 40000 tokens.",
    type => 'BadRequestError', param => undef, code => 400 } } ) ),
  kind => 'context_exceeded', is_retryable => 0 );

# --- Ollama native: a bare error string -----------------------------------

check( 'Ollama native bare error string',
  error_of( $ollama, http( 404, { error => "model 'llama9' not found, try pulling it first" } ) ),
  provider_message => "model 'llama9' not found, try pulling it first", code => undef, type => undef,
  kind => 'not_found', is_retryable => 0 );

# --- errors inside an open stream ------------------------------------------

sub stream_error_of {
  my ( $engine, $data ) = @_;
  local $@;
  return eval { $engine->process_stream_data($data); 1 } ? undef : $@;
}

check( 'Anthropic SSE error event',
  stream_error_of( $anthropic, qq{event: error\ndata: {"type":"error","error":{"type":"overloaded_error","message":"Overloaded"}}\n\n} ),
  what => 'stream', status => undef, response => undef, type => 'overloaded_error',
  kind => 'overloaded', is_retryable => 1, engine_class => 'Langertha::Engine::Anthropic', model => 'claude-x' );

check( 'Ollama NDJSON error line',
  stream_error_of( $ollama, qq{{"message":{"content":"Half"},"done":false}\n{"error":"model runner has unexpectedly stopped"}\n} ),
  what => 'stream', provider_message => 'model runner has unexpectedly stopped', kind => 'unknown', is_retryable => 0 );

# --- prose matches only the provider's own message, word-anchored, gated ---

check( 'a 422 that echoes the user input is not context_exceeded',
  # FastAPI-style validation error: no provider message field, the input is
  # echoed back; the raw body is never matched against prose
  error_of( $vllm, http( 422, { detail => [ { type => 'string_type', loc => [ 'body', 'messages' ],
    msg => 'Input should be a valid string', input => 'what is the maximum context length of this model?' } ] } ) ),
  provider_message => undef, kind => 'unknown', is_retryable => 0 );

check( 'a plain-text 500 naming CUDA in its body only is still retryable',
  error_of( $vllm, http( 500, 'CUDA error: out of memory' ) ),
  provider_message => undef, kind => 'unknown', is_retryable => 1 );

check( '"barracuda" is not CUDA',
  error_of( $vllm, http( 500, { error => { message => 'barracuda pipeline stalled', type => 'InternalServerError', code => 500 } } ) ),
  kind => 'unknown', is_retryable => 1 );

check( 'a CUDA out-of-memory message is not retryable',
  error_of( $vllm, http( 500, { error => { message => 'CUDA out of memory. Tried to allocate 2.00 GiB', type => 'InternalServerError', code => 500 } } ) ),
  kind => 'unknown', is_retryable => 0 );

check( 'context prose on a 500 is not context_exceeded (gated on 400/413/422)',
  error_of( $vllm, http( 500, { error => { message => 'prompt is too long for the tokenizer worker', type => 'InternalServerError', code => 500 } } ) ),
  kind => 'unknown', is_retryable => 1 );

check( 'invalid_image_content with image prose is a bad image, not no_vision (code prefix)',
  error_of( $openai, http( 400, { error => {
    message => 'image input is not supported for this content', type => 'invalid_request_error', code => 'invalid_image_content' } } ) ),
  kind => 'unknown', is_retryable => 0 );

check( 'no_vision prose inside a word does not match',
  error_of( $vllm, http( 400, { error => { message => 'Qwen3-8B is not a multimodal modeling target', type => 'BadRequestError', code => 400 } } ) ),
  kind => 'unknown' );

# --- errors inside a 200 body or a stream: the provider's numeric code ---
# OpenRouter puts the HTTP status into error.code (documented: 408/429/502/503
# retryable); inside a 200 or a stream that is the only status there is. The
# status attribute keeps saying what HTTP said.

sub body_error_of {
  my ( $engine, $data ) = @_;
  local $@;
  return eval { $engine->chat_response( http( 200, $data ) ); 1 } ? undef : $@;
}

check( 'OpenRouter 502 inside a 200 body',
  body_error_of( $openrouter, { error => { code => 502, message => 'Provider returned error', metadata => { provider_name => 'X' } } } ),
  status => 200, classification_status => 502, kind => 'unknown', is_retryable => 1 );
check( 'OpenRouter 429 inside a 200 body',
  body_error_of( $openrouter, { error => { code => 429, message => 'Rate limit exceeded' } } ),
  status => 200, classification_status => 429, kind => 'rate_limit', is_retryable => 1 );
check( 'OpenRouter 502 as an SSE error frame',
  stream_error_of( $openrouter, qq{data: {"error":{"code":502,"message":"Provider returned error"}}\n\n} ),
  status => undef, classification_status => 502, kind => 'unknown', is_retryable => 1 );
check( 'OpenRouter 429 as an SSE error frame',
  stream_error_of( $openrouter, qq{data: {"error":{"code":429,"message":"Rate limit exceeded"}}\n\n} ),
  classification_status => 429, kind => 'rate_limit', is_retryable => 1 );
check( 'context prose with a numeric 400 code inside a 200 body',
  body_error_of( $openrouter, { error => { code => 400,
    message => "This endpoint's maximum context length is 8192 tokens. However, you requested about 9000 tokens." } } ),
  status => 200, classification_status => 400, kind => 'context_exceeded', is_retryable => 0 );
check( 'Anthropic in-stream overloaded_error has no number and stays classified by its type',
  stream_error_of( $anthropic, qq{event: error\ndata: {"type":"error","error":{"type":"overloaded_error","message":"Overloaded"}}\n\n} ),
  classification_status => undef, kind => 'overloaded', is_retryable => 1 );
check( 'Gemini in-stream error: the status string is the code, the number the status',
  stream_error_of( $gemini, qq{data: {"error":{"code":503,"message":"The model is overloaded.","status":"UNAVAILABLE"}}\n\n} ),
  code => 'UNAVAILABLE', classification_status => 503, kind => 'overloaded', is_retryable => 1 );

# --- more context-window prose ---------------------------------------------

check( 'Gemini "input token count exceeds the maximum number of tokens" (documented wording)',
  error_of( $gemini, http( 400, { error => { code => 400, status => 'INVALID_ARGUMENT',
    message => 'The input token count (1200000) exceeds the maximum number of tokens allowed (1048576).' } } ) ),
  code => 'INVALID_ARGUMENT', kind => 'context_exceeded', is_retryable => 0 );
check( 'vLLM "max_tokens must be at least 1, got -N" (issue-derived wording)',
  error_of( $vllm, http( 400, { error => { message => 'max_tokens must be at least 1, got -312.', type => 'BadRequestError', code => 400 } } ) ),
  kind => 'context_exceeded', is_retryable => 0 );
check( 'SGLang "Input length (N) exceeds the maximum allowed length" (issue-derived wording)',
  error_of( $vllm, http( 400, { error => { message => 'Input length (40000 tokens) exceeds the maximum allowed length (32768 tokens).', type => 'BadRequestError', code => 400 } } ) ),
  kind => 'context_exceeded', is_retryable => 0 );
check( 'SGLang "Input length (N) exceeds the maximum allowed length", count only (issue-derived wording)',
  error_of( $vllm, http( 400, { error => { message => 'Input length (40000) exceeds the maximum allowed length (32768). Please reduce the input.', type => 'BadRequestError', code => 400 } } ) ),
  kind => 'context_exceeded', is_retryable => 0 );
check( 'SGLang "is longer than the model\'s context length" (issue-derived wording)',
  error_of( $vllm, http( 400, { error => { message => "The input (40000 tokens) is longer than the model's context length (32768 tokens).", type => 'BadRequestError', code => 400 } } ) ),
  kind => 'context_exceeded', is_retryable => 0 );

# --- the model the request asked for --------------------------------------

{
  my $response = http( 400, { error => { message => 'nope' } } );
  $response->request( HTTP::Request->new( POST => 'http://x', [ 'Content-Type' => 'application/json' ],
    encode_json( { model => 'per-request-model', messages => [] } ) ) );
  my $err = error_of( $openai, $response );
  is( $err->model, 'per-request-model', 'model comes from the request body when the response holds it' );
  is( $err->engine_model, 'gpt-x', 'engine_model is the engine\'s' );
}

done_testing;
