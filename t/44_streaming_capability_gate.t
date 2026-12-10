#!/usr/bin/env perl
# ABSTRACT: Streaming entry points refuse when supports('streaming') is false, before any request
use strict;
use warnings;
use FindBin (); use lib "$FindBin::Bin/lib"; use Test::ConfigIsolation;  # k464: not your engine configuration
use Test2::Bundle::More;
use lib 't/lib';

# Why (karr k461, ADR 0002): the capability registry is the truth a caller
# asks, so the streaming entry points must answer the same question. The
# refusal used to ask can('chat_stream_request') instead; OpenAIResponses
# inherits that builder from Role::ResponsesCompatible while it clears the
# streaming flag, so a "refused" stream went out to the real provider (a
# dummy-key call came back 401). Every engine is checked here against a
# recording transport: the sync agent and the injected async client both
# record and answer 599 without touching the network, and the URL points at a
# closed local port as a second fence. A refusal must leave both empty.

use HTTP::Response;
use Module::Runtime qw( use_module );
use Moose::Util qw( apply_all_roles );
use Path::Tiny;
use Test::FreePort qw( free_port );
use Test::MockAsyncHTTP;
use Langertha::Chat;

{
  package RecordingUA;
  use parent 'LWP::UserAgent';
  our @SEEN;
  sub request        { push @SEEN, $_[1]; HTTP::Response->new( 599, 'recorded' ) }
  sub simple_request { push @SEEN, $_[1]; HTTP::Response->new( 599, 'recorded' ) }
}

{
  package NoStreamingCapability;
  use Moose::Role;
  around engine_capabilities => sub {
    my ( $orig, $self, @rest ) = @_;
    my $caps = $self->$orig(@rest);
    delete $caps->{streaming};
    return $caps;
  };
}

my $port = free_port();

# Each entry point, called the way a caller calls it. An _f method returns a
# Future; ->get turns its failure into a die for the eval.
my @ENTRY_POINTS = (
  [ chat_stream                   => sub { $_[0]->chat_stream('hi') } ],
  [ simple_chat_stream            => sub { $_[0]->simple_chat_stream( sub {}, 'hi' ) } ],
  [ simple_chat_stream_iterator   => sub { $_[0]->simple_chat_stream_iterator('hi') } ],
  [ simple_chat_stream_f          => sub { $_[0]->simple_chat_stream_f('hi')->get } ],
  [ simple_chat_stream_realtime_f => sub { $_[0]->simple_chat_stream_realtime_f( undef, 'hi' )->get } ],
  [ chat_stream_realtime_f        => sub { $_[0]->chat_stream_realtime_f( messages => ['hi'] )->get } ],
  [ 'Chat->simple_chat_stream'    => sub {
      Langertha::Chat->new( engine => $_[0] )->simple_chat_stream( sub {}, 'hi' ) } ],
  [ 'Chat->simple_chat_stream_realtime_f' => sub {
      Langertha::Chat->new( engine => $_[0] )->simple_chat_stream_realtime_f( undef, 'hi' )->get } ],
);
my %RETURNS_FUTURE = map { $_ => 1 } qw(
  simple_chat_stream_f simple_chat_stream_realtime_f chat_stream_realtime_f
  Chat->simple_chat_stream_realtime_f
);

# A fresh engine per call, on the recording transport. Engines without a
# default model get one; a keyless self-hosted engine takes no api_key.
sub build_engine {
  my ( $class, $mock, @roles ) = @_;
  my %args = (
    url              => 'http://127.0.0.1:'.$port.'/v1',
    api_key          => 'dummy',
    langfuse_enabled => 0,
    _async_http      => $mock,
    user_agent       => RecordingUA->new,
  );
  $args{model} = 'test-model'
    unless eval { $class->new(%args)->chat_model; 1 };
  my $engine = eval { $class->new(%args) }
    // do { delete $args{api_key}; $class->new(%args) };
  apply_all_roles( $engine, @roles ) if @roles;
  return $engine;
}

# Runs one entry point; returns ( requests attempted, error or undef ).
sub run_entry_point {
  my ( $class, $code, @roles ) = @_;
  my $mock   = Test::MockAsyncHTTP->new( responses => [ { status => 599, content => 'x' } ] );
  my $engine = build_engine( $class, $mock, @roles );
  @RecordingUA::SEEN = ();
  my $ok = eval { $code->($engine); 1 };
  return ( $mock->request_count + scalar @RecordingUA::SEEN, $ok ? undef : $@ );
}

sub check_engine {
  my ( $class, @roles ) = @_;
  my $streams = build_engine( $class, Test::MockAsyncHTTP->new, @roles )->supports('streaming');
  my $name = $class =~ s/\ALangertha::Engine:://r;
  $name .= ' + '.join( ',', @roles ) if @roles;
  for my $entry (@ENTRY_POINTS) {
    my ( $method, $code ) = @$entry;
    my ( $sent, $error ) = run_entry_point( $class, $code, @roles );
    if ($streams) {
      if ( $method eq 'chat_stream' ) {
        ok( !defined $error && !$sent, "$name $method builds the request without sending" )
          or diag $error;
      }
      else {
        is( $sent, 1, "$name $method reaches the transport" ) or diag $error;
      }
    }
    else {
      is( $sent, 0, "$name $method attempts no request" );
      # A role applied at runtime reblesses into an anonymous subclass, and
      # the message names the engine's own class.
      my $named = @roles ? qr/Moose::Meta::Class::__ANON__::SERIAL::\d+/ : qr/\Q$class\E/;
      like( $error // '', qr/\A$named does not support streaming at /,
        "$name $method refuses with the streaming message" );
    }
  }
  return $streams;
}

my @engines = sort map { 'Langertha::Engine::'.$_->basename('.pm') }
  path('lib/Langertha/Engine')->children(qr/\.pm\z/);

subtest 'every chat engine: the flag decides, on every entry point' => sub {
  my %refused;
  for my $class (@engines) {
    use_module($class);
    next unless $class->does('Langertha::Role::Chat');
    $refused{$class} = 1 unless check_engine($class);
  }
  # The engines that do not stream today. A new row here is a decision, not
  # a side effect: the test names them so a flag change shows up.
  is_deeply( [ sort keys %refused ],
    [ 'Langertha::Engine::AKI', 'Langertha::Engine::OpenAIResponses' ],
    'AKI and OpenAIResponses are the engines without streaming' );
};

subtest 'OpenAIResponses: a refused _f call is a failed Future, not a sync croak' => sub {
  my $class = 'Langertha::Engine::OpenAIResponses';
  for my $method (qw( simple_chat_stream_f simple_chat_stream_realtime_f chat_stream_realtime_f )) {
    my $mock   = Test::MockAsyncHTTP->new;
    my $engine = build_engine( $class, $mock );
    my $f = eval {
      $method eq 'chat_stream_realtime_f'        ? $engine->chat_stream_realtime_f( messages => ['hi'] )
      : $method eq 'simple_chat_stream_realtime_f' ? $engine->simple_chat_stream_realtime_f( undef, 'hi' )
      :                                              $engine->simple_chat_stream_f('hi')
    };
    ok( $f && $f->isa('Future') && $f->is_failed, "$method returns a failed Future" );
    my ($failure) = $f ? $f->failure : ();
    ok( !ref $failure, "$method fails with a plain message, not a Langertha::Error" );
    like( $failure // '', qr/\A\Q$class\E does not support streaming at /, "$method failure text" );
    is( $mock->request_count, 0, "$method attempts no request" );
  }
  my $chat = Langertha::Chat->new( engine => build_engine( $class, Test::MockAsyncHTTP->new ) );
  my $f = eval { $chat->simple_chat_stream_realtime_f( undef, 'hi' ) };
  ok( $f && $f->is_failed, 'Chat->simple_chat_stream_realtime_f returns a failed Future' );
};

subtest 'the registry is the gate: a role clearing streaming makes OpenAI refuse' => sub {
  my $class = 'Langertha::Engine::OpenAI';
  ok( build_engine( $class, Test::MockAsyncHTTP->new )->supports('streaming'),
    'OpenAI streams by default' );
  ok( !check_engine( $class, 'NoStreamingCapability' ),
    'with the role applied at runtime, supports(streaming) is false and every entry point refuses' );
};

# The low-level path: a caller builds the request with the public
# chat_stream_request and runs it with execute_streaming_request (sync) or
# the async runner behind chat_stream_realtime_f. Both execution doors check
# the registry too, so an engine without streaming cannot be made to send one.
subtest 'OpenAIResponses: the low-level execution path refuses as well' => sub {
  my $class = 'Langertha::Engine::OpenAIResponses';

  my $mock   = Test::MockAsyncHTTP->new;
  my $engine = build_engine( $class, $mock );
  @RecordingUA::SEEN = ();
  my $request = $engine->chat_stream_request( [ { role => 'user', content => 'hi' } ] );
  ok( !eval { $engine->execute_streaming_request($request); 1 },
    'execute_streaming_request croaks' );
  like( $@, qr/\A\Q$class\E does not support streaming at /, 'with the streaming message' );
  is( scalar @RecordingUA::SEEN, 0, 'and attempts no request' );

  my $f = eval { $engine->_stream_request_realtime_f($request) };
  ok( $f && $f->is_failed, 'the async runner returns a failed Future' );
  like( ( $f ? $f->failure : '' ) // '', qr/\A\Q$class\E does not support streaming at /,
    'with the streaming message' );
  is( $mock->request_count, 0, 'and attempts no request' );
};

# can('chat_stream_request') is the second half of the gate: composing
# Role::Streaming turns the flag on, but the role does not require a request
# builder. Such an engine must get the refusal, not "Can't locate object
# method". AKI (chat, no builder) with the streaming role applied is one.
{
  package BuilderlessStreamer;
  use Moose;
  extends 'Langertha::Engine::AKI';
  sub stream_format      { 'sse' }
  sub parse_stream_chunk { return }
  with 'Langertha::Role::Streaming';
  __PACKAGE__->meta->make_immutable;
}

subtest 'flag on but no request builder: every entry point refuses' => sub {
  my $engine = build_engine( 'BuilderlessStreamer', Test::MockAsyncHTTP->new );
  ok( $engine->supports('streaming'), 'the flag is on' );
  ok( !$engine->can('chat_stream_request'), 'and there is no chat_stream_request' );
  for my $entry (@ENTRY_POINTS) {
    my ( $method, $code ) = @$entry;
    my ( $sent, $error ) = run_entry_point( 'BuilderlessStreamer', $code );
    is( $sent, 0, "$method attempts no request" );
    like( $error // '', qr/\ABuilderlessStreamer does not support streaming at /,
      "$method refuses with the streaming message" );
  }
};

done_testing;
