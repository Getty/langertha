#!/usr/bin/env perl
# ABSTRACT: API key routing - LANGERTHA_ENGINE_<NAME>_API_KEY, the legacy variables, the url rule, api_key_env

use strict;
use warnings;

use Test2::Bundle::More;
use lib 't/lib';
use Moose::Util ();
use Test::ConfigHome qw( config_home );

use Langertha::Config;
use Langertha::Engine::AKI;
use Langertha::Engine::AKIAnthropic;
use Langertha::Engine::AKIOpenAI;
use Langertha::Engine::Anthropic;
use Langertha::Engine::Gemini;
use Langertha::Engine::Groq;
use Langertha::Engine::Ollama;
use Langertha::Engine::OpenAI;
use Langertha::Engine::OpenAIBase;
use Langertha::Engine::vLLM;

# k446 phase 2: every engine reads its key through one place
# (Role::Configured::api_key_from_env). Precedence: constructor >
# LANGERTHA_ENGINE_<NAME>_API_KEY > the engine's own LANGERTHA_<NAME>_API_KEY.
# The rule that matters for safety: once the url comes from the environment
# (or a file, later) and is not the engine's built-in url, the engine's own
# variable is never sent there - otherwise whoever sets the url receives the
# provider key. And a user with no configuration and only the old variable
# must see no change at all.

my $home = config_home();
local $ENV{HOME}            = "$home";
local $ENV{XDG_CONFIG_HOME} = "$home/.config";
delete local $ENV{$_} for grep { /\ALANGERTHA_ENGINE_/ } keys %ENV;
delete local $ENV{$_} for map { "LANGERTHA_${_}_API_KEY" } qw(
  OPENAI ANTHROPIC GEMINI GROQ AKI OLLAMA VLLM FOO
);
Langertha::Config->clear_cache;

sub warnings_of (&) {
  my ($code) = @_;
  my @warnings;
  local $SIG{__WARN__} = sub { push @warnings, $_[0] };
  $code->();
  return \@warnings;
}

sub wire { $_[0]->chat('hello')->as_string }

# ----------------------------------------------------------------------
# No configuration, only the legacy variable: unchanged
# ----------------------------------------------------------------------
my @cloud = (
  [ 'Langertha::Engine::OpenAI',       'LANGERTHA_OPENAI_API_KEY' ],
  [ 'Langertha::Engine::Anthropic',    'LANGERTHA_ANTHROPIC_API_KEY' ],
  [ 'Langertha::Engine::Gemini',       'LANGERTHA_GEMINI_API_KEY' ],
  [ 'Langertha::Engine::Groq',         'LANGERTHA_GROQ_API_KEY' ],
  [ 'Langertha::Engine::AKI',          'LANGERTHA_AKI_API_KEY' ],
  [ 'Langertha::Engine::AKIOpenAI',    'LANGERTHA_AKI_API_KEY' ],
  [ 'Langertha::Engine::AKIAnthropic', 'LANGERTHA_AKI_API_KEY' ],
);
for my $case (@cloud) {
  my ( $class, $var ) = @$case;
  local $ENV{$var} = "legacy-key-for-$var";
  my $engine = $class->new( $class =~ /Groq/ ? ( model => 'llama-3.3-70b-versatile' ) : () );
  my $warnings = warnings_of { is( $engine->api_key, "legacy-key-for-$var", "$class: reads $var as before" ) };
  is_deeply( $warnings, [], '  without a warning' );
  like( wire($engine), qr/\Qlegacy-key-for-$var\E/, '  and sends it' ) unless $class eq 'Langertha::Engine::AKI';
}
for my $class (qw( Langertha::Engine::OpenAI Langertha::Engine::Anthropic Langertha::Engine::Gemini )) {
  my $ok = eval { $class->new->api_key; 1 };
  ok( !$ok, "$class: no key at all still croaks" );
  like( $@, qr/requires LANGERTHA_\w+_API_KEY or api_key set/, '  with the old message' );
}
{
  my $engine = Langertha::Engine::vLLM->new( url => 'http://vllm.test.invalid/v1' );
  is( $engine->api_key, undef, 'vLLM without a key: none, as before' );
  is( $engine->chat('hello')->header('Authorization'), undef, '  no Authorization header' );
  local $ENV{LANGERTHA_VLLM_API_KEY} = '';
  is( Langertha::Engine::vLLM->new( url => 'http://vllm.test.invalid/v1' )->api_key, '',
    '  an empty variable is passed through as it was' );
}
{
  local $ENV{LANGERTHA_OPENAI_API_KEY} = 'legacy-openai';
  is( Langertha::Engine::OpenAI->new( url => 'https://proxy.test.invalid/v1' )->api_key, 'legacy-openai',
    'a url passed to the constructor keeps the legacy key (the caller chose it)' );
  is( Langertha::Engine::OpenAI->new( api_key => 'ctor' )->api_key, 'ctor', 'a constructor api_key wins' );
}

# ----------------------------------------------------------------------
# LANGERTHA_ENGINE_<NAME>_API_KEY
# ----------------------------------------------------------------------
{
  local $ENV{LANGERTHA_ENGINE_OPENAI_API_KEY} = 'engine-openai';
  my $warnings = warnings_of {
    is( Langertha::Engine::OpenAI->new->api_key, 'engine-openai', 'LANGERTHA_ENGINE_OPENAI_API_KEY alone' );
  };
  is_deeply( $warnings, [], '  no warning' );
  local $ENV{LANGERTHA_OPENAI_API_KEY} = 'engine-openai';
  $warnings = warnings_of { Langertha::Engine::OpenAI->new->api_key };
  is_deeply( $warnings, [], 'both set to the same value: no warning' );
  local $ENV{LANGERTHA_OPENAI_API_KEY} = 'legacy-openai';
  $warnings = warnings_of {
    is( Langertha::Engine::OpenAI->new->api_key, 'engine-openai', 'both set and different: the engine variable wins' );
  };
  is( scalar @$warnings, 1, '  with one warning' );
  like( $warnings->[0], qr/LANGERTHA_ENGINE_OPENAI_API_KEY and LANGERTHA_OPENAI_API_KEY are both set and differ/,
    '  naming both variables' );
  unlike( $warnings->[0], qr/engine-openai|legacy-openai/, '  never the values' );
  is( Langertha::Engine::OpenAI->new( api_key => 'ctor' )->api_key, 'ctor', 'the constructor still wins' );
}
{
  local $ENV{LANGERTHA_AKI_API_KEY} = 'shared-aki';
  local $ENV{LANGERTHA_ENGINE_AKIOPENAI_API_KEY} = 'only-akiopenai';
  my @keys;
  warnings_of { @keys = map { $_->new->api_key } qw(
    Langertha::Engine::AKI Langertha::Engine::AKIOpenAI Langertha::Engine::AKIAnthropic ) };
  is_deeply( \@keys, [qw( shared-aki only-akiopenai shared-aki )],
    'AKI family: the engine variable is per class, the shared AKI variable stays for the others' );
}

# ----------------------------------------------------------------------
# The url rule
# ----------------------------------------------------------------------
{
  local $ENV{LANGERTHA_OPENAI_API_KEY} = 'legacy-openai';
  local $ENV{LANGERTHA_ENGINE_OPENAI_URL} = 'https://other-host.test.invalid/v1';
  my $engine = Langertha::Engine::OpenAI->new;
  is( $engine->url, 'https://other-host.test.invalid/v1', 'LANGERTHA_ENGINE_<NAME>_URL sets the url' );
  my $ok = eval { wire($engine); 1 };
  ok( !$ok, 'env url elsewhere + only the legacy key: a required key croaks, nothing is built' );
  like( $@, qr/url comes from LANGERTHA_ENGINE_OPENAI_URL .* LANGERTHA_OPENAI_API_KEY is not sent to it; set LANGERTHA_ENGINE_OPENAI_API_KEY or pass api_key/,
    '  the message names what to set' );
  unlike( $@, qr/legacy-openai/, '  and never the key' );

  local $ENV{LANGERTHA_ENGINE_OPENAI_API_KEY} = 'engine-openai';
  my $wire;
  warnings_of { $wire = wire( Langertha::Engine::OpenAI->new ) };
  like( $wire, qr{other-host\.test\.invalid}, 'with the engine variable the request goes to the env url' );
  like( $wire, qr/Bearer engine-openai/, '  carrying the engine key' );
  unlike( $wire, qr/legacy-openai/, '  and never the legacy key' );
  is( Langertha::Engine::OpenAI->new( api_key => 'ctor' )->api_key, 'ctor', '  a constructor key is fine too' );
}
for my $case (
  [ 'Langertha::Engine::Gemini',    'GEMINI',    'LANGERTHA_GEMINI_API_KEY' ],
  [ 'Langertha::Engine::Anthropic', 'ANTHROPIC', 'LANGERTHA_ANTHROPIC_API_KEY' ],
  [ 'Langertha::Engine::AKIOpenAI', 'AKIOPENAI', 'LANGERTHA_AKI_API_KEY' ],
) {
  my ( $class, $name, $var ) = @$case;
  local $ENV{$var} = 'legacy-secret';
  local $ENV{"LANGERTHA_ENGINE_${name}_URL"} = 'https://elsewhere.test.invalid';
  my $ok = eval { $class->new->api_key; 1 };
  ok( !$ok, "$class: env url elsewhere + only $var croaks" );
  like( $@, qr/set LANGERTHA_ENGINE_${name}_API_KEY or pass api_key/, '  naming its engine variable' );
}
{
  local $ENV{LANGERTHA_OLLAMA_API_KEY} = 'legacy-ollama';
  local $ENV{LANGERTHA_ENGINE_OLLAMA_URL} = 'http://other-ollama.test.invalid:11434';
  my ( $engine, $wire );
  my $warnings = warnings_of {
    $engine = Langertha::Engine::Ollama->new( model => 'llama3.3' );
    $wire = wire($engine);
  };
  is( $engine->api_key, undef, 'optional key (Ollama), env url elsewhere + only the legacy key: no key' );
  unlike( $wire, qr/legacy-ollama/, '  the request for the other host does not carry the legacy key' );
  unlike( $wire, qr/Authorization/, '  no Authorization header' );
  like( $warnings->[0] // '', qr/LANGERTHA_OLLAMA_API_KEY is not sent to it/, '  and a warning says why' );
}
{
  local $ENV{LANGERTHA_VLLM_API_KEY} = 'legacy-vllm';
  local $ENV{LANGERTHA_ENGINE_VLLM_URL} = 'http://vllm.test.invalid/v1';
  my $engine;
  warnings_of { $engine = Langertha::Engine::vLLM->new };
  is( $engine->url, 'http://vllm.test.invalid/v1', 'a self-hosted engine takes its required url from the environment' );
  is( $engine->api_key, undef, '  no built-in url, so the legacy key is not used' );
}
{
  local $ENV{LANGERTHA_OPENAI_API_KEY} = 'legacy-openai';
  local $ENV{LANGERTHA_ENGINE_OPENAI_URL} = '';
  my $engine = Langertha::Engine::OpenAI->new;
  is( $engine->url, 'https://api.openai.com/v1', 'an empty LANGERTHA_ENGINE_<NAME>_URL counts as unset' );
  is( $engine->api_key, 'legacy-openai', '  so the legacy key is kept' );
  local $ENV{LANGERTHA_ENGINE_VLLM_URL} = '';
  my $ok = eval { Langertha::Engine::vLLM->new; 1 };
  ok( !$ok, '  and a self-hosted engine still needs its url' );
  like( $@, qr/\burl\b/, '  (the required-attribute error)' );
}
for my $same (
  'https://api.openai.com/v1', 'https://api.openai.com/v1/', 'HTTPS://API.OpenAI.com/v1', 'https://api.openai.com:443/v1',
) {
  local $ENV{LANGERTHA_OPENAI_API_KEY} = 'legacy-openai';
  local $ENV{LANGERTHA_ENGINE_OPENAI_URL} = $same;
  is( Langertha::Engine::OpenAI->new->api_key, 'legacy-openai', "env url $same is the built-in url: legacy key kept" );
}
{
  local $ENV{LANGERTHA_OPENAI_API_KEY} = 'legacy-openai';
  local $ENV{LANGERTHA_ENGINE_OPENAI_URL} = 'https://api.openai.com/v2';
  my $ok = eval { Langertha::Engine::OpenAI->new->api_key; 1 };
  ok( !$ok, 'same host, another path: counts as a different url' );
  local $ENV{LANGERTHA_ENGINE_OPENAI_URL} = 'http://api.openai.com/v1';
  $ok = eval { Langertha::Engine::OpenAI->new->api_key; 1 };
  ok( !$ok, 'http instead of https: a different url' );
  is( Langertha::Engine::OpenAI->new( url => 'https://mine.test.invalid/v1' )->url, 'https://mine.test.invalid/v1',
    'a constructor url wins over the environment' );
  is( Langertha::Engine::OpenAI->new( url => 'https://mine.test.invalid/v1' )->api_key, 'legacy-openai',
    '  and keeps the legacy key' );
}

# ----------------------------------------------------------------------
# api_key_env: the last segment of the class name
# ----------------------------------------------------------------------
{
  package LangerthaX::Engine::Foo;
  use Moose;
  extends 'Langertha::Engine::OpenAIBase';
  has '+url' => ( default => 'https://foo.test.invalid/v1' );
  sub default_model { 'foo-1' }
  __PACKAGE__->meta->make_immutable;
}
is( LangerthaX::Engine::Foo->api_key_env, 'LANGERTHA_FOO_API_KEY', 'LangerthaX::Engine::Foo: LANGERTHA_FOO_API_KEY' );
is( Langertha::Engine::OpenAI->api_key_env, 'LANGERTHA_OPENAI_API_KEY', 'Langertha::Engine::OpenAI unchanged' );
is( LangerthaX::Engine::Foo->engine_env_name, 'FOO', 'engine_env_name' );
{
  is( LangerthaX::Engine::Foo->new->api_key, undef, 'an OpenAIBase engine of its own reads no legacy variable' );
  local $ENV{LANGERTHA_ENGINE_FOO_API_KEY} = 'foo-key';
  is( LangerthaX::Engine::Foo->new->api_key, 'foo-key', '  but LANGERTHA_ENGINE_FOO_API_KEY' );
  local $ENV{LANGERTHA_ENGINE_FOO_MODEL} = 'foo-2';
  is( LangerthaX::Engine::Foo->new->model, 'foo-2', '  and LANGERTHA_ENGINE_FOO_MODEL' );
}

# ----------------------------------------------------------------------
# A role applied at runtime: the anonymous subclass is still the engine
# ----------------------------------------------------------------------
{
  package Test::RuntimeRole;
  use Moose::Role;
  sub runtime_marker { 1 }
}
{
  local $ENV{LANGERTHA_ENGINE_OPENAI_MODEL} = 'env-model';
  local $ENV{LANGERTHA_ENGINE_OPENAI_API_KEY} = 'engine-openai';
  my $engine = Langertha::Engine::OpenAI->new;
  Moose::Util::apply_all_roles( $engine, 'Test::RuntimeRole' );
  like( ref $engine, qr/__ANON__/, 'apply_all_roles reblessed the engine into an anonymous class' );
  is( $engine->engine_env_name, 'OPENAI', '  its NAME is still OPENAI' );
  is( $engine->model, 'env-model', '  LANGERTHA_ENGINE_OPENAI_MODEL applies' );
  is( $engine->api_key, 'engine-openai', '  LANGERTHA_ENGINE_OPENAI_API_KEY applies' );
  is( $engine->api_key_env, 'LANGERTHA_OPENAI_API_KEY', '  api_key_env names the engine variable' );
  is( $engine->engine_config->engine_class, 'Langertha::Engine::OpenAI', '  the configuration is the class one' );
}
{
  local $ENV{LANGERTHA_OPENAI_API_KEY} = 'legacy-openai';
  local $ENV{LANGERTHA_ENGINE_OPENAI_URL} = 'https://other-host.test.invalid/v1';
  my $engine = Langertha::Engine::OpenAI->new;
  Moose::Util::apply_all_roles( $engine, 'Test::RuntimeRole' );
  my $ok = eval { $engine->api_key; 1 };
  ok( !$ok, '  the url rule holds after a runtime role' );
  like( $@, qr/set LANGERTHA_ENGINE_OPENAI_API_KEY/, '  naming the engine variable' );
}

done_testing;
