#!/usr/bin/env perl
# ABSTRACT: response_sizes rules from configuration files, and how they rank against defaults.response_size

use strict;
use warnings;

use Test2::Bundle::More;
use lib 't/lib';
use JSON::MaybeXS ();
use Test::ConfigHome qw( config_home write_config );

use Langertha::Config;
use Langertha::Engine::Groq;
use Langertha::Engine::Moonshot;
use Langertha::Engine::Whisper;

# k446 phase 4 (ADR 0043 decision 7): the per-model response size table
# (model_response_size_defaults, later wins) takes the file's response_sizes
# rules after the built-in rows: built-in < generated < hand. The more specific
# setting wins: a per-model rule from a file beats the file's own
# defaults.response_size for the models it matches; defaults.response_size
# still beats the built-in per-model rows (phase 3), and an explicit
# response_size or a per-request max_tokens beats everything.

my $home = config_home();
local $ENV{HOME}            = "$home";
local $ENV{XDG_CONFIG_HOME} = "$home/.config";
delete local $ENV{$_} for grep { /\ALANGERTHA_ENGINE_/ } keys %ENV;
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
# +response_sizes: a user rule beats the built-in row
# ----------------------------------------------------------------------
configure( engines => moonshot => <<'YAML' );
+response_sizes:
  - { match: kimi-k3, size: 9000 }
  - { match: /^kimi-k2\.5/, size: 12000 }
YAML
is( size('kimi-k3'), 9000, 'exact rule beats the built-in row' );
is( max_tokens_on_wire( Langertha::Engine::Moonshot->new( model => 'kimi-k3' ) ), 9000, '  and goes on the wire' );
is( size('kimi-k3-preview'), 16000, '  an exact id does not match a longer one' );
is( size('kimi-k2.5'), 12000, 'regex rule for a model the code leaves at the engine default' );
is( size('kimi-k2.6'), 16000, 'a model no user rule matches keeps the built-in row' );
is( size( 'kimi-k3', response_size => 77 ), 77, 'the constructor response_size beats the rule' );
is( max_tokens_on_wire( Langertha::Engine::Moonshot->new( model => 'kimi-k3' ), max_tokens => 55 ), 55,
  'a per-request max_tokens beats it' );

configure( engines => moonshot => <<'YAML' );
+response_sizes:
  - { match: /^KIMI-K3$/, size: 1 }
  - { match: /^KIMI-K2\.5$/i, size: 2 }
YAML
is( size('kimi-k3'), 16000, '/re/ is case-sensitive' );
is( size('kimi-k2.5'), 2, '/re/i is not' );

# ----------------------------------------------------------------------
# A per-model rule from a file beats the file's defaults.response_size;
# defaults.response_size beats the built-in per-model rows
# ----------------------------------------------------------------------
configure( engines => moonshot => <<'YAML' );
defaults:
  response_size: 2048
+response_sizes:
  - { match: kimi-k3, size: 9000 }
YAML
is( size('kimi-k3'), 9000, 'the per-model rule of the file beats its defaults.response_size' );
is( size('kimi-k2.6'), 2048, 'defaults.response_size beats a built-in per-model row' );
is( size('kimi-k2.5'), 2048, '  and the engine default' );
unconfigure();
configure( generated => moonshot => "+response_sizes:\n  - { match: kimi-k2.6, size: 3000 }\n" );
configure( engines => moonshot => "defaults:\n  response_size: 2048\n" );
is( size('kimi-k2.6'), 3000, 'a generated per-model rule beats the hand defaults.response_size too' );

# ----------------------------------------------------------------------
# Ordering: hand beats generated; a later rule in a file beats an earlier one
# ----------------------------------------------------------------------
unconfigure();
configure( generated => moonshot => "+response_sizes:\n  - { match: kimi-k3, size: 1000 }\n" );
is( size('kimi-k3'), 1000, 'generated beats built-in' );
configure( engines => moonshot => "+response_sizes:\n  - { match: /^kimi-k3/, size: 2000 }\n  - { match: kimi-k3, size: 3000 }\n" );
is( size('kimi-k3'), 3000, 'hand beats generated, the later rule of the file wins' );
is( size('kimi-k3-x'), 2000, '  where only the earlier one matches, it applies' );

# ----------------------------------------------------------------------
# Operators: bare replaces the built-in rows, - removes one by its match
# string, - and + together
# ----------------------------------------------------------------------
unconfigure();
configure( engines => moonshot => "response_sizes:\n  - { match: kimi-k2.5, size: 5000 }\n" );
is( size('kimi-k3'), 4096, 'bare response_sizes: the built-in kimi-k3 row is gone (engine default)' );
is( size('kimi-k2.6'), 4096, '  so is the kimi-k2.6 row' );
is( size('kimi-k2.5'), 5000, '  the file rule applies' );

configure( engines => moonshot => "-response_sizes:\n  - '/\\Akimi-k3(?!\\d)/'\n" );
is( size('kimi-k3'), 4096, '-response_sizes removes the built-in row named by its match string' );
is( size('kimi-k2.6'), 16000, '  the other row stays' );

configure( engines => moonshot => <<'YAML' );
-response_sizes:
  - '/\Akimi-k3(?!\d)/'
+response_sizes:
  - { match: '/\Akimi-k3(?!\d)/', size: 8000 }
YAML
is( size('kimi-k3'), 8000, '- and + together: removed first, then added' );

unconfigure();
configure( generated => moonshot => "+response_sizes:\n  - { match: kimi-k3, size: 1000 }\n" );
configure( engines => moonshot => "-response_sizes: [kimi-k3]\n" );
is( size('kimi-k3'), 16000, 'the hand file removes a generated rule; the built-in row applies again' );

# ----------------------------------------------------------------------
# No model: the rule lookup does not croak (k446 review)
# ----------------------------------------------------------------------
{
  local $ENV{LANGERTHA_GROQ_API_KEY} = 'test-groq';
  configure( engines => groq => "+response_sizes:\n  - { match: llama-x, size: 1000 }\n" );
  my $size;
  ok( eval { $size = Langertha::Engine::Groq->new->get_response_size; 1 }, 'Groq without a model: get_response_size answers' )
    or diag $@;
  is( $size, undef, '  with no size' );
  is( Langertha::Engine::Groq->new( model => 'llama-x' )->get_response_size, 1000, '  with the model the rule applies' );
  unconfigure();
}

# ----------------------------------------------------------------------
# A removal entry that removes nothing warns; sizes are exact integers in range
# ----------------------------------------------------------------------
{
  configure( engines => moonshot => "-response_sizes: [kimi-k3]\n" );
  my @warnings;
  local $SIG{__WARN__} = sub { push @warnings, @_ };
  is( size('kimi-k3'), 16000, '-response_sizes naming no rule: the built-in row stays' );
  size('kimi-k3');
  is( scalar @warnings, 1, '  one warning' );
  like( $warnings[0] // '', qr/'kimi-k3'/, '  naming the entry' );
  unconfigure();
}
for my $bad ( '99999999999999999999', '2147483648', '1.5', '0', '-1', '1e3' ) {
  write_config( "$dir/engines/moonshot.yaml", "langertha_engine: 1\n+response_sizes:\n  - { match: kimi-k3, size: $bad }\n" );
  Langertha::Config->clear_cache;
  ok( !eval { Langertha::Engine::Moonshot->new; 1 }, "size $bad is refused" );
  like( $@, qr/size: must be a positive whole number from 1 to 2147483647/, '  with the range in the message' );
}
write_config( "$dir/engines/moonshot.yaml", "langertha_engine: 1\n+response_sizes:\n  - { match: kimi-k3, size: 2147483647 }\n" );
Langertha::Config->clear_cache;
is( size('kimi-k3'), 2147483647, 'the upper bound itself is accepted' );
unconfigure();

# ----------------------------------------------------------------------
# An engine without response sizes says it ignores the rules, once
# ----------------------------------------------------------------------
{
  configure( engines => whisper => "+response_sizes:\n  - { match: x, size: 10 }\n" );
  my @warnings;
  local $SIG{__WARN__} = sub { push @warnings, @_ };
  Langertha::Engine::Whisper->new( url => 'http://whisper.test.invalid/v1' ) for 1 .. 2;
  is( scalar( grep { /response_sizes/ } @warnings ), 1, 'Whisper: response_sizes rules are ignored with one warning' );
  like( $warnings[0] // '', qr{\Q$dir/engines/whisper.yaml\E}, '  naming the file' );
  unconfigure();
}

unconfigure();
is( size('kimi-k3'), 16000, 'no file: the built-in row' );

done_testing;
