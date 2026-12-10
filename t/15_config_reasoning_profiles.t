#!/usr/bin/env perl
# ABSTRACT: reasoning_profiles rules from configuration files: per-engine profile overlay over the built-in registry

use strict;
use warnings;
use FindBin (); use lib "$FindBin::Bin/lib"; use Test::ConfigIsolation;  # k464: not your engine configuration

use Test2::Bundle::More;
use lib 't/lib';
use JSON::MaybeXS ();
use Scalar::Util qw( refaddr );
use Test::ConfigHome qw( config_home write_config );

use Langertha::Config;
use Langertha::Reasoning::Profile;
use Langertha::Engine::AKI;
use Langertha::Engine::Anthropic;
use Langertha::Engine::Gemini;
use Langertha::Engine::MiniMax;
use Langertha::Engine::Ollama;
use Langertha::Engine::OpenAI;
use Langertha::Engine::OpenAIResponses;

# k446 phase 5 (ADR 0043 decisions 7 and 10, ADR 0023): a configuration file's
# reasoning_profiles rules give a model id a Reasoning::Profile on THAT engine
# class only. The table is first-wins, so the user rules are checked before the
# built-in registry: hand file, generated file, built-in rows. An id no user
# rule matches falls through to the registry (Profile->for_model). The profile
# decides what goes on the wire (the effort ladder, the toggle, the Gemini
# level, Ollama's think level) and, for the OpenAI engines, whether a
# temperature is dropped (ADR 0025). Profile objects stay refaddr-stable per
# configuration: Role::Chat compares them by identity to tell whether a
# per-request model flips a wire decision. A rule never touches the capability
# registry: where the engine's own table clears reasoning_effort for a model,
# a +capabilities rule is needed as well, exactly as for the built-in rows.

my $home = config_home();
local $ENV{HOME}            = "$home";
local $ENV{XDG_CONFIG_HOME} = "$home/.config";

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

sub engine {
  my ( $class, $model, @args ) = @_;
  my %url = $class =~ /Ollama\z/ ? ( url => 'http://127.0.0.1:9' ) : ();
  return "Langertha::Engine::$class"->new( api_key => 'k', model => $model, %url, @args );
}

sub profile { my ( $class, $model ) = @_; return engine( $class, $model )->reasoning_profile_for($model) }

sub registry { Langertha::Reasoning::Profile->for_model( $_[0] ) }

sub warnings_of {
  my ( $code ) = @_;
  my @warnings;
  local $SIG{__WARN__} = sub { push @warnings, @_ };
  $code->();
  return @warnings;
}

# The request body for one set of per-request controls, warnings collected.
sub body {
  my ( $engine, %controls ) = @_;
  my @warnings;
  local $SIG{__WARN__} = sub { push @warnings, @_ };
  my $body = $json->decode( $engine->chat_request( $engine->chat_messages('hi'),
    ( %controls ? ( controls => \%controls ) : () ) )->content );
  return wantarray ? ( $body, \@warnings ) : $body;
}

sub effort_on_chat { body( engine( 'OpenAI', $_[0] ), reasoning_effort => $_[1] )->{reasoning_effort} }

unconfigure();

# ----------------------------------------------------------------------
# No file: the engine seam is the registry, object for object
# ----------------------------------------------------------------------
for my $id ( 'gpt-5.6-terra', 'my-model', '', 'claude-opus-4-6' ) {
  is( refaddr( profile( 'OpenAI', $id ) ), refaddr( registry($id) ), "no file: '$id' resolves the registry's object" );
}
is( effort_on_chat( 'my-model', 'max' ), 'max', 'code: an unknown id passes max on chat completions' );
is( effort_on_chat( 'gpt-5.6-terra', 'max' ), undef, 'code: gpt-5.6-terra drops max on chat completions' );

# ----------------------------------------------------------------------
# like: alone
# ----------------------------------------------------------------------
configure( engines => openai => <<'YAML' );
+reasoning_profiles:
  - { match: my-model, like: gpt-5.6-terra }
YAML
{
  my $profile = profile( 'OpenAI', 'my-model' );
  my $terra   = registry('gpt-5.6-terra');
  ok( $profile->is_reasoning_model, 'like: my-model is a reasoning model now' );
  is_deeply( $profile->levels_by_wire, $terra->levels_by_wire, '  with the ladder of the model it is like' );
  is( $profile->model_match, 'my-model', '  matched by the rule, not by the like id' );
  isnt( refaddr($profile), refaddr($terra), '  its own object, the registry row is untouched' );
  like( $profile->source, qr{\Q$dir/engines/openai.yaml\E}, '  its source names the file' );
  is( effort_on_chat( 'my-model', 'max' ), undef, '  wire: max dropped on chat completions' );
  is( effort_on_chat( 'my-model', 'xhigh' ), 'xhigh', '  wire: xhigh sent' );
  is( effort_on_chat( 'my-model', 'none' ), 'none', '  wire: none sent' );
  is( effort_on_chat( 'gpt-5.6-terra', 'max' ), undef, '  the built-in row still applies to its own id' );
}

# ADR 0025: a model the rule makes a reasoning model drops a temperature
# while reasoning is active, and keeps it at effort none.
{
  my ( $body, $warnings ) = body( engine( 'OpenAI', 'my-model', temperature => 0.7 ), reasoning_effort => 'high' );
  ok( !exists $body->{temperature}, 'ADR 0025: effort high drops the temperature on a configured reasoning model' );
  is( $body->{reasoning_effort}, 'high', '  the effort goes on the wire' );
  ok( scalar( grep { /temperature/ } @$warnings ), '  with a warning' );
  ( $body ) = body( engine( 'OpenAI', 'my-model', temperature => 0.7 ), reasoning_effort => 'none' );
  is( $body->{temperature}, 0.7, '  effort none keeps it' );
  ( $body ) = body( engine( 'OpenAI', 'my-model', temperature => 0.7 ) );
  ok( !exists $body->{temperature}, '  no effort: the server default reasons, so it is dropped' );
  ( $body ) = body( engine( 'OpenAI', 'other-model', temperature => 0.7 ), reasoning_effort => 'high' );
  is( $body->{temperature}, 0.7, '  a model no rule names keeps it (unknown id, not reasoning)' );
}

# ----------------------------------------------------------------------
# explicit fields alone, and both
# ----------------------------------------------------------------------
configure( engines => openai => <<'YAML' );
+reasoning_profiles:
  - match: /^my-r/
    control: effort
    wire_format: openai
    levels: [low, high]
    levels_by_wire: { openai: [low, high] }
    is_reasoning_model: true
    source: my curation
  - match: my-both
    like: gpt-5.6-terra
    levels_by_wire: { openai: [low] }
YAML
{
  my $profile = profile( 'OpenAI', 'my-r1' );
  is( $profile->source, 'my curation', 'explicit fields: the given source' );
  ok( $profile->is_reasoning_model, '  is_reasoning_model as given' );
  is( effort_on_chat( 'my-r1', 'medium' ), undef, '  wire: medium is not in the ladder' );
  is( effort_on_chat( 'my-r1', 'high' ), 'high', '  wire: high is' );
  my $both = profile( 'OpenAI', 'my-both' );
  ok( $both->is_reasoning_model, 'like + fields: the like base fills what the rule leaves out' );
  is_deeply( $both->levels_by_wire, { openai => ['low'] }, '  the rule overrides what it names' );
  is( effort_on_chat( 'my-both', 'high' ), undef, '  wire: high dropped' );
  is( effort_on_chat( 'my-both', 'low' ), 'low', '  wire: low sent' );
}

# ----------------------------------------------------------------------
# Order: first match wins; hand before generated before built-in
# ----------------------------------------------------------------------
# A user rule for a built-in id beats the built-in row. gpt-5 (legacy) takes
# minimal and no none; gpt-5.6-terra the reverse -- each order gives a
# different wire.
configure( engines => openai => <<'YAML' );
+reasoning_profiles:
  - { match: gpt-5.6-terra, like: gpt-5 }
YAML
is( effort_on_chat( 'gpt-5.6-terra', 'minimal' ), 'minimal', 'user rule before the built-in row: minimal sent' );
is( effort_on_chat( 'gpt-5.6-terra', 'none' ), undef, '  none dropped' );

# Within one file the first matching rule wins.
configure( engines => openai => <<'YAML' );
+reasoning_profiles:
  - { match: /^my-/, like: gpt-5 }
  - { match: my-model, like: gpt-5.6-terra }
YAML
is( effort_on_chat( 'my-model', 'minimal' ), 'minimal', 'first rule of a file wins over a later one' );

# The generated file below the hand file, both above the built-in rows.
configure( generated => openai => <<'YAML' );
+reasoning_profiles:
  - { match: my-model, like: gpt-5 }
  - { match: gpt-5.6-luna, like: gpt-5 }
  - { match: my-gen, like: gpt-5 }
YAML
configure( engines => openai => <<'YAML' );
+reasoning_profiles:
  - { match: my-model, like: gpt-5.6-terra }
YAML
is( effort_on_chat( 'my-model', 'minimal' ), undef, 'hand rule before generated rule: the hand ladder' );
is( effort_on_chat( 'my-model', 'none' ), 'none', '  none sent' );
is( effort_on_chat( 'gpt-5.6-luna', 'minimal' ), 'minimal', 'generated rule before the built-in row' );
is( effort_on_chat( 'my-gen', 'minimal' ), 'minimal', 'a generated rule the hand file does not shadow applies' );
unconfigure();

# ----------------------------------------------------------------------
# exact vs /re/ vs /re/i
# ----------------------------------------------------------------------
configure( engines => openai => <<'YAML' );
+reasoning_profiles:
  - { match: my-model, like: gpt-5.6-terra }
  - { match: /^CASE-/, like: gpt-5.6-terra }
  - { match: /^nocase-/i, like: gpt-5.6-terra }
YAML
ok( profile( 'OpenAI', 'my-model' )->is_reasoning_model, 'exact id matches the id' );
ok( !profile( 'OpenAI', 'my-model-2' )->is_reasoning_model, '  and not a longer one' );
ok( !profile( 'OpenAI', 'case-x' )->is_reasoning_model, '/re/ is case-sensitive' );
ok( profile( 'OpenAI', 'CASE-x' )->is_reasoning_model, '  and matches its case' );
ok( profile( 'OpenAI', 'NOCASE-x' )->is_reasoning_model, '/re/i is not case-sensitive' );

# ----------------------------------------------------------------------
# Per-engine isolation
# ----------------------------------------------------------------------
ok( !profile( 'OpenAIResponses', 'my-model' )->is_reasoning_model,
  'a rule in openai.yaml does not reach OpenAIResponses (a subclass, its own file)' );
ok( !profile( 'Anthropic', 'my-model' )->is_reasoning_model, '  nor another engine class' );
is( refaddr( registry('my-model') ), refaddr( registry('') ), '  nor a direct Profile->for_model call' );
unconfigure();

# ----------------------------------------------------------------------
# -reasoning_profiles and the bare key
# ----------------------------------------------------------------------
configure( engines => openai => <<'YAML' );
-reasoning_profiles:
  - /\Agpt-5\.6(?!\d)/
YAML
{
  my $profile = profile( 'OpenAI', 'gpt-5.6-terra' );
  is( refaddr($profile), refaddr( registry('gpt-5.7') ), '-reasoning_profiles drops a built-in row: the next row applies' );
  is( effort_on_chat( 'gpt-5.6-terra', 'max' ), 'max', '  wire: max passes the uncurated gpt-5.N ladder' );
  is( refaddr( registry('gpt-5.6-terra') ), refaddr( registry('gpt-5.6') ), '  the registry itself keeps the row' );
}

configure( engines => openai => <<'YAML' );
-reasoning_profiles: [ /no-such-row/ ]
YAML
{
  my $engine = engine( 'OpenAI', 'gpt-5.6-terra' );
  my @warnings = warnings_of( sub { $engine->reasoning_profile_for('gpt-5.6-terra') } );
  is( scalar @warnings, 1, 'a - entry that removes nothing warns once' );
  like( $warnings[0] // '', qr{\Q$dir/engines/openai.yaml\E.*/no-such-row/}s, '  naming the file and the entry' );
  like( $warnings[0] // '', qr{/\\Agpt-5\\\.6\(\?!\\d\)/}, '  and listing the names it could have used' );
  is( scalar( warnings_of( sub { engine( 'OpenAI', 'x' )->reasoning_profile_for('x') } ) ), 0, '  only once' );
}

# A hand -entry removes a rule of the generated file by its match string.
configure( generated => openai => <<'YAML' );
+reasoning_profiles:
  - { match: my-model, like: gpt-5.6-terra }
YAML
configure( engines => openai => <<'YAML' );
-reasoning_profiles: [ my-model ]
YAML
ok( !profile( 'OpenAI', 'my-model' )->is_reasoning_model, 'a hand - entry removes a generated rule' );
unconfigure();

configure( engines => openai => <<'YAML' );
reasoning_profiles:
  - { match: my-model, like: gpt-5.6-terra }
YAML
{
  ok( profile( 'OpenAI', 'my-model' )->is_reasoning_model, 'bare reasoning_profiles: its own rules apply' );
  is( refaddr( profile( 'OpenAI', 'gpt-5.6-terra' ) ), refaddr( registry('') ),
    '  and every built-in row is gone: gpt-5.6-terra gets the provider default' );
  is( effort_on_chat( 'gpt-5.6-terra', 'max' ), 'max', '  wire: max is no longer dropped' );
  ok( !profile( 'OpenAI', 'gpt-5.6-terra' )->is_reasoning_model, '  nor is it a reasoning model' );
  ok( profile( 'OpenAIResponses', 'gpt-5.6-terra' )->is_reasoning_model, '  on this engine only' );
}
unconfigure();

# ----------------------------------------------------------------------
# refaddr stability and clear_cache
# ----------------------------------------------------------------------
configure( engines => openai => <<'YAML' );
+reasoning_profiles:
  - { match: my-model, like: gpt-5.6-terra }
YAML
{
  my $one = engine( 'OpenAI', 'my-model' );
  my $two = engine( 'OpenAI', 'my-model' );
  my $first = $one->reasoning_profile_for('my-model');
  is( refaddr( $one->reasoning_profile_for('my-model') ), refaddr($first), 'the same engine resolves the same object' );
  is( refaddr( $two->reasoning_profile_for('my-model') ), refaddr($first), '  so does another engine of the class' );
  is( refaddr( $one->reasoning_profile_for('gpt-5.6-terra') ), refaddr( registry('gpt-5.6-terra') ),
    '  an id no rule names is the registry object' );
  is( refaddr( $one->meta->clone_object( $one, chat_model => 'gpt-5.6-terra' )->reasoning_profile_for('my-model') ),
    refaddr($first), '  a clone (the per-request model probe) resolves the same object' );
  # Role::Chat's per-request model check compares the profiles by identity:
  # with the rule, my-model and other-model resolve different profiles, so a
  # per-request model crossing between them is a flipped wire decision.
  my $decision = sub {
    my %decisions = engine( 'OpenAI', $_[0] )->_model_scoped_wire_decisions( { reasoning => 1 }, {} );
    return $decisions{'reasoning profile'};
  };
  isnt( $decision->('my-model'), $decision->('other-model'),
    'the per-request model check sees the configured profile' );
  is( $decision->('my-model'), refaddr($first), '  by identity' );
  Langertha::Config->clear_cache;
  my $three = engine( 'OpenAI', 'my-model' );
  isnt( refaddr( $three->reasoning_profile_for('my-model') ), refaddr($first),
    'clear_cache: an engine built after it gets a fresh object' );
  is( refaddr( $one->reasoning_profile_for('my-model') ), refaddr($first), '  one built before keeps its own' );
  ok( $three->reasoning_profile_for('my-model')->is_reasoning_model, '  from the file read again' );
}
unconfigure();

# ----------------------------------------------------------------------
# The wire on other dialects
# ----------------------------------------------------------------------
configure( engines => openairesponses => <<'YAML' );
+reasoning_profiles:
  - { match: my-model, like: gpt-5.6-terra }
YAML
{
  my $effort = sub { ( body( engine( 'OpenAIResponses', $_[0] ), reasoning_effort => $_[1] )->{reasoning} // {} )->{effort} };
  is( $effort->( 'other', 'minimal' ), 'minimal', 'OpenAIResponses code: an unknown id passes minimal' );
  is( $effort->( 'my-model', 'minimal' ), undef, 'OpenAIResponses: the configured ladder drops minimal' );
  is( $effort->( 'my-model', 'max' ), 'max', '  and keeps max (Responses-only)' );
  my ( $body ) = body( engine( 'OpenAIResponses', 'my-model', temperature => 0.7 ), reasoning_effort => 'high' );
  ok( !exists $body->{temperature}, '  ADR 0025 on the responses wire: temperature dropped' );
}

configure( engines => anthropic => <<'YAML' );
+reasoning_profiles:
  - { match: my-claude, like: claude-opus-4-6 }
  - { match: my-fable, like: claude-fable-5 }
YAML
{
  is( body( engine( 'Anthropic', 'other' ), reasoning_effort => 'xhigh' )->{output_config}{effort}, 'xhigh',
    'Anthropic code: an unknown id sends xhigh' );
  ok( !exists body( engine( 'Anthropic', 'my-claude' ), reasoning_effort => 'xhigh' )->{output_config},
    'Anthropic: like claude-opus-4-6 drops xhigh' );
  is( body( engine( 'Anthropic', 'my-claude' ), reasoning_effort => 'max' )->{output_config}{effort}, 'max', '  sends max' );
  my $fable = body( engine( 'Anthropic', 'my-fable' ), reasoning_effort => 'high' );
  is( $fable->{output_config}{effort}, 'high', 'Anthropic: like a Fable-class model sends the effort' );
  ok( !exists $fable->{thinking}, '  and never a thinking block' );
  ok( exists body( engine( 'Anthropic', 'other' ), reasoning_effort => 'high' )->{thinking},
    '  where an unknown id gets one' );
}

configure( engines => gemini => <<'YAML' );
+reasoning_profiles:
  - { match: my-gemini, like: gemini-4-argon }
  - { match: my-budget, like: gemini-2.5-flash }
+capabilities:
  - { match: my-budget, thinking_budget: true, reasoning_effort: false }
YAML
{
  my $level = sub { body( engine( 'Gemini', $_[0] ), reasoning_effort => $_[1] )->{generationConfig}{thinkingConfig}{thinkingLevel} };
  is( $level->( 'other', 'medium' ), 'low', 'Gemini code: an unknown id collapses medium to low' );
  is( $level->( 'my-gemini', 'medium' ), 'medium', 'Gemini: like gemini-4-argon keeps medium' );
  is( $level->( 'my-gemini', 'minimal' ), 'low', '  and raises minimal to its floor' );
  is( body( engine( 'Gemini', 'my-budget' ), thinking_enabled => 0 )->{generationConfig}{thinkingConfig}{thinkingBudget}, 0,
    'Gemini: like gemini-2.5-flash turns the off switch into thinkingBudget 0' );
}

# The capability registry is not touched by a profile: MiniMax clears
# reasoning_effort for every model its own table does not name, so a profile
# alone sends nothing; with a +capabilities rule the toggle goes on the wire.
configure( engines => minimax => <<'YAML' );
+reasoning_profiles:
  - { match: my-mm, like: MiniMax-M3 }
YAML
ok( !exists body( engine( 'MiniMax', 'my-mm' ), reasoning_effort => 'none' )->{thinking},
  'MiniMax: a profile alone does not open reasoning_effort' );
configure( engines => minimax => <<'YAML' );
+reasoning_profiles:
  - { match: my-mm, like: MiniMax-M3 }
+capabilities:
  - { match: my-mm, reasoning_effort: true }
YAML
is_deeply( body( engine( 'MiniMax', 'my-mm' ), reasoning_effort => 'none' )->{thinking}, { type => 'disabled' },
  '  with +capabilities: the toggle of the profile' );
is_deeply( body( engine( 'MiniMax', 'my-mm' ), reasoning_effort => 'high' )->{thinking}, { type => 'adaptive' },
  '  on for any level' );

configure( engines => ollama => <<'YAML' );
+reasoning_profiles:
  - { match: my-oss, like: gpt-oss:20b }
YAML
is( body( engine( 'Ollama', 'other' ), reasoning_effort => 'xhigh' )->{think}, JSON::MaybeXS::true(),
  'Ollama code: an unknown id takes the boolean think' );
is( body( engine( 'Ollama', 'my-oss' ), reasoning_effort => 'xhigh' )->{think}, 'max',
  'Ollama: like gpt-oss takes the graded level' );
unconfigure();

# ----------------------------------------------------------------------
# Load-time errors name the file and the rule
# ----------------------------------------------------------------------
my @bad = (
  [ '{ match: m, like: no-such-model }', qr/\+reasoning_profiles\[0\]\.like: 'no-such-model' names no built-in reasoning profile/,
    'a like id the registry does not know' ],
  [ '{ match: m, control: turbo, wire_format: openai }', qr/\+reasoning_profiles\[0\]\.control: 'turbo' is not one of/,
    'a control outside the vocabulary' ],
  [ '{ match: m, like: gpt-5, levels: [ultra] }', qr/\+reasoning_profiles\[0\]\.levels\[0\]: 'ultra' is not one of/,
    'a level outside the vocabulary' ],
  [ '{ match: m, like: gemini-2.5-pro, budget_min: lots }', qr/\+reasoning_profiles\[0\]\.budget_min: must be a whole number/,
    'a budget that is not a number' ],
  [ '{ match: m, like: gpt-5, can_disable: maybe }', qr/\+reasoning_profiles\[0\]\.can_disable must be a boolean/,
    'a flag that is not a boolean' ],
  [ '{ match: m, levels: [low] }', qr/\+reasoning_profiles\[0\]: needs like: or both control and wire_format/,
    'no like and no control / wire_format' ],
  [ '{ match: m, like: gpt-5, gemini_level_for: high }', qr/\+reasoning_profiles\[0\]: 'gemini_level_for' is code in Langertha::Reasoning::Profile, not a field/,
    'a behavior of the profile given as data' ],
  [ '{ match: m, like: gpt-5, model_match: x }', qr/\+reasoning_profiles\[0\]: 'model_match' is set by match/,
    'model_match given as a field' ],
  # Checks on the resolved profile (like: + fields), each derived from what
  # a serializer of Langertha::Reasoning needs (review of phase 5).
  [ '{ match: m, control: effort, wire_format: gemini, is_gemini3: true }',
    qr/\+reasoning_profiles\[0\]: not a valid reasoning profile: control effort needs a level other than none in levels/,
    'an effort profile without levels (thinkingLevel null on Gemini, every effort dropped on Anthropic)' ],
  [ '{ match: m, like: gpt-5, levels: [none] }',
    qr/control effort needs a level other than none in levels/, 'an effort profile whose only level is none' ],
  [ '{ match: m, like: gemini-3.6-flash, levels: [xhigh] }',
    qr/is_gemini3 needs a Gemini thinkingLevel \(minimal, low, medium, high\) in levels/,
    'a Gemini 3 profile without a Gemini level (thinkingLevel null)' ],
  [ '{ match: m, like: gpt-5.6-terra, levels_by_wire: { openai: [] } }',
    qr/levels_by_wire\.openai needs a level other than none/, 'a per-wire ladder that drops every effort' ],
  [ '{ match: m, control: budget, wire_format: openai }',
    qr/control budget needs wire_format gemini/, 'a budget profile off the gemini wire (every effort croaks)' ],
  [ '{ match: m, like: gemini-2.5-flash, levels: [low] }',
    qr/control budget takes no levels/, 'a budget profile with an effort ladder' ],
  [ '{ match: m, like: gpt-5, budget_max: 100 }',
    qr/control effort takes no budget_max/, 'an effort profile with a budget field' ],
  [ '{ match: m, like: gemini-2.5-pro, budget_min: 900, budget_max: 100 }',
    qr/budget_min 900 is above budget_max 100/, 'budget_min above budget_max' ],
  [ '{ match: m, like: gemini-2.5-flash, off_value: 7 }',
    qr/off_value must be 0/, 'an off budget other than 0 (the off switch would contradict it)' ],
);
for my $case (@bad) {
  my ( $rule, $error, $name ) = @$case;
  configure( engines => openai => "+reasoning_profiles:\n  - $rule\n" );
  my $ok = eval { engine( 'OpenAI', 'm' ); 1 };
  my $err = $@;
  ok( !$ok, "load error: $name" );
  like( $err, qr{\Q$dir/engines/openai.yaml\E}, '  names the file' );
  like( $err, $error, '  and the rule' );
}
unconfigure();

# ----------------------------------------------------------------------
# An engine that reads no reasoning profile says so once
# ----------------------------------------------------------------------
configure( engines => aki => <<'YAML' );
+reasoning_profiles:
  - { match: m, like: gpt-5 }
YAML
{
  my @warnings = warnings_of( sub { engine( 'AKI', 'm' ); engine( 'AKI', 'm' ) } );
  is( scalar( grep { /reasoning_profiles/ } @warnings ), 1, 'an engine without a reasoning control warns once at construction' );
  like( $warnings[0] // '', qr{\Q$dir/engines/aki.yaml\E.*no reasoning_profiles table}s, '  naming the file' );
}
unconfigure();

# ----------------------------------------------------------------------
# The load-time checks hold for every shipped profile
# ----------------------------------------------------------------------
for my $row ( Langertha::Reasoning::Profile->registry, registry('') ) {
  my $name = ref $row->model_match ? Langertha::Config::Engine->match_string( $row->model_match ) : "'" . $row->model_match . "'";
  is_deeply( [ Langertha::Config::Engine->profile_problems($row) ], [], "built-in row $name passes the load checks" );
}

# Defensive: a Gemini 3 profile built by hand with no Gemini level sends no
# thinkingLevel at all rather than a null.
{
  my $profile = Langertha::Reasoning::Profile->new( control => 'effort', wire_format => 'gemini',
    is_gemini3 => 1, levels => ['xhigh'] );
  is_deeply( [ Langertha::Reasoning->new( effort => 'high', profile => $profile )->to('gemini') ], [],
    'no Gemini level: no thinkingConfig instead of thinkingLevel null' );
}

# ----------------------------------------------------------------------
# Messages about a profile from a file name the profile, not "Gemini 2.5"
# ----------------------------------------------------------------------
configure( engines => openai => <<'YAML' );
+reasoning_profiles:
  - { match: my-flash, like: gemini-2.5-flash }
YAML
{
  # The off switch on a budget profile becomes thinkingBudget 0, which only
  # the gemini wire carries: dropped with a warning on chat completions. The
  # profile has an off budget, so the warning does not claim the model
  # cannot switch off (the registry's provider default would).
  my ( $body, $warnings ) = body( engine( 'OpenAI', 'my-flash' ), thinking_enabled => 0 );
  my ($warning) = grep { /dropping thinking_enabled/ } @$warnings;
  like( $warning // '', qr/model 'my-flash' takes a thinking budget/, 'the dropped-switch warning reads the configured profile' );
  unlike( $warning // '', qr/cannot switch thinking off/, '  which has an off budget' );
  my $err = do { local $@; eval { body( engine( 'OpenAI', 'my-flash' ), reasoning_effort => 'high' ) }; $@ };
  like( $err, qr/'effort' is not valid on model 'my-flash'/, 'effort on a configured budget profile names the model' );
  like( $err, qr{\Q$dir/engines/openai.yaml\E}, '  and the profile source' );
  unlike( $err, qr/Gemini 2\.5/, '  not Gemini 2.5' );
}
configure( engines => openai => <<'YAML' );
+reasoning_profiles:
  - { match: my-effort, like: gpt-5 }
YAML
{
  my $err = do { local $@; eval { Langertha::Reasoning->new( thinking_budget => 100, model => 'my-effort',
    profile => engine( 'OpenAI', 'my-effort' )->reasoning_profile_for('my-effort') ) }; $@ };
  like( $err, qr/'thinking_budget' is not valid on model 'my-effort'/, 'a budget on a configured effort profile names the model' );
  like( $err, qr{\Q$dir/engines/openai.yaml\E}, '  and the profile source' );
}
unconfigure();

done_testing;
