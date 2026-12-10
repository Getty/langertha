#!/usr/bin/env perl
# ABSTRACT: OpenAI non-reasoning models take no reasoning_effort; the responses wire carries prompt_cache_key

use strict;
use warnings;
use FindBin (); use lib "$FindBin::Bin/lib"; use Test::ConfigIsolation;  # k464: not your engine configuration

use Test2::Bundle::More;
use lib 't/lib';
use JSON::MaybeXS ();
use Test::ConfigHome qw( config_home write_config );

use Langertha::Config;
use Langertha::Engine::OpenAI;
use Langertha::Engine::OpenAIResponses;
use Langertha::Engine::Perplexity;

# k462 (ADR 0019 layer 3, ADR 0009). Two capability claims disagreed with the
# body the engine builds (documentation-derived, langertha-llm-advisor
# 2026-12-10, not live-verified):
#
# 1. OpenAI's non-reasoning chat models (gpt-4*, gpt-3.5*, chatgpt-*, the
#    gpt-5(.N)-chat carve-outs) claimed reasoning_effort, so a configured
#    effort was sent and OpenAI answered "400 Unsupported parameter:
#    'reasoning.effort' is not supported with this model". A model-scoped row
#    on Engine::OpenAI (inherited by OpenAIResponses) clears the flag; the
#    effort is dropped silently through the reasoning_kwargs_for gate, like the
#    MiniMax / Kimi K2 rows. The temperature stays: these models
#    do not reason (ADR 0025). A configuration rule can turn the flag back on.
#
# 2. OpenAIResponses claimed prompt_cache_key, but both Open-Responses body
#    builders skipped prompt_cache_kwargs_for. The Responses API takes a
#    top-level prompt_cache_key, so the key now reaches the body. Perplexity
#    does not compose Role::PromptCache and stays unchanged.

my $json = JSON::MaybeXS->new( canonical => 1 );
my $msgs = [ { role => 'user', content => 'hi' } ];

my %ENGINE = (
  OpenAI          => 'Langertha::Engine::OpenAI',
  OpenAIResponses => 'Langertha::Engine::OpenAIResponses',
);

sub body_of {
  my ( $engine, $builder, %extra ) = @_;
  my @warnings;
  local $SIG{__WARN__} = sub { push @warnings, @_ };
  my $body = $json->decode( $engine->$builder( $msgs, %extra )->content );
  return ( $body, @warnings );
}

# Where each wire puts the effort.
sub effort_on_wire {
  my ( $name, $body ) = @_;
  return $name eq 'OpenAI' ? $body->{reasoning_effort} : $body->{reasoning} && $body->{reasoning}{effort};
}

my @NON_REASONING = qw( gpt-4.1 gpt-4.1-mini gpt-4o-mini chatgpt-4o-latest gpt-3.5-turbo gpt-5.1-chat-latest gpt-5-chat-latest );
my @REASONING     = qw( gpt-5.5 gpt-5.6-terra gpt-6-astra o3 );

for my $name ( sort keys %ENGINE ) {
  for my $model (@NON_REASONING) {
    my $engine = $ENGINE{$name}->new( api_key => 'x', model => $model, reasoning_effort => 'high', temperature => 0.3 );
    ok( !$engine->supports('reasoning_effort'), "$name $model: supports('reasoning_effort') is false" );
    my ( $body, @warnings ) = body_of( $engine, 'chat_request' );
    ok( !defined effort_on_wire( $name, $body ), "$name $model: engine effort not on the wire" );
    ok( !exists $body->{reasoning} && !exists $body->{reasoning_effort}, "$name $model: no reasoning field at all" );
    is( $body->{temperature}, 0.3, "$name $model: temperature kept (not a reasoning model, ADR 0025)" );
    is( scalar @warnings, 0, "$name $model: silent drop, no carp" ) or diag @warnings;

    ( $body, @warnings ) = body_of( $engine, 'chat_request', controls => { reasoning_effort => 'low' } );
    ok( !defined effort_on_wire( $name, $body ), "$name $model: per-request effort not on the wire" );
    is( $body->{temperature}, 0.3, "$name $model: temperature kept with a per-request effort" );

    ( $body, @warnings ) = body_of( $engine, 'chat_request', controls => { thinking_enabled => 0 } );
    ok( !exists $body->{reasoning} && !exists $body->{reasoning_effort}, "$name $model: thinking_enabled => 0 sends nothing" );
    is( $body->{temperature}, 0.3, "$name $model: temperature kept with thinking off" );
    is( scalar @warnings, 0, "$name $model: thinking_enabled => 0 is silent" ) or diag @warnings;

    ( $body, @warnings ) = body_of( $engine, 'chat_stream_request' );
    ok( !exists $body->{reasoning} && !exists $body->{reasoning_effort}, "$name $model: stream builder sends no effort" );
  }

  for my $model (@REASONING) {
    my $engine = $ENGINE{$name}->new( api_key => 'x', model => $model, reasoning_effort => 'high' );
    ok( $engine->supports('reasoning_effort'), "$name $model: still supports('reasoning_effort')" );
    my ( $body ) = body_of( $engine, 'chat_request' );
    is( effort_on_wire( $name, $body ), 'high', "$name $model: effort still on the wire" );
  }
}

# Unknown and multi-digit ids are left to the default (k196): no row hits them.
for my $model (qw( gpt-5.10-chat-latest ft:gpt-4.1-2025-04-14:org::abc my-proxy-model )) {
  ok( Langertha::Engine::OpenAI->new( api_key => 'x', model => $model )->supports('reasoning_effort'),
    "OpenAI $model: an id no row matches keeps reasoning_effort" );
}

# ----------------------------------------------------------------------
# A configuration rule turns the flag back on (config rules fold in after the
# built-in rows, ADR 0043 / ADR 0019)
# ----------------------------------------------------------------------
{
  my $home = config_home();
  local $ENV{HOME}            = "$home";
  local $ENV{XDG_CONFIG_HOME} = "$home/.config";
  for my $file (qw( openai openairesponses )) {
    write_config( "$home/.config/langertha/engines/$file.yaml",
      "langertha_engine: 1\n+capabilities:\n  - { match: gpt-4.1, reasoning_effort: true }\n" );
  }
  Langertha::Config->clear_cache;
  for my $name ( sort keys %ENGINE ) {
    my $engine = $ENGINE{$name}->new( api_key => 'x', model => 'gpt-4.1', reasoning_effort => 'high' );
    ok( $engine->supports('reasoning_effort'), "$name gpt-4.1: a configuration rule claims reasoning_effort again" );
    my ( $body ) = body_of( $engine, 'chat_request' );
    is( effort_on_wire( $name, $body ), 'high', "$name gpt-4.1: and the effort is sent again" );
    ok( !Langertha::Engine::OpenAI->new( api_key => 'x', model => 'gpt-4o' )->supports('reasoning_effort'),
      "$name: the rule names gpt-4.1 only" ) if $name eq 'OpenAI';
  }

  # A reasoning_profiles rule alone never touches the capability registry
  # (t/15_config_reasoning_profiles.t); together with the +capabilities rule
  # it makes the model a reasoning model with its own ladder.
  for my $file (qw( openai openairesponses )) {
    write_config( "$home/.config/langertha/engines/$file.yaml", "langertha_engine: 1\n"
      . "+reasoning_profiles:\n  - { match: gpt-4o, like: gpt-5.6-terra }\n" );
  }
  Langertha::Config->clear_cache;
  ok( !Langertha::Engine::OpenAI->new( api_key => 'x', model => 'gpt-4o' )->supports('reasoning_effort'),
    'OpenAI gpt-4o: a reasoning_profiles rule alone does not claim reasoning_effort' );
  for my $file (qw( openai openairesponses )) {
    write_config( "$home/.config/langertha/engines/$file.yaml", "langertha_engine: 1\n"
      . "+reasoning_profiles:\n  - { match: gpt-4o, like: gpt-5.6-terra }\n"
      . "+capabilities:\n  - { match: gpt-4o, reasoning_effort: true }\n" );
  }
  Langertha::Config->clear_cache;
  for my $name ( sort keys %ENGINE ) {
    my $engine = $ENGINE{$name}->new( api_key => 'x', model => 'gpt-4o', reasoning_effort => 'high', temperature => 0.3 );
    ok( $engine->reasoning_profile_for('gpt-4o')->is_reasoning_model, "$name gpt-4o: the configured profile makes it a reasoning model" );
    my ( $body, @warnings ) = body_of( $engine, 'chat_request' );
    is( effort_on_wire( $name, $body ), 'high', "$name gpt-4o: profile + capability rule send the effort" );
    ok( !exists $body->{temperature}, "$name gpt-4o: and the ADR 0025 gate drops the temperature" );
  }
  unlink glob "$home/.config/langertha/engines/*.yaml";
  Langertha::Config->clear_cache;
}

# ----------------------------------------------------------------------
# prompt_cache_key on the responses wire
# ----------------------------------------------------------------------
{
  my $engine = Langertha::Engine::OpenAIResponses->new( api_key => 'x', model => 'gpt-5.6-terra', prompt_cache_key => 'route-a' );
  ok( $engine->supports('prompt_cache_key'), 'OpenAIResponses supports prompt_cache_key' );
  for my $builder (qw( chat_request chat_stream_request )) {
    my ( $body ) = body_of( $engine, $builder );
    is( $body->{prompt_cache_key}, 'route-a', "OpenAIResponses $builder: engine attribute key is a top-level field" );
    ( $body ) = body_of( $engine, $builder, controls => { prompt_cache_key => 'route-b' } );
    is( $body->{prompt_cache_key}, 'route-b', "OpenAIResponses $builder: a per-request key beats the attribute" );
  }
  my $plain = Langertha::Engine::OpenAIResponses->new( api_key => 'x', model => 'gpt-5.6-terra', prompt_cache => 1 );
  for my $builder (qw( chat_request chat_stream_request )) {
    my ( $body ) = body_of( $plain, $builder, controls => { prompt_cache_key => 'route-c' } );
    is( $body->{prompt_cache_key}, 'route-c', "OpenAIResponses $builder: per-request key without an attribute" );
    ( $body ) = body_of( $plain, $builder );
    ok( !exists $body->{prompt_cache_key}, "OpenAIResponses $builder: no key, no field" );
    ok( !exists $body->{cache_control}, "OpenAIResponses $builder: prompt_cache => 1 puts no cache_control on this wire" );
  }
}

{
  my $engine = Langertha::Engine::Perplexity->new( api_key => 'x' );
  ok( !$engine->supports('prompt_cache_key'), 'Perplexity does not claim prompt_cache_key' );
  for my $builder (qw( chat_request chat_stream_request )) {
    my ( $body ) = body_of( $engine, $builder, controls => { prompt_cache_key => 'route-a', prompt_cache => 1 } );
    ok( !exists $body->{prompt_cache_key} && !exists $body->{cache_control}, "Perplexity $builder: no cache field on the body" );
  }
}

done_testing;
