#!/usr/bin/env perl
# ABSTRACT: every provider failure choke point throws a Langertha::Error whose text is exactly the pre-k389 croak/die text, carrying the full response (karr k389)
use strict;
use warnings;
use FindBin (); use lib "$FindBin::Bin/lib"; use Test::ConfigIsolation;  # k464: not your engine configuration
use Test2::Bundle::More;

BEGIN {
  plan skip_all => 'fork-based HTTP::Daemon test not supported on Windows' if $^O eq 'MSWin32';
}

use Future;
use HTTP::Request;
use HTTP::Response;
use JSON::MaybeXS;
use Path::Tiny;

use lib 't/lib';
use Test::MockAsyncHTTP;
use Test::LocalHTTPDaemon;

use Langertha::Chat;
use Langertha::Engine::Anthropic;
use Langertha::Engine::Gemini;
use Langertha::Engine::LMStudio;
use Langertha::Engine::Ollama;
use Langertha::Engine::OpenAI;
use Langertha::Engine::OpenAIResponses;
use Langertha::Engine::vLLM;

# Why: the text of a failed call is a public seam -- ~236 core assertions,
# langertha-holmgang's retry/classify regexes and the " at FILE line N."
# stripping in raider/knarr read it. k389 turns every choke point into a
# Langertha::Error; the MESSAGES pinned below are the exact strings the
# pre-k389 code produced for these inputs (captured before the change), and
# the location must name the same statement croak/die named. On top, the
# object keeps what the text shortens: the whole body, the response, the
# status, the rate limit, the request id.

{
  package LoopUserAgent;
  our @ISA = ('LWP::UserAgent');
  sub new { my ( $class, @r ) = @_; my $self = $class->SUPER::new; $self->{queue} = [@r]; $self }
  sub request { shift @{ $_[0]{queue} } }
}
{
  package LoopMCP;
  sub new { bless {}, shift }
  sub list_tools { Future->done( [ { name => 'echo', description => 'Echo', inputSchema => { type => 'object', properties => {} } } ] ) }
  sub call_tool { Future->done( { content => [ { type => 'text', text => 'ok' } ] } ) }
}

my $message_x = 'x' x 700;
my $long = '{"error":{"message":"' . $message_x . '","type":"invalid_request_error","code":"context_length_exceeded"}}';
sub failed {
  HTTP::Response->new( 429, 'Too Many Requests',
    [ 'Content-Type' => 'application/json', 'Retry-After' => '8', 'x-request-id' => 'req_k389' ], $long );
}
sub ok200 { HTTP::Response->new( 200, 'OK', [ 'Content-Type' => 'application/json' ], encode_json( $_[0] ) ) }

# The pre-k389 text: the body collapsed and cut at 500 characters.
my $cut = '{"error":{"message":"' . ( 'x' x 479 ) . '...';
sub failed_text { "Langertha::Engine::$_[0] $_[1] failed: 429 Too Many Requests (retry after 8s) - $cut" }

sub caught { my ($code) = @_; local $@; eval { $code->(); 1 } ? undef : $@ }

# The statement a location points at.
sub located_source {
  my ($err) = @_;
  return undef unless "$err" =~ / at (\S+) line (\d+)\.\n\z/;
  my ( $file, $line ) = ( $1, $2 );
  return ( $file, ( path($file)->lines )[ $line - 1 ] );
}

sub check_http_error {
  my ( $name, $err, %want ) = @_;
  subtest $name => sub {
    is( ref $err, 'Langertha::Error', 'a Langertha::Error' );
    is( $err->message, $want{message}, 'message is the pre-k389 text' );
    my ( $file, $source ) = located_source($err);
    if ( $want{here} ) {
      is( "$err", $want{message} . " at $0 line $want{here}.\n", 'located at the caller, as croak did' );
    }
    else {
      like( $file, $want{file}, "located in $want{file}" );
      like( $source, $want{source}, 'at the statement that threw' );
    }
    is( $err->what, $want{what}, 'what' );
    is( $err->status, 429, 'status' );
    ok( $err->response && $err->response->isa('HTTP::Response'), 'the response' );
    is( scalar $err->response->header('Retry-After'), '8', 'with all its headers' );
    is( $err->body, $long, 'the whole body, beyond 500 characters' );
    ok( length( $err->body ) > 500 && length( $err->message ) < length( $err->body ), 'only the message is cut' );
    is( $err->provider_message, $message_x, 'the provider message, uncut' );
    is( $err->code, 'context_length_exceeded', 'the provider code' );
    is( $err->type, 'invalid_request_error', 'the provider type' );
    is( $err->request_id, 'req_k389', 'the request id' );
    is( $err->engine_class, $want{engine}, 'the engine class' );
    is( $err->model, $want{model}, 'the model' ) if exists $want{model};
    is( $err->kind, 'context_exceeded', 'kind from the code' );
    is( $err->retry_after, 8, 'retry_after from the rate limit recorded before the error' );
  };
}

my $oai = sub { Langertha::Engine::OpenAI->new( api_key => 'k', model => 'gpt-x', @_ ) };
my %oai = ( engine => 'Langertha::Engine::OpenAI', model => 'gpt-x' );
my $role_chat = qr{lib/Langertha/Role/Chat\.pm\z};
my $chat_pm   = qr{lib/Langertha/Chat\.pm\z};
my $throw_at  = qr/->throw_at\( __FILE__, __LINE__ \)/;

# --- non-2xx, synchronous croak sites -------------------------------------

check_http_error( 'parse_response',
  caught( sub { Langertha::Engine::vLLM->new( url => 'http://x' )->parse_response( failed() ) } ),
  message => failed_text( 'vLLM', 'request' ), here => __LINE__ - 1, what => 'request',
  engine => 'Langertha::Engine::vLLM' );

check_http_error( 'execute_streaming_request',
  caught( sub { $oai->( user_agent => LoopUserAgent->new( failed() ) )->execute_streaming_request( HTTP::Request->new( POST => 'http://x' ) ) } ),
  message => failed_text( 'OpenAI', 'streaming request' ), here => __LINE__ - 1, what => 'streaming request',
  engine => 'Langertha::Engine::OpenAI' );

check_http_error( 'Langertha::Chat simple_chat',
  caught( sub { Langertha::Chat->new( engine => $oai->( user_agent => LoopUserAgent->new( failed() ) ) )->simple_chat('hi') } ),
  message => failed_text( 'OpenAI', 'request' ), file => qr{lib/Langertha/Role/OpenAICompatible\.pm\z},
  source => qr/parse_response/, what => 'request', %oai );

check_http_error( 'Langertha::Chat simple_chat_stream',
  caught( sub { Langertha::Chat->new( engine => $oai->( user_agent => LoopUserAgent->new( failed() ) ) )->simple_chat_stream( sub {}, 'hi' ) } ),
  message => failed_text( 'OpenAI', 'streaming request' ), file => $chat_pm,
  source => qr/on_response/, what => 'streaming request', %oai );

# --- non-2xx, asynchronous die sites --------------------------------------

check_http_error( 'chat_f',
  caught( sub { $oai->( _async_http => Test::MockAsyncHTTP->new( responses => [ failed() ] ) )->chat_f( messages => [ { role => 'user', content => 'hi' } ] )->get } ),
  message => failed_text( 'OpenAI', 'request' ), file => $role_chat, source => $throw_at, what => 'request', %oai );

check_http_error( 'chat_with_tools_f',
  caught( sub { $oai->( _async_http => Test::MockAsyncHTTP->new( responses => [ failed() ] ), mcp_servers => [ LoopMCP->new ] )->chat_with_tools_f('hi')->get } ),
  message => failed_text( 'OpenAI', 'tool chat request' ), file => qr{lib/Langertha/Role/Tools\.pm\z},
  source => $throw_at, what => 'tool chat request', %oai );

check_http_error( 'Langertha::Chat simple_chat_f',
  caught( sub { Langertha::Chat->new( engine => $oai->( _async_http => Test::MockAsyncHTTP->new( responses => [ failed() ] ) ) )->simple_chat_f('hi')->get } ),
  message => failed_text( 'OpenAI', 'request' ), file => $chat_pm, source => $throw_at, what => 'request', %oai );

check_http_error( 'Langertha::Chat simple_chat_with_tools',
  caught( sub { Langertha::Chat->new( engine => $oai->( user_agent => LoopUserAgent->new( failed() ) ), mcp_servers => [ LoopMCP->new ] )->simple_chat_with_tools('hi') } ),
  message => failed_text( 'OpenAI', 'tool chat request' ), file => $chat_pm, source => $throw_at,
  what => 'tool chat request', %oai );

check_http_error( 'Langertha::Chat simple_chat_with_tools_f',
  caught( sub { Langertha::Chat->new( engine => $oai->( _async_http => Test::MockAsyncHTTP->new( responses => [ failed() ] ) ), mcp_servers => [ LoopMCP->new ] )->simple_chat_with_tools_f('hi')->get } ),
  message => failed_text( 'OpenAI', 'tool chat request' ), file => $chat_pm, source => $throw_at,
  what => 'tool chat request', %oai );

{
  my $server = Test::LocalHTTPDaemon->start( sub { failed() } );
  check_http_error( 'chat_stream_realtime_f',
    caught( sub { $oai->( url => $server->url )->chat_stream_realtime_f( messages => [ { role => 'user', content => 'hi' } ] )->get } ),
    message => failed_text( 'OpenAI', 'streaming request' ), file => $role_chat, source => $throw_at,
    what => 'streaming request', engine => 'Langertha::Engine::OpenAI' );
}

# --- errors inside a 200 body or an open stream ---------------------------

sub check_body_error {
  my ( $name, $err, %want ) = @_;
  subtest $name => sub {
    is( ref $err, 'Langertha::Error', 'a Langertha::Error' );
    is( $err->message, $want{message}, 'message is the pre-k389 text' );
    my ( $file, $source ) = located_source($err);
    like( $file, $want{file}, "located in $want{file}, as croak did" );
    like( $source, $want{source}, 'at the same statement' ) if $want{source};
    is( $err->what, $want{what}, 'what' );
    for my $field (qw( code type provider_message status kind is_retryable request_id )) {
      is( $err->$field, $want{$field}, $field ) if exists $want{$field};
    }
  };
}

my $think_tag = qr{lib/Langertha/Role/ThinkTag\.pm\z};
my $streaming = qr{lib/Langertha/Role/Streaming\.pm\z};
my $o = $oai->();
my $a = Langertha::Engine::Anthropic->new( api_key => 'k' );
my $r = Langertha::Engine::OpenAIResponses->new( api_key => 'k' );
my $g = Langertha::Engine::Gemini->new( api_key => 'k' );

check_body_error( 'OpenAI 200 body error',
  caught( sub { $o->chat_response( ok200( { error => { message => 'upstream', code => 502 } } ) ) } ),
  message => 'Langertha::Engine::OpenAI response carried an error: upstream (502)', file => $think_tag,
  what => 'response', code => '502', provider_message => 'upstream', status => 200 );
check_body_error( 'OpenRouter choice error',
  caught( sub { $o->chat_response( ok200( { choices => [ { error => { message => 'prov', code => 'x', metadata => { provider_code => 'p' } }, finish_reason => 'error' } ] } ) ) } ),
  message => 'Langertha::Engine::OpenAI response carried an error: prov (x)', file => $think_tag,
  what => 'response', code => 'x', provider_message => 'prov' );
check_body_error( 'OpenAI finish_reason error',
  caught( sub { $o->chat_response( ok200( { choices => [ { message => { content => '' }, finish_reason => 'error' } ] } ) ) } ),
  message => 'Langertha::Engine::OpenAI response ended with finish_reason error', file => $think_tag,
  what => 'response', kind => 'unknown', is_retryable => 0 );
check_body_error( 'OpenAI stream error frame',
  caught( sub { $o->process_stream_data( qq{data: {"error":{"message":"mid","code":"server_error"}}\n\n} ) } ),
  message => 'Langertha::Engine::OpenAI stream carried an error: mid (server_error)', file => $streaming,
  source => qr/parse_stream_chunk/, what => 'stream', code => 'server_error', status => undef,
  kind => 'unknown', is_retryable => 1 );
check_body_error( 'OpenAI stream choice error',
  caught( sub { $o->process_stream_data( qq{data: {"choices":[{"delta":{},"finish_reason":"error","error":{"message":"c"}}]}\n\n} ) } ),
  message => 'Langertha::Engine::OpenAI stream carried an error: c', file => $streaming, what => 'stream',
  provider_message => 'c' );
check_body_error( 'OpenAI stream finish_reason error',
  caught( sub { $o->process_stream_data( qq{data: {"choices":[{"delta":{},"finish_reason":"error"}]}\n\n} ) } ),
  message => 'Langertha::Engine::OpenAI stream ended with finish_reason error', file => $streaming, what => 'stream' );
check_body_error( 'Anthropic 200 error envelope',
  caught( sub { $a->chat_response( ok200( { type => 'error', error => { type => 'overloaded_error', message => 'Overloaded' }, request_id => 'req_a' } ) ) } ),
  message => 'Langertha::Engine::Anthropic response carried an error: Overloaded', file => $think_tag,
  what => 'response', type => 'overloaded_error', kind => 'overloaded', is_retryable => 1, request_id => 'req_a' );
check_body_error( 'Responses 200 error',
  caught( sub { $r->chat_response( ok200( { error => { message => 'bad', code => 'server_error' } } ) ) } ),
  message => 'Langertha::Engine::OpenAIResponses response carried an error: bad (server_error)', file => qr/\Q$0\E\z/,
  what => 'response', code => 'server_error' );
check_body_error( 'Responses response.failed',
  caught( sub { $r->parse_stream_chunk( { type => 'response.failed', response => { error => { code => 'server_error', message => 'boom' } } }, 'response.failed', {} ) } ),
  message => 'Langertha::Engine::OpenAIResponses stream failed (server_error): boom', file => qr/\Q$0\E\z/,
  what => 'stream', code => 'server_error', provider_message => 'boom' );
check_body_error( 'Gemini 200 error',
  caught( sub { $g->chat_response( ok200( { error => { code => 429, message => 'quota', status => 'RESOURCE_EXHAUSTED' } } ) ) } ),
  message => 'Langertha::Engine::Gemini response carried an error: quota (429)', file => $think_tag,
  what => 'response', code => 'RESOURCE_EXHAUSTED', kind => 'rate_limit', is_retryable => 1 );
check_body_error( 'Gemini stream error',
  caught( sub { $g->process_stream_data( qq{data: {"error":{"code":503,"message":"over","status":"UNAVAILABLE"}}\n\n} ) } ),
  message => 'Langertha::Engine::Gemini stream carried an error: over (503)', file => $streaming,
  what => 'stream', code => 'UNAVAILABLE', kind => 'overloaded', is_retryable => 1 );
check_body_error( 'Ollama NDJSON error line',
  caught( sub { Langertha::Engine::Ollama->new( url => 'http://x', model => 'm' )->process_stream_data( qq{{"error":"model runner has unexpectedly stopped"}\n} ) } ),
  message => 'Langertha::Engine::Ollama stream carried an error: model runner has unexpectedly stopped',
  file => $streaming, what => 'stream', provider_message => 'model runner has unexpectedly stopped',
  code => undef, kind => 'unknown', is_retryable => 0 );
check_body_error( 'LM Studio stream error',
  caught( sub { Langertha::Engine::LMStudio->new( url => 'http://x', model => 'm' )->parse_stream_chunk( { type => 'error', error => { message => 'lm boom' } }, 'error', {} ) } ),
  message => 'LMStudio stream error: lm boom', file => qr/\Q$0\E\z/, what => 'stream', provider_message => 'lm boom' );

# The location of a stream error is exactly what croak named before k389.
{
  my $err = caught( sub { $o->process_stream_data( qq{data: {"error":{"message":"mid","code":"server_error"}}\n\n} ) } );
  my ( $file, $line ) = "$err" =~ / at (\S+) line (\d+)\.\n\z/;
  is( "$err", "Langertha::Engine::OpenAI stream carried an error: mid (server_error) at $file line $line.\n",
    'stream error: message plus one location, nothing else' );
}

done_testing;
