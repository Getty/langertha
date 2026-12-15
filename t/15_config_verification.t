#!/usr/bin/env perl
# ABSTRACT: verification level for engine and model knowledge

use strict;
use warnings;
use FindBin (); use lib "$FindBin::Bin/lib"; use Test::ConfigIsolation;  # k464: not your engine configuration

use Test2::Bundle::More;
use lib 't/lib';
use Test::ConfigHome qw( config_home write_config );

use Langertha;
use Langertha::Config;
use Langertha::Engine::NousResearch;
use Langertha::Engine::OpenAI;
use Langertha::Engine::Replicate;
use Langertha::Engine::TSystems;

# k446 phase 9 (ADR 0033 / ADR 0043): consumers need to distinguish live
# provider verification from documentation-derived and unverified engine
# knowledge.  The value is public, model-aware where the wire is model-aware,
# and may be corrected only by the generated/hand configuration layers.

sub level_of {
  my ($engine) = @_;
  return eval { $engine->verification_level };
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

subtest 'built-in defaults are public and follow provider/model verification' => sub {
  is level_of( Langertha::Engine::OpenAI->new( api_key => 'test-key' ) ), 'live',
    'ordinary engines default to live verification';
  is level_of( Langertha::Engine::TSystems->new( api_key => 'test-key' ) ), 'documentation-derived',
    'TSystems is documentation-derived';
  is level_of( Langertha::Engine::Replicate->new( api_key => 'test-key' ) ), 'unverified',
    'Replicate is unverified';
  is level_of( Langertha::Engine::NousResearch->new( api_key => 'test-key', model => 'Hermes-4-70B' ) ),
    'documentation-derived', 'Hermes is documentation-derived';
  is level_of( Langertha::Engine::NousResearch->new( api_key => 'test-key', model => 'DeepHermes-3-Mistral-24B-Preview' ) ),
    'documentation-derived', 'DeepHermes is documentation-derived';
  is level_of( Langertha::Engine::NousResearch->new( api_key => 'test-key', model => 'anthropic/claude-sonnet-4.6' ) ),
    'live', 'other NousResearch slugs remain live';
};

subtest 'generated and hand verification values override in layer order' => sub {
  with_config_home(sub {
    my ($home) = @_;
    write_config( "$home/.config/langertha/generated/replicate.yaml", <<'YAML' );
langertha_engine: 1
verification: documentation-derived
YAML
    is level_of( Langertha::Engine::Replicate->new( api_key => 'test-key' ) ), 'documentation-derived',
      'generated verification overrides the built-in level';

    write_config( "$home/.config/langertha/engines/replicate.yaml", <<'YAML' );
langertha_engine: 1
verification: live
YAML
    Langertha::Config->clear_cache;
    is level_of( Langertha::Engine::Replicate->new( api_key => 'test-key' ) ), 'live',
      'the hand file overrides generated verification';

    write_config( "$home/.config/langertha/engines/nousresearch.yaml", <<'YAML' );
langertha_engine: 1
verification: unverified
YAML
    Langertha::Config->clear_cache;
    is level_of( Langertha::Engine::NousResearch->new( api_key => 'test-key', model => 'Hermes-4-70B' ) ), 'unverified',
      'a hand file can override a model-specific built-in level';
  });
};

subtest 'config-only engines start unverified and file settings can raise their declared level' => sub {
  with_config_home(sub {
    my ($home) = @_;
    my $unverified = Langertha->engine( 'OpenAI', 'UnverifiedGateway',
      url => 'http://127.0.0.1:1/v1', api_key => 'test-key' );
    is level_of($unverified), 'unverified', 'a config-only engine has no live-verification claim by default';

    write_config( "$home/.config/langertha/generated/verifiedgateway.yaml", <<'YAML' );
langertha_engine: 1
verification: documentation-derived
YAML
    write_config( "$home/.config/langertha/engines/verifiedgateway.yaml", <<'YAML' );
langertha_engine: 1
verification: live
YAML
    Langertha::Config->clear_cache;
    my $verified = Langertha->engine( 'OpenAI', 'VerifiedGateway',
      url => 'http://127.0.0.1:1/v1', api_key => 'test-key' );
    is level_of($verified), 'live', 'the config-only hand file overrides its generated level';
  });
};

# A class call has no instance whose construction could croak, so it reads a
# refused file as "no file" and answers the built-in value. Whatever it
# caught must stay out of the caller's $@: code that checks $@ after the call
# would see an error that did not happen to it.
subtest 'a class call ignores a refused file and leaves $@ alone' => sub {
  with_config_home(sub {
    my ($home) = @_;
    my $gateway = ref Langertha->engine( 'OpenAI', 'LeakGateway',
      url => 'http://127.0.0.1:1/v1', api_key => 'test-key' );
    write_config( "$home/.config/langertha/engines/replicate.yaml", "langertha_engine: 2\n" );
    write_config( "$home/.config/langertha/engines/leakgateway.yaml", "langertha_engine: 2\n" );
    Langertha::Config->clear_cache;

    $@ = '';
    is( Langertha::Engine::Replicate->verification_level, 'unverified',
      'verification_level on the class falls back to the built-in level' );
    is $@, '', 'verification_level leaves no error in $@';

    $@ = '';
    is( $gateway->configured_provider_name, 'leakgateway',
      'configured_provider_name on the class falls back to the own name' );
    is $@, '', 'configured_provider_name leaves no error in $@';

    ok !eval { Langertha::Engine::Replicate->new( api_key => 'test-key' ); 1 },
      'building an instance with the refused file croaks';
    like $@, qr/replicate\.yaml: langertha_engine: unsupported version 2/, 'naming the file';
  });
};

subtest 'verification is not an environment or constructor setting' => sub {
  local $ENV{LANGERTHA_ENGINE_OPENAI_VERIFICATION} = 'unverified';
  is level_of( Langertha::Engine::OpenAI->new( api_key => 'test-key' ) ), 'live',
    'an environment variable cannot alter verification';
  is level_of( Langertha::Engine::OpenAI->new( api_key => 'test-key', verification => 'unverified' ) ), 'live',
    'a constructor value cannot alter verification';
};

done_testing;
