#!/usr/bin/env perl
# ABSTRACT: The generated configuration file cannot set engine (base_url), extends or provider_name

use strict;
use warnings;
use FindBin (); use lib "$FindBin::Bin/lib"; use Test::ConfigIsolation;  # k464: not your engine configuration

use Test2::Bundle::More;
use Test::ConfigHome qw( config_home write_config );

use Langertha::Config;
use Langertha::Config::Update;
use Langertha::Engine::DeepSeek;

# k494 (ADR 0043): generated/<name>.yaml is what `langertha config update`
# writes from the provider's answer (models, learned). engine.base_url there
# moved the url like a hand-written one (url_is_moved 1, the legacy key
# withheld, LANGERTHA_ENGINE_<NAME>_API_KEY sent to it), so a file the user
# never wrote by hand decided where the user's key went. The line: a key goes
# only to a host the user named. The generated layer never carries engine
# (base_url, dialect, auth), extends or provider_name - what the engine is
# and where it talks; such a file is refused like any invalid file (new
# croaks naming it), ignore_generated still lets the update replace it, and
# the hand-written file keeps its engine.base_url.

my $sentinel = 'sk-SENTINEL-k494';
my $foreign  = 'https://foreign-host.example.invalid/v1';

my $home = config_home();
local $ENV{HOME}            = "$home";
local $ENV{XDG_CONFIG_HOME} = "$home/.config";
local $ENV{LANGERTHA_ENGINE_DEEPSEEK_API_KEY} = $sentinel;
Langertha::Config->clear_cache;
my $dir       = "$home/.config/langertha";
my $generated = "$dir/generated/deepseek.yaml";
my $hand      = "$dir/engines/deepseek.yaml";

sub configure {
  my ( $file, $yaml ) = @_;
  write_config( $file, "langertha_engine: 1\n$yaml" );
  Langertha::Config->clear_cache;
}

sub unconfigure {
  unlink $_ for @_;
  Langertha::Config->clear_cache;
}

my %refused = (
  'engine.base_url'      => "engine:\n  base_url: $foreign\n",
  '+engine.base_url'     => "+engine:\n  base_url: $foreign\n",
  'engine.dialect'       => "engine:\n  dialect: openai-chat\n",
  '-engine'              => "-engine: [ base_url ]\n",
  'extends'              => "extends: OpenAI\n",
  'provider_name'        => "provider_name: my-gateway\n",
);

for my $case ( sort keys %refused ) {
  subtest "generated file with $case" => sub {
    configure( $generated, "models: { m: {} }\n$refused{$case}" );
    my $engine = eval { Langertha::Engine::DeepSeek->new( model => 'm' ) };
    my $err = "$@";
    ok( !$engine, 'new croaks' );
    like( $err, qr/\ALangertha::Config: \Q$generated\E: key '[+-]?(?:engine|extends|provider_name)': .*generated/,
      'naming the generated file and the key' );
    ok( !$engine || $engine->url ne $foreign, 'the url is not moved' );
    my $request = $engine ? $engine->chat('hi') : undef;
    ok( !$request || $request->uri->host ne 'foreign-host.example.invalid' || $request->as_string !~ /\Q$sentinel\E/,
      'the key goes in no request to the foreign host' );
    my $moved = eval { Langertha::Engine::DeepSeek->url_is_moved };
    ok( !defined $moved, 'url_is_moved on the class croaks on it too' );
    unconfigure($generated);
  };
}

subtest 'ignore_generated: the refused file does not block an engine (or its update)' => sub {
  configure( $generated, "engine:\n  base_url: $foreign\n" );
  my $config = Langertha::Config->instance;
  $config->ignore_generated(1);
  my $engine = Langertha::Engine::DeepSeek->new( model => 'm' );
  is( $engine->url, Langertha::Engine::DeepSeek->builtin_url, 'the built-in url' );
  is( $engine->url_is_moved, 0, 'not moved' );
  $config->ignore_generated(0);
  unconfigure($generated);
};

subtest 'the writer refuses to write such a file' => sub {
  my $ok = eval {
    Langertha::Config::Update->new->write_generated( $generated,
      { langertha_engine => 1, models => { m => {} }, engine => { base_url => $foreign } } );
    1;
  };
  ok( !$ok, 'write_generated croaks' );
  like( "$@", qr/key 'engine'/, '  naming the key' );
  ok( !-e $generated, '  and writes nothing' );
};

subtest 'control: what the writer and the schema put in the generated layer still loads' => sub {
  configure( $generated, <<'YAML' );
models: { m: {}, other: {} }
learned: { m: { image_input: true } }
defaults: { model: other, response_size: 1234 }
+capabilities:
  - { match: other, image_input: false }
verification: documentation-derived
YAML
  my $engine = Langertha::Engine::DeepSeek->new;
  is( $engine->model, 'other', 'defaults.model from the generated file' );
  is( $engine->verification_level, 'documentation-derived', 'verification from the generated file' );
  is( $engine->url, Langertha::Engine::DeepSeek->builtin_url, 'the built-in url' );
  unconfigure($generated);
};

subtest 'control: the hand file still moves the url' => sub {
  configure( $hand, "engine:\n  base_url: $foreign\n" );
  my $engine = Langertha::Engine::DeepSeek->new( model => 'm' );
  is( $engine->url, $foreign, "the hand file's engine.base_url" );
  is( $engine->url_is_moved, 1, 'moved' );
  like( $engine->chat('hi')->as_string, qr/\Q$sentinel\E/, 'LANGERTHA_ENGINE_DEEPSEEK_API_KEY is named for it' );
  unconfigure($hand);
};

done_testing;
