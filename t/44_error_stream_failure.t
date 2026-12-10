#!/usr/bin/env perl
# ABSTRACT: a failure in the middle of chat_stream_realtime_f reaches the caller as the Langertha::Error itself, not inside a Future::Exception (karr k454)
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
use HTTP::Response;
use JSON::MaybeXS;
use LWP::UserAgent;
use Scalar::Util qw( blessed refaddr );
use Time::HiRes ();
use Test::LocalHTTPDaemon;
use Langertha::Chat;
use Langertha::Request::SyncHTTP;
use Langertha::Engine::Anthropic;
use Langertha::Engine::OpenAI;

# Why (karr k454, ADR 0042): an error event inside an open stream became a
# Langertha::Error in phase 1, but the stream's Future failed with it plus the
# category http, the stream's response and its request. Future's ->get (and
# await, which calls it) rethrows every failure with more than one element as
# a Future::Exception, so the caller caught a Future::Exception whose ->message
# was the error: `$@->isa('Langertha::Error')` was false here, unlike every
# other _f path, and the request in the failure carried the API key. Now the
# stream fails with the exception alone: the caller catches the
# Langertha::Error itself (category http on it), on Net::Async::HTTP and on
# the sync LWP fallback, through Langertha::Chat and its failure hook too. An
# exception of the caller's own (a chunk_callback that dies) comes back as it
# is, not wrapped either.

BEGIN {
  package Test::StreamFailRecorder;
  use Moose;
  extends 'Langertha::Plugin';
  has failed => ( is => 'ro', default => sub { [] } );
  sub plugin_llm_call_failed { my ( $self, $error ) = @_; push @{ $self->failed }, $error; return Future->done }
  __PACKAGE__->meta->make_immutable;
}

my $HAVE_NAHTTP = eval { require Net::Async::HTTP; require IO::Async::Loop; 1 };
my $loop = $HAVE_NAHTTP ? IO::Async::Loop->new : undef;
my $json = JSON::MaybeXS->new( utf8 => 1, canonical => 1 );

sub sse { ( $_[1] ? "event: $_[1]\n" : '' ) . 'data: ' . $json->encode( $_[0] ) . "\n\n" }
my $chunk_one = sse( { choices => [ { index => 0, delta => { content => 'one' } } ] } );
my $openai_error = sse( { error => { message => 'upstream boom', type => 'server_error', code => 'server_error' } } );
my $anthropic_stream = sse( { type => 'message_start', message => { id => 'm', type => 'message', role => 'assistant',
    content => [], model => 'claude-x', usage => { input_tokens => 1, output_tokens => 0 } } }, 'message_start' )
  . sse( { type => 'content_block_start', index => 0, content_block => { type => 'text', text => '' } }, 'content_block_start' )
  . sse( { type => 'content_block_delta', index => 0, delta => { type => 'text_delta', text => 'one' } }, 'content_block_delta' )
  . sse( { type => 'error', error => { type => 'overloaded_error', message => 'Overloaded' } }, 'error' );

my $done = sse( { choices => [ { index => 0, delta => {}, finish_reason => 'stop' } ] } ) . "data: [DONE]\n\n";

# Each part in a chunk of its own, a moment apart, so the client reads (and
# delivers) the first event before the error arrives.
my $server = Test::LocalHTTPDaemon->start( sub {
  my ($request) = @_;
  my $path = $request->uri->path;
  my @parts = $path =~ m{^/anthropic/} ? ($anthropic_stream)
    : $path =~ m{^/ok/} ? ( $chunk_one, $done )
    : ( $chunk_one, $openai_error );
  my $sent = 0;
  return HTTP::Response->new( 200, 'OK', [ 'Content-Type' => 'text/event-stream' ], sub {
    return '' unless @parts;
    Time::HiRes::sleep(0.2) if $sent++;
    return shift @parts;
  } );
} );
my $base = $server->url;

sub backend_args {
  my ($backend) = @_;
  return $backend eq 'sync'
    ? ( _async_http => Langertha::Request::SyncHTTP->new( user_agent => LWP::UserAgent->new( timeout => 5 ) ) )
    : ();
}

sub openai {
  my ( $backend, %args ) = @_;
  return Langertha::Engine::OpenAI->new( api_key => 'sk-SECRET-k454', model => 'gpt-x', url => "$base/v1",
    backend_args($backend), %args );
}

sub drive {
  my ($f) = @_;
  return $f if $f->is_ready || !$loop;
  my $cap = $loop->delay_future( after => 10 );
  $loop->await( Future->wait_any( $f->without_cancel, $cap ) );
  $cap->cancel unless $cap->is_ready;
  return $f;
}

async sub awaited { my ($f) = @_; my $ok = eval { await $f; 1 }; return $ok ? undef : $@ }

my @msg = ( messages => [ { role => 'user', content => 'hi' } ] );

for my $backend ( $HAVE_NAHTTP ? 'nahttp' : (), 'sync' ) {
  subtest "$backend: an SSE error event after a chunk" => sub {
    my @seen;
    my $f = drive( openai($backend)->chat_stream_realtime_f( @msg,
      chunk_callback => sub { push @seen, $_[0]->content } ) );
    ok( $f->is_failed, 'the stream fails' );
    my $err = eval { $f->get; 1 } ? undef : $@;
    ok( blessed($err) && $err->isa('Langertha::Error'), '->get throws the Langertha::Error itself' )
      or return diag( 'got: ' . ( ref($err) || "$err" ) );
    ok( !$err->isa('Future::Exception'), '... not a Future::Exception' );
    is( refaddr( awaited($f)->get ), refaddr($err), 'await throws the same object' );
    my @failure = $f->failure;
    is( scalar @failure, 1, '->failure holds it alone' );
    is( refaddr( $failure[0] ), refaddr($err), '... the same object' );
    is( $err->category, 'http', 'the category the failure carried is on the object' );
    is( $err->what, 'stream', 'what: stream' );
    is( $err->code, 'server_error', 'the provider code' );
    ok( $err->is_retryable, 'server_error is retryable' );
    is( $err->status, undef, 'no HTTP status for an error inside a stream' );
    like( "$err", qr/\ALangertha::Engine::OpenAI stream carried an error: upstream boom \(server_error\) at \S+ line \d+\.\n\z/,
      'the text it always had' );
    is_deeply( \@seen, ['one'], 'the chunk before the error was delivered' );
  };

  subtest "$backend: Anthropic error event is classified" => sub {
    my $engine = Langertha::Engine::Anthropic->new( api_key => 'sk-ant-SECRET', model => 'claude-x',
      url => "$base/anthropic", backend_args($backend) );
    my $f = drive( $engine->chat_stream_realtime_f(@msg) );
    my $err = eval { $f->get; 1 } ? undef : $@;
    ok( blessed($err) && $err->isa('Langertha::Error'), 'a Langertha::Error' ) or return;
    is( $err->kind, 'overloaded', 'kind overloaded' );
    ok( $err->is_retryable, 'retryable' );
    like( "$err", qr/\ALangertha::Engine::Anthropic stream carried an error: Overloaded/, 'the text' );
  };

  subtest "$backend: a chunk_callback that dies" => sub {
    my $f = drive( openai( $backend, url => "$base/ok/v1" )->chat_stream_realtime_f( @msg,
      chunk_callback => sub { die "caller broke\n" } ) );
    my $err = eval { $f->get; 1 } ? undef : $@;
    is( $err, "caller broke\n", 'the caller\'s own exception comes back as it is' );
    is_deeply( [ $f->failure ], ["caller broke\n"], '... alone in the failure' );
  };

  subtest "$backend: through Langertha::Chat, plugin_llm_call_failed gets the same object" => sub {
    my $chat = Langertha::Chat->new( engine => openai($backend), plugins => ['+Test::StreamFailRecorder'] );
    my ($rec) = @{ $chat->plugin_instances };
    my $f = drive( $chat->simple_chat_stream_realtime_f( undef, 'hi' ) );
    my $err = eval { $f->get; 1 } ? undef : $@;
    ok( blessed($err) && $err->isa('Langertha::Error'), 'the caller catches the Langertha::Error' ) or return;
    is( refaddr( $rec->failed->[0] ), refaddr($err), 'the hook got the same object' );
    is( $err->category, 'http', 'category http' );
    like( "$err", qr/stream carried an error: upstream boom/, 'the text' );
  };
}

SKIP: {
  skip 'Net::Async::HTTP not installed', 1 unless $HAVE_NAHTTP;
  # Cancelling a stream still cancels the request in flight (perl 5.24 floor:
  # Future::AsyncAwait passes a cancel on to the awaited Future from there on).
  my $slow = Test::LocalHTTPDaemon->start( sub {
    my @parts = ( $chunk_one, 'SLEEP' );
    return HTTP::Response->new( 200, 'OK', [ 'Content-Type' => 'text/event-stream' ], sub {
      return '' unless @parts;
      my $next = shift @parts;
      if ( $next eq 'SLEEP' ) { sleep 20; return '' }
      return $next;
    } );
  }, keep_alive => 1 );
  my @inner;
  no warnings 'redefine';
  my $orig = \&Net::Async::HTTP::do_request;
  local *Net::Async::HTTP::do_request = sub { my $f = $orig->(@_); push @inner, $f; $f };
  my $seen = Future->new;
  my $f = Langertha::Engine::OpenAI->new( api_key => 'k', model => 'm', url => $slow->url . '/v1' )
    ->chat_stream_realtime_f( @msg, chunk_callback => sub { $seen->done unless $seen->is_ready } );
  $loop->await( Future->wait_any( $seen, $loop->delay_future( after => 10 ) ) );
  ok( $seen->is_ready, 'the first chunk arrived' );
  $f->cancel;
  ok( $f->is_cancelled, 'cancelling the stream cancels it' );
  ok( @inner && $inner[0]->is_cancelled, '... and the request in flight' );
}

done_testing;
