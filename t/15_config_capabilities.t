#!/usr/bin/env perl
# ABSTRACT: capabilities rules from configuration files join layer 3 and change what goes on the wire

use strict;
use warnings;
use FindBin (); use lib "$FindBin::Bin/lib"; use Test::ConfigIsolation;  # k464: not your engine configuration

use Test2::Bundle::More;
use lib 't/lib';
use JSON::MaybeXS ();
use Moose::Util ();
use Test::ConfigHome qw( config_home write_config );

use Langertha::Config;
use Langertha::Engine::AKI;
use Langertha::Engine::Anthropic;
use Langertha::Engine::DeepSeek;
use Langertha::Engine::Gemini;
use Langertha::Engine::Groq;
use Langertha::Engine::TSystems;
use Time::HiRes qw( time );

# k446 phase 4 (ADR 0043 decisions 6, 7, 9; ADR 0019 layer 3): a user corrects
# the per-model capability table without a release. The file's rules join the
# engine's model_capability_corrections at the one consuming seam, in the
# later-wins order built-in < generated < hand, so a user rule beats the
# built-in one in both directions. A flag alone proves little (k393): each
# direction is also checked on the request the engine builds. Above the user's
# rules stay the role inventory (layer 1) and the engine-wide wire corrections
# (layer 2): a claim the wire cannot carry is dropped with one warning naming
# the file and the rule. The learned layer (ADR 0032) keeps its place after
# layer 3, so a probed fact still beats a user rule.

my $home = config_home();
local $ENV{HOME}            = "$home";
local $ENV{XDG_CONFIG_HOME} = "$home/.config";
local $ENV{LANGERTHA_ANTHROPIC_API_KEY} = 'test-anthropic';
local $ENV{LANGERTHA_DEEPSEEK_API_KEY}  = 'test-deepseek';
local $ENV{LANGERTHA_GEMINI_API_KEY}    = 'test-gemini';

my $dir  = "$home/.config/langertha";
my $json = JSON::MaybeXS->new( canonical => 1 );

sub configure {
  my ( $kind, $name, $yaml ) = @_;
  write_config( "$dir/$kind/$name.yaml", "langertha_engine: 1\n$yaml" );
  Langertha::Config->clear_cache;
}

sub unconfigure {
  unlink glob "$dir/*/*.yaml";
  Langertha::Config->clear_cache;
}

sub anthropic { Langertha::Engine::Anthropic->new( response_size => 256, @_ ) }

sub supports_for {
  my ( $class, $model, $cap ) = @_;
  return $class->new( model => $model )->supports($cap) ? 1 : 0;
}

# The request body of an Anthropic json_object call: a synthesized tool, forced
# by a named tool_choice where tool_choice_named holds, else tool_choice auto.
sub json_object_choice {
  my ( $engine ) = @_;
  my $body = $json->decode( $engine->chat_request( $engine->chat_messages('hi'),
    response_format => { type => 'json_object' } )->content );
  return $body->{tool_choice}{type};
}

sub temperature_on_wire {
  my ( $engine ) = @_;
  my @warnings;
  local $SIG{__WARN__} = sub { push @warnings, @_ };
  my $body = $json->decode( $engine->chat_request( $engine->chat_messages('hi') )->content );
  return exists $body->{temperature} ? 1 : 0;
}

sub warnings_of {
  my ( $code ) = @_;
  my @warnings;
  local $SIG{__WARN__} = sub { push @warnings, @_ };
  $code->();
  return @warnings;
}

unconfigure();

# ----------------------------------------------------------------------
# The built-in picture the rules below correct
# ----------------------------------------------------------------------
is( supports_for( 'Langertha::Engine::Anthropic', 'claude-fable-5-1', 'tool_choice_named' ), 0,
  'code: claude-fable-5-1 denies a forced named tool' );
is( json_object_choice( anthropic( model => 'claude-fable-5-1' ) ), 'auto', '  json_object degrades to tool_choice auto' );
is( supports_for( 'Langertha::Engine::Anthropic', 'claude-sonnet-4-6', 'tool_choice_named' ), 1,
  'code: claude-sonnet-4-6 claims it' );
is( json_object_choice( anthropic( model => 'claude-sonnet-4-6' ) ), 'tool', '  json_object forces the tool' );
is( temperature_on_wire( anthropic( model => 'claude-opus-4-7', temperature => 0.5 ) ), 0,
  'code: claude-opus-4-7 takes no temperature' );
is( temperature_on_wire( anthropic( model => 'claude-sonnet-4-6', temperature => 0.5 ) ), 1,
  'code: claude-sonnet-4-6 sends it' );

# ----------------------------------------------------------------------
# +capabilities: a user rule turns a capability ON where the code denies it
# and OFF where the code claims it -- on supports() and on the wire
# ----------------------------------------------------------------------
configure( engines => anthropic => <<'YAML' );
+capabilities:
  - match: claude-fable-5-1
    tool_choice_named: true
  - match: claude-sonnet-4-6
    tool_choice_named: false
    temperature: false
  - match: /^claude-opus-4-7/
    temperature: true
YAML
is( supports_for( 'Langertha::Engine::Anthropic', 'claude-fable-5-1', 'tool_choice_named' ), 1,
  'ON: claude-fable-5-1 claims tool_choice_named' );
is( json_object_choice( anthropic( model => 'claude-fable-5-1' ) ), 'tool', '  and the request forces the tool' );
is( supports_for( 'Langertha::Engine::Anthropic', 'claude-mythos-5-1', 'tool_choice_named' ), 0,
  '  a model the rule does not match keeps the built-in answer' );
is( supports_for( 'Langertha::Engine::Anthropic', 'claude-sonnet-4-6', 'tool_choice_named' ), 0,
  'OFF: claude-sonnet-4-6 no longer claims it' );
is( json_object_choice( anthropic( model => 'claude-sonnet-4-6' ) ), 'auto', '  and the request degrades to auto' );
is( temperature_on_wire( anthropic( model => 'claude-sonnet-4-6', temperature => 0.5 ) ), 0,
  '  temperature OFF: dropped from the request' );
is( temperature_on_wire( anthropic( model => 'claude-opus-4-7', temperature => 0.5 ) ), 1,
  'regex rule: temperature ON for claude-opus-4-7, sent' );
is( temperature_on_wire( anthropic( model => 'claude-opus-4-7-20261201', temperature => 0.5 ) ), 1,
  '  and for a dated id the pattern matches' );

# ----------------------------------------------------------------------
# match: exact id vs /re/ vs /re/i
# ----------------------------------------------------------------------
configure( engines => anthropic => <<'YAML' );
+capabilities:
  - { match: claude-opus-4, temperature: true }
  - { match: /^CLAUDE-OPUS-5$/, temperature: true }
  - { match: /^claude-sonnet-5$/i, temperature: true }
YAML
is( supports_for( 'Langertha::Engine::Anthropic', 'claude-opus-4-7', 'temperature' ), 0,
  'an exact id does not match a longer id' );
is( supports_for( 'Langertha::Engine::Anthropic', 'claude-opus-5', 'temperature' ), 0,
  '/re/ is case-sensitive' );
is( supports_for( 'Langertha::Engine::Anthropic', 'claude-sonnet-5', 'temperature' ), 1,
  '/re/i is not' );

# ----------------------------------------------------------------------
# Ordering: hand beats generated beats built-in; within a file the later rule
# wins
# ----------------------------------------------------------------------
unconfigure();
configure( generated => anthropic => "+capabilities:\n  - { match: claude-fable-5-1, tool_choice_named: true }\n" );
is( supports_for( 'Langertha::Engine::Anthropic', 'claude-fable-5-1', 'tool_choice_named' ), 1,
  'generated file beats the built-in rule' );
configure( engines => anthropic => "+capabilities:\n  - { match: /^claude-fable/, tool_choice_named: false }\n" );
is( supports_for( 'Langertha::Engine::Anthropic', 'claude-fable-5-1', 'tool_choice_named' ), 0,
  'hand file beats the generated file' );
configure( engines => anthropic => <<'YAML' );
+capabilities:
  - { match: claude-fable-5-1, tool_choice_named: false }
  - { match: /^claude-fable-5/, tool_choice_named: true }
YAML
is( supports_for( 'Langertha::Engine::Anthropic', 'claude-fable-5-1', 'tool_choice_named' ), 1,
  'a later rule in the same file beats an earlier one' );
unconfigure();

# ----------------------------------------------------------------------
# Operators: bare replaces every built-in rule, - removes one by its match
# string, - and + together remove first and then add
# ----------------------------------------------------------------------
configure( engines => anthropic => "capabilities:\n  - { match: claude-none, seed: false }\n" );
is( supports_for( 'Langertha::Engine::Anthropic', 'claude-fable-5-1', 'tool_choice_named' ), 1,
  'bare capabilities: the built-in tool_choice rule is gone' );
is( supports_for( 'Langertha::Engine::Anthropic', 'claude-opus-4-7', 'temperature' ), 1,
  '  so is the temperature rule' );
is( supports_for( 'Langertha::Engine::Anthropic', 'claude-2.1', 'image_input' ), 1,
  '  and the image_input rule' );

configure( engines => anthropic => "-capabilities:\n  - '/\\Aclaude-fable-5-1/'\n" );
is( supports_for( 'Langertha::Engine::Anthropic', 'claude-fable-5-1', 'tool_choice_named' ), 1,
  '-capabilities removes the built-in rule named by its match string' );
is( supports_for( 'Langertha::Engine::Anthropic', 'claude-mythos-5-1', 'tool_choice_named' ), 0,
  '  the other rules stay' );
is( supports_for( 'Langertha::Engine::Anthropic', 'claude-opus-4-7', 'temperature' ), 0,
  '  (temperature too)' );

configure( engines => anthropic => <<'YAML' );
-capabilities:
  - '/\Aclaude-opus-4-7/'
+capabilities:
  - { match: /\Aclaude-opus-4-7/, temperature: true, tool_choice_named: false }
YAML
my $opus = anthropic( model => 'claude-opus-4-7' );
ok( $opus->supports('temperature') && !$opus->supports('tool_choice_named'),
  '- and + of the same match string: removed first, then the new rule added' );

unconfigure();
configure( generated => anthropic => "+capabilities:\n  - { match: claude-fable-5-1, tool_choice_named: true }\n" );
configure( engines => anthropic => "-capabilities: [claude-fable-5-1]\n" );
is( supports_for( 'Langertha::Engine::Anthropic', 'claude-fable-5-1', 'tool_choice_named' ), 0,
  'the hand file removes a rule of the generated file by its match string (the built-in rule stays)' );
unconfigure();

# ----------------------------------------------------------------------
# Wire gates stay above user rules: a claim the wire cannot carry is dropped
# with one warning naming the file and the rule
# ----------------------------------------------------------------------
{
  configure( engines => deepseek => "+capabilities:\n  - { match: deepseek-flash, response_format_json_schema: true }\n" );
  my $engine = Langertha::Engine::DeepSeek->new( model => 'deepseek-flash' );
  my @warnings = warnings_of( sub { ok( !$engine->supports('response_format_json_schema'),
    'layer 2: DeepSeek clears json_schema for its whole endpoint, a user rule cannot claim it' ) } );
  is( scalar @warnings, 1, '  one warning' );
  like( $warnings[0] // '', qr{\Q$dir/engines/deepseek.yaml\E}, '  naming the file' );
  like( $warnings[0] // '', qr/deepseek-flash/, '  the rule' );
  like( $warnings[0] // '', qr/response_format_json_schema/, '  and the capability' );
  is( scalar( warnings_of( sub { $engine->supports('response_format_json_schema') } ) ), 0,
    '  and only once' );
}
{
  configure( engines => anthropic => "+capabilities:\n  - { match: /^claude/, embedding: true }\n" );
  my $engine = anthropic( model => 'claude-sonnet-4-6' );
  my @warnings = warnings_of( sub { ok( !$engine->supports('embedding'),
    'layer 1: no composed role gives Anthropic embeddings, a user rule cannot claim them' ) } );
  is( scalar @warnings, 1, '  one warning' );
  like( $warnings[0] // '', qr/embedding/, '  naming the capability' );
  like( $warnings[0] // '', qr{/\^claude/}, '  and the rule' );
}
{
  configure( engines => gemini => "+capabilities:\n  - { match: gemini-3.6-flash, tool_result_images: true }\n" );
  my $engine = Langertha::Engine::Gemini->new( model => 'gemini-3.6-flash', tool_wire_format => 'openai' );
  my @warnings = warnings_of( sub { ok( !$engine->supports('tool_result_images'),
    'tool wire without a native image form: the claim is dropped' ) } );
  is( scalar @warnings, 1, '  with one warning' );
  my $native = Langertha::Engine::Gemini->new( model => 'gemini-3.6-flash' );
  is( scalar( warnings_of( sub { ok( $native->supports('tool_result_images'), '  on the gemini wire it holds' ) } ) ), 0,
    '  without a warning' );
}
{
  configure( engines => aki => "+capabilities:\n  - { match: gpt_oss_chat, image_input: true }\n" );
  my $engine = Langertha::Engine::AKI->new( api_key => 'test-aki', model => 'gpt_oss_chat' );
  my @first = warnings_of( sub { ok( !$engine->supports('image_input'), 'AKI has no ImageInput role: no claim' ) } );
  is( scalar @first, 1, '  one warning' );
  Moose::Util::apply_all_roles( $engine, 'Langertha::Role::ImageInput' );
  ok( $engine->supports('image_input'),
    'a role applied at runtime opens the gate: engine_capabilities is not cached' );
}
unconfigure();

# A rule that only clears is never a wire question
{
  configure( engines => deepseek => "+capabilities:\n  - { match: deepseek-flash, tools_native: false }\n" );
  my $engine = Langertha::Engine::DeepSeek->new( model => 'deepseek-flash' );
  is( scalar( warnings_of( sub { ok( !$engine->supports('tools_native'), 'a user rule clears a layer-1 flag' ) } ) ), 0,
    '  silently' );
  unconfigure();
}

# ----------------------------------------------------------------------
# A hand rule beats the learned layer (ADR 0032): user configuration is never
# overridden by generated or probed data (k446 phase 8, reverses phase 4)
# ----------------------------------------------------------------------
{
  configure( engines => gemini => <<'YAML' );
+capabilities:
  - { match: gemini-3.6-flash, image_input: false }
  - { match: gemini-3.7-flash, image_input: true }
YAML
  my $off = Langertha::Engine::Gemini->new( model => 'gemini-3.6-flash' );
  ok( !$off->supports('image_input'), 'user rule clears image_input' );
  ok( !$off->supports('tool_result_images'), '  and with it the vision-gated tool-result images (ADR 0039)' );
  $off->import_learned_capabilities( { 'gemini-3.6-flash' => { image_input => 1 } } );
  ok( !$off->supports('image_input'), '  a learned fact does not re-assert what a hand rule cleared' );
  my $on = Langertha::Engine::Gemini->new( model => 'gemini-3.7-flash' );
  $on->import_learned_capabilities( { 'gemini-3.7-flash' => { image_input => 0 } } );
  ok( $on->supports('image_input'), 'a learned fact does not clear what a hand rule claims' );
  unconfigure();
}

# ----------------------------------------------------------------------
# Gemini: the generation branches are layer-3 rows now -- unchanged without a
# file, correctable with one
# ----------------------------------------------------------------------
{
  my %expect = (
    'gemini-2.5-pro'               => { thinking_budget => 1, reasoning_effort => 0, cached_content => 1 },
    'gemini-2.5-flash-preview-tts' => { thinking_budget => 0, reasoning_effort => 0, cached_content => 1 },
    'gemini-3.6-flash'             => { thinking_budget => 0, reasoning_effort => 1, cached_content => 1 },
    'gemini-4-argon'               => { thinking_budget => 0, reasoning_effort => 1, cached_content => 0 },
    'gemini-2.0-flash'             => { thinking_budget => 0, reasoning_effort => 1, cached_content => 0 },
  );
  for my $model ( sort keys %expect ) {
    my $engine = Langertha::Engine::Gemini->new( model => $model );
    is_deeply( { map { $_ => $engine->supports($_) ? 1 : 0 } keys %{ $expect{$model} } }, $expect{$model},
      "Gemini $model: generation flags as before" );
    ok( !$engine->supports('parallel_tool_use'), '  parallel_tool_use stays cleared (layer 2)' );
  }
  configure( engines => gemini => <<'YAML' );
+capabilities:
  - { match: gemini-2.0-flash, cached_content: true }
  - { match: /^gemini-2\.5-pro$/, reasoning_effort: true, thinking_budget: false }
  - { match: gemini-4-argon, thinking_budget: true }
YAML
  ok( Langertha::Engine::Gemini->new( model => 'gemini-2.0-flash' )->supports('cached_content'),
    'a user rule claims cached_content for a generation the code clears' );
  my $pro = Langertha::Engine::Gemini->new( model => 'gemini-2.5-pro' );
  ok( $pro->supports('reasoning_effort') && !$pro->supports('thinking_budget'),
    '  and swaps the 2.5 reasoning knob' );
  ok( Langertha::Engine::Gemini->new( model => 'gemini-4-argon' )->supports('thinking_budget'),
    '  thinking_budget, granted by a built-in row, can be claimed for another model' );
  unconfigure();
}

# ----------------------------------------------------------------------
# Groq: the no-model guard is a layer-3 walk over '' now, so a model that
# comes from the configuration is seen like a constructor model
# ----------------------------------------------------------------------
{
  local $ENV{LANGERTHA_GROQ_API_KEY} = 'test-groq';
  ok( !Langertha::Engine::Groq->new->supports('image_input'), 'Groq without a model: no image_input claim' );
  ok( Langertha::Engine::Groq->new( model => 'qwen/qwen3.8-27b' )->supports('image_input'), '  the vision model claims it' );
  local $ENV{LANGERTHA_ENGINE_GROQ_MODEL} = 'qwen/qwen3.8-27b';
  my $engine = Langertha::Engine::Groq->new;
  ok( $engine->supports('image_input'), '  also when the model comes from LANGERTHA_ENGINE_GROQ_MODEL' );
  is( $engine->model, 'qwen/qwen3.8-27b', '  (it does)' );
}

# ----------------------------------------------------------------------
# A wrapper that calls $orig without @_ (legal, e.g. applied at runtime) must
# not send the claim check into endless recursion (k446 review)
# ----------------------------------------------------------------------
{
  package Test::DropArgsWrapper;
  use Moose::Role;
  around engine_capabilities => sub { my ( $orig, $self ) = @_; return $self->$orig() };
}
{
  configure( engines => deepseek => "+capabilities:\n  - { match: deepseek-flash, response_format_json_schema: true }\n" );
  my $engine = Langertha::Engine::DeepSeek->new( model => 'deepseek-flash' );
  Moose::Util::apply_all_roles( $engine, 'Test::DropArgsWrapper' );
  my ( @warnings, $answer );
  my $ok = eval {
    local $SIG{ALRM} = sub { die "timeout\n" };
    local $SIG{__WARN__} = sub { push @warnings, @_ };
    alarm 20;
    $answer = $engine->supports('response_format_json_schema') ? 1 : 0;
    $engine->supports('response_format_json_schema');
    alarm 0;
    1;
  };
  alarm 0;
  ok( $ok, 'a wrapper dropping @_ terminates' ) or diag $@;
  is( $answer, 0, '  layer 2 still removes the claim' );
  is( scalar( grep { /response_format_json_schema/ } @warnings ), 1, '  with exactly one warning' );
  unconfigure();
}

# Cost: a claim layer 2 lets pass, and one it removes, against no file at all
{
  my $time = sub {
    my ( $engine ) = @_;
    my $start = time;
    $engine->engine_capabilities for 1 .. 300;
    return time - $start;
  };
  my $plain = $time->( Langertha::Engine::DeepSeek->new( model => 'deepseek-flash' ) );
  configure( engines => deepseek => "+capabilities:\n  - { match: deepseek-flash, response_format_json_schema: true, temperature: true }\n" );
  my @warnings;
  local $SIG{__WARN__} = sub { push @warnings, @_ };
  my $claimed = $time->( Langertha::Engine::DeepSeek->new( model => 'deepseek-flash' ) );
  note sprintf 'engine_capabilities x300: no file %.3fs, file claims (one removed by layer 2) %.3fs', $plain, $claimed;
  unconfigure();
}

# ----------------------------------------------------------------------
# A removal entry that removes nothing says so, once
# ----------------------------------------------------------------------
{
  configure( engines => anthropic => "-capabilities:\n  - claude-fable-5-1\n  - '/\\Aclaude-fable-5-1/'\n" );
  my $engine = anthropic( model => 'claude-fable-5-1' );
  my @warnings = warnings_of( sub { $engine->supports('tool_choice_named'); $engine->supports('chat') } );
  is( scalar @warnings, 1, '-capabilities: one warning for the entry that matched no rule' );
  like( $warnings[0] // '', qr{\Q$dir/engines/anthropic.yaml\E}, '  naming the file' );
  like( $warnings[0] // '', qr/'claude-fable-5-1'/, '  and the entry' );
  unconfigure();
}

# ----------------------------------------------------------------------
# A flagged built-in row (TSystems, qr//i) is named with its flag
# ----------------------------------------------------------------------
{
  local $ENV{LANGERTHA_TSYSTEMS_API_KEY} = 'test-tsystems';
  ok( Langertha::Engine::TSystems->new( model => 'Gemma-4-31B' )->supports('image_input'), 'TSystems: the /i row grants image_input' );
  configure( engines => tsystems => "-capabilities:\n  - '/\\Agemma-?4(?!\\d)/i'\n" );
  ok( !Langertha::Engine::TSystems->new( model => 'Gemma-4-31B' )->supports('image_input'),
    '  removed by its match string with the flag' );
  configure( engines => tsystems => "-capabilities:\n  - '/\\Agemma-?4(?!\\d)/'\n" );
  my @warnings = warnings_of( sub {
    ok( Langertha::Engine::TSystems->new( model => 'Gemma-4-31B' )->supports('image_input'), '  without the flag it names another rule' );
  } );
  is( scalar @warnings, 1, '  and warns that it removed nothing' );
  unconfigure();
}

# Every built-in rule of every engine can be named in a removal list
{
  my $checked = 0;
  for my $file ( sort glob 'lib/Langertha/Engine/*.pm' ) {
    my ($name) = $file =~ m{/(\w+)\.pm\z};
    my $class = "Langertha::Engine::$name";
    eval "require $class; 1" or die $@;
    # (The response_sizes rule list is gone, Q49: the built-in per-model sizes
    # are overridden through defaults.response_size, not removed.)
    for my $section ( [ capabilities => 'model_capability_corrections' ] ) {
      my ( $key, $table ) = @$section;
      next unless $class->can($table);
      my @pairs = $class->$table;
      my @rules;
      while ( my ( $matcher, $values ) = splice @pairs, 0, 2 ) {
        push @rules, { matcher => $matcher, values => ref $values ? $values : { size => $values } };
      }
      for my $i ( 0 .. $#rules ) {
        my $entry = Langertha::Config::Engine->match_string( $rules[$i]{matcher} );
        my $config = eval {
          Langertha::Config::Engine->new( engine_class => $class, layers => [
            Langertha::Config::Engine->validate_layer( { langertha_engine => 1, "-$key" => [$entry] }, 'test' ),
          ] );
        };
        ok( 0, "$class $key: '$entry' is a valid removal entry: $@" ), next unless $config;
        my $left = $config->fold_rules( $key, \@rules );
        ok( !grep( { $_ == $rules[$i] } @$left ), "$class $key: '$entry' removes its own rule" )
          or next;
        $checked++;
      }
    }
  }
  ok( $checked > 80, "every built-in rule name is a removal entry ($checked rules)" );
}

# ----------------------------------------------------------------------
# Caching: compiled per configuration, dropped by clear_cache; an engine keeps
# the configuration it was built with
# ----------------------------------------------------------------------
{
  configure( engines => anthropic => "+capabilities:\n  - { match: claude-fable-5-1, tool_choice_named: true }\n" );
  my $before = anthropic( model => 'claude-fable-5-1' );
  ok( $before->supports('tool_choice_named'), 'rule in effect' );
  configure( engines => anthropic => "+capabilities:\n  - { match: claude-other, tool_choice_named: true }\n" );
  ok( !anthropic( model => 'claude-fable-5-1' )->supports('tool_choice_named'),
    'after clear_cache a new engine reads the changed file' );
  ok( $before->supports('tool_choice_named'), '  the engine built before keeps its configuration' );
  unconfigure();
  ok( !anthropic( model => 'claude-fable-5-1' )->supports('tool_choice_named'), 'no file: the built-in answer' );
}

done_testing;
