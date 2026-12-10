#!/usr/bin/env perl
# ABSTRACT: Config-only engines read only their own key - every shipped base, every base variable set at once

use strict;
use warnings;
use FindBin (); use lib "$FindBin::Bin/lib"; use Test::ConfigIsolation;  # k464: not your engine configuration

use Test2::Bundle::More;
use lib 't/lib';
use Path::Tiny ();
use Test::ConfigHome qw( config_home write_config );

use Langertha;
use Langertha::Config;

# k446 phase 7, the safety rule of config-only engines: an engine built with
# Langertha->engine('Base', 'OwnName') reads its key from
# LANGERTHA_ENGINE_<OWNNAME>_API_KEY or the constructor - never from a
# variable of its base (LANGERTHA_<BASE>_API_KEY, the shared AKI / LM Studio /
# MiniMax / Moonshot variables, LANGERTHA_ENGINE_<BASE>_API_KEY). Its url can
# come from a file someone else may have written; a base key there would be
# sent to that host. The rule holds whatever the url is, the base's built-in
# one included ("my OpenAI"). Every check below inspects the BUILT request:
# nothing is sent.

my $home = config_home();
local $ENV{HOME}            = "$home";
local $ENV{XDG_CONFIG_HOME} = "$home/.config";
Langertha::Config->clear_cache;
my $dir = "$home/.config/langertha";

# Every base variable at once, each with its own sentinel value.
my @bases = grep { /\ALangertha::Engine::/ } @{ Langertha->available_engine_classes };
my %sentinel;
for my $class (@bases) {
  my ($name) = $class =~ /::(\w+)\z/;
  $sentinel{ 'LANGERTHA_' . uc($name) . '_API_KEY' }        = 'sentinel-legacy-' . lc $name;
  $sentinel{ 'LANGERTHA_ENGINE_' . uc($name) . '_API_KEY' } = 'sentinel-engine-' . lc $name;
}
$sentinel{$_} = 'sentinel-foreign-' . lc $_ for qw(
  OPENAI_API_KEY ANTHROPIC_API_KEY GEMINI_API_KEY HF_TOKEN REPLICATE_API_TOKEN AKI_API_KEY
);
local @ENV{ keys %sentinel } = values %sentinel;

sub quietly (&) {
  my ($code) = @_;
  local $SIG{__WARN__} = sub { };
  return $code->();
}

sub request_of {
  my ($engine) = @_;
  return undef unless $engine->can('chat');
  return quietly { eval { $engine->chat('hi') } };
}

sub no_sentinel {
  my ( $text, $name ) = @_;
  my @found = grep { index( $text // '', $_ ) >= 0 } sort values %sentinel;
  ok( !@found, $name ) or diag "found: @found";
}

my $chat_bases = 0;
for my $base (@bases) {
  my ($short) = $base =~ /::(\w+)\z/;
  my $own   = 'Iso' . $short;
  my $var   = 'LANGERTHA_ENGINE_' . uc($own) . '_API_KEY';
  my $class = eval { Langertha::Config->own_engine_class( Langertha->resolve_engine_class($base), $own ) };
  ok( defined $class, "$short: an own-name class" ) or do { diag $@; next };
  is( $class->api_key_env, ( $base->can('api_key_env') && defined $base->api_key_env ? $var : undef ),
    "  $short: api_key_env is the own variable (undef where the base reads none)" ) if $class->can('api_key_env');
  is( $class->api_key_required, $base->api_key_required, "  $short: api_key_required as for the base" )
    if $class->can('api_key_required');
  my $has_builtin = defined eval { quietly { $base->new( api_key => 'x' )->url } };

  write_config( "$dir/engines/" . lc($own) . '.yaml',
    "langertha_engine: 1\nengine:\n  base_url: http://file-host.example.invalid/v1\n" );
  Langertha::Config->clear_cache;
  for my $where ( ( $has_builtin ? 'builtin' : () ), 'file', 'ctor' ) {
    my %url = $where eq 'ctor' ? ( url => 'http://ctor-host.example.invalid/v1' ) : ();
    my $file = "$dir/engines/" . lc($own) . '.yaml';
    if ( $where eq 'builtin' ) { rename $file, "$file.off" }
    Langertha::Config->clear_cache;

    # Every base variable set, the own one not.
    {
      my $engine = eval { quietly { $class->new( %url, model => 'm' ) } };
      ok( defined $engine, "  $short ($where url): builds" ) or do { diag $@; next };
      my $key;
      my $ok = eval { $key = quietly { $engine->api_key }; 1 } if $engine->can('api_key');
      if ( $engine->can('api_key') && !$ok ) {
        like( $@, qr/\Q$var\E/, "  $short ($where url): no own key croaks naming $var" );
        no_sentinel( $@, "  $short ($where url): and names no sentinel" );
      }
      else {
        no_sentinel( $key, "  $short ($where url): the key is no base variable" );
        no_sentinel( eval { request_of($engine)->as_string }, "  $short ($where url): the built request carries none" );
      }
    }
    # The own variable is read.
    {
      local $ENV{$var} = 'own-key-' . lc $own;
      my $engine = quietly { $class->new( %url, model => 'm' ) };
      if ( $engine->can('api_key') ) {
        is( quietly { $engine->api_key }, 'own-key-' . lc $own, "  $short ($where url): reads $var" );
        my $request = request_of($engine);
        if ($request) {
          $chat_bases++;
          like( $request->as_string, qr/own-key-\L$own\E/, "  $short ($where url): and sends it" );
          no_sentinel( $request->as_string, "  $short ($where url): and nothing else" );
        }
      }
      # The constructor wins over the own variable.
      my $ctor = quietly { $class->new( %url, model => 'm', api_key => 'ctor-key' ) };
      is( $ctor->api_key, 'ctor-key', "  $short ($where url): a constructor api_key wins" ) if $ctor->can('api_key');
    }
    rename "$file.off", $file if $where eq 'builtin';
  }
}
ok( $chat_bases > 30, "built and checked requests on $chat_bases base/url combinations" );

# whisper on an OpenAI-based own engine: the transcription engine gets the
# own key, never LANGERTHA_OPENAI_API_KEY.
{
  my $class = Langertha::Config->own_engine_class( 'Langertha::Engine::OpenAI', 'IsoWhisperHost' );
  local $ENV{LANGERTHA_ENGINE_ISOWHISPERHOST_API_KEY} = 'own-whisper-host';
  my $engine = $class->new;
  is( $engine->whisper->api_key, 'own-whisper-host', 'whisper: the own key' );
  my $audio = Path::Tiny->tempfile;
  $audio->spew_raw('not really audio');
  my $request = $engine->whisper->transcription_request("$audio");
  like( $request->as_string, qr/own-whisper-host/, '  the transcription request carries the own key' );
  no_sentinel( $request->as_string, '  and no base variable' );
  delete local $ENV{LANGERTHA_ENGINE_ISOWHISPERHOST_API_KEY};
  my $keyless = $class->new;
  ok( !eval { $keyless->whisper; 1 }, '  without the own key whisper croaks instead of using a base variable' );
  like( $@, qr/LANGERTHA_ENGINE_ISOWHISPERHOST_API_KEY/, '  naming the own variable' );
}

done_testing;
