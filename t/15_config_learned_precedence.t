#!/usr/bin/env perl
# ABSTRACT: generated learned facts and explicit configuration precedence

use strict;
use warnings;
use FindBin (); use lib "$FindBin::Bin/lib"; use Test::ConfigIsolation;  # k464: not your engine configuration

use Test2::Bundle::More;
use lib 't/lib';
use Test::ConfigHome qw( config_home write_config );

use Langertha::Config;
use Langertha::Engine::Gemini;
use Langertha::Engine::OpenRouter;

# k446 phase 8 (ADR 0032 / ADR 0043): update writes provider facts below the
# hand-edited layer.  A fresh provider probe remains authoritative until a
# user explicitly says otherwise; a hand learned/capability entry then wins.
# Neither data source may open an endpoint-wide wire gate.

{
  package Test::ConfigLearnedClosedRouter;
  use Moose;
  extends 'Langertha::Engine::OpenRouter';
  around engine_capabilities => sub {
    my ( $orig, $self, @rest ) = @_;
    my $caps = $self->$orig(@rest);
    delete $caps->{image_input};
    return $caps;
  };
  __PACKAGE__->meta->make_immutable;
}

sub with_config_home {
  my ($code) = @_;
  my $home = config_home();
  local $ENV{HOME}            = "$home";
  local $ENV{XDG_CONFIG_HOME} = "$home/.config";
  Langertha::Config->clear_cache;
  $code->($home);
  Langertha::Config->clear_cache;
}

sub router {
  return Langertha::Engine::OpenRouter->new( api_key => 'test-key', model => 'vision-model' );
}

sub write_generated {
  my ( $home, $yaml ) = @_;
  return write_config( "$home/.config/langertha/generated/openrouter.yaml", $yaml );
}

sub write_hand {
  my ( $home, $yaml ) = @_;
  return write_config( "$home/.config/langertha/engines/openrouter.yaml", $yaml );
}

subtest 'generated learned facts apply, while an in-memory probe keeps ADR 0032 precedence without a hand override' => sub {
  with_config_home(sub {
    my ($home) = @_;
    write_generated( $home, <<'YAML' );
langertha_engine: 1
learned:
  vision-model: { image_input: true }
YAML

    my $current = router();
    $current->import_learned_capabilities( { 'vision-model' => { image_input => 0 } } );
    ok !$current->supports('image_input'), 'the current in-memory provider fact beats generated knowledge';

    Langertha::Config->clear_cache;
    my $from_generated = router();
    ok $from_generated->supports('image_input'), 'without a current probe, the generated fact is applied';
  });
};

# The generated learned layer runs after the built-in per-model table (layer
# 3): for a model the provider reported, its statement beats the static
# default in both directions. OpenRouter's built-in row clears image_input for
# every model (a gateway); Gemini's built-in rows grant it to gemini-2.5-flash
# and clear it for gemini-pro.
subtest 'generated learned facts beat a built-in per-model row in both directions' => sub {
  with_config_home(sub {
    my ($home) = @_;
    ok !router()->supports('image_input'), 'the built-in OpenRouter row clears image_input';
    ok( Langertha::Engine::Gemini->new( api_key => 'test-key', model => 'gemini-2.5-flash' )->supports('image_input'),
      'the built-in Gemini default grants image_input to gemini-2.5-flash' );
    ok !Langertha::Engine::Gemini->new( api_key => 'test-key', model => 'gemini-pro' )->supports('image_input'),
      'the built-in Gemini row clears image_input for gemini-pro';

    write_generated( $home, <<'YAML' );
langertha_engine: 1
learned:
  vision-model: { image_input: true }
YAML
    write_config( "$home/.config/langertha/generated/gemini.yaml", <<'YAML' );
langertha_engine: 1
learned:
  gemini-2.5-flash: { image_input: false }
  gemini-pro: { image_input: true }
YAML
    Langertha::Config->clear_cache;
    ok router()->supports('image_input'), 'a generated true beats the OpenRouter row that clears it';
    ok !Langertha::Engine::Gemini->new( api_key => 'test-key', model => 'gemini-2.5-flash' )->supports('image_input'),
      'a generated false beats the Gemini default that grants it';
    ok( Langertha::Engine::Gemini->new( api_key => 'test-key', model => 'gemini-pro' )->supports('image_input'),
      'a generated true beats the Gemini row that clears it' );
  });
};

subtest 'an explicit hand learned entry overrides generated and current provider facts' => sub {
  with_config_home(sub {
    my ($home) = @_;
    write_generated( $home, <<'YAML' );
langertha_engine: 1
learned:
  vision-model: { image_input: true }
YAML
    write_hand( $home, <<'YAML' );
langertha_engine: 1
+learned:
  vision-model: { image_input: false }
YAML

    my $engine = router();
    $engine->import_learned_capabilities( { 'vision-model' => { image_input => 1 } } );
    ok !$engine->supports('image_input'), 'the explicit hand learned fact has the final word';
  });
};

subtest 'an explicit hand capability rule overrides generated and current learned facts' => sub {
  with_config_home(sub {
    my ($home) = @_;
    write_generated( $home, <<'YAML' );
langertha_engine: 1
learned:
  vision-model: { image_input: true }
YAML
    write_hand( $home, <<'YAML' );
langertha_engine: 1
+capabilities:
  - match: vision-model
    image_input: false
YAML

    my $engine = router();
    $engine->import_learned_capabilities( { 'vision-model' => { image_input => 1 } } );
    ok !$engine->supports('image_input'), 'the hand capability correction wins over the current probe';
  });
};

subtest 'a hand learned fact cannot open a closed wire gate' => sub {
  with_config_home(sub {
    my ($home) = @_;
    write_config( "$home/.config/langertha/engines/configlearnedclosedrouter.yaml", <<'YAML' );
langertha_engine: 1
learned:
  vision-model: { image_input: true }
YAML

    my $engine = Test::ConfigLearnedClosedRouter->new( api_key => 'test-key', model => 'vision-model' );
    $engine->import_learned_capabilities( { 'vision-model' => { image_input => 1 } } );
    ok !$engine->supports('image_input'), 'the endpoint-wide wire gate remains absolute';
  });
};

done_testing;
