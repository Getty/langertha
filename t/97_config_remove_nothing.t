#!/usr/bin/env perl
# ABSTRACT: A -key entry that removes nothing warns once, for every list and map section

use strict;
use warnings;
use FindBin (); use lib "$FindBin::Bin/lib"; use Test::ConfigIsolation;  # k464: not your engine configuration

use Test2::Bundle::More;
use lib 't/lib';
use Test::ConfigHome qw( config_home write_config );

use Langertha::Config;
use Langertha::Engine::Perplexity;

# k446 (review of phase 7, ADR 0043 audit): -capabilities and
# -reasoning_profiles already warned when an entry names nothing below it - a
# typo there silently keeps the entry the user meant to drop. -static_models,
# -models and -learned name entries by id the same way and now warn the same
# way. -defaults / -engine are different: their entries are checked against
# the closed key set at load (a typo croaks), and a key no lower file sets
# falls back to the code value, which is what the removal asks for - so they
# never warn (the POD recipe '-defaults: [response_size]' must stay quiet).

my $home = config_home();
local $ENV{HOME}            = "$home";
local $ENV{XDG_CONFIG_HOME} = "$home/.config";
local $ENV{LANGERTHA_PERPLEXITY_API_KEY} = 'test-perplexity';
my $file = "$home/.config/langertha/engines/perplexity.yaml";

sub configure {
  my ($yaml) = @_;
  write_config( $file, "langertha_engine: 1\n$yaml" );
  Langertha::Config->clear_cache;
}

sub warnings_of (&) {
  my ($code) = @_;
  my @warnings;
  local $SIG{__WARN__} = sub { push @warnings, $_[0] };
  $code->();
  return \@warnings;
}

configure("-static_models: [ no-such-model ]\n");
{
  my $engine = Langertha::Engine::Perplexity->new;
  my $warnings = warnings_of { $engine->static_models; $engine->engine_config->merge_list( static_models => [ { id => 'a' } ] ) };
  is( scalar @$warnings, 1, '-static_models naming nothing warns once' );
  like( $warnings->[0], qr/\Q$file\E.*-static_models entry 'no-such-model'.*removes nothing/s, '  naming file and entry' );
  like( $warnings->[0], qr/'sonar'/, '  and listing the ids it could have named' );
}

configure("-static_models: [ sonar ]\n");
{
  my $warnings = warnings_of { Langertha::Engine::Perplexity->new->static_models };
  is_deeply( $warnings, [], '-static_models naming a built-in id is quiet' );
}

configure("-models: [ ghost ]\n-learned: [ ghost ]\n");
{
  my $config = Langertha::Engine::Perplexity->new->engine_config;
  my $warnings = warnings_of { $config->merge_map( models => { real => {} } ) };
  is( scalar @$warnings, 1, '-models naming nothing warns' );
  like( $warnings->[0], qr/-models entry 'ghost'.*removes nothing.*'real'/s, '  naming entry and the ids below' );
  $warnings = warnings_of { $config->merge_map( learned => {} ) };
  like( "@$warnings", qr/-learned entry 'ghost'.*removes nothing.*\(none\)/s, '-learned too' );
}

configure("-defaults: [ response_size, model ]\ndefaults:\n  response_size: 42\n");
{
  my $engine;
  my $warnings = warnings_of { $engine = Langertha::Engine::Perplexity->new; $engine->get_response_size; $engine->model };
  is_deeply( $warnings, [], '-defaults of keys only the code provides is quiet (the POD recipe)' );
  is( $engine->get_response_size, 42, '  and the recipe works' );
}

done_testing;
