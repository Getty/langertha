#!/usr/bin/env perl
# ABSTRACT: Langertha::Config::Engine - schema validation, merge operators, match patterns, safe YAML

use strict;
use warnings;
use FindBin (); use lib "$FindBin::Bin/lib"; use Test::ConfigIsolation;  # k464: not your engine configuration

use Test2::Bundle::More;
use lib 't/lib';
use Path::Tiny ();
use Test::ConfigHome qw( config_home write_config );

use Langertha::Config;
use Langertha::Config::Engine;

# k446: a configuration file describes an engine class and is written by a
# user, so it is validated like the provider manifest (ADR 0029) and the
# error rules (k389): a closed key set at every level, a schema marker, no
# secrets, typed values. The merge operators (bare = replace, +key = add,
# -key = remove) are the maintainer's decision of 2026-12-10; the file must
# be plain data (no tags, no aliases, no Perl objects) and a match pattern
# can never run code.

my $home = config_home();
local $ENV{HOME}            = "$home";
local $ENV{XDG_CONFIG_HOME} = "$home/.config";

my $class = 'Langertha::Config::Engine';

sub layer  { $class->validate_layer( { langertha_engine => 1, %{ $_[0] } }, 'test.yaml' ) }
sub config { $class->new( engine_class => 'Langertha::Engine::OpenAI', layers => [@_] ) }

sub rejects {
  my ( $data, $like, $name ) = @_;
  my $ok = eval { $class->validate_layer( $data, 'test.yaml' ); 1 };
  ok( !$ok, "rejected: $name" );
  like( $@, $like, "  message: $name" );
  like( $@, qr/\ALangertha::Config: test\.yaml: /, "  names the file: $name" );
}

sub v1 { return { langertha_engine => 1, %{ $_[0] } } }

# ----------------------------------------------------------------------
# A complete file of the planned schema validates
# ----------------------------------------------------------------------
{
  my $file = write_config( "$home/full.yaml", <<'YAML' );
langertha_engine: 1
extends: OpenAI
provider_name: my-gateway
verification: unverified
engine:
  dialect: openai-chat
  base_url: https://llm.example.com/v1
  auth: api_key
defaults:
  model: my-model
  embedding_model: my-embedder
  transcription_model: my-whisper
  image_model: my-painter
  response_size:
    my-model: 8192
    /^my-/: 2048
    default: 4096
+static_models:
  - id: my-model
  - my-other-model
models:
  my-model:
    context_window: 131072
    price: { input_per_million: 1, output_per_million: 2.5, cached_input_per_million: 0.1 }
+capabilities:
  - match: /^my-model/i
    image_input: true
    tool_choice_named: false
+reasoning_profiles:
  - { match: my-model, like: gpt-5.6-terra, levels: [low, high], can_disable: false }
learned:
  my-model: { image_input: true }
YAML
  my $layer = Langertha::Config->instance->load_file("$file");
  my $config = config($layer);
  is( $config->extends_class, 'OpenAI', 'extends stored' );
  is( $config->provider_name, 'my-gateway', 'provider_name stored' );
  is( $config->verification, 'unverified', 'verification stored' );
  is_deeply( $config->engine_settings,
    { dialect => 'openai-chat', base_url => 'https://llm.example.com/v1', auth => 'api_key' }, 'engine stored' );
  is_deeply( $config->defaults, {
    model => 'my-model', embedding_model => 'my-embedder', transcription_model => 'my-whisper',
    image_model => 'my-painter', response_size => { 'my-model' => 8192, '/^my-/' => 2048, default => 4096 },
  }, 'defaults stored' );
  is( $config->response_size_for('my-model'), 8192, 'response_size: exact id' );
  is( $config->response_size_for('my-other'), 2048, '  pattern' );
  is( $config->response_size_for('x'), 4096, '  default' );
  is_deeply( $config->merge_list( static_models => [ { id => 'builtin' } ] ),
    [ { id => 'builtin' }, { id => 'my-model' }, { id => 'my-other-model' } ],
    '+static_models adds, a plain string is an id' );
  is( $config->merge_map( models => {} )->{'my-model'}{price}{output_per_million}, 2.5, 'models stored' );
  is( scalar @{ $config->merge_list( capabilities => [] ) }, 1, 'capabilities stored' );
  ok( $config->merge_map( learned => {} )->{'my-model'}{image_input}, 'learned stored' );
}

# ----------------------------------------------------------------------
# Version marker
# ----------------------------------------------------------------------
rejects( { defaults => { model => 'x' } }, qr/'langertha_engine: 1' is missing/, 'no schema marker' );
rejects( { langertha_engine => 2, whatever => 1 }, qr/unsupported version 2/, 'another version, checked before keys' );
rejects( { langertha_engine => '1' }, qr/must be the number 1/, 'the string "1"' );
rejects( { langertha_engine => 1.5 }, qr/must be the number 1/, 'not whole' );

# ----------------------------------------------------------------------
# Unknown keys at every level, secret-shaped keys
# ----------------------------------------------------------------------
rejects( v1( { bogus => 1 } ), qr/unknown key 'bogus'/, 'unknown top-level key' );
rejects( v1( { defaults => { modle => 'x' } } ), qr/defaults: unknown key 'modle'/, 'unknown key in defaults' );
rejects( v1( { engine => { url => 'https://x.example' } } ), qr/engine: unknown key 'url'/, 'unknown key in engine' );
rejects( v1( { static_models => [ { id => 'a', name => 'A' } ] } ), qr/static_models\[0\]: unknown key 'name'/,
  'unknown key in a static model' );
rejects( v1( { models => { m => { context => 1 } } } ), qr/models\.m: unknown key 'context'/, 'unknown key in a model' );
rejects( v1( { models => { m => { price => { input => 1 } } } } ), qr/models\.m\.price: unknown key 'input'/,
  'unknown key in a price' );
rejects( v1( { capabilities => [ { match => 'm', vision => 1 } ] } ), qr/capabilities\[0\]: unknown key 'vision'/,
  'unknown capability name' );
rejects( v1( { reasoning_profiles => [ { match => 'm', effort => 'high' } ] } ),
  qr/reasoning_profiles\[0\]: unknown key 'effort'/, 'unknown key in a profile' );
# Error classification is code (maintainer answer Q48): the section is refused
# in every form, pointing to the place that configures it: a subclass of
# Langertha::Error, given to the engine as error_class (karr k466).
for my $key (qw( errors +errors -errors )) {
  rejects( v1( { $key => $key eq '-errors' ? ['x'] : { kind => [] } } ),
    qr/'\Q$key\E': error classification is not configurable in an engine file; .*classification_rules.*Langertha::Error.*error_class => 'My::Error'/s,
    "the $key section" );
}
rejects( v1( { learned => { m => { tools_native => 1 } } } ), qr/learned\.m: unknown key 'tools_native'/,
  'unknown learned capability' );

rejects( v1( { api_key => 'sk-123' } ), qr/key 'api_key': secrets never go into a configuration file/, 'api_key' );
rejects( v1( { apiKey => 'sk-123' } ), qr/secrets never go into a configuration file/, 'apiKey' );
rejects( v1( { token => 'x' } ), qr/secrets never go into a configuration file/, 'token' );
rejects( v1( { engine => { password => 'x' } } ), qr/engine: key 'password': secrets never go/, 'nested password' );
rejects( v1( { engine => { base_url => 'https://user:secret@llm.example.com/v1' } } ),
  qr/engine\.base_url: must not carry userinfo/, 'credentials in the url' );
rejects( v1( { engine => { base_url => 'https://llm.example.com/v1?key=secret' } } ),
  qr/engine\.base_url: must not carry a query string/, 'key in the url query' );

# ----------------------------------------------------------------------
# Wrong types
# ----------------------------------------------------------------------
rejects( v1( { defaults => [] } ), qr/defaults: must be a mapping/, 'defaults as a list' );
rejects( v1( { defaults => { model => [] } } ), qr/defaults\.model: must be a string/, 'model as a list' );
rejects( v1( { defaults => { model => '' } } ), qr/defaults\.model: must not be empty/, 'empty model' );
rejects( v1( { defaults => { response_size => 0 } } ), qr/response_size: must be a positive whole number/, 'size 0' );
rejects( v1( { defaults => { response_size => '4096' } } ), qr/response_size: must be a positive whole number/,
  'size as a string' );
rejects( v1( { static_models => { a => 1 } } ), qr/static_models: must be a list/, 'static_models as a map' );
rejects( v1( { static_models => [ 'a', 'a' ] } ), qr/duplicate id 'a'/, 'duplicate static model' );
rejects( v1( { models => [] } ), qr/models: must be a mapping/, 'models as a list' );
rejects( v1( { models => { m => { context_window => -1 } } } ), qr/context_window: must be a positive/, 'negative window' );
rejects( v1( { capabilities => [ { match => 'm', image_input => 'yes' } ] } ), qr/image_input must be a boolean/,
  'capability as a string' );
rejects( v1( { capabilities => [ { match => 'm' } ] } ), qr/names no capability/, 'rule without a capability' );
rejects( v1( { capabilities => [ { image_input => 1 } ] } ), qr/match is required/, 'rule without match' );
rejects( v1( { reasoning_profiles => [ { match => 'm', control => 'turbo' } ] } ), qr/control: 'turbo' is not one of/,
  'profile enum value' );
rejects( v1( { reasoning_profiles => [ { match => 'm', levels => ['ultra'] } ] } ), qr/levels\[0\]: 'ultra' is not one of/,
  'profile level value' );
rejects( v1( { verification => 'trust-me' } ), qr/verification: must be live, documentation-derived or unverified/,
  'verification value' );
rejects( v1( { extends => 'Not A Class' } ), qr/extends: must be an engine class name/, 'extends value' );
rejects( v1( { engine => { dialect => 'Open AI' } } ), qr/engine\.dialect must match/, 'dialect token' );

# ----------------------------------------------------------------------
# Merge operators
# ----------------------------------------------------------------------
my @builtin_models = map { { id => $_ } } qw( a b c );

{
  my $bare = config( layer( { static_models => ['x'] } ) );
  is_deeply( $bare->merge_list( static_models => \@builtin_models ), [ { id => 'x' } ],
    'list: a bare key replaces the built-in list' );
  my $plus = config( layer( { '+static_models' => [ 'x', { id => 'b' } ] } ) );
  is_deeply( $plus->merge_list( static_models => \@builtin_models ),
    [ map { { id => $_ } } qw( a b c x ) ], 'list: +key adds (a known id replaces in place)' );
  my $minus = config( layer( { '-static_models' => ['b'] } ) );
  is_deeply( $minus->merge_list( static_models => \@builtin_models ),
    [ map { { id => $_ } } qw( a c ) ], 'list: -key removes by id' );
  my $both = config( layer( { '-static_models' => ['a'], '+static_models' => ['a2'] } ) );
  is_deeply( $both->merge_list( static_models => \@builtin_models ),
    [ map { { id => $_ } } qw( b c a2 ) ], 'list: - and + together, remove first then add' );
  my $re_add = config( layer( { '-static_models' => ['a'], '+static_models' => ['a'] } ) );
  is_deeply( $re_add->merge_list( static_models => \@builtin_models ),
    [ map { { id => $_ } } qw( b c a ) ], 'list: removing and adding the same id moves it last' );
}

{
  my @rules = ( { match => '/^gpt/i', image_input => 1 }, { match => 'gpt-x', image_input => 0 } );
  my $minus = config( layer( { '-capabilities' => ['/^gpt/i'] } ) );
  is_deeply( $minus->merge_list( capabilities => \@rules ), [ $rules[1] ], 'rule list: -key removes by match string' );
  my $bare = config( layer( { capabilities => [ { match => 'z', tools_native => 0 } ] } ) );
  is( scalar @{ $bare->merge_list( capabilities => \@rules ) }, 1, 'rule list: a bare key replaces every built-in rule' );
}

{
  my %builtin = ( a => { context_window => 1 }, b => { context_window => 2 } );
  my $bare = config( layer( { models => { x => { context_window => 9 } } } ) );
  is_deeply( [ sort keys %{ $bare->merge_map( models => \%builtin ) } ], ['x'], 'map: a bare key replaces' );
  my $plus = config( layer( { '+models' => { b => { context_window => 20 }, x => { context_window => 9 } } } ) );
  is_deeply( $plus->merge_map( models => \%builtin ),
    { a => { context_window => 1 }, b => { context_window => 20 }, x => { context_window => 9 } },
    'map: +key adds and replaces whole entries' );
  my $minus = config( layer( { '-models' => ['a'] } ) );
  is_deeply( [ sort keys %{ $minus->merge_map( models => \%builtin ) } ], ['b'], 'map: -key removes by id' );
  my $both = config( layer( { '-models' => ['a'], '+models' => { a => { context_window => 5 } } } ) );
  is( $both->merge_map( models => \%builtin )->{a}{context_window}, 5, 'map: - and + together' );
}

{
  # Two file layers: generated below hand.
  my $generated = layer( { defaults => { model => 'gen', embedding_model => 'gen-embed' },
    static_models => [ 'g1', 'g2' ] } );
  my $config = config( $generated, layer( { '+defaults' => { model => 'hand' }, '-static_models' => ['g1'],
    '+static_models' => ['h1'] } ) );
  is_deeply( $config->defaults, { model => 'hand', embedding_model => 'gen-embed' }, 'defaults: +key over the generated layer' );
  is_deeply( $config->merge_list( static_models => \@builtin_models ), [ map { { id => $_ } } qw( g2 h1 ) ],
    'hand +/- applies to the generated replacement' );
  # Q45a: for defaults and engine a bare key and +key are the same: key by key.
  my $bare = config( $generated, layer( { defaults => { model => 'hand' } } ) );
  is_deeply( $bare->defaults, { model => 'hand', embedding_model => 'gen-embed' },
    'defaults: a bare key changes only the keys it names' );
  my $engine_bare = config( layer( { engine => { dialect => 'openai-chat', auth => 'api_key' } } ),
    layer( { engine => { auth => 'none' } } ) );
  is_deeply( $engine_bare->engine_settings, { dialect => 'openai-chat', auth => 'none' }, 'engine: the same, key by key' );
  my $bare_minus = config( $generated, layer( { '-defaults' => ['embedding_model'], defaults => { model => 'hand' } } ) );
  is_deeply( $bare_minus->defaults, { model => 'hand' }, 'defaults: a bare key and -key stand together, removal first' );
  rejects( v1( { defaults => { model => 'a' }, '+defaults' => { model => 'b' } } ),
    qr/defaults: a bare 'defaults' and '\+defaults' mean the same; write one of them/, 'bare and + of defaults' );
  my $minus = config( $generated, layer( { '-defaults' => ['embedding_model'] } ) );
  is_deeply( $minus->defaults, { model => 'gen' }, 'defaults: -key drops a key (it falls through to the engine)' );
  # response_size merges key by key; a plain number is the default key.
  my $sizes = config( layer( { defaults => { response_size => { a => 1, b => 2, default => 3 } } } ),
    layer( { '+defaults' => { response_size => { b => 20 } } } ) );
  is_deeply( $sizes->defaults->{response_size}, { a => 1, b => 20, default => 3 }, 'response_size: the hand map overrides key by key' );
  my $number = config( layer( { defaults => { response_size => { a => 1, default => 3 } } } ),
    layer( { '+defaults' => { response_size => 30 } } ) );
  is_deeply( $number->defaults->{response_size}, { a => 1, default => 30 }, 'response_size: a plain number sets default only' );
  rejects( v1( { '-defaults' => ['url'] } ), qr/-defaults: unknown key 'url'/, '-defaults names an unknown key' );
}

{
  my @order = (
    layer( { '+capabilities' => [ { match => 'g', image_input => 1 } ] } ),
    layer( { '+capabilities' => [ { match => 'h1', image_input => 1 }, { match => 'h2', image_input => 1 } ] } ),
  );
  my $config = config(@order);
  my $builtin = [ { match => 'b', image_input => 0 } ];
  is_deeply( [ map { $_->{match} } @{ $config->merge_list( capabilities => $builtin ) } ], [qw( b g h1 h2 )],
    'later_wins order: built-in, generated, hand' );
  is_deeply( [ map { $_->{match} } @{ $config->merge_list( capabilities => $builtin, order => 'first_wins' ) } ],
    [qw( h1 h2 g b )], 'first_wins order: hand, generated, built-in, each in file order' );
}

rejects( v1( { static_models => ['a'], '+static_models' => ['b'] } ),
  qr/a bare 'static_models' replaces the layer below and cannot stand with/, 'bare and + of one key' );
rejects( v1( { models => {}, '-models' => ['a'] } ), qr/a bare 'models' replaces/, 'bare and - of one key' );
rejects( v1( { '+extends' => 'OpenAI' } ), qr/extends is a single value and takes no \+ or - operator/, '+ on a scalar' );
rejects( v1( { '- models' => ['a'] } ), qr/write '-models' without the space/, 'quoted "- models" key' );
rejects( [ { '-models' => ['a'] } ], qr/'- models:' is a list item; to remove entries write the key '-models:'/,
  'the document is a list (the "- models" typo)' );
rejects( v1( { '-static_models' => 'a' } ), qr/-static_models: must be a list/, '-key takes a list' );

# ----------------------------------------------------------------------
# match: exact id or /re/ with only the i flag
# ----------------------------------------------------------------------
is( $class->compile_match('gpt-5.6-terra'), 'gpt-5.6-terra', 'exact id stays a string' );
{
  my $re = $class->compile_match('/^gpt-5/');
  is( ref $re, 'Regexp', '/re/ is a regex' );
  ok( 'gpt-5.6' =~ $re && 'GPT-5.6' !~ $re, '  case-sensitive' );
  my $re_i = $class->compile_match('/^gpt-5/i');
  ok( 'GPT-5.6' =~ $re_i, '/re/i is case-insensitive' );
}
for my $case (
  [ '/^a/x',             qr/flag 'x' is not allowed, only i/,   'another flag' ],
  [ '/^a/im',            qr/flag 'im' is not allowed/,           'two flags' ],
  [ '/(unclosed/',       qr/not a valid pattern/,                'bad regex' ],
  [ '//',                qr/is not \/pattern\//,                 'empty pattern' ],
  [ '/abc',              qr/is not \/pattern\//,                 'no closing slash' ],
  [ '/(?{ 1 })/',        qr/code blocks are not allowed/,        '(?{ })' ],
  [ '/(??{ "a" })/',     qr/code blocks are not allowed/,        '(??{ })' ],
  [ '/(*{ 1 })/',        qr/code blocks are not allowed/,        '(*{ })' ],
  [ '/' . ( 'a' x 255 ) . '/', qr/longer than 256 characters/,   'too long' ],
  [ 'a' x 257,           qr/longer than 256 characters/,         'exact id too long' ],
  [ "a\nb",              qr/control characters/,                 'control character' ],
  [ '/(?i)gpt/',         qr/inline flags such as \(\?i\)/,       'inline (?i)' ],
  [ '/(?x) g p t/',      qr/inline flags/,                       'inline (?x)' ],
  [ '/(?s)a.b/',         qr/inline flags/,                       'inline (?s)' ],
  [ '/(?m)^a/',          qr/inline flags/,                       'inline (?m)' ],
  [ '/(?x:a b)/',        qr/inline flags/,                       'scoped (?x:...)' ],
  [ '/(?i:gpt)/',        qr/inline flags/,                       'scoped (?i:...)' ],
  [ '/(?^:a)/',          qr/inline flags/,                       '(?^:...)' ],
  [ '/(?^x)a/',          qr/inline flags/,                       '(?^x)' ],
  [ '/(?-i)a/',          qr/inline flags/,                       '(?-i)' ],
) {
  my ( $match, $like, $name ) = @$case;
  my $ok = eval { $class->compile_match($match); 1 };
  ok( !$ok, "match rejected: $name" );
  like( $@, $like, "  message: $name" );
}
ok( eval { $class->compile_match( '/' . ( 'a' x 254 ) . '/' ); 1 }, 'a 256-character match is allowed' );
ok( eval { $class->compile_match('/^(?:gpt|o)-(?=\d)(?<v>\d+)(?!x)/'); 1 },
  'non-capturing, lookaround and named groups are not flags' ) or diag $@;
rejects( v1( { capabilities => [ { match => '/(?{ system("x") })/', image_input => 1 } ] } ),
  qr/capabilities\[0\]\.match: code blocks are not allowed/, 'code block in a rule' );
rejects( v1( { '-capabilities' => ['/a/s'] } ), qr/-capabilities\[0\]: flag 's' is not allowed/,
  'a -capabilities name is a match too' );

# ----------------------------------------------------------------------
# YAML: plain data only, parsed with the safe settings
# ----------------------------------------------------------------------
sub file_rejects {
  my ( $yaml, $like, $name ) = @_;
  my $file = write_config( "$home/yaml/case.yaml", $yaml );
  my $ok = eval { Langertha::Config->instance->load_file("$file"); 1 };
  ok( !$ok, "file rejected: $name" );
  like( $@, $like, "  message: $name" );
  like( $@, qr/\Q$file\E/, "  names the file: $name" );
}

file_rejects( "langertha_engine: 1\ndefaults:\n  model: a\n  model: b\n", qr/Duplicate key 'model'/, 'duplicate keys' );
file_rejects( "langertha_engine: 1\nlearned: &x\n  m: *x\n", qr/anchors \(&name\) are not allowed/, 'cyclic alias' );
file_rejects( "langertha_engine: 1\ndefaults: &d { model: a }\n+models: { m: *d }\n", qr/anchors/, 'shared alias' );
file_rejects( "langertha_engine: 1\ndefaults: !!perl/hash:Foo { model: a }\n", qr/tags \(!name\) are not allowed/,
  'a Perl-object tag' );
file_rejects( "langertha_engine: 1\ndefaults: !foo { model: a }\n", qr/tags/, 'a local tag' );
file_rejects( "langertha_engine: 1\n---\nlangertha_engine: 1\n", qr/more than one YAML document/, 'two documents' );
file_rejects( "langertha_engine: 1\ndefaults:\n  model: a\n- models: [a]\n",
  qr/not valid YAML.*'- models:' is a list item; to remove entries write the key '-models:'/s,
  'the "- models" typo inside a mapping' );
file_rejects( "langertha_engine: 1\napi_key: sk-123\n", qr/secrets never go into a configuration file/, 'secret in a file' );
file_rejects( "langertha_engine: 1\ndefaults:\n  modle: x\n", qr/defaults: unknown key 'modle'/, 'unknown key in a file' );

{
  my $file = write_config( "$home/yaml/bom.yaml", "\x{FEFF}langertha_engine: 1\ndefaults:\n  model: with-bom\n" );
  my $config = config( Langertha::Config->instance->load_file("$file") );
  is( $config->default('model'), 'with-bom', 'a UTF-8 byte-order mark is not part of the document' );
}
{
  my $file = write_config( "$home/yaml/latin1.yaml", "langertha_engine: 1\n" );
  Path::Tiny::path($file)->spew_raw("langertha_engine: 1\ndefaults:\n  model: caf\xe9\n");
  chmod 0600, "$file";
  my $ok = eval { Langertha::Config->instance->load_file("$file"); 1 };
  ok( !$ok, 'bytes that are not UTF-8 are refused' );
  like( $@, qr/not valid UTF-8/, '  message' );
}

{
  my $file = write_config( "$home/yaml/bool.yaml", "langertha_engine: 1\n+capabilities:\n  - { match: m, image_input: true, streaming: 0 }\n" );
  my $config = config( Langertha::Config->instance->load_file("$file") );
  my ($rule) = @{ $config->merge_list( capabilities => [] ) };
  ok( JSON::MaybeXS::is_bool( $rule->{image_input} ) && $rule->{image_input}, 'YAML true is a JSON true' );
  ok( JSON::MaybeXS::is_bool( $rule->{streaming} ) && !$rule->{streaming}, 'the number 0 is a JSON false' );
}

# ----------------------------------------------------------------------
# Immutable: neither the input nor a returned structure changes the config
# ----------------------------------------------------------------------
{
  my $data = v1( { defaults => { model => 'a' }, '+static_models' => ['x'] } );
  my $layer = $class->validate_layer( $data, 'test.yaml' );
  my $config = config($layer);
  $layer->{sections}{defaults}{add}{model} = 'changed';
  $config->defaults->{model} = 'changed too';
  push @{ $config->merge_list( static_models => [] ) }, { id => 'y' };
  $config->merge_list( static_models => [] )->[0]{id} = 'z';
  is( $config->default('model'), 'a', 'the stored defaults do not change' );
  is_deeply( $config->merge_list( static_models => [] ), [ { id => 'x' } ], 'the stored list does not change' );
  ok( $class->meta->is_immutable, 'Moose class is immutable' );
}

done_testing;
