#!/usr/bin/env perl
# ABSTRACT: a Langertha::Error keeps the whole response but neither the API key nor the prompt of its request (karr k389)
use strict;
use warnings;
use Test2::Bundle::More;

BEGIN {
  plan skip_all => 'fork-based HTTP::Daemon test not supported on Windows' if $^O eq 'MSWin32';
}

use Data::Dumper ();
use HTTP::Request;
use HTTP::Response;
use JSON::MaybeXS;

use lib 't/lib';
use Test::LocalHTTPDaemon;

use Langertha::Engine::Anthropic;
use Langertha::Engine::Gemini;
use Langertha::Engine::OpenAI;
use Langertha::Error;

# Why: an exception travels far -- into logs, Data::Dumper output, a Future's
# stored failure, lists of collected errors. An HTTP::Response holds its
# request, and the request carries the API key (Authorization: Bearer,
# x-api-key, Gemini's ?key=) and the whole prompt (base64 images included).
# The error keeps the response side complete (status, every header, the
# whole body) and reduces the request to its method and a credential-free
# URL (reviewer finding on k389 phase 1).

my $OAI_KEY    = 'sk-SECRET-oai-k389';
my $ANT_KEY    = 'sk-ant-SECRET-k389';
my $GEMINI_KEY = 'AIzaSECRETgeminik389';
my $PROMPT     = 'PROMPT-TEXT-k389 please do not leak me';

my $error_body = encode_json( { error => { message => 'nope', type => 'invalid_request_error', code => 'bad' } } );
my $server = Test::LocalHTTPDaemon->start( sub {
  my ($request) = @_;
  if ( $request->content =~ /in-body/ ) {
    return HTTP::Response->new( 200, 'OK', [ 'Content-Type' => 'application/json', 'x-request-id' => 'req_1' ],
      encode_json( { type => 'error', error => { type => 'overloaded_error', message => 'Overloaded' } } ) );
  }
  return HTTP::Response->new( 400, 'Bad Request',
    [ 'Content-Type' => 'application/json', 'x-request-id' => 'req_1', 'x-extra' => 'kept' ], $error_body );
} );

sub dump_of { local $Data::Dumper::Sortkeys = 1; return Data::Dumper::Dumper( $_[0] ) }

sub no_secrets {
  my ( $name, $err, @secrets ) = @_;
  subtest $name => sub {
    is( ref $err, 'Langertha::Error', 'a Langertha::Error' ) or return;
    # build every lazy attribute, so the dump shows all the object holds
    $err->$_ for qw( model status body code type param provider_message metadata request_id should_retry kind is_retryable );
    my $dump = dump_of($err);
    for my $secret ( @secrets, $PROMPT ) {
      unlike( $dump, qr/\Q$secret\E/, "the dump does not hold '$secret'" );
    }
    unlike( $dump, qr/Bearer|x-api-key/i, 'no auth header in the dump' );
    my $request = $err->response->request;
    ok( $request, 'the response keeps a reduced request' );
    is( $request->content, '', 'without content' );
    is( scalar $request->headers->header_field_names, 0, 'without headers' );
    like( $request->uri->path, qr{\S}, 'with its URL path' );
    is( $err->response->code, $err->status, 'status kept' );
    is( scalar $err->response->header('x-request-id'), 'req_1', 'response headers kept' );
    is( $err->request_id, 'req_1', 'request id' );
  };
}

my $url = $server->url;
my %messages = ( messages => [ { role => 'user', content => $PROMPT } ] );

# --- sync -------------------------------------------------------------------

{
  my $engine = Langertha::Engine::OpenAI->new( url => $url, api_key => $OAI_KEY, model => 'gpt-x' );
  my $err = do { local $@; eval { $engine->simple_chat($PROMPT) }; $@ };
  no_secrets( 'sync OpenAI (Bearer)', $err, $OAI_KEY );
  is( $err->model, 'gpt-x', 'model read from the request before it was dropped' );
  is( $err->body, $error_body, 'the whole body kept' );
  is( scalar $err->response->header('x-extra'), 'kept', 'every response header kept' );
}
{
  my $engine = Langertha::Engine::Anthropic->new( url => $url, api_key => $ANT_KEY, model => 'claude-x' );
  my $err = do { local $@; eval { $engine->simple_chat($PROMPT) }; $@ };
  no_secrets( 'sync Anthropic (x-api-key)', $err, $ANT_KEY );
}
{
  my $engine = Langertha::Engine::Gemini->new( url => $url, api_key => $GEMINI_KEY, model => 'gemini-x' );
  my $err = do { local $@; eval { $engine->simple_chat($PROMPT) }; $@ };
  no_secrets( 'sync Gemini (?key=)', $err, $GEMINI_KEY );
  unlike( $err->response->request->uri->as_string, qr/key=/, 'no key= in the kept URL' );
}

# --- async ------------------------------------------------------------------

{
  my $engine = Langertha::Engine::OpenAI->new( url => $url, api_key => $OAI_KEY, model => 'gpt-x' );
  my $err = do { local $@; eval { $engine->chat_f(%messages)->get }; $@ };
  no_secrets( 'async OpenAI chat_f', $err, $OAI_KEY );
  is( $err->model, 'gpt-x', 'model' );
}
{
  my $engine = Langertha::Engine::Gemini->new( url => $url, api_key => $GEMINI_KEY, model => 'gemini-x' );
  my $err = do { local $@; eval { $engine->chat_f(%messages)->get }; $@ };
  no_secrets( 'async Gemini chat_f', $err, $GEMINI_KEY );
}

# --- an error inside a 200 body ---------------------------------------------

{
  my $engine = Langertha::Engine::Anthropic->new( url => $url, api_key => $ANT_KEY, model => 'claude-x' );
  my $err = do { local $@; eval { $engine->simple_chat("$PROMPT in-body") }; $@ };
  no_secrets( 'Anthropic error envelope in a 200', $err, $ANT_KEY );
  is( $err->kind, 'overloaded', 'still classified' );
}

# --- a redirect chain ------------------------------------------------------

{
  my $first = HTTP::Response->new( 307, 'Temporary Redirect', [ Location => 'http://y/v1/chat' ] );
  $first->request( HTTP::Request->new( POST => "http://user:pass\@x/v1/chat?key=$GEMINI_KEY&alt=sse",
    [ Authorization => "Bearer $OAI_KEY" ], $PROMPT ) );
  my $last = HTTP::Response->new( 400, 'Bad Request', [ 'Content-Type' => 'application/json' ], $error_body );
  $last->request( HTTP::Request->new( POST => 'http://y/v1/chat', [ 'x-api-key' => $ANT_KEY ], $PROMPT ) );
  $last->previous($first);
  my $err = Langertha::Error->new( message => 'm', response => $last );
  my $dump = dump_of($err);
  unlike( $dump, qr/\Q$_\E/, "redirect chain: no '$_'" ) for $OAI_KEY, $ANT_KEY, $GEMINI_KEY, $PROMPT, 'user:pass';
  is( $err->response->previous->request->uri->as_string, 'http://x/v1/chat?alt=sse',
    'the earlier URL keeps its other parameters, loses userinfo and key' );
  is( $err->response->previous->code, 307, 'the earlier response itself is kept' );
  ok( $last->request->header('x-api-key') && $first->request->content eq $PROMPT,
    'the caller\'s own response objects are not changed' );
}

done_testing;
