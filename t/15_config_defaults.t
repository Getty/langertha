#!/usr/bin/env perl
# ABSTRACT: defaults.* and static_models from configuration files and the environment, layer by layer

use strict;
use warnings;
use FindBin (); use lib "$FindBin::Bin/lib"; use Test::ConfigIsolation;  # k464: not your engine configuration

use Test2::Bundle::More;
use lib 't/lib';
use JSON::MaybeXS ();
use Test::ConfigHome qw( config_home write_config );

use Langertha::Config;
use Langertha::Engine::Moonshot;
use Langertha::Engine::NousResearch;
use Langertha::Engine::OpenAI;
use Langertha::Engine::Perplexity;
use Langertha::Engine::vLLM;

# k446 phase 3, the first user-visible value: a model, the default models of
# the other call kinds, the response size and the static model list can be
# changed without a release. Layers, later wins: engine code < generated file
# < hand file < LANGERTHA_ENGINE_<NAME>_* < constructor. Each assertion below
# peels one layer off with one key that differs per layer.

my $home = config_home();
local $ENV{HOME}            = "$home";
local $ENV{XDG_CONFIG_HOME} = "$home/.config";
local $ENV{LANGERTHA_OPENAI_API_KEY}       = 'test-openai';
local $ENV{LANGERTHA_MOONSHOT_API_KEY}     = 'test-moonshot';
local $ENV{LANGERTHA_NOUSRESEARCH_API_KEY} = 'test-nous';
local $ENV{LANGERTHA_PERPLEXITY_API_KEY}   = 'test-perplexity';

my $dir = "$home/.config/langertha";
my $json = JSON::MaybeXS->new( canonical => 1 );
sub body { $json->decode( $_[0]->content ) }

sub configure {
  my ( $kind, $name, $yaml ) = @_;
  write_config( "$dir/$kind/$name.yaml", "langertha_engine: 1\n$yaml" );
  Langertha::Config->clear_cache;
}

# ----------------------------------------------------------------------
# model: code < generated < hand < ENV < constructor
# ----------------------------------------------------------------------
Langertha::Config->clear_cache;
is( Langertha::Engine::OpenAI->new->model, 'gpt-5.6-terra', 'code: the engine default' );
configure( generated => openai => "defaults:\n  model: gen-model\n  embedding_model: gen-embed\n  transcription_model: gen-transcribe\n  image_model: gen-image\n  response_size: 111\n" );
is( Langertha::Engine::OpenAI->new->model, 'gen-model', 'generated file over code' );
configure( engines => openai => "+defaults:\n  model: hand-model\n  embedding_model: hand-embed\n  transcription_model: hand-transcribe\n  image_model: hand-image\n  response_size: 222\n" );
{
  my $engine = Langertha::Engine::OpenAI->new;
  is( $engine->model, 'hand-model', 'hand file over generated' );
  is( body( $engine->chat('hi') )->{model}, 'hand-model', '  and it goes on the wire' );
  is( $engine->embedding_model, 'hand-embed', 'embedding_model from the file' );
  is( body( $engine->embedding('text') )->{model}, 'hand-embed', '  on the wire' );
  is( $engine->transcription_model, 'hand-transcribe', 'transcription_model from the file' );
  is( $engine->image_model, 'hand-image', 'image_model from the file' );
  is( $engine->get_response_size, 222, 'response_size from the file' );
}
{
  local $ENV{LANGERTHA_ENGINE_OPENAI_MODEL} = 'env-model';
  is( Langertha::Engine::OpenAI->new->model, 'env-model', 'LANGERTHA_ENGINE_OPENAI_MODEL over the hand file' );
  my $engine = Langertha::Engine::OpenAI->new( model => 'ctor-model', embedding_model => 'ctor-embed',
    transcription_model => 'ctor-transcribe', image_model => 'ctor-image', response_size => 333 );
  is( $engine->model, 'ctor-model', 'constructor over everything' );
  is( $engine->embedding_model, 'ctor-embed', '  embedding_model' );
  is( $engine->transcription_model, 'ctor-transcribe', '  transcription_model' );
  is( $engine->image_model, 'ctor-image', '  image_model' );
  is( $engine->get_response_size, 333, '  response_size' );
  is( body( $engine->chat('hi') )->{model}, 'ctor-model', '  on the wire' );
  local $ENV{LANGERTHA_ENGINE_OPENAI_MODEL} = '';
  is( Langertha::Engine::OpenAI->new->model, 'hand-model', 'an empty variable counts as unset' );
}
configure( engines => openai => "-defaults: [model, embedding_model]\n" );
{
  my $engine = Langertha::Engine::OpenAI->new;
  is( $engine->model, 'gpt-5.6-terra', '-defaults drops a key of the layer below: it falls through to the code' );
  is( $engine->embedding_model, 'text-embedding-3-large', '  (embedding_model too)' );
  is( $engine->transcription_model, 'gen-transcribe', '  a key it does not name stays from the generated layer' );
}
# Q45a: a bare defaults changes only the keys it names; the others stay as
# the layer below has them (the generated file, then the code).
configure( engines => openai => "defaults:\n  image_model: only-this\n" );
{
  my $engine = Langertha::Engine::OpenAI->new;
  is( $engine->model, 'gen-model', 'a bare defaults keeps the generated keys it does not name' );
  is( $engine->embedding_model, 'gen-embed', '  embedding_model too' );
  is( $engine->get_response_size, 111, '  and response_size' );
  is( $engine->image_model, 'only-this', '  the key it sets applies' );
}
configure( engines => openai => "-defaults: [model]\ndefaults:\n  image_model: only-this\n" );
{
  my $engine = Langertha::Engine::OpenAI->new;
  is( $engine->model, 'gpt-5.6-terra', '-defaults and a bare defaults in one file: the removed key falls through to the code' );
  is( $engine->image_model, 'only-this', '  the set key applies' );
  is( $engine->embedding_model, 'gen-embed', '  the others stay from the generated file' );
}
unlink "$dir/engines/openai.yaml", "$dir/generated/openai.yaml";
Langertha::Config->clear_cache;
{
  my $engine = Langertha::Engine::OpenAI->new;
  is( $engine->model, 'gpt-5.6-terra', 'files gone: the code default again' );
  is( $engine->embedding_model, 'text-embedding-3-large', '  embedding_model' );
  is( $engine->transcription_model, 'gpt-transcribe', '  transcription_model' );
  is( $engine->get_response_size, undef, '  no response size' );
}

# ----------------------------------------------------------------------
# response_size: the file is a later layer than the engine's per-model default
# ----------------------------------------------------------------------
is( Langertha::Engine::Moonshot->new( model => 'kimi-k3' )->get_response_size, 16000,
  'Moonshot kimi-k3: the per-model default of the code' );
configure( engines => moonshot => "defaults:\n  response_size: 2048\n" );
is( Langertha::Engine::Moonshot->new( model => 'kimi-k3' )->get_response_size, 2048, '  defaults.response_size wins over it' );
is( Langertha::Engine::Moonshot->new( model => 'kimi-k3', response_size => 99 )->get_response_size, 99,
  '  the constructor wins over the file' );

# ----------------------------------------------------------------------
# The embedding model of a self-hosted server: a configured default model is
# still the engine's default, not the caller's choice
# ----------------------------------------------------------------------
{
  my $url = 'http://vllm.test.invalid/v1';
  is( Langertha::Engine::vLLM->new( url => $url )->embedding_model, undef, 'vLLM: no model, no embedding model (as before)' );
  is( Langertha::Engine::vLLM->new( url => $url, model => 'mine' )->embedding_model, 'mine', '  the caller model is used (as before)' );
  configure( engines => vllm => "defaults:\n  model: Qwen/Qwen3-8B\n" );
  my $engine = Langertha::Engine::vLLM->new( url => $url );
  is( $engine->model, 'Qwen/Qwen3-8B', 'vLLM: defaults.model' );
  is( $engine->embedding_model, undef, '  is not sent as the embedding model' );
  configure( engines => vllm => "defaults:\n  model: Qwen/Qwen3-8B\n  embedding_model: Qwen/Qwen3-Embedding\n" );
  is( Langertha::Engine::vLLM->new( url => $url )->embedding_model, 'Qwen/Qwen3-Embedding',
    '  defaults.embedding_model applies even where the engine has no default of its own' );
  local $ENV{LANGERTHA_ENGINE_VLLM_URL} = $url;
  is( Langertha::Engine::vLLM->new->url, $url, 'LANGERTHA_ENGINE_VLLM_URL satisfies the required url' );
}

# ----------------------------------------------------------------------
# static_models
# ----------------------------------------------------------------------
{
  my $builtin = Langertha::Engine::NousResearch->new->list_models;
  ok( scalar @$builtin, 'NousResearch has a built-in static list' );
  configure( engines => nousresearch => "+static_models:\n  - Hermes-5-1T\n-static_models:\n  - $builtin->[0]\n" );
  my $engine = Langertha::Engine::NousResearch->new;
  is_deeply( $engine->list_models, [ @$builtin[ 1 .. $#$builtin ], 'Hermes-5-1T' ], '+ and - on the static list' );
  is_deeply( $engine->list_models( full => 1 )->[-1], { id => 'Hermes-5-1T' }, '  full entries' );
  configure( engines => nousresearch => "static_models: [only-one]\n" );
  is_deeply( Langertha::Engine::NousResearch->new->list_models, ['only-one'], 'a bare static_models replaces the list' );
  is_deeply( Langertha::Engine::NousResearch->new( static_models => [ { id => 'ctor' } ] )->list_models, ['ctor'],
    'a constructor list is taken as it is' );
  unlink "$dir/engines/nousresearch.yaml";
  Langertha::Config->clear_cache;
  is_deeply( Langertha::Engine::NousResearch->new->list_models, $builtin, 'file gone: the built-in list' );
}

# ----------------------------------------------------------------------
# Perplexity reads its default model where chat_model is unset
# ----------------------------------------------------------------------
{
  configure( engines => perplexity => "defaults:\n  model: sonar-pro\n" );
  my $engine = Langertha::Engine::Perplexity->new;
  is( $engine->model, 'sonar-pro', 'Perplexity: defaults.model' );
  is_deeply( { $engine->_responses_model_kwargs }, { effort => 'low' }, '  mapped to its preset' );
  is_deeply( { Langertha::Engine::Perplexity->new( model => undef )->_responses_model_kwargs }, { effort => 'low' },
    '  with model and chat_model undef the configured default still comes before the code default' );
}

done_testing;
