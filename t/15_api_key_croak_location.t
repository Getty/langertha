#!/usr/bin/env perl
# ABSTRACT: A missing API key croaks at the caller's line, not at a Moose-generated reader

use strict;
use warnings;
use FindBin (); use lib "$FindBin::Bin/lib"; use Test::ConfigIsolation;  # k464: not your engine configuration

use Test2::Bundle::More;

# karr k469. The key of a shipped engine is built lazily; a missing one
# croaked from _build_api_key, called by the attribute reader Moose generates,
# so Carp named that reader: "... at reader
# Langertha::Engine::OpenAIBase::api_key (defined at
# lib/Langertha/Role/OpenAICompatible.pm line 84) line 8." The builders now
# croak through Langertha::Config->croak_at_caller, as config-only engines and
# error_class already do, so the message names the user's line that first
# needed the key: the ->api_key read, or the chat / simple_chat / chat_f call
# that builds the request. The text before " at " is unchanged.
#
# The same holds for the croak and the warnings of api_key_from_env (a url
# moved by the environment, only the engine's legacy variable set; both key
# variables set and different), and for a croak_at_caller reached through a
# Future callback in a Langertha frame: Future frames are skipped as
# Role::Warnings::langertha_carp skips them.
#
# Offline: Test::ConfigIsolation removes every key variable, and the url is a
# closed local port; the croak comes before any request is sent. The key and
# url variables some subtests need are dummy values, set with local inside this
# file only (the pattern of t/15_config_api_key.t); every url there is
# .test.invalid and only ->api_key is read, no request is built.

use lib 't/lib';
use Test::FreePort qw( free_port );

use Future;
use Langertha::Config;
use Langertha::Engine::Anthropic;
use Langertha::Engine::AnthropicBase;
use Langertha::Engine::Gemini;
use Langertha::Engine::Ollama;
use Langertha::Engine::OpenAI;

my $file = __FILE__;
my $dead = 'http://127.0.0.1:' . free_port();

# The text before " at ". AnthropicBase is the one class that keeps
# Role::AnthropicCompatible's own _build_api_key; every shipped Anthropic-wire
# engine overrides it.
my %engine = (
  'Langertha::Engine::OpenAI'        => 'requires LANGERTHA_OPENAI_API_KEY or api_key set',      # OpenAIBase
  'Langertha::Engine::Anthropic'     => 'requires LANGERTHA_ANTHROPIC_API_KEY or api_key set',   # AnthropicBase
  'Langertha::Engine::Gemini'        => 'requires LANGERTHA_GEMINI_API_KEY or api_key set',      # Remote, own wire
  'Langertha::Engine::AnthropicBase' => 'requires api_key to be set',                            # the role's builder
);

# Each call sits on one line; the closure returns that line.
my @entry = (
  api_key       => sub { ( __LINE__, eval { $_[0]->api_key } ) },
  chat          => sub { ( __LINE__, eval { $_[0]->chat('hi') } ) },
  simple_chat   => sub { ( __LINE__, eval { $_[0]->simple_chat('hi') } ) },
  chat_f        => sub { ( __LINE__, eval { $_[0]->chat_f( messages => [ { role => 'user', content => 'hi' } ] )->get } ) },
  simple_chat_f => sub { ( __LINE__, eval { $_[0]->simple_chat_f('hi')->get } ) },
);

for my $class ( sort keys %engine ) {
  subtest $class => sub {
    for ( my $i = 0; $i < @entry; $i += 2 ) {
      my ( $name, $call ) = @entry[ $i, $i + 1 ];
      my $engine = $class->new( url => $dead, model => 'm' );
      my ($line) = $call->($engine);
      my $err = "$@";
      is( $err, "$class $engine{$class} at $file line $line.\n",
        "$name: the old text, at the calling line" );
    }
  };
}

sub warnings_of {
  my ($code) = @_;
  my @warnings;
  local $SIG{__WARN__} = sub { push @warnings, $_[0] };
  $code->();
  return \@warnings;
}

subtest 'api_key_from_env: url moved by the environment, only the legacy key' => sub {
  local $ENV{LANGERTHA_OPENAI_API_KEY}   = 'legacy-dummy';
  local $ENV{LANGERTHA_ENGINE_OPENAI_URL} = 'https://other-host.test.invalid/v1';
  my $line;
  eval { $line = __LINE__; Langertha::Engine::OpenAI->new->api_key };
  is( "$@", "Langertha::Engine::OpenAI: the url comes from LANGERTHA_ENGINE_OPENAI_URL and is not the"
    . " engine's built-in url, so LANGERTHA_OPENAI_API_KEY is not sent to it; set"
    . " LANGERTHA_ENGINE_OPENAI_API_KEY or pass api_key at $file line $line.\n",
    'a required key croaks, the old text at the calling line' );

  local $ENV{LANGERTHA_OLLAMA_API_KEY}   = 'legacy-dummy';
  local $ENV{LANGERTHA_ENGINE_OLLAMA_URL} = 'http://other-ollama.test.invalid:11434';
  my @lines;
  my $warnings = warnings_of( sub {
    for ( 1 .. 2 ) { Langertha::Engine::Ollama->new( model => 'm' )->api_key; push @lines, __LINE__ }
  } );
  is( scalar @$warnings, 2, 'an optional key warns once per engine, as before' );
  is( $warnings->[$_], "Langertha::Engine::Ollama: the url comes from LANGERTHA_ENGINE_OLLAMA_URL and is"
    . " not the engine's built-in url, so LANGERTHA_OLLAMA_API_KEY is not sent to it; set"
    . " LANGERTHA_ENGINE_OLLAMA_API_KEY or pass api_key at $file line $lines[$_].\n",
    "warning $_: the old text at the calling line" ) for 0, 1;
};

subtest 'api_key_from_env: both key variables set and different' => sub {
  local $ENV{LANGERTHA_OPENAI_API_KEY}        = 'legacy-dummy';
  local $ENV{LANGERTHA_ENGINE_OPENAI_API_KEY} = 'engine-dummy';
  my $line;
  my $warnings = warnings_of( sub { $line = __LINE__; Langertha::Engine::OpenAI->new->api_key } );
  is_deeply( $warnings, [ "Langertha::Engine::OpenAI: LANGERTHA_ENGINE_OPENAI_API_KEY and"
    . " LANGERTHA_OPENAI_API_KEY are both set and differ; LANGERTHA_ENGINE_OPENAI_API_KEY is used"
    . " at $file line $line.\n" ], 'one warning, the old text at the calling line' );
};

# A Langertha frame that croaks from inside a Future callback, as an engine
# whose key is first built after an await would.
{
  package Langertha::Test::FutureFrame;
  sub run { Future->done->then( sub { Langertha::Config->croak_at_caller('boom') } ) }
}

subtest 'croak_at_caller skips Future frames' => sub {
  my $line;
  eval { $line = __LINE__; Langertha::Test::FutureFrame->run->get };
  is( "$@", "boom at $file line $line.\n", 'the calling line, not Future\'s' );
};

done_testing;
