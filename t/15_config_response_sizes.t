#!/usr/bin/env perl
# ABSTRACT: defaults.response_size as a number or a per-model map, and how it ranks against the built-in sizes

use strict;
use warnings;
use FindBin (); use lib "$FindBin::Bin/lib"; use Test::ConfigIsolation;  # k464: not your engine configuration

use Test2::Bundle::More;
use lib 't/lib';
use JSON::MaybeXS ();
use Test::ConfigHome qw( config_home write_config );

use Langertha::Config;
use Langertha::Engine::Groq;
use Langertha::Engine::Moonshot;
use Langertha::Engine::Whisper;

# k446 (ADR 0043, maintainer answer Q49 of 2026-12-10): a file's
# defaults.response_size is a number or a map { <model id> | /re/ | default: N }.
# It replaced the response_sizes rule list of phase 4, which is refused now.
# Resolution for a model: the exact id, else the matching pattern (the
# longest pattern string wins; two patterns of the same length matching one
# model croak), else default, else the engine's built-in per-model size, else
# the engine default. An explicit response_size or a per-request max_tokens
# beats everything. The hand file overrides the generated file key by key; a
# plain number in a file sets its default only.

my $home = config_home();
local $ENV{HOME}            = "$home";
local $ENV{XDG_CONFIG_HOME} = "$home/.config";
local $ENV{LANGERTHA_MOONSHOT_API_KEY} = 'test-moonshot';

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

sub size { Langertha::Engine::Moonshot->new( model => $_[0], @_[ 1 .. $#_ ] )->get_response_size }

sub max_tokens_on_wire {
  my ( $engine, %extra ) = @_;
  return $json->decode( $engine->chat_request( $engine->chat_messages('hi'), %extra )->content )->{max_tokens};
}

unconfigure();
is( size('kimi-k3'), 16000, 'code: kimi-k3 has a per-model size' );
is( size('kimi-k2.6'), 16000, 'code: kimi-k2.6 too' );
is( size('kimi-k2.5'), 4096, 'code: other models the engine default' );

# ----------------------------------------------------------------------
# A plain number is the default for every model, above the built-in sizes
# ----------------------------------------------------------------------
configure( engines => moonshot => "defaults:\n  response_size: 2048\n" );
is( size('kimi-k3'), 2048, 'a plain number beats the built-in per-model size' );
is( size('kimi-k2.5'), 2048, '  and the engine default' );
is( size( 'kimi-k3', response_size => 77 ), 77, '  the constructor response_size beats it' );

# ----------------------------------------------------------------------
# The map: exact id, then the longest matching pattern, then default
# ----------------------------------------------------------------------
configure( engines => moonshot => <<'YAML' );
defaults:
  response_size:
    kimi-k3: 50000
    /^kimi-/: 20000
    /^kimi-k2\./: 30000
    /^KIMI-X$/i: 40000
    default: 10000
YAML
is( size('kimi-k3'), 50000, 'the exact id wins over the patterns' );
is( max_tokens_on_wire( Langertha::Engine::Moonshot->new( model => 'kimi-k3' ) ), 50000, '  and goes on the wire' );
is( max_tokens_on_wire( Langertha::Engine::Moonshot->new( model => 'kimi-k3' ), max_tokens => 55 ), 55,
  '  a per-request max_tokens beats it' );
is( size('kimi-k2.6'), 30000, 'of two matching patterns the longer one wins' );
is( size('kimi-k3-preview'), 20000, 'an exact id does not match a longer one; the pattern applies' );
is( size('kimi-x'), 40000, '/re/i is case-insensitive' );
is( size('moonshot-v1'), 10000, 'no key matches: default' );
is( size( 'kimi-k3', response_size => 77 ), 77, 'the constructor response_size beats the map' );

configure( engines => moonshot => "defaults:\n  response_size:\n    /^KIMI-K3\$/: 1\n" );
is( size('kimi-k3'), 16000, '/re/ is case-sensitive; no default in the map: the built-in size' );
is( size('kimi-k2.5'), 4096, '  and the engine default' );

configure( engines => moonshot => "defaults:\n  response_size:\n    /^default\$/: 5\n    default: 6\n" );
is( size('default'), 5, 'a model named default is written as a pattern' );
is( size('other'), 6, '  the word default is the fallback' );

# Two patterns of the same length matching one model: the lexically smaller
# key wins, with one warning naming both and the file. A request never dies
# for it. The length is the pattern's body: slashes and flags do not count.
configure( engines => moonshot => "defaults:\n  response_size:\n    /^kimi-/: 1\n    /kimi-k/: 2\n    /^qwen-/: 3\n" );
{
  my @warnings;
  local $SIG{__WARN__} = sub { push @warnings, @_ };
  my $engine = Langertha::Engine::Moonshot->new( model => 'kimi-k3' );
  my $size;
  ok( eval { $size = $engine->get_response_size; 1 }, 'two equally long patterns match: no croak' ) or diag $@;
  is( $size, 1, '  the lexically smaller key wins' );
  is( max_tokens_on_wire($engine), 1, '  and the request builds' );
  is( size('kimi-k2.6'), 1, '  for every model in the tie' );
  is( scalar @warnings, 1, '  one warning, however often' );
  like( $warnings[0] // '', qr{'/\^kimi-/'.*'/kimi-k/'}s, '  naming both keys' );
  like( $warnings[0] // '', qr{\Q$dir/engines/moonshot.yaml\E}, '  and the file' );
  @warnings = ();
  is( size('qwen-3'), 3, '  a pattern that does not hit the same model is fine' );
  is( scalar @warnings, 0, '  without a warning' );
}
configure( engines => moonshot => "defaults:\n  response_size:\n    /^kimi-/i: 1\n    /^kimi-k/: 2\n" );
{
  my @warnings;
  local $SIG{__WARN__} = sub { push @warnings, @_ };
  is( size('kimi-k3'), 2, 'the longer body wins; the i flag does not count' );
  is( scalar @warnings, 0, '  not a tie' );
}

# ----------------------------------------------------------------------
# Layering (Q45a/Q49): the hand file overrides the generated file key by
# key, in the bare form as in the + form; a plain number sets default only
# ----------------------------------------------------------------------
for my $op ( '', '+' ) {
  my $form = $op ? '+defaults' : 'bare defaults';
  unconfigure();
  configure( generated => moonshot => "defaults:\n  response_size:\n    kimi-k3: 50000\n" );
  is( size('kimi-k3'), 50000, "generated only: its key ($form run)" );
  is( size('kimi-k2.5'), 4096, '  other models: the engine default' );
  configure( engines => moonshot => "${op}defaults:\n  response_size: 4096\n" );
  is( size('kimi-k3'), 50000, "$form: a hand number keeps the generated per-model key" );
  is( size('kimi-k2.5'), 4096, '  and is the default of the rest' );
  configure( engines => moonshot => "${op}defaults:\n  model: kimi-k2.5\n" );
  is( size('kimi-k3'), 50000, "$form: a hand defaults without response_size keeps the generated sizes" );
  configure( generated => moonshot => "defaults:\n  response_size:\n    kimi-k3: 1000\n    kimi-k2.6: 1100\n    default: 1200\n" );
  configure( engines => moonshot => "${op}defaults:\n  response_size:\n    kimi-k3: 2000\n" );
  is( size('kimi-k3'), 2000, "$form: a hand key beats the same generated key" );
  is( size('kimi-k2.6'), 1100, '  the other generated keys stay' );
  is( size('kimi-k2.5'), 1200, '  default included' );
  unlink "$dir/generated/moonshot.yaml";
  Langertha::Config->clear_cache;
  is( size('kimi-k3'), 2000, "$form: hand only" );
  is( size('kimi-k2.6'), 16000, '  other models: the built-in size' );
}
unconfigure();
configure( generated => moonshot => "defaults:\n  response_size:\n    kimi-k3: 1000\n    default: 1200\n" );
configure( engines => moonshot => "-defaults: [response_size]\n" );
is( size('kimi-k3'), 16000, '-defaults: [response_size] drops the whole map: the built-in size' );
configure( engines => moonshot => "-defaults: [response_size]\ndefaults:\n  response_size:\n    default: 7\n" );
is( size('kimi-k3'), 7, '-defaults and defaults in one file: the generated sizes go, the new map applies' );

# ----------------------------------------------------------------------
# No model: the lookup does not croak
# ----------------------------------------------------------------------
{
  local $ENV{LANGERTHA_GROQ_API_KEY} = 'test-groq';
  configure( engines => groq => "defaults:\n  response_size:\n    llama-x: 1000\n" );
  my $size;
  ok( eval { $size = Langertha::Engine::Groq->new->get_response_size; 1 }, 'Groq without a model: get_response_size answers' )
    or diag $@;
  is( $size, undef, '  with no size' );
  is( Langertha::Engine::Groq->new( model => 'llama-x' )->get_response_size, 1000, '  with the model the key applies' );
  unconfigure();
}

# ----------------------------------------------------------------------
# Values are exact integers in range, keys are ids, patterns or default
# ----------------------------------------------------------------------
sub refused {
  my ( $yaml, $like, $name ) = @_;
  write_config( "$dir/engines/moonshot.yaml", "langertha_engine: 1\n$yaml" );
  Langertha::Config->clear_cache;
  ok( !eval { Langertha::Engine::Moonshot->new; 1 }, "refused: $name" );
  like( $@, $like, "  message: $name" );
  like( $@, qr{\Q$dir/engines/moonshot.yaml\E}, "  names the file: $name" );
}
for my $bad ( '99999999999999999999', '2147483648', '1.5', '0', '-1', '1e3' ) {
  refused( "defaults:\n  response_size:\n    kimi-k3: $bad\n",
    qr/response_size\.kimi-k3: must be a positive whole number from 1 to 2147483647/, "size $bad" );
}
refused( "defaults:\n  response_size: 0\n", qr/response_size: must be a positive whole number/, 'a plain 0' );
refused( "defaults:\n  response_size:\n    '*': 5\n", qr/response_size: key '\*' .*write default/, 'the * key' );
refused( "defaults:\n  response_size:\n    /(?i)kimi/: 5\n", qr/inline flags/, 'an inline flag in a pattern key' );
refused( "defaults:\n  response_size:\n    /(?{ 1 })/: 5\n", qr/code blocks are not allowed/, 'a code block in a pattern key' );
refused( "defaults:\n  response_size:\n    /^a/x: 5\n", qr/flag 'x' is not allowed/, 'another flag' );
refused( "defaults:\n  response_size: {}\n", qr/response_size: names no model and no default/, 'an empty map' );
refused( "defaults:\n  response_size: [1]\n", qr/response_size: must be a positive whole number or a mapping/, 'a list' );
write_config( "$dir/engines/moonshot.yaml", "langertha_engine: 1\ndefaults:\n  response_size:\n    kimi-k3: 2147483647\n" );
Langertha::Config->clear_cache;
is( size('kimi-k3'), 2147483647, 'the upper bound itself is accepted' );

# ----------------------------------------------------------------------
# The response_sizes rule list is gone; the message shows the new form
# ----------------------------------------------------------------------
for my $key (qw( response_sizes +response_sizes -response_sizes )) {
  my $value = $key =~ /\A-/ ? '[kimi-k3]' : "\n  - { match: kimi-k3, size: 9000 }";
  refused( "$key: $value\n",
    qr/'\Q$key\E': the response_sizes rule list is gone; write the sizes as defaults\.response_size.*kimi-k3: 9000/s,
    "the old $key section" );
}
unconfigure();

# ----------------------------------------------------------------------
# An engine without response sizes says it ignores defaults.response_size, once
# ----------------------------------------------------------------------
{
  configure( engines => whisper => "defaults:\n  response_size:\n    x: 10\n" );
  my @warnings;
  local $SIG{__WARN__} = sub { push @warnings, @_ };
  Langertha::Engine::Whisper->new( url => 'http://whisper.test.invalid/v1' ) for 1 .. 2;
  is( scalar( grep { /response_size/ } @warnings ), 1, 'Whisper: defaults.response_size is ignored with one warning' );
  like( $warnings[0] // '', qr{\Q$dir/engines/whisper.yaml\E}, '  naming the file' );
  unconfigure();
}

unconfigure();
is( size('kimi-k3'), 16000, 'no file: the built-in row' );

done_testing;
