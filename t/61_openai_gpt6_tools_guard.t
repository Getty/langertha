#!/usr/bin/env perl
# ABSTRACT: gpt-6-luna / gpt-6-sol reasoning profile and the Engine::OpenAI Chat Completions tools guard
use strict;
use warnings;
use FindBin (); use lib "$FindBin::Bin/lib"; use Test::ConfigIsolation;  # k464: not your engine configuration

use Test2::Bundle::More;

use JSON::MaybeXS;
use Langertha::Engine::OpenAI;
use Langertha::Engine::OpenAIResponses;
use Langertha::Reasoning;
use Langertha::Reasoning::Profile;
use Test::MockAsyncHTTP;
use Test::MockMCP;
use Test::ConfigHome qw( config_home write_config );
use Langertha::Config;

# karr k392 (OpenAI docs, llm-advisor 2026-11-06, re-validated 2026-12-09;
# documentation-derived, NOT live-verified):
#
# - gpt-6-luna and gpt-6-sol take reasoning_effort 'none' (gpt-6-astra does
#   not), and on Chat Completions they do function calling ONLY at
#   reasoning_effort 'none'. Before k392 both ids fell into the astra-derived
#   gpt-6 profile row, which drops 'none' -- so Engine::OpenAI could not send
#   the one effort under which their tools work.
# - gpt-6-astra and gpt-6.1-sol do no function calling on Chat Completions at
#   all; tools need the Responses API (Engine::OpenAIResponses).
#
# So Engine::OpenAI refuses a Chat Completions request that carries tools for
# those models with a local croak instead of the provider's 400, and never
# forces the effort to 'none' on its own (a silent effort change would alter
# what the caller asked for). The guard sits in the request builders
# (chat_request / chat_stream_request), the one place chat_f, the streaming
# path and the chat_with_tools_f loop (build_tool_chat_request) all pass; it
# holds for the `openai` tool wire only, so OpenAIResponses, which inherits
# from Engine::OpenAI, is untouched.
#
# "Resolved effort" is read the way ADR 0025 reads it for the temperature
# gate: a per-request control beats the engine attribute, thinking_enabled => 0
# is effort 'none', and no effort at all means the model's server default --
# which the luna/sol profile row records as reasoning ON (default_reasoning_off
# 0, the docs give no reasoning-off default). So tools without an explicit
# 'none' croak too. Not live-verified: whether such a request really 400s.

my $json = JSON::MaybeXS->new( utf8 => 1, canonical => 1 );

my $TOOL = {
  type     => 'function',
  function => {
    name        => 'get_weather',
    description => 'Weather for a city',
    parameters  => { type => 'object', properties => { city => { type => 'string' } } },
  },
};

sub openai    { Langertha::Engine::OpenAI->new( api_key => 'k', @_ ) }
sub responses { Langertha::Engine::OpenAIResponses->new( api_key => 'k', @_ ) }

# Builds a request with the given builder; returns ( $decoded_body, $error ).
sub build {
  my ( $engine, $builder, %extra ) = @_;
  my $request = eval { $engine->$builder( $engine->chat_messages('hi'), %extra ) };
  return ( undef, $@ ) unless $request;
  return ( $json->decode( $request->content ), undef );
}

# --- the profile row --------------------------------------------------------

for my $id (qw( gpt-6-luna gpt-6-sol gpt-6-sol-2026-12-01 )) {
  my $profile = Langertha::Reasoning::Profile->for_model($id);
  is_deeply( $profile->levels, [qw( none low medium high xhigh max )],
    "$id: levels none..max" );
  is_deeply( $profile->levels_by_wire,
    { openai    => [qw( none low medium high xhigh )],
      responses => [qw( none low medium high xhigh max )] },
    "$id: max is Responses-only, none on both wires" );
  is( $profile->disable_form, 'explicit_none', "$id: off is the literal none" );
  ok( $profile->is_reasoning_model, "$id: a reasoning model" );
  ok( !$profile->default_reasoning_off, "$id: the server default reasons" );

  my %chat = Langertha::Reasoning->new( effort => 'none', model => $id )->to('openai');
  is_deeply( \%chat, { reasoning_effort => 'none' }, "$id: none goes on the chat wire" );
  my %resp = Langertha::Reasoning->new( effort => 'none', model => $id )->to('responses');
  is_deeply( \%resp, { reasoning => { effort => 'none' } }, "$id: none goes on the responses wire" );
}

# The gpt-6 row keeps astra, the point release and any other gpt-6 id --
# including unknown ids that only start like luna / sol (a -mini or -pro
# variant OpenAI has not documented): the luna/sol row is the base id plus an
# optional dated snapshot, nothing else.
for my $id (qw( gpt-6-astra gpt-6.1-sol gpt-6.1-luna gpt-6-solar gpt-6
                gpt-6-luna-mini gpt-6-sol-pro gpt-6-luna-2026-12 )) {
  my $profile = Langertha::Reasoning::Profile->for_model($id);
  is_deeply( $profile->levels, [qw( low medium high xhigh max )],
    "$id: still the gpt-6 row (no none)" );
}

# --- the guard on the request builders --------------------------------------

for my $builder (qw( chat_request chat_stream_request )) {

  # gpt-6-astra / gpt-6.1-sol: tools need the Responses API, at every effort.
  for my $model (qw( gpt-6-astra gpt-6.1-sol gpt-6-astra-2026-09-14 gpt-6.1-sol-2026-12-01 )) {
    for my $effort ( undef, 'high' ) {
      my ( $body, $err ) = build(
        openai( model => $model, defined $effort ? ( reasoning_effort => $effort ) : () ),
        $builder, tools => [$TOOL] );
      my $label = "$builder $model effort=" . ( $effort // 'unset' );
      ok( !$body, "$label + tools: refused" );
      like( $err, qr/\Q$model\E.*Chat Completions/s, "$label: names the model and the wire" );
      like( $err, qr/Langertha::Engine::OpenAIResponses/, "$label: points to OpenAIResponses" );
    }
    my ( $body, $err ) = build( openai( model => $model ), $builder );
    ok( $body && !$err, "$builder $model without tools: built" );
  }

  # gpt-6-luna / gpt-6-sol: tools only at a resolved effort of none.
  for my $model (qw( gpt-6-luna gpt-6-sol gpt-6-sol-2026-12-01 )) {
    my @refused = (
      [ 'no effort (server default reasons)', {} ],
      [ 'engine effort low',                   { reasoning_effort => 'low' } ],
      [ 'engine effort high',                  { reasoning_effort => 'high' } ],
      [ 'request high beats engine none',      { reasoning_effort => 'none' },
        { controls => { reasoning_effort => 'high' } } ],
    );
    for my $case (@refused) {
      my ( $label, $attrs, $extra ) = @$case;
      my ( $body, $err ) = build( openai( model => $model, %$attrs ),
        $builder, tools => [$TOOL], %{ $extra // {} } );
      ok( !$body, "$builder $model + tools, $label: refused" );
      like( $err, qr/\Q$model\E.*reasoning_effort.*'none'/s,
        "$builder $model, $label: says reasoning_effort 'none'" );
      like( $err, qr/Langertha::Engine::OpenAIResponses/,
        "$builder $model, $label: points to OpenAIResponses" );
    }

    my @allowed = (
      [ 'engine effort none',                 { reasoning_effort => 'none' } ],
      [ 'request none beats engine high',     { reasoning_effort => 'high' },
        { controls => { reasoning_effort => 'none' } } ],
      [ 'thinking_enabled 0 (off switch)',    { thinking_enabled => 0 } ],
    );
    for my $case (@allowed) {
      my ( $label, $attrs, $extra ) = @$case;
      my ( $body, $err ) = build( openai( model => $model, %$attrs ),
        $builder, tools => [$TOOL], %{ $extra // {} } );
      ok( $body, "$builder $model + tools, $label: built" ) or diag $err;
      is( $body && $body->{reasoning_effort}, 'none',
        "$builder $model, $label: reasoning_effort none on the wire" );
      is( $body && $body->{tools}[0]{function}{name}, 'get_weather',
        "$builder $model, $label: the tool goes out" );
    }

    # No tools, or an empty list (zero tools on the wire): nothing to refuse.
    for my $extra ( [], [ tools => [] ] ) {
      my ( $body, $err ) = build( openai( model => $model ), $builder, @$extra );
      ok( $body && !$err, "$builder $model, " . ( @$extra ? 'tools => []' : 'no tools' )
        . ', no effort: built' );
    }
  }

  # Other OpenAI models are untouched -- unknown ids that only start like a
  # guarded one included: the guard is the base id plus an optional dated
  # snapshot, nothing else.
  for my $model (qw( gpt-5.6-terra gpt-4o-mini gpt-6.1-luna
                     gpt-6-luna-mini gpt-6-astra-pro gpt-6-sol-pro gpt-6-astra-2026 )) {
    my ( $body, $err ) = build( openai( model => $model ), $builder, tools => [$TOOL] );
    ok( $body && !$err, "$builder $model + tools: built" ) or diag $err;
  }
}

# The guard holds for the `openai` tool wire only. A subclass on the hermes wire
# (Role::HermesTools, the documented way) builds even with a `tools` key that
# reaches the builder: on that wire it is not Chat Completions function calling.
{
  package Test::OpenAIHermes;
  use Moose;
  extends 'Langertha::Engine::OpenAI';
  with 'Langertha::Role::HermesTools';
  sub _build_tool_wire_format { 'hermes' }
  __PACKAGE__->meta->make_immutable;
}
{
  my $engine = Test::OpenAIHermes->new( api_key => 'k', model => 'gpt-6-astra' );
  is( $engine->tool_wire_format, 'hermes', 'test subclass is on the hermes wire' );
  my $request = eval { $engine->build_tool_chat_request( $engine->chat_messages('hi'), [$TOOL] ) };
  ok( $request, 'gpt-6-astra on the hermes tool wire, tool loop: built (tools ride the prompt)' )
    or diag $@;
  $request = eval { $engine->chat_request( $engine->chat_messages('hi'), tools => [$TOOL] ) };
  ok( $request, 'gpt-6-astra on the hermes tool wire, tools key: not refused' ) or diag $@;
}

# OpenAIResponses inherits from Engine::OpenAI but speaks the responses wire.
for my $model (qw( gpt-6-astra gpt-6.1-sol gpt-6-luna gpt-6-sol )) {
  my $engine = responses( model => $model, reasoning_effort => 'high' );
  my $request = eval { $engine->chat_request( $engine->chat_messages('hi'), tools => [$TOOL] ) };
  ok( $request, "OpenAIResponses $model + tools, effort high: built" ) or diag $@;
}

# --- every call site reaches the guard --------------------------------------

my $REPLY = Test::MockAsyncHTTP->mock_json_response( {
  choices => [ { message => { role => 'assistant', content => 'ok' }, finish_reason => 'stop' } ],
} );

sub mocked {
  my ( %args ) = @_;
  my $mock = Test::MockAsyncHTTP->new( responses => [$REPLY] );
  return ( openai( %args, _async_http => $mock ), $mock );
}

# chat_f
{
  my ( $engine, $mock ) = mocked( model => 'gpt-6-luna' );
  my $ok = eval { $engine->chat_f( messages => ['hi'], tools => [$TOOL] )->get; 1 };
  ok( !$ok, 'chat_f gpt-6-luna + tools, no effort: fails' );
  like( $@, qr/reasoning_effort.*'none'/s, 'chat_f: the guard message' );
  is( $mock->request_count, 0, 'chat_f: nothing was sent' );

  ( $engine, $mock ) = mocked( model => 'gpt-6-luna' );
  my $response = eval {
    $engine->chat_f( messages => ['hi'], tools => [$TOOL], reasoning_effort => 'none' )->get };
  ok( defined $response, 'chat_f gpt-6-luna + tools, per-request effort none: answered' )
    or diag $@;
  my ($sent) = $mock->requests;
  is( $sent && $json->decode( $sent->content )->{reasoning_effort}, 'none',
    'chat_f: reasoning_effort none on the wire' );

  ( $engine, $mock ) = mocked( model => 'gpt-6-astra', reasoning_effort => 'high' );
  $ok = eval { $engine->chat_f( messages => ['hi'], tools => [$TOOL] )->get; 1 };
  ok( !$ok, 'chat_f gpt-6-astra + tools: fails' );
  like( $@, qr/Langertha::Engine::OpenAIResponses/, 'chat_f: points to OpenAIResponses' );
  is( $mock->request_count, 0, 'chat_f gpt-6-astra: nothing was sent' );
}

# chat_stream_realtime_f
{
  my ( $engine, $mock ) = mocked( model => 'gpt-6-sol', reasoning_effort => 'medium' );
  my $ok = eval {
    $engine->chat_stream_realtime_f( messages => ['hi'], tools => [$TOOL],
      chunk_callback => sub {} )->get; 1 };
  ok( !$ok, 'chat_stream_realtime_f gpt-6-sol + tools, effort medium: fails' );
  like( $@, qr/reasoning_effort.*'none'/s, 'chat_stream_realtime_f: the guard message' );
  is( $mock->request_count, 0, 'chat_stream_realtime_f: nothing was sent' );

  ( $engine, $mock ) = mocked( model => 'gpt-6.1-sol' );
  $ok = eval {
    $engine->chat_stream_realtime_f( messages => ['hi'], tools => [$TOOL],
      chunk_callback => sub {} )->get; 1 };
  ok( !$ok, 'chat_stream_realtime_f gpt-6.1-sol + tools: fails' );
  like( $@, qr/Langertha::Engine::OpenAIResponses/, 'chat_stream_realtime_f: points to OpenAIResponses' );
  is( $mock->request_count, 0, 'chat_stream_realtime_f gpt-6.1-sol: nothing was sent' );
}

# chat_with_tools_f (the MCP tool loop never consults the ADR 0024 exclusions)
{
  my $mcp = Test::MockMCP->new( tools => [ {
    name         => 'get_weather',
    description  => 'Weather for a city',
    input_schema => { type => 'object', properties => { city => { type => 'string' } } },
    code         => sub { $_[0]->text_result('sunny') },
  } ] );

  my ( $engine, $mock ) = mocked( model => 'gpt-6-sol', mcp_servers => [$mcp] );
  my $ok = eval { $engine->chat_with_tools_f('hi')->get; 1 };
  ok( !$ok, 'chat_with_tools_f gpt-6-sol, no effort: fails' );
  like( $@, qr/reasoning_effort.*'none'/s, 'chat_with_tools_f: the guard message' );
  is( $mock->request_count, 0, 'chat_with_tools_f: nothing was sent' );

  ( $engine, $mock ) = mocked( model => 'gpt-6-sol', reasoning_effort => 'none',
    mcp_servers => [$mcp] );
  my $response = eval { $engine->chat_with_tools_f('hi')->get };
  ok( defined $response, 'chat_with_tools_f gpt-6-sol, effort none: answered' ) or diag $@;
  my ($sent) = $mock->requests;
  my $body = $sent && $json->decode( $sent->content );
  is( $body && $body->{reasoning_effort}, 'none', 'chat_with_tools_f: reasoning_effort none on the wire' );
  is( $body && $body->{tools}[0]{function}{name}, 'get_weather', 'chat_with_tools_f: the tool goes out' );

  ( $engine, $mock ) = mocked( model => 'gpt-6-astra', mcp_servers => [$mcp] );
  $ok = eval { $engine->chat_with_tools_f('hi')->get; 1 };
  ok( !$ok, 'chat_with_tools_f gpt-6-astra: fails' );
  like( $@, qr/Langertha::Engine::OpenAIResponses/, 'chat_with_tools_f gpt-6-astra: points to OpenAIResponses' );
}

# --- capabilities stay honest (ADR 0002 / 0019) ------------------------------
#
# On Chat Completions every tools request to gpt-6-astra / gpt-6.1-sol croaks,
# so Engine::OpenAI does not claim the tool flags for them (a layer-3 row):
# supports() and the manifest must not promise what the guard refuses.
# OpenAIResponses inherits the table and claims them back -- the Responses API
# is where these models do tools. gpt-6-luna / gpt-6-sol keep their flags:
# their limit depends on the effort, which a flag cannot carry.

my @TOOL_CAPS = qw( tools_native tool_choice_auto tool_choice_any tool_choice_none
  tool_choice_named parallel_tool_use );

for my $model (qw( gpt-6-astra gpt-6.1-sol gpt-6-astra-2026-09-14 )) {
  my $engine = openai( model => $model );
  ok( !$engine->supports($_), "OpenAI $model: no $_ on Chat Completions" ) for @TOOL_CAPS;
  ok( $engine->supports('chat'), "OpenAI $model: still a chat model" );
  ok( $engine->supports('response_format_json_schema'), "OpenAI $model: json_schema kept" );
  my $resp = responses( model => $model );
  ok( $resp->supports($_), "OpenAIResponses $model: $_ claimed back" ) for @TOOL_CAPS;
}
for my $model (qw( gpt-6-luna gpt-6-sol gpt-5.6-terra gpt-6-astra-pro gpt-6-luna-mini )) {
  my $engine = openai( model => $model );
  ok( $engine->supports($_), "OpenAI $model: $_ kept" ) for @TOOL_CAPS;
}

# With the flags honest, chat_f's own decisions apply instead of the croak:
# a forced named tool takes the ADR 0005 rewrite (json_schema + a synthetic
# ToolCall, no tools on the wire) and tool_choice none withholds the tools
# (Role::ChatControls::gate_tool_choice) -- neither puts a tool on the wire.
{
  my $mock = Test::MockAsyncHTTP->new( responses => [ Test::MockAsyncHTTP->mock_json_response( {
    choices => [ { message => { role => 'assistant', content => '{"city":"Oslo"}' },
      finish_reason => 'stop' } ],
  } ) ] );
  my $engine = openai( model => 'gpt-6-astra', _async_http => $mock );
  my $response = eval { $engine->chat_f( messages => ['hi'], tools => [$TOOL],
    tool_choice => { type => 'tool', name => 'get_weather' } )->get };
  ok( defined $response, 'chat_f gpt-6-astra, forced named tool: rewritten, answered' ) or diag $@;
  my ($sent) = $mock->requests;
  my $body = $sent && $json->decode( $sent->content );
  ok( $body && !exists $body->{tools}, 'forced named tool: no tools on the wire' );
  is( $body && $body->{response_format}{type}, 'json_schema', 'forced named tool: json_schema instead' );
  my $tc = $response && $response->tool_call('get_weather');
  ok( $tc && $tc->synthetic, 'forced named tool: a synthetic ToolCall' );
  is_deeply( $tc && $tc->arguments, { city => 'Oslo' }, 'forced named tool: its arguments' );
}
{
  my $mock = Test::MockAsyncHTTP->new( responses => [$REPLY] );
  my $engine = openai( model => 'gpt-6.1-sol', _async_http => $mock );
  my @warnings;
  local $SIG{__WARN__} = sub { push @warnings, $_[0] };
  my $response = eval { $engine->chat_f( messages => ['hi'], tools => [$TOOL],
    tool_choice => 'none' )->get };
  ok( defined $response, 'chat_f gpt-6.1-sol, tool_choice none: answered, not refused' ) or diag $@;
  my ($sent) = $mock->requests;
  my $body = $sent && $json->decode( $sent->content );
  ok( $body && !exists $body->{tools} && !exists $body->{tool_choice},
    'tool_choice none: tools and tool_choice withheld' );
  ok( ( grep { /tools are withheld/ } @warnings ), 'tool_choice none: the gate says so' );
}
# A choice the gate cannot withhold the tools for still croaks.
for my $choice ( 'auto', 'required' ) {
  my ( $body, $err ) = build( openai( model => 'gpt-6-astra' ), 'chat_request',
    tools => [$TOOL], tool_choice => $choice );
  ok( !$body, "chat_request gpt-6-astra + tools, tool_choice $choice: refused" );
}

# --- a per-request model override names the guard (k247) --------------------
#
# The guard follows chat_model, like every model-scoped wire decision; a
# per-request `model` that the guard would treat differently is named by
# Role::Chat::warn_model_override.

for my $case (
  [ 'gpt-6-astra', {} ],
  [ 'gpt-6-luna',  {} ],
  [ 'gpt-6-sol',   { reasoning_effort => 'high' } ],
) {
  my ( $override, $opts ) = @$case;
  my $engine = openai( model => 'gpt-5.6-terra' );
  my @warnings;
  local $SIG{__WARN__} = sub { push @warnings, $_[0] };
  $engine->warn_model_override( 'chat_f', { model => $override, tools => [$TOOL], %$opts }, 0 );
  ok( ( grep { /Chat Completions tools guard/ } @warnings ),
    "override gpt-5.6-terra -> $override + tools: the warning names the guard" )
    or diag join "", @warnings;
}
{
  # Same decision on both sides: nothing to name.
  my $engine = openai( model => 'gpt-6-luna', reasoning_effort => 'none' );
  my @warnings;
  local $SIG{__WARN__} = sub { push @warnings, $_[0] };
  $engine->warn_model_override( 'chat_f', { model => 'gpt-6-sol', tools => [$TOOL] }, 0 );
  ok( !( grep { /Chat Completions tools guard/ } @warnings ),
    'override gpt-6-luna -> gpt-6-sol at effort none: the guard does not differ' );
  # Without tools the guard is not consulted.
  $engine = openai( model => 'gpt-5.6-terra' );
  @warnings = ();
  $engine->warn_model_override( 'chat_f', { model => 'gpt-6-luna' }, 0 );
  ok( !( grep { /Chat Completions tools guard/ } @warnings ),
    'override gpt-5.6-terra -> gpt-6-luna without tools: the guard is not named' );
}
{
  # OpenAIResponses: there is no such guard on the responses wire.
  my $engine = responses( model => 'gpt-5.6-terra' );
  my @warnings;
  local $SIG{__WARN__} = sub { push @warnings, $_[0] };
  $engine->warn_model_override( 'chat_f', { model => 'gpt-6-astra', tools => [$TOOL] }, 0 );
  ok( !( grep { /Chat Completions tools guard/ } @warnings ),
    'OpenAIResponses override gpt-5.6-terra -> gpt-6-astra: the guard is not named' );
}

# --- a hand configuration claims the flags back (ADR 0043, k462) ------------
#
# The guard on gpt-6-astra / gpt-6.1-sol follows the capability, not the id: a
# hand-written engine file that claims tools_native back (a proxy or a
# deployment that does take tools there) is honoured, so the tools request
# goes out and the override warning has no guard to name. Without that, the
# flag would answer 1 while every tools request croaks -- the mismatch the
# layer-3 row exists to avoid.
{
  my $home = config_home();
  local $ENV{HOME}            = "$home";
  local $ENV{XDG_CONFIG_HOME} = "$home/.config";
  write_config( "$home/.config/langertha/engines/openai.yaml",
    "langertha_engine: 1\n+capabilities:\n"
    . "  - { match: gpt-6-astra, tools_native: true, tool_choice_auto: true }\n" );
  Langertha::Config->clear_cache;

  my $engine = openai( model => 'gpt-6-astra' );
  ok( $engine->supports('tools_native'), 'hand claim-back: gpt-6-astra supports tools_native' );
  for my $builder (qw( chat_request chat_stream_request )) {
    my ( $body, $err ) = build( $engine, $builder, tools => [$TOOL] );
    ok( $body, "hand claim-back: $builder gpt-6-astra + tools built" ) or diag $err;
    is( $body && $body->{tools}[0]{function}{name}, 'get_weather',
      "hand claim-back: $builder sends the tool" );
  }

  my ( $mocked, $mock ) = mocked( model => 'gpt-6-astra' );
  my $response = eval { $mocked->chat_f( messages => ['hi'], tools => [$TOOL] )->get };
  ok( defined $response, 'hand claim-back: chat_f gpt-6-astra + tools answered' ) or diag $@;
  is( $mock->request_count, 1, 'hand claim-back: chat_f sent the request' );

  my %decision = $engine->_model_scoped_wire_decisions( { tools => 1 }, { tools => [$TOOL] } );
  ok( !$decision{'Chat Completions tools guard'}, 'hand claim-back: the guard decision is off' );
  my @warnings;
  local $SIG{__WARN__} = sub { push @warnings, $_[0] };
  openai( model => 'gpt-5.6-terra' )
    ->warn_model_override( 'chat_f', { model => 'gpt-6-astra', tools => [$TOOL] }, 0 );
  ok( !( grep { /Chat Completions tools guard/ } @warnings ),
    'hand claim-back: override gpt-5.6-terra -> gpt-6-astra does not name the guard' )
    or diag join '', @warnings;

  # gpt-6.1-sol is not claimed back by that rule: still refused.
  my ( $body, $err ) = build( openai( model => 'gpt-6.1-sol' ), 'chat_request', tools => [$TOOL] );
  ok( !$body, 'hand claim-back for gpt-6-astra only: gpt-6.1-sol + tools still refused' );
}
Langertha::Config->clear_cache;

done_testing;
