#!/usr/bin/env perl
# ABSTRACT: error_class - an engine throws an own Langertha::Error subclass on every failure path, and every engine derived from it does too (karr k466)
use strict;
use warnings;
use FindBin (); use lib "$FindBin::Bin/lib"; use Test::ConfigIsolation;  # k464: not your engine configuration
use Test2::Bundle::More;
use lib 't/lib';

BEGIN {
  plan skip_all => 'fork-based HTTP::Daemon test not supported on Windows' if $^O eq 'MSWin32';
}

use Future;
use HTTP::Response;
use JSON::MaybeXS;
use Moose::Util ();
use Path::Tiny;
use Scalar::Util qw( blessed );
use Test::ConfigHome qw( config_home );
use Test::FreePort qw( free_port );
use Test::LocalHTTPDaemon;

use Langertha;
use Langertha::Chat;
use Langertha::Config;
use Langertha::Embedder;
use Langertha::Engine::AKI;
use Langertha::Engine::LlamaCpp;
use Langertha::Engine::LMStudio;
use Langertha::Engine::Ollama;
use Langertha::Engine::OpenAI;
use Langertha::Engine::Virtual;
use Langertha::Plugin::OTel;
use Langertha::Request::SyncHTTP;
use Langertha::Virtual::Rules qw( answer error );

# Why (karr k466, ADR 0042 k460 Update 3): the engine configuration has no
# errors section; classification is customised by subclassing
# Langertha::Error and overriding classification_rules. Until now an engine
# could be made to throw that subclass only through the private _error_class
# hook. error_class is the public way: a constructor argument naming a loaded
# subclass, checked at construction (its rules too), used wherever the engine
# builds its error (non-2xx, an error in a 200 body, in an open stream, a 200
# that is no usable answer, a request that got no answer, the model probe,
# Langertha::Chat), and carried to every engine derived from it (clones,
# ->whisper, ->openai, config-only engines, runtime-applied roles). The
# subclass changes the classification hints only: its text stays the base
# class's text for the same failure (the k389 promise).

# Never the real configuration directory.
my $home = config_home();
local $ENV{HOME}            = "$home";
local $ENV{XDG_CONFIG_HOME} = "$home/.config";
Langertha::Config->clear_cache;

BEGIN {
  # Flips the default hints: a 500 is overloaded and not retryable (default:
  # unknown, retryable); a failure inside a 200 (in a body, in an open stream,
  # a 200 that is no usable answer) is overloaded and retryable (default:
  # unknown, not retryable).
  package Test::K466::Error;
  use Moose;
  extends 'Langertha::Error';
  sub classification_rules {
    my ( $self ) = @_;
    return $self->compile_rules( {
      kind      => [ { match => { status => [ 200, 500 ] }, kind => 'overloaded' } ],
      retryable => [
        { match => { status => 500 }, retryable => 0 },
        { match => { status => 200 }, retryable => 1 },
      ],
    } );
  }
  sub is_mine { 'mine' }
  __PACKAGE__->meta->make_immutable;

  # A rule that does not compile.
  package Test::K466::BrokenError;
  use Moose;
  extends 'Langertha::Error';
  sub classification_rules {
    my ( $self ) = @_;
    return $self->compile_rules( { kind => [ { match => { bogus => 1 }, kind => 'quota' } ] } );
  }
  __PACKAGE__->meta->make_immutable;

  # Not a Langertha::Error.
  package Test::K466::Other;
  use Moose;
  __PACKAGE__->meta->make_immutable;

  # Loaded, but neither a class with new nor a Langertha::Error.
  package Test::K466::Plain;
  sub hello { 1 }

  # A sibling that overrode the private hook before error_class existed.
  package Test::K466::HookEngine;
  use Moose;
  extends 'Langertha::Engine::Virtual';
  sub _error_class { 'Test::K466::Error' }
  __PACKAGE__->meta->make_immutable;

  package Test::K466::FailRecorder;
  use Moose;
  extends 'Langertha::Plugin';
  has failed => ( is => 'ro', default => sub { [] } );
  sub plugin_llm_call_failed { my ( $self, $error ) = @_; push @{ $self->failed }, $error; return Future->done }
  __PACKAGE__->meta->make_immutable;
}

my $MINE = 'Test::K466::Error';
my $BASE = 'Langertha::Error';
my $json = JSON::MaybeXS->new( utf8 => 1, canonical => 1 );

sub sse { 'data: ' . $json->encode( $_[0] ) . "\n\n" }

my $server = Test::LocalHTTPDaemon->start( sub {
  my ($request) = @_;
  my $path = $request->uri->path;
  my $body = eval { $json->decode( $request->content ) } // {};
  my $text = ref $body->{messages} eq 'ARRAY' ? ( $body->{messages}[-1]{content} // '' ) : '';
  my $json_response = sub { HTTP::Response->new( $_[0], $_[1], [ 'Content-Type' => 'application/json' ], $_[2] ) };
  return $json_response->( 500, 'Internal Server Error', '{"error":{"message":"down"}}' )
    if $path =~ m{/(?:embeddings|audio/transcriptions|props|images/generations)\z} || $text eq 'fail500';
  return $json_response->( 200, 'OK', '{"error":{"message":"the backend failed"}}' ) if $text eq 'inbody';
  return $json_response->( 200, 'OK', 'this is not json' ) if $text eq 'notjson';
  return $json_response->( 200, 'OK', '{"id":"x","choices":[]}' ) if $text eq 'nochoices';
  if ( $text eq 'stream' ) {
    return HTTP::Response->new( 200, 'OK', [ 'Content-Type' => 'text/event-stream' ],
      sse( { choices => [ { index => 0, delta => { content => 'one' } } ] } )
      . sse( { error => { message => 'the stream broke' } } ) );
  }
  return HTTP::Response->new( 404, 'Not Found', [], '' );
} );
my $base = $server->url . '/v1';
my $refused = 'http://127.0.0.1:' . free_port() . '/v1';

sub openai {
  my ( $url, %args ) = @_;
  return Langertha::Engine::OpenAI->new( api_key => 'sk-test-k466', model => 'gpt-test', url => $url,
    user_agent_timeout => 2,
    _async_http => Langertha::Request::SyncHTTP->new( user_agent =>
      LWP::UserAgent->new( agent => 'k466', timeout => 2 ) ),
    %args );
}

sub virtual {
  my ( %args ) = @_;
  return Langertha::Engine::Virtual->new( langfuse_enabled => 0,
    rules => [ 'boom' => error( 500, 'upstream down' ) ], fallback => answer('fine'), %args );
}

# Runs $call once with the base class and once with the subclass, from one
# line, so the texts (with their " at FILE line N.") are comparable.
sub both {
  my ( $make, $call ) = @_;
  my %error;
  for my $class ( $BASE, $MINE ) {
    my $engine = $make->( error_class => $class );
    $error{$class} = eval { $call->($engine); 1 } ? undef : $@;
  }
  return @error{ $BASE, $MINE };
}

# The subclass contract on one failure path.
sub is_mine {
  my ( $name, $base_error, $mine, %want ) = @_;
  subtest $name => sub {
    ok( blessed($base_error) && ref $base_error eq $BASE, 'the default engine throws a Langertha::Error' )
      or diag( 'got: ' . ( ref($base_error) || $base_error // 'no error' ) );
    is( ref $mine, $MINE, 'error_class: ref $@ is the subclass' )
      or return diag( 'got: ' . ( ref($mine) || $mine // 'no error' ) );
    is( "$mine", "$base_error", 'the text is byte-identical to the base class for the same failure' );
    is( $mine->is_mine, 'mine', 'a method of the subclass works on the error' );
    is( $base_error->kind, $want{base_kind}, "base kind $want{base_kind}" );
    is( $base_error->is_retryable, $want{base_retryable}, "base is_retryable $want{base_retryable}" );
    is( $mine->kind, $want{kind}, "subclass kind $want{kind}" );
    is( $mine->is_retryable, $want{retryable}, "subclass is_retryable $want{retryable}" );
  };
}

# --- the attribute -------------------------------------------------------------

subtest 'error_class: default, accepted, refused' => sub {
  my $engine = virtual();
  is( $engine->error_class, 'Langertha::Error', 'default Langertha::Error' );
  is( $engine->_error_class, 'Langertha::Error', '_error_class follows the attribute' );
  my $mine = virtual( error_class => $MINE );
  is( $mine->error_class, $MINE, 'a loaded subclass is accepted' );
  is( $mine->_error_class, $MINE, '_error_class returns it' );

  my $unloaded = 'Test::K466::NeverLoaded';
  ok( !eval { virtual( error_class => $unloaded ); 1 }, 'an unloaded class is refused' );
  like( $@, qr/error_class 'Test::K466::NeverLoaded' is not loaded; load it \(use Test::K466::NeverLoaded;\) before/,
    '... saying to load it first' );
  ok( !$INC{'Test/K466/NeverLoaded.pm'}, '... and nothing was loaded' );
  ok( !eval { virtual( error_class => 'Test::K466::Other' ); 1 }, 'a class that is no Langertha::Error is refused' );
  like( $@, qr/error_class 'Test::K466::Other' is not a subclass of Langertha::Error/, '... with that reason' );
  ok( !eval { virtual( error_class => 'Test::K466::Plain' ); 1 }, 'a loaded package without new, no Langertha::Error' );
  like( $@, qr/error_class 'Test::K466::Plain' is not a subclass of Langertha::Error/, '... is not called unloaded' );
  ok( !eval { virtual( error_class => [] ); 1 }, 'a reference is refused' );
  for my $name ( '', 'My Error', '1Error', 'My::Error;' ) {
    ok( !eval { virtual( error_class => $name ); 1 }, "'$name' is refused" );
    like( $@, qr/error_class '\Q$name\E' is not a class name/, '... as no class name' );
  }

  # The croak names the line that built the engine, not a Moose internal.
  my $line = __LINE__; eval { Langertha::Engine::Virtual->new( error_class => 'Test::K466::Other' ) };
  like( $@, qr/ at \Q${\ __FILE__}\E line $line\.\n\z/, 'the croak is at the caller of ->new' );

  # Decided at construction: a rule that does not compile fails the engine,
  # with the rule's own error, not the first failed call.
  Langertha::Error->clear_rule_cache;
  ok( !eval { virtual( error_class => 'Test::K466::BrokenError' ); 1 }, 'a subclass whose rules do not compile is refused' );
  like( $@, qr/error_class 'Test::K466::BrokenError'.*rules: kind rule 1 has an unknown match key 'bogus'/s,
    '... with the rule error' );
};

subtest 'a subclass that overrides the private _error_class keeps working' => sub {
  my $engine = Test::K466::HookEngine->new( langfuse_enabled => 0, rules => [ 'boom' => error( 500, 'x' ) ] );
  eval { $engine->simple_chat('boom') };
  is( ref $@, $MINE, 'the overridden hook decides' );
};

# --- every failure path ----------------------------------------------------------

is_mine( 'non-2xx, sync (Virtual)', both( \&virtual, sub { $_[0]->simple_chat('boom') } ),
  base_kind => 'unknown', base_retryable => 1, kind => 'overloaded', retryable => 0 );
is_mine( 'non-2xx, simple_chat_f (Virtual)', both( \&virtual, sub { $_[0]->simple_chat_f('boom')->get } ),
  base_kind => 'unknown', base_retryable => 1, kind => 'overloaded', retryable => 0 );
is_mine( 'non-2xx, chat_f (daemon)', both( sub { openai( $base, @_ ) },
    sub { $_[0]->chat_f( messages => [ { role => 'user', content => 'fail500' } ] )->get } ),
  base_kind => 'unknown', base_retryable => 1, kind => 'overloaded', retryable => 0 );
is_mine( 'error inside a 200 body', both( sub { openai( $base, @_ ) }, sub { $_[0]->simple_chat('inbody') } ),
  base_kind => 'unknown', base_retryable => 0, kind => 'overloaded', retryable => 1 );
is_mine( 'error inside an open stream', both( sub { openai( $base, @_ ) },
    sub { $_[0]->simple_chat_stream( sub { }, 'stream' ) } ),
  base_kind => 'unknown', base_retryable => 0, kind => 'overloaded', retryable => 1 );
is_mine( 'a 200 that is not JSON', both( sub { openai( $base, @_ ) }, sub { $_[0]->simple_chat('notjson') } ),
  base_kind => 'unknown', base_retryable => 0, kind => 'overloaded', retryable => 1 );
is_mine( 'a 200 without choices', both( sub { openai( $base, @_ ) }, sub { $_[0]->simple_chat('nochoices') } ),
  base_kind => 'unknown', base_retryable => 0, kind => 'overloaded', retryable => 1 );
is_mine( 'embedding non-2xx', both( sub { openai( $base, @_ ) }, sub { $_[0]->simple_embedding('x') } ),
  base_kind => 'unknown', base_retryable => 1, kind => 'overloaded', retryable => 0 );
is_mine( 'image generation non-2xx', both( sub { openai( $base, @_ ) }, sub { $_[0]->simple_image('x') } ),
  base_kind => 'unknown', base_retryable => 1, kind => 'overloaded', retryable => 0 );
is_mine( 'model probe non-2xx', both( sub { Langertha::Engine::LlamaCpp->new( url => $base, @_ ) },
    sub { $_[0]->probe_model_capabilities_f->get } ),
  base_kind => 'unknown', base_retryable => 1, kind => 'overloaded', retryable => 0 );

# A request without an answer is kind transport, decided by the builder from
# its cause, never by the rules (ADR 0042, k454 Update 5): the subclass is
# thrown, its rules do not apply.
subtest 'transport failure (connection refused): the subclass, kind transport' => sub {
  my ( $base_error, $mine ) = both( sub { openai( $refused, @_ ) }, sub { $_[0]->simple_chat_f('hi')->get } );
  is( ref $base_error, $BASE, 'base class by default' );
  is( ref $mine, $MINE, 'error_class: the subclass' );
  is( "$mine", "$base_error", 'the same text' );
  is( $mine->kind, 'transport', 'kind transport, not from the rules' );
  is( $mine->is_retryable, $base_error->is_retryable, 'is_retryable from the cause, as for the base class' );
};

SKIP: {
  skip 'Net::Async::HTTP not installed', 1
    unless eval { require Net::Async::HTTP; require IO::Async::Loop; 1 };
  subtest 'transport failure on Net::Async::HTTP' => sub {
    my $engine = Langertha::Engine::OpenAI->new( api_key => 'sk-test-k466', model => 'gpt-test', url => $refused,
      error_class => $MINE );
    my $f = $engine->chat_f( messages => [ { role => 'user', content => 'hi' } ] );
    my $loop = $engine->async_loop;
    $loop->await( Future->wait_any( $f->without_cancel, $loop->delay_future( after => 10 ) ) ) if $loop;
    my $err = eval { $f->get; 1 } ? undef : $@;
    is( ref $err, $MINE, 'the subclass' );
    is( eval { $err->kind }, 'transport', 'kind transport' );
  };
}

# --- the wrappers, the hooks, the trace -----------------------------------------

subtest 'Langertha::Chat: the failure hook and the OTel span see the subclass' => sub {
  my %seen;
  for my $class ( $BASE, $MINE ) {
    my $chat = Langertha::Chat->new( engine => virtual( error_class => $class ), plugins => [
      '+Test::K466::FailRecorder',
      OTel => { endpoint => 'http://127.0.0.1:' . free_port() . '/v1/traces', headers => {} },
    ] );
    my ($otel) = grep { $_->isa('Langertha::Plugin::OTel') } @{ $chat->plugin_instances };
    my ($recorder) = grep { $_->isa('Test::K466::FailRecorder') } @{ $chat->plugin_instances };
    my $error = eval { $chat->simple_chat('boom'); 1 } ? undef : $@;
    my $spans = $json->decode( $otel->_otlp->to_json( $otel->_batch ) )->{resourceSpans}[0]{scopeSpans}[0]{spans};
    my %attr = map { $_->{key} => $_->{value} } @{ $spans->[-1]{attributes} };
    $seen{$class} = { error => $error, hooked => $recorder->failed->[0], type => $attr{'error.type'} };
  }
  is( ref $seen{$MINE}{error}, $MINE, 'the caller gets the subclass' );
  is( ref $seen{$MINE}{hooked}, $MINE, 'plugin_llm_call_failed gets the subclass' );
  is( $seen{$MINE}{hooked}, $seen{$MINE}{error}, '... the same object' );
  is( $seen{$MINE}{error}->kind, 'overloaded', 'classified by the subclass' );
  is_deeply( $seen{$MINE}{type}, $seen{$BASE}{type}, 'error.type is what the base class gives (the status), not the class name' );
  is_deeply( $seen{$MINE}{type}, { stringValue => '500' }, '... 500' );
};

subtest 'Langertha::Embedder: the engine class' => sub {
  my $embedder = Langertha::Embedder->new( engine => openai( $base, error_class => $MINE ) );
  eval { $embedder->simple_embedding('x') };
  is( ref $@, $MINE, 'the subclass' );
};

# --- it follows the engine -------------------------------------------------------

subtest 'derived engines carry error_class' => sub {
  my $engine = openai( $base, error_class => $MINE );
  is( $engine->meta->clone_object($engine)->error_class, $MINE, 'clone_object (the per-request model probe)' );
  is( $engine->whisper->error_class, $MINE, '->whisper' );
  my $audio = Path::Tiny->tempfile( SUFFIX => '.mp3' );
  $audio->spew_raw('ID3');
  eval { $engine->whisper->simple_transcription("$audio") };
  is( ref $@, $MINE, '->whisper throws the subclass' );

  my $ollama = Langertha::Engine::Ollama->new( url => 'http://127.0.0.1:1', model => 'm', error_class => $MINE );
  is( $ollama->openai->error_class, $MINE, 'Ollama->openai' );
  my $lmstudio = Langertha::Engine::LMStudio->new( url => 'http://127.0.0.1:1', model => 'm', error_class => $MINE );
  is( $lmstudio->openai->error_class, $MINE, 'LMStudio->openai' );
  is( $lmstudio->anthropic->error_class, $MINE, 'LMStudio->anthropic' );
  my $aki = Langertha::Engine::AKI->new( api_key => 'k', model => 'm', error_class => $MINE );
  is( $aki->openai( model => 'x' )->error_class, $MINE, 'AKI->openai' );
  is( $aki->anthropic( model => 'x' )->error_class, $MINE, 'AKI->anthropic' );
  is( $ollama->openai( error_class => $BASE )->error_class, $BASE, 'an explicit argument wins' );

  my $own = Langertha->engine( 'OpenAI', 'KSixSixSix', url => $base, api_key => 'k', model => 'gpt-test',
    error_class => $MINE );
  is( $own->error_class, $MINE, 'a config-only engine (Langertha->engine)' );

  my $applied = virtual( error_class => $MINE );
  Moose::Util::apply_all_roles( $applied, 'Langertha::Role::ImageInput' );
  is( $applied->error_class, $MINE, 'a runtime-applied role keeps it' );
  eval { $applied->simple_chat('boom') };
  is( ref $@, $MINE, '... and throws the subclass' );
};

# Every method of an engine class that builds another engine (a literal
# Langertha::Engine::X->new( inside a sub, POD stripped) must pass
# error_class on. The list is found in the source, so a new derived engine
# without a case here fails the test instead of being missed.
subtest 'every engine-building method of lib/Langertha/Engine carries error_class' => sub {
  my %derive = (
    'AKI::anthropic'     => sub { Langertha::Engine::AKI->new( api_key => 'k', model => 'm', @_ )->anthropic( model => 'x' ) },
    'AKI::openai'        => sub { Langertha::Engine::AKI->new( api_key => 'k', model => 'm', @_ )->openai( model => 'x' ) },
    'LMStudio::anthropic' => sub { Langertha::Engine::LMStudio->new( url => 'http://127.0.0.1:1', model => 'm', @_ )->anthropic },
    'LMStudio::openai'   => sub { Langertha::Engine::LMStudio->new( url => 'http://127.0.0.1:1', model => 'm', @_ )->openai },
    'Ollama::openai'     => sub { Langertha::Engine::Ollama->new( url => 'http://127.0.0.1:1', model => 'm', @_ )->openai },
    'OpenAI::_build_whisper' => sub { Langertha::Engine::OpenAI->new( api_key => 'k', @_ )->whisper },
  );
  my %found;
  for my $file ( sort( path('lib/Langertha/Engine')->children(qr/\.pm\z/) ) ) {
    my $source = $file->slurp_utf8;
    $source =~ s/^=[a-z].*?^=cut\b[^\n]*\n//msg;   # POD out
    $source =~ s/^__END__\n.*//ms;
    my $name = $file->basename('.pm');
    my $sub;
    for my $line ( split /\n/, $source ) {
      $sub = $1 if $line =~ /^\s*(?:async\s+)?sub\s+(\w+)/;
      next if $line =~ /^\s*#/;
      $found{"${name}::$sub"} = 1 if defined $sub && $line =~ /\bLangertha::Engine::\w+->new\(/;
    }
  }
  is_deeply( [ sort keys %found ], [ sort keys %derive ], 'the methods that build an engine from an engine' )
    or diag( 'found: ' . join( ', ', sort keys %found ) );
  for my $method ( sort keys %derive ) {
    my $derived = do { local $SIG{__WARN__} = sub { }; $derive{$method}->( error_class => $MINE ) };
    is( $derived->error_class, $MINE, "$method carries error_class" );
  }
};

done_testing;
