#!/usr/bin/env perl
# ABSTRACT: builtin_url and url_is_moved on the engine class - the key isolation rule asked before construction

use strict;
use warnings;
use FindBin (); use lib "$FindBin::Bin/lib"; use Test::ConfigIsolation;  # k464: not your engine configuration

use Test2::Bundle::More;
use lib 't/lib';
use Moose::Util ();
use Test::ConfigHome qw( config_home write_config );

use Langertha;
use Langertha::Config;

# k483 (ADR 0043 decision 5 and its phase 7 Update, ADR 0028): a sibling that
# builds engines (langertha-raider's EngineResolver, langertha-knarr) has to
# know BEFORE construction whether core will move the engine's url
# (LANGERTHA_ENGINE_<NAME>_URL, or engine.base_url in the engine's file) away
# from its built-in one - then the legacy LANGERTHA_<NAME>_API_KEY is not
# sent there, and a sibling that read that variable itself must not pass it
# to the constructor either, or it hands the provider key to whoever set the
# url. Two readers make that possible without a private method:
#   - builtin_url on the class returns the url string, as on an instance
#     (it returned the CODE ref of the lazy default);
#   - url_is_moved(%constructor_args) answers the same rule the instance's
#     key isolation applies. The cross-checks below build the instance and
#     compare: one rule, not a second copy that can drift.

my $home = config_home();
local $ENV{HOME}            = "$home";
local $ENV{XDG_CONFIG_HOME} = "$home/.config";
Langertha::Config->clear_cache;
my $dir = "$home/.config/langertha";

sub quietly (&) {
  my ($code) = @_;
  local $SIG{__WARN__} = sub { };
  return $code->();
}

sub configure {
  my ( $name, $yaml ) = @_;
  write_config( "$dir/engines/$name.yaml", "langertha_engine: 1\n$yaml" );
  Langertha::Config->clear_cache;
}

sub unconfigure {
  my ($name) = @_;
  unlink "$dir/engines/$name.yaml";
  Langertha::Config->clear_cache;
}

my @classes = grep { /\ALangertha::Engine::/ } @{ Langertha->available_engine_classes };
Langertha->resolve_engine_class($_) for @classes;
ok( @classes > 30, 'every shipped engine class (' . scalar(@classes) . ')' );

my $ctor_url  = 'http://ctor-host.example.invalid/v1';
my $other_url = 'https://other-host.example.invalid/v1';

# ----------------------------------------------------------------------
# builtin_url on the class: the string a fresh instance gets
# ----------------------------------------------------------------------
my %builtin;
for my $class (@classes) {
  my $fresh = eval { quietly { $class->new( api_key => 'x', model => 'm' ) } };
  my $got = $class->builtin_url;
  ok( !ref $got, "$class: builtin_url on the class is no reference" );
  if ($fresh) {
    is( $got, $fresh->url, "  $class: the url a fresh instance without url gets" );
    is( $fresh->builtin_url, $got, "  $class: the same answer on the instance" );
  }
  else {
    is( $got, undef, "  $class: undef, the url must be given" );
    my $given = eval { quietly { $class->new( url => $ctor_url, api_key => 'x', model => 'm' ) } };
    is( $given->builtin_url, undef, "  $class: undef on an instance with a given url too" ) if $given;
  }
  $builtin{$class} = $got;
}
ok( scalar( grep { defined } values %builtin ) > 25, 'most shipped engines have a built-in url' );

# ----------------------------------------------------------------------
# url_is_moved on the class, every shipped engine, every source; the
# instance built with the same arguments gives the same answer, and where
# the engine reads a legacy variable, the key it gets agrees with it.
# ----------------------------------------------------------------------
my $checked_keys = 0;
for my $class (@classes) {
  my $name    = Langertha::Config->engine_name($class);
  my $url_var = Langertha::Config->env_var( $class, 'URL' );
  my $legacy  = $class->can('api_key_env') ? $class->api_key_env : undef;
  my $builtin = $builtin{$class};
  local $ENV{$legacy} = 'sentinel-legacy-key' if defined $legacy;

  # Reads its legacy variable at all? Asked with a constructor url, which
  # never moves (the caller chose it).
  my $reads_legacy = defined $legacy && do {
    my $engine = eval { quietly { $class->new( url => $ctor_url, model => 'm' ) } };
    my $key = $engine && $engine->can('api_key') ? eval { quietly { $engine->api_key } } : undef;
    defined $key && $key eq 'sentinel-legacy-key';
  };

  my @cases = (
    [ 'nothing set',              0, {},                   undef,      undef ],
    [ 'constructor url',          0, { url => $ctor_url }, undef,      undef ],
    [ 'env url elsewhere',        1, {},                   $other_url, undef ],
    [ 'empty env url',            0, {},                   '',         undef ],
    [ 'file base_url elsewhere',  1, {},                   undef,      $other_url ],
    [ 'constructor beats env',    0, { url => $ctor_url }, $other_url, undef ],
    [ 'constructor beats file',   0, { url => $ctor_url }, undef,      $other_url ],
    defined $builtin ? (
      [ 'env url = built-in',              0, {}, $builtin,          undef ],
      [ 'env url = built-in, other spell', 0, {}, ( $builtin =~ s{\A(\w+://[^/]+)}{\U$1\E}r ) . '/', undef ],
      [ 'file base_url = built-in',        0, {}, undef,             $builtin ],
      [ 'env = built-in beats file',       0, {}, $builtin,          $other_url ],
    ) : (
      [ 'env url, no built-in url',        1, {}, $ctor_url,         undef ],
    ),
    [ 'env elsewhere beats file = other', 1, {}, $other_url, $ctor_url ],
  );
  for my $case (@cases) {
    my ( $what, $moved, $args, $env_url, $file_url ) = @$case;
    local $ENV{$url_var} = $env_url if defined $env_url;
    configure( $name, "engine:\n  base_url: $file_url\n" ) if defined $file_url;
    is( $class->url_is_moved(%$args), $moved, "$class, $what: url_is_moved is $moved" );
    is( $class->url_is_moved($args), $moved, "  $class, $what: the same for a hash reference" );
    my $engine = eval { quietly { $class->new( %$args, model => 'm' ) } };
    if ($engine) {
      is( $engine->url_is_moved, $moved, "  $class, $what: the instance agrees" );
      if ($reads_legacy) {
        my $key = eval { quietly { $engine->api_key } };
        is( ( defined $key && $key eq 'sentinel-legacy-key' ) ? 0 : 1, $moved,
          "  $class, $what: and the legacy key is " . ( $moved ? 'not ' : '' ) . 'used' );
        $checked_keys++;
      }
    }
    else {
      ok( !$builtin && !$env_url && !$file_url && !$args->{url},
        "  $class, $what: only an engine without any url fails to build" ) or diag $@;
    }
    unconfigure($name) if defined $file_url;
  }
}
ok( $checked_keys > 150, "legacy key use agreed with url_is_moved $checked_keys times" );

# A configuration file named by config_file or LANGERTHA_ENGINE_<NAME>_CONFIG
# is the one the constructor reads.
{
  my $file = write_config( "$home/elsewhere/openai.yaml", "langertha_engine: 1\nengine:\n  base_url: $other_url\n" );
  Langertha::Config->clear_cache;
  is( Langertha::Engine::OpenAI->url_is_moved, 0, 'OpenAI: the file elsewhere is not read on its own' );
  is( Langertha::Engine::OpenAI->url_is_moved( config_file => "$file" ), 1, '  config_file names it: moved' );
  local $ENV{LANGERTHA_ENGINE_OPENAI_CONFIG} = "$file";
  is( Langertha::Engine::OpenAI->url_is_moved, 1, '  LANGERTHA_ENGINE_OPENAI_CONFIG names it: moved' );
  is( Langertha::Engine::OpenAI->new( api_key => 'x' )->url_is_moved, 1, '  the instance agrees' );
}
Langertha::Config->clear_cache;

# ----------------------------------------------------------------------
# A refused file: the class croaks as new does, it does not answer as
# without the file
# ----------------------------------------------------------------------
{
  configure( openai => "engine:\n  base_url: $other_url\n" );
  chmod 0666, "$dir/engines/openai.yaml";
  Langertha::Config->clear_cache;
  my $ok = eval { Langertha::Engine::OpenAI->new( api_key => 'x' ); 1 };
  ok( !$ok, 'a group/world-writable file makes new croak' );
  ( my $new_error = $@ ) =~ s/ at \S+ line \d+.*//s;
  $ok = eval { Langertha::Engine::OpenAI->url_is_moved; 1 };
  ok( !$ok, '  url_is_moved croaks too' );
  like( $@, qr/\A\Q$new_error\E/, '  with the same message' );
  local $ENV{LANGERTHA_ENGINE_OPENAI_URL} = $other_url;
  $ok = eval { Langertha::Engine::OpenAI->url_is_moved; 1 };
  ok( !$ok, '  also when the environment sets the url (new croaks then as well)' );
  $ok = eval { Langertha::Engine::OpenAI->url_is_moved( url => $ctor_url ); 1 };
  ok( !$ok, '  and with a constructor url' );
  unconfigure('openai');
}

# ----------------------------------------------------------------------
# Config-only engines: their own variable and file, never the base's
# ----------------------------------------------------------------------
{
  my $class = Langertha::Config->own_engine_class( 'Langertha::Engine::OpenAI', 'UrlGw' );
  is( $class->builtin_url, 'https://api.openai.com/v1', 'config-only engine: builtin_url is the base\'s' );
  is( $class->url_is_moved, 0, '  nothing set: not moved' );
  {
    local $ENV{LANGERTHA_ENGINE_OPENAI_URL} = $other_url;
    is( $class->url_is_moved, 0, '  the base\'s LANGERTHA_ENGINE_OPENAI_URL does not move it' );
  }
  {
    local $ENV{LANGERTHA_ENGINE_URLGW_URL} = $other_url;
    is( $class->url_is_moved, 1, '  LANGERTHA_ENGINE_URLGW_URL elsewhere moves it' );
    is( Langertha::Engine::OpenAI->url_is_moved, 0, '  and does not move the base' );
    is( Langertha->engine( 'OpenAI', 'UrlGw' )->url_is_moved, 1, '  the instance agrees' );
    local $ENV{LANGERTHA_ENGINE_URLGW_URL} = 'https://api.openai.com/v1/';
    is( $class->url_is_moved, 0, '  the base\'s built-in url there: not moved' );
  }
  configure( urlgw => "engine:\n  base_url: $other_url\n" );
  is( $class->url_is_moved, 1, '  its own file\'s base_url moves it' );
  is( Langertha->engine( 'OpenAI', 'UrlGw' )->url_is_moved, 1, '  the instance agrees' );
  is( Langertha::Engine::OpenAI->url_is_moved, 0, '  the base is not moved by that file' );
  unconfigure('urlgw');
  configure( openai => "engine:\n  base_url: $other_url\n" );
  is( $class->url_is_moved, 0, '  the base\'s file does not move it' );
  is( Langertha::Engine::OpenAI->url_is_moved, 1, '  (it moves the base)' );
  unconfigure('openai');
}

# ----------------------------------------------------------------------
# A hand-written engine class with its own default url, and an instance
# reblessed by a runtime role
# ----------------------------------------------------------------------
{
  package LangerthaX::Engine::UrlFoo;
  use Moose;
  extends 'Langertha::Engine::OpenAIBase';
  has '+url' => ( lazy => 1, default => sub { 'https://foo.example.invalid/v1' } );
  sub default_model { 'foo-1' }
  __PACKAGE__->meta->make_immutable;
}
{
  package Test::UrlRuntimeRole;
  use Moose::Role;
  sub runtime_marker { 1 }
}
{
  is( LangerthaX::Engine::UrlFoo->builtin_url, 'https://foo.example.invalid/v1', 'a hand-written engine: its own built-in url' );
  local $ENV{LANGERTHA_ENGINE_URLFOO_URL} = $other_url;
  is( LangerthaX::Engine::UrlFoo->url_is_moved, 1, '  moved by LANGERTHA_ENGINE_URLFOO_URL' );
  local $ENV{LANGERTHA_ENGINE_OPENAI_URL} = $other_url;
  my $engine = Langertha::Engine::OpenAI->new( api_key => 'x' );
  Moose::Util::apply_all_roles( $engine, 'Test::UrlRuntimeRole' );
  like( ref $engine, qr/__ANON__/, 'a runtime role reblessed the engine' );
  is( $engine->url_is_moved, 1, '  url_is_moved still answers for it' );
  is( $engine->builtin_url, 'https://api.openai.com/v1', '  builtin_url too' );
  is( ( ref $engine )->builtin_url, 'https://api.openai.com/v1', '  also on its anonymous class' );
}

# ----------------------------------------------------------------------
# Arguments
# ----------------------------------------------------------------------
{
  my $ok = eval { Langertha::Engine::OpenAI->new( api_key => 'x' )->url_is_moved( url => $ctor_url ); 1 };
  ok( !$ok, 'arguments on an instance croak (it was built already)' );
  like( $@, qr/url_is_moved takes no arguments on an instance/, '  saying so' );
  $ok = eval { Langertha::Engine::OpenAI->url_is_moved('url'); 1 };
  ok( !$ok, 'an odd argument list croaks' );
  like( $@, qr/key\/value pairs or a hash reference/, '  saying what it takes' );
  my $line = __LINE__ + 1;
  $ok = eval { Langertha::Engine::OpenAI->url_is_moved('url'); 1 };
  like( $@, qr/ line $line\b/, '  at the caller\'s line' );
}

done_testing;
