#!/usr/bin/env perl
# ABSTRACT: a request that gets no (complete) HTTP answer fails as a Langertha::Error of kind transport on both backends (karr k454, k455)
use strict;
use warnings;
use FindBin (); use lib "$FindBin::Bin/lib"; use Test::ConfigIsolation;  # k464: not your engine configuration
use Test2::Bundle::More;
use lib 't/lib';

BEGIN {
  plan skip_all => 'fork-based HTTP::Daemon test not supported on Windows' if $^O eq 'MSWin32';
}

use Future;
use Future::AsyncAwait;
use HTTP::Request;
use HTTP::Response;
use JSON::MaybeXS;
use LWP::UserAgent;
use Future::Exception;
use Scalar::Util qw( blessed refaddr );
use Test::FreePort qw( free_port );
use Test::LocalHTTPDaemon;
use Langertha::Chat;
use Langertha::Error;
use Langertha::HTTP::UserAgent;
use Langertha::Request::SyncHTTP;
use Langertha::Engine::OpenAI;

# Why (karr k454, ADR 0042): phase 1 made every non-2xx answer a
# Langertha::Error, but a request that never got an answer did not. On
# Net::Async::HTTP a refused connection, a timeout or a connection dropped in
# the middle of the body failed the _f Future with a plain string or with a
# Future::Exception (->get wraps every failure that carries a category), so
# `$@->isa('Langertha::Error')` was false; on the sync LWP fallback the same
# failure came back as LWP's synthetic "500 Can't connect" and was classified
# like a provider 500. Now both backends give the same thing: a
# Langertha::Error of kind transport, no status, no response, no provider
# code, is_retryable decided per cause, the text exactly what the failure said
# before, the Future's category on the object (->category) and the object alone
# in the Future's failure (->get, await and ->failure hand over the object).

my $HAVE_NAHTTP = eval { require Net::Async::HTTP; require IO::Async::Loop; 1 };
my $loop = $HAVE_NAHTTP ? IO::Async::Loop->new : undef;
my $json = JSON::MaybeXS->new( utf8 => 1, canonical => 1 );
my $KEY  = 'sk-SECRET-k454-transport';

my $refused_base = 'http://127.0.0.1:' . free_port();

sub sse { 'data: ' . $json->encode( $_[0] ) . "\n\n" }
my $c1 = sse( { choices => [ { index => 0, delta => { content => 'one' } } ] } );
my $c2 = sse( { choices => [ { index => 0, delta => { content => 'two' } } ] } );

my $server = Test::LocalHTTPDaemon->start( sub {
  my ($request) = @_;
  my $path = $request->uri->path;
  # A chunked stream whose connection closes after two events, without the
  # terminating chunk: a body cut off in the middle.
  if ( $path =~ m{^/dropstream/} ) {
    my $chunk = sub { sprintf( "%x\r\n%s\r\n", length $_[0], $_[0] ) };
    return "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nTransfer-Encoding: chunked\r\n"
      . "Connection: close\r\n\r\n" . $chunk->($c1) . $chunk->($c2);
  }
  # A stream framed by Content-Length whose connection closes after two
  # events, long before the length it announced (k455).
  if ( $path =~ m{^/dropstreamcl/} ) {
    return "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nContent-Length: 5000\r\n"
      . "Connection: close\r\n\r\n$c1$c2";
  }
  # A 429 and a 200 whose connection closes before the Content-Length they
  # announced (the 200 before its first byte): the headers, rate limit
  # included, arrived all the same (k455 review).
  if ( $path =~ m{^/ratelimitcut/} ) {
    return "HTTP/1.1 429 Too Many Requests\r\nContent-Type: application/json\r\nContent-Length: 500\r\n"
      . "x-ratelimit-remaining-requests: 0\r\nConnection: close\r\n\r\n{\"error\":";
  }
  if ( $path =~ m{^/emptycut/} ) {
    return "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nContent-Length: 500\r\n"
      . "x-ratelimit-remaining-requests: 0\r\nConnection: close\r\n\r\n";
  }
  # A plain body shorter than its Content-Length.
  if ( $path =~ m{^/dropbody/} ) {
    return "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: 500\r\n"
      . "Connection: close\r\n\r\n{\"id\":\"x\",";
  }
  # A real provider 500 that happens to carry LWP's own marker header.
  if ( $path =~ m{^/fake500/} ) {
    return HTTP::Response->new( 500, 'Internal Server Error', [ 'Client-Warning' => 'Internal response',
      'Content-Type' => 'application/json' ],
      '{"error":{"message":"the model crashed","type":"server_error","code":"server_error"}}' );
  }
  return HTTP::Response->new( 404, 'Not Found', [], '' );
} );
my $base = $server->url;

# The slow answers, on a daemon that gives each connection a child of its own
# (keep_alive), so a hanging request does not hold up the next one.
my $slow = Test::LocalHTTPDaemon->start( sub {
  my ($request) = @_;
  my $path = $request->uri->path;
  # Reads the request and never answers.
  if ( $path =~ m{^/hang/} ) { sleep 30; return HTTP::Response->new( 504, 'late', [], '' ) }
  # A stream that sends one event, then nothing for longer than the timeout.
  if ( $path =~ m{^/stallstream/} ) {
    my @parts = ( $c1, 'SLEEP' );
    return HTTP::Response->new( 200, 'OK', [ 'Content-Type' => 'text/event-stream' ], sub {
      return '' unless @parts;
      my $next = shift @parts;
      if ( $next eq 'SLEEP' ) { sleep 5; return '' }
      return $next;
    } );
  }
  return HTTP::Response->new( 404, 'Not Found', [], '' );
}, keep_alive => 1 );
my $hang_base = $slow->url . '/hang';
my $stall_base = $slow->url . '/stallstream';

sub engine {
  my ( $backend, $url, %args ) = @_;
  if ( $backend eq 'sync' ) {
    $args{_async_http} = Langertha::Request::SyncHTTP->new( user_agent =>
      Langertha::HTTP::UserAgent->new( agent => 'Langertha::Engine::OpenAI', timeout => 1 ) );
  }
  return Langertha::Engine::OpenAI->new( api_key => $KEY, model => 'gpt-test', url => $url,
    user_agent_timeout => 1, %args );
}

# Drives $f to its end, never longer than 10s (a regression must fail, not hang).
sub drive {
  my ($f) = @_;
  return $f if $f->is_ready || !$loop;
  my $cap = $loop->delay_future( after => 10 );
  $loop->await( Future->wait_any( $f->without_cancel, $cap ) );
  $cap->cancel unless $cap->is_ready;
  return $f;
}

# The failure of $f as the caller sees it: through ->get, through await in an
# async sub, and the Future's failure list.
async sub awaited { my ($f) = @_; my $ok = eval { await $f; 1 }; return $ok ? undef : $@ }

sub caught {
  my ($f) = @_;
  drive($f);
  my @failure = $f->is_failed ? $f->failure : ();
  my $via_get = eval { $f->get; 1 } ? undef : $@;
  my $via_await = awaited($f)->get;
  return ( $via_get, $via_await, @failure );
}

# The common claims for a transport failure.
sub is_transport {
  my ( $name, $f, %want ) = @_;
  subtest $name => sub {
    my ( $err, $awaited, @failure ) = caught($f);
    ok( blessed($err) && $err->isa('Langertha::Error'), '->get throws a Langertha::Error' )
      or return diag( 'got: ' . ( ref($err) || "$err" ) );
    is( refaddr($awaited), refaddr($err), 'await throws the same object' );
    is( scalar @failure, 1, '->failure holds the object alone' );
    is( refaddr( $failure[0] ), refaddr($err), '... the same object' );
    is( $err->kind, 'transport', 'kind transport' );
    is( $err->status, undef, 'no status' );
    ok( !$err->has_response, 'no response' );
    is( $err->code, undef, 'no provider code' );
    is( $err->rate_limit, undef, 'no rate limit' );
    is( $err->is_retryable, $want{retryable}, "is_retryable $want{retryable}" );
    is( $err->category, $want{category}, 'category ' . ( $want{category} // 'undef' ) );
    is( $err->what, $want{what} // 'request', 'what' );
    is( $err->engine_class, 'Langertha::Engine::OpenAI', 'engine_class' );
    is( "$err", $err->message . $err->location, 'stringifies to message + location' );
    like( "$err", $want{text}, 'the text' ) if $want{text};
    is( $err->message, $want{message}, 'the message is the transport text' ) if defined $want{message};
    $want{more}->($err) if $want{more};
  };
}

my @msg = ( messages => [ { role => 'user', content => 'hi' } ] );

# --- connection refused --------------------------------------------------------

SKIP: {
  skip 'Net::Async::HTTP not installed', 1 unless $HAVE_NAHTTP;
  # The text is Net::Async::HTTP's, with the " at FILE line N." Future's
  # ->get adds where the call awaits it: compare with the same request through
  # the unchanged public hook.
  my $raw = drive( engine( 'nahttp', "$refused_base/v1" )->_async_do_request_f(
    request => HTTP::Request->new( POST => "$refused_base/v1/chat/completions" ) ) );
  my $raw_text = scalar $raw->failure;
  is_transport( 'Net::Async::HTTP: refused (chat_f)', engine( 'nahttp', "$refused_base/v1" )->chat_f(@msg),
    retryable => 1, message => $raw_text,
    text => qr/\A\Q$raw_text\E at \S+Chat\.pm line \d+\.\n\z/ );
  is_transport( 'Net::Async::HTTP: refused (chat_stream_realtime_f)',
    engine( 'nahttp', "$refused_base/v1" )->chat_stream_realtime_f(@msg),
    retryable => 1, what => 'streaming request', message => $raw_text );
  is_transport( 'Net::Async::HTTP: refused (simple_embedding_f)',
    engine( 'nahttp', "$refused_base/v1" )->simple_embedding_f('hi'),
    retryable => 1, message => $raw_text, text => qr/ at \S+Embedding\.pm line \d+\.\n\z/ );
}

{
  my $raw = engine( 'sync', "$refused_base/v1" )->async_request_f(
    HTTP::Request->new( POST => "$refused_base/v1/chat/completions" ) )->get;
  is $raw->header('Client-Warning'), 'Internal response', 'sync: LWP answers a refused connection with its own 500';
  my $line = $raw->status_line;
  is_transport( 'sync LWP: refused (chat_f)', engine( 'sync', "$refused_base/v1" )->chat_f(@msg),
    retryable => 1,
    text => qr/\ALangertha::Engine::OpenAI request failed: \Q$line\E - Can't connect .* at \S+Chat\.pm line \d+\.\n\z/s );
  is_transport( 'sync LWP: refused (chat_stream_realtime_f)',
    engine( 'sync', "$refused_base/v1" )->chat_stream_realtime_f(@msg),
    retryable => 1, what => 'streaming request',
    text => qr/\ALangertha::Engine::OpenAI streaming request failed: \Q$line\E/ );

  # The synchronous methods throw the same.
  my $err = eval { engine( 'sync', "$refused_base/v1" )->simple_chat('hi'); 1 } ? undef : $@;
  ok( blessed($err) && $err->isa('Langertha::Error'), 'sync simple_chat: a Langertha::Error' );
  is( $err && $err->kind, 'transport', '... kind transport, not a provider 500' );
  is( $err && $err->status, undef, '... no status' );
  ok( $err && $err->is_retryable, '... retryable' );
  like( "$err", qr/\ALangertha::Engine::OpenAI request failed: \Q$line\E/, '... the text it always had' );
}

# --- timeout -------------------------------------------------------------------

SKIP: {
  skip 'Net::Async::HTTP not installed', 1 unless $HAVE_NAHTTP;
  is_transport( 'Net::Async::HTTP: timeout (chat_f)', engine( 'nahttp', "$hang_base/v1" )->chat_f(@msg),
    retryable => 1, category => 'timeout',
    message => "Langertha::Engine::OpenAI: request to $hang_base/v1/chat/completions timed out after 1s",
    more => sub { is( $_[0]->location, "\n", '... its final newline is the location' ) } );
  is_transport( 'Net::Async::HTTP: stall (chat_stream_realtime_f)',
    engine( 'nahttp', "$hang_base/v1" )->chat_stream_realtime_f(@msg),
    retryable => 1, category => 'stall_timeout', what => 'streaming request',
    text => qr/\ALangertha::Engine::OpenAI: streaming request to \Q$hang_base\E\/v1\/chat\/completions timed out after 1s without data \([^)]+\)\n\z/ );
}
is_transport( 'sync LWP: timeout (chat_f)', engine( 'sync', "$hang_base/v1" )->chat_f(@msg),
  retryable => 1, category => 'timeout',
  text => qr/\ALangertha::Engine::OpenAI request failed: 500 read timeout/ );
is_transport( 'sync LWP: stall before the stream began', engine( 'sync', "$hang_base/v1" )->chat_stream_realtime_f(@msg),
  retryable => 1, category => 'stall_timeout', what => 'streaming request',
  text => qr/\ALangertha::Engine::OpenAI streaming request failed: 500 read timeout/ );

# --- the connection drops in the middle of the body ----------------------------

for my $backend ( $HAVE_NAHTTP ? 'nahttp' : (), 'sync' ) {
  my @seen;
  my $f = engine( $backend, "$base/dropstream/v1" )->chat_stream_realtime_f( @msg,
    chunk_callback => sub { push @seen, $_[0]->content } );
  is_transport( "$backend: a stream cut off after two events", $f,
    retryable => 1, category => 'http', what => 'streaming request',
    text => $backend eq 'sync' ? qr/\AEOF when chunk header expected/ : qr/\AConnection closed while awaiting chunk/,
    more => sub { is_deeply( \@seen, [qw( one two )], '... after the chunks that did arrive' ) } );
}
SKIP: {
  skip 'Net::Async::HTTP not installed', 1 unless $HAVE_NAHTTP;
  is_transport( 'Net::Async::HTTP: a plain body cut off', engine( 'nahttp', "$base/dropbody/v1" )->chat_f(@msg),
    retryable => 1, category => 'http', message => 'Connection closed while awaiting body' );
}
# k455: LWP leaves no marker when the connection closes before the
# Content-Length bytes arrived (a 200 with the bytes that came). The sync
# backend compares the length itself and fails the way Net::Async::HTTP does,
# instead of resolving: a cut-off JSON body is no longer "not valid JSON"
# about a response, and a cut-off stream no longer ends as a success.
is_transport( 'sync LWP: a plain body cut off', engine( 'sync', "$base/dropbody/v1" )->chat_f(@msg),
  retryable => 1, category => 'http',
  message => 'Connection closed while awaiting body (10 of 500 bytes of its Content-Length arrived)' );
for my $backend ( $HAVE_NAHTTP ? 'nahttp' : (), 'sync' ) {
  my @seen;
  my $f = engine( $backend, "$base/dropstreamcl/v1" )->chat_stream_realtime_f( @msg,
    chunk_callback => sub { push @seen, $_[0]->content } );
  is_transport( "$backend: a Content-Length stream cut off after two events", $f,
    retryable => 1, category => 'http', what => 'streaming request',
    text => qr/\AConnection closed while awaiting body/,
    more => sub { is_deeply( \@seen, [qw( one two )], '... after the chunks that did arrive' ) } );
}
# k455 review: the headers of a stream cut off before its Content-Length
# reach the caller on Net::Async::HTTP, so they must on the sync backend too,
# also when LWP never ran its content callback (a non-2xx, or no byte of the
# body): the rate limit of a cut-off 429 is recorded before the failure (ADR
# 0022, k300), and the failure stays the transport one.
for my $backend ( $HAVE_NAHTTP ? 'nahttp' : (), 'sync' ) {
  for my $case ( [ 'a 429', 'ratelimitcut' ], [ 'a 200 with no byte of its body', 'emptycut' ] ) {
    my $engine = engine( $backend, "$base/$case->[1]/v1" );
    is_transport( "$backend: $case->[0] stream cut off before its Content-Length",
      $engine->chat_stream_realtime_f(@msg),
      retryable => 1, category => 'http', what => 'streaming request',
      text => qr/\AConnection closed while awaiting body/ );
    ok( $engine->has_rate_limit, '... the rate limit of its headers was recorded' );
    is( $engine->has_rate_limit && $engine->rate_limit->requests_remaining, 0, '... requests_remaining 0' );
  }
}

# --- TLS verification fails ----------------------------------------------------

SKIP: {
  skip 'Test::LocalTLSDaemon needs IO::Socket::SSL', 1 unless eval { require Test::LocalTLSDaemon; 1 };
  my $tls = Test::LocalTLSDaemon->start( names => ['right.invalid'],
    handler => sub { HTTP::Response->new( 200, 'OK', [], '{}' ) } );
  # The certificate is signed by a CA nobody trusts: verification fails.
  my $tls_base = 'https://127.0.0.1:' . $tls->port;
  for my $backend ( ( $HAVE_NAHTTP && eval { require IO::Async::SSL; 1 } ) ? 'nahttp' : (), 'sync' ) {
    is_transport( "$backend: TLS verification fails", engine( $backend, "$tls_base/v1" )->chat_f(@msg),
      retryable => 0, text => qr/certificate verify failed/ );
  }
}

# --- connect_address refusals (ADR 0037) ----------------------------------------

SKIP: {
  skip 'Net::Async::HTTP not installed', 1 unless $HAVE_NAHTTP;
  my $proxied = Net::Async::HTTP->new( proxy_host => 'proxy.invalid', proxy_port => 3128 );
  $loop->add($proxied);
  my $e = Langertha::Engine::OpenAI->new( url => 'http://pinned.invalid/v1', api_key => $KEY, model => 'm',
    connect_address => '127.0.0.1', _async_http => $proxied );
  is_transport( 'Net::Async::HTTP: connect_address cannot pin through a proxy', $e->chat_f(@msg),
    retryable => 0, category => 'connect_address', text => qr/cannot be used through a proxy \(proxy_host\)\n\z/ );
}
{
  my $ua = Langertha::HTTP::UserAgent->new( connect_host => 'pinned.invalid', connect_address => '127.0.0.1' );
  $ua->proxy( [ 'http', 'https' ], 'http://proxy.invalid:3128' );
  my $e = Langertha::Engine::OpenAI->new( url => 'http://pinned.invalid/v1', api_key => $KEY, model => 'm',
    connect_address => '127.0.0.1', user_agent => $ua,
    _async_http => Langertha::Request::SyncHTTP->new( user_agent => $ua ) );
  is_transport( 'sync LWP: connect_address cannot pin through a proxy', $e->chat_f(@msg),
    retryable => 0, text => qr/cannot be used for a request that goes through a proxy/ );
}

# --- a redirect the policy refused (ADR 0036) ------------------------------------

{
  my $e = engine( 'sync', "$base/v1" );
  my $refused = HTTP::Response->new( 302, 'Found', [ Location => 'http://elsewhere.invalid/x',
    'Client-Warning' => 'redirect not followed: Langertha::HTTP::Redirect: https to http' ], '' );
  $refused->request( HTTP::Request->new( GET => "$base/v1/models" ) );
  my $err = $e->_request_failed_error( $refused, 'request' );
  is( $err->kind, 'transport', 'a refused redirect: kind transport' );
  is( $err->is_retryable, 0, '... not retryable' );
  is( $err->status, 302, '... the 3xx the server sent stays the status' );
  like( "$err", qr/\ALangertha::Engine::OpenAI request failed: 302 Found\z/, '... the text it always had' );
  my $plain = HTTP::Response->new( 307, 'Temporary Redirect', [ Location => '/x' ], '' );
  is( $e->_request_failed_error( $plain, 'request' )->kind, 'unknown',
    'a 3xx nobody refused (a POST is never followed) keeps the rules\' kind' );
}

# --- Langertha::Chat and the plugin hook (ADR 0028) ------------------------------

{
  package Test::FailRecorder;
  use Moose;
  extends 'Langertha::Plugin';
  has failed => ( is => 'ro', default => sub { [] } );
  sub plugin_llm_call_failed { my ( $self, $error ) = @_; push @{ $self->failed }, $error; return Future->done }
  __PACKAGE__->meta->make_immutable;
}
for my $backend ( $HAVE_NAHTTP ? 'nahttp' : (), 'sync' ) {
  my $chat = Langertha::Chat->new( engine => engine( $backend, "$refused_base/v1" ), plugins => ['+Test::FailRecorder'] );
  my ($rec) = @{ $chat->plugin_instances };
  my $f = $chat->simple_chat_f('hi');
  is_transport( "$backend: Langertha::Chat simple_chat_f, refused", $f, retryable => 1,
    more => sub { is( refaddr( $rec->failed->[0] ), refaddr( $_[0] ), 'plugin_llm_call_failed got the same object' ) } );
}

# --- the public hook keeps its contract -----------------------------------------

SKIP: {
  skip 'Net::Async::HTTP not installed', 1 unless $HAVE_NAHTTP;
  my $f = drive( engine( 'nahttp', "$hang_base/v1" )->async_request_f(
    HTTP::Request->new( GET => "$hang_base/v1/models" ) ) );
  is( ( $f->failure )[1], 'timeout', 'async_request_f still fails with the raw text and its category' );
  ok( !ref scalar $f->failure, '... a plain string, not a Langertha::Error' );
}

# --- cancelling still cancels ------------------------------------------------------

SKIP: {
  skip 'Net::Async::HTTP not installed', 1 unless $HAVE_NAHTTP;
  my @inner;
  no warnings 'redefine';
  my $orig = \&Net::Async::HTTP::do_request;
  local *Net::Async::HTTP::do_request = sub { my $f = $orig->(@_); push @inner, $f; $f };
  my $e = engine( 'nahttp', "$hang_base/v1", user_agent_timeout => 30 );
  my $f = $e->chat_f(@msg);
  $loop->delay_future( after => 0.2 )->get;
  ok( !$f->is_ready, 'chat_f is pending against a server that never answers' );
  $f->cancel;
  ok( $f->is_cancelled, 'cancelling it cancels the call' );
  ok( @inner && $inner[0]->is_cancelled, '... and the request in flight' );
}

# --- a provider 500 that carries LWP's marker header is a provider 500 ---------
#
# k454 review: a server can send any header. A real 500 with Client-Warning:
# Internal response was read as LWP's own error: kind transport, no status, no
# body. A response read off a connection has the protocol of its status line
# (and on LWP a Client-Peer); one LWP made up has neither.

for my $backend ( $HAVE_NAHTTP ? 'nahttp' : (), 'sync' ) {
  my $f = drive( engine( $backend, "$base/fake500/v1" )->chat_f(@msg) );
  my $err = eval { $f->get; 1 } ? undef : $@;
  subtest "$backend: a provider 500 with Client-Warning: Internal response" => sub {
    ok( blessed($err) && $err->isa('Langertha::Error'), 'a Langertha::Error' ) or return;
    is( $err->status, 500, 'status 500' );
    ok( $err->has_response, 'the response is kept' );
    like( $err->body, qr/the model crashed/, 'the body is kept' );
    is( $err->provider_message, 'the model crashed', 'the provider message' );
    is( $err->kind, 'unknown', 'kind by the rules, not transport' );
    ok( $err->is_retryable, 'a 500 is retryable by the rules' );
    is( $err->category, undef, 'no transport category' );
  };
}
{
  my $err = eval { engine( 'sync', "$base/fake500/v1" )->simple_chat('hi'); 1 } ? undef : $@;
  is( $err && $err->status, 500, 'sync simple_chat: the same provider 500' );
  is( $err && $err->kind, 'unknown', '... kind by the rules, not transport' );
}
{
  my $e = engine( 'sync', "$base/v1" );
  my $made_up = HTTP::Response->new( 500, "Can't connect to x:1 (Connection refused)",
    [ 'Client-Warning' => 'Internal response' ], "Can't connect\n" );
  is( $e->_request_failed_error( $made_up, 'request' )->kind, 'transport',
    'one LWP made up (no protocol, no Client-Peer) stays transport' );
  $made_up->protocol('HTTP/1.1');
  is( $e->_request_failed_error( $made_up, 'request' )->kind, 'unknown', '... with a protocol it is a server\'s' );
  $made_up->protocol(undef);
  $made_up->header( 'Client-Peer' => '127.0.0.1:1' );
  is( $e->_request_failed_error( $made_up, 'request' )->kind, 'unknown', '... with a Client-Peer too' );
}

# --- the same failure, the same kind / category / is_retryable on both backends --
#
# k454 review: knarr maps category timeout to a 504, so a timeout must say so on
# the sync backend too. LWP's texts are read where they name the cause without
# doubt (Net::HTTP's "read timeout"); a refused connection and a TLS failure
# have no category on Net::Async::HTTP either.

SKIP: {
  skip 'Net::Async::HTTP not installed: no parity to check', 1 unless $HAVE_NAHTTP;
  my $tls_base = eval {
    require Test::LocalTLSDaemon;
    require IO::Async::SSL;
    my $tls = Test::LocalTLSDaemon->start( names => ['right.invalid'],
      handler => sub { HTTP::Response->new( 200, 'OK', [], '{}' ) } );
    our $TLS_KEEP = $tls;
    'https://127.0.0.1:' . $tls->port;
  };
  my @causes = (
    [ 'refused',                     sub { $_[0]->( "$refused_base/v1" )->chat_f(@msg) } ],
    [ 'timeout',                     sub { $_[0]->( "$hang_base/v1" )->chat_f(@msg) } ],
    [ 'stall before the stream',     sub { $_[0]->( "$hang_base/v1" )->chat_stream_realtime_f(@msg) } ],
    [ 'stall inside the stream',     sub { $_[0]->( "$stall_base/v1" )->chat_stream_realtime_f(@msg) } ],
    [ 'stream cut off',              sub { $_[0]->( "$base/dropstream/v1" )->chat_stream_realtime_f(@msg) } ],
    [ 'plain body cut off',          sub { $_[0]->( "$base/dropbody/v1" )->chat_f(@msg) } ],
    [ 'Content-Length stream cut off', sub { $_[0]->( "$base/dropstreamcl/v1" )->chat_stream_realtime_f(@msg) } ],
    $tls_base ? [ 'TLS verification', sub { $_[0]->( "$tls_base/v1" )->chat_f(@msg) } ] : (),
  );
  for my $cause (@causes) {
    my ( $name, $run ) = @$cause;
    my %seen;
    for my $backend (qw( nahttp sync )) {
      my $f = drive( $run->( sub { engine( $backend, $_[0] ) } ) );
      my $err = eval { $f->get; 1 } ? undef : $@;
      $seen{$backend} = blessed($err) && $err->isa('Langertha::Error')
        ? [ $err->kind, $err->category, $err->is_retryable ? 1 : 0 ] : [ 'not an error: ' . ( $err // 'none' ) ];
    }
    is_deeply( $seen{sync}, $seen{nahttp}, "parity, $name: "
      . join( ' / ', map { $_ // 'undef' } @{ $seen{nahttp} } ) );
  }
}

# --- an injected client's own exception object -------------------------------
#
# k454 review: an injected client may fail with a Future::Exception around an
# object of its own. That object is the caller's, so it is not swallowed into
# a Langertha::Error; but the details beside it (the client's response and
# request, the request holding the key) do not ride along in the failure.

{
  package Test::ForeignError;
  sub new { bless { what => $_[1] }, $_[0] }
}
{
  package Test::ForeignClient;
  use Future;
  use HTTP::Request;
  sub new { bless {}, shift }
  sub do_request {
    my ( $self, %args ) = @_;
    my $copy = $args{request}->clone;
    return Future->fail( Test::ForeignError->new('upstream went away'), 'connect', undef, $copy );
  }
}
{
  my $e = Langertha::Engine::OpenAI->new( api_key => $KEY, model => 'm', url => 'http://x.invalid/v1',
    _async_http => Test::ForeignClient->new );
  my $f = $e->chat_f(@msg);
  my @failure = $f->failure;
  is( ref $failure[0], 'Test::ForeignError', 'the client\'s own object comes back as it is' );
  is( $failure[1], 'connect', '... with its category' );
  is( scalar @failure, 2, '... and nothing else: no response, no request' );
  my $caught = eval { $f->get; 1 } ? undef : $@;
  ok( blessed($caught) && $caught->isa('Future::Exception') && ref( $caught->message ) eq 'Test::ForeignError',
    '->get throws it inside a Future::Exception, as Future does for an object with a category' );
  is_deeply( [ $caught->details ], [], '... without details' );
  require Data::Dumper;
  local $Data::Dumper::Deparse = 0;
  unlike( Data::Dumper::Dumper( \@failure, $caught ), qr/\Q$KEY\E/, 'no key anywhere in it' );

  my $plain = Langertha::Engine::OpenAI->new( api_key => $KEY, model => 'm', url => 'http://x.invalid/v1',
    _async_http => do {
      package Test::ForeignClientNoCat;
      sub new { bless {}, shift }
      sub do_request { Future->fail( Future::Exception->new( Test::ForeignError->new('x'), undef ) ) }
      __PACKAGE__->new;
    } );
  my @bare = $plain->chat_f(@msg)->failure;
  is( scalar @bare, 1, 'without a category: the object alone' );
  is( ref $bare[0], 'Test::ForeignError', '... the client\'s own' );
}

# --- the /metrics scrape stays plain --------------------------------------------
#
# ADR 0014: a monitoring scrape, not a provider call. Its failures are croak
# texts; a body refused over response_max_bytes is the same text, not an object.

{
  require IO::Compress::Gzip;
  my $zeros = "\0" x 100_000;
  IO::Compress::Gzip::gzip( \$zeros => \my $bomb ) or die 'gzip';
  my $metrics = Test::LocalHTTPDaemon->start( sub {
    HTTP::Response->new( 200, 'OK', [ 'Content-Type' => 'text/plain', 'Content-Encoding' => 'gzip' ], $bomb );
  } );
  require Langertha::Engine::vLLM;
  my $v = Langertha::Engine::vLLM->new( url => $metrics->url . '/v1', model => 'm', response_max_bytes => 1000,
    _async_http => Langertha::Request::SyncHTTP->new( user_agent => LWP::UserAgent->new( timeout => 5 ) ) );
  my $err = eval { $v->poll_metrics; 1 } ? undef : $@;
  ok( defined $err && !ref $err, 'sync /metrics over response_max_bytes: a plain croak text' );
  like( $err, qr/\ALangertha::Engine::vLLM response body exceeds response_max_bytes \(1000\) at \S+ line \d+\.\n\z/,
    '... the text it always had' );
}

done_testing;
