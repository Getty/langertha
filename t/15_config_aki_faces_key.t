#!/usr/bin/env perl
# ABSTRACT: AKI->openai / AKI->anthropic hand the AKI key only to a url the derived engine was not moved to

use strict;
use warnings;
use FindBin (); use lib "$FindBin::Bin/lib"; use Test::ConfigIsolation;  # k464: not your engine configuration

use Test2::Bundle::More;
use Test::ConfigHome qw( config_home write_config );

use Langertha::Config;
use Langertha::Engine::AKI;

# k490 (ADR 0043 decision 5): AKI->openai and AKI->anthropic build an
# AKIOpenAI / AKIAnthropic with the native engine's key but no url, so the
# derived engine takes its url from its OWN LANGERTHA_ENGINE_AKIOPENAI_URL /
# _AKIANTHROPIC_URL or the engine.base_url of its own file. A constructor
# api_key is the caller's choice and passes the key isolation, so the AKI key
# went to whoever moved that url (seen against a local daemon: the sentinel
# arrived at the foreign host on /v1/chat/completions and /v1/messages).
# AKIOpenAI->new alone withholds LANGERTHA_AKI_API_KEY there and croaks; the
# faces built from the native engine must do the same: the derived engine's
# api_key_from_env decides (its new-style key, or a croak naming it). A url
# the caller passes, or the built-in one, still gets the AKI key, and an
# api_key the caller passes still wins.

my $sentinel = 'sk-SENTINEL-AKI-k490';
my $foreign  = 'http://foreign-host.example.invalid/v1';

my $home = config_home();
local $ENV{HOME}            = "$home";
local $ENV{XDG_CONFIG_HOME} = "$home/.config";
Langertha::Config->clear_cache;
my $dir = "$home/.config/langertha";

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

# Every header and the body of the request the derived engine builds.
sub wire { my ($request) = @_; return $request->as_string }

my %face = (
  openai    => { class => 'Langertha::Engine::AKIOpenAI',    name => 'akiopenai',    var => 'AKIOPENAI' },
  anthropic => { class => 'Langertha::Engine::AKIAnthropic', name => 'akianthropic', var => 'AKIANTHROPIC' },
);

for my $method (qw( openai anthropic )) {
  my $face    = $face{$method};
  my $url_var = "LANGERTHA_ENGINE_$face->{var}_URL";
  my $key_var = "LANGERTHA_ENGINE_$face->{var}_API_KEY";

  # The native engine's key from the constructor and from the shared
  # LANGERTHA_AKI_API_KEY: neither may reach a url the derived engine moved.
  my @parents = (
    [ 'constructor key' => sub { Langertha::Engine::AKI->new( api_key => $sentinel ) } ],
    [ 'LANGERTHA_AKI_API_KEY' => sub { Langertha::Engine::AKI->new } ],
  );

  for my $parent (@parents) {
    my ( $origin, $build ) = @$parent;
    # Set for both parents: the native key is built lazily, at the first read.
    local $ENV{LANGERTHA_AKI_API_KEY} = $sentinel;

    subtest "$method, $origin: $url_var moved elsewhere" => sub {
      local $ENV{$url_var} = $foreign;
      my $engine = $build->()->$method( model => 'm' );
      isa_ok( $engine, $face->{class} );
      is( $engine->url, $foreign, 'the derived engine takes the moved url' );
      my $request = eval { $engine->chat('hi') };
      like( $@, qr/\Q$key_var\E/, "building the request croaks naming $key_var" );
      ok( !$request || wire($request) !~ /\Q$sentinel\E/, 'the AKI key is in no request to the moved url' );
    };

    subtest "$method, $origin: engine.base_url of $face->{name}.yaml elsewhere" => sub {
      configure( $face->{name}, "engine:\n  base_url: $foreign\n" );
      my $engine = $build->()->$method( model => 'm' );
      is( $engine->url, $foreign, 'the derived engine takes the file url' );
      my $request = eval { $engine->chat('hi') };
      like( $@, qr/\Q$key_var\E/, "building the request croaks naming $key_var" );
      ok( !$request || wire($request) !~ /\Q$sentinel\E/, 'the AKI key is in no request to the file url' );
      unconfigure( $face->{name} );
    };

    subtest "$method, $origin: url not moved" => sub {
      my $engine = $build->()->$method( model => 'm' );
      is( $engine->url, $face->{class}->builtin_url, 'the built-in url' );
      like( wire( $engine->chat('hi') ), qr/\Q$sentinel\E/, 'the AKI key goes to the built-in url' );
    };

    subtest "$method, $origin: $url_var = the built-in url" => sub {
      local $ENV{$url_var} = $face->{class}->builtin_url;
      my $engine = $build->()->$method( model => 'm' );
      like( wire( $engine->chat('hi') ), qr/\Q$sentinel\E/, 'no move: the AKI key goes along' );
    };

    subtest "$method, $origin: the caller passes url" => sub {
      local $ENV{$url_var} = 'http://env-host.example.invalid/v1';
      my $engine = $build->()->$method( model => 'm', url => $foreign );
      is( $engine->url, $foreign, "the caller's url beats $url_var" );
      like( wire( $engine->chat('hi') ), qr/\Q$sentinel\E/, "the caller's own url gets the AKI key" );
    };

    subtest "$method, $origin: the caller passes api_key to the moved url" => sub {
      local $ENV{$url_var} = $foreign;
      my $engine = $build->()->$method( model => 'm', api_key => 'caller-key' );
      my $wire = wire( $engine->chat('hi') );
      like( $wire, qr/caller-key/, "the caller's api_key is used" );
      unlike( $wire, qr/\Q$sentinel\E/, 'the AKI key is not' );
    };

    subtest "$method, $origin: $key_var set for the moved url" => sub {
      local $ENV{$url_var} = $foreign;
      local $ENV{$key_var} = 'own-face-key';
      my $engine = $build->()->$method( model => 'm' );
      my $wire = wire( $engine->chat('hi') );
      like( $wire, qr/own-face-key/, "$key_var is used" );
      unlike( $wire, qr/\Q$sentinel\E/, 'the AKI key is not' );
    };
  }
}

# k497: the other direction. When the NATIVE engine's url is moved
# (LANGERTHA_ENGINE_AKI_URL, or engine.base_url of aki.yaml), its key is the
# one the user named for that proxy: LANGERTHA_ENGINE_AKI_API_KEY (the legacy
# LANGERTHA_AKI_API_KEY is withheld there), or a constructor api_key given
# for it. A face that keeps its built-in aki.io url was not named for that
# key, so the key stays behind and the face reads its own variables
# (LANGERTHA_AKI_API_KEY is meant for aki.io and may go there). A url the
# caller passes for the face, or an api_key, is still the caller's choice.
my $aki_io_key = 'aki-io-key-k497';

for my $method (qw( openai anthropic )) {
  my $face = $face{$method};

  my @moves = (
    [ 'LANGERTHA_ENGINE_AKI_URL' => sub { $ENV{LANGERTHA_ENGINE_AKI_URL} = $foreign }, sub { delete $ENV{LANGERTHA_ENGINE_AKI_URL} } ],
    [ 'engine.base_url of aki.yaml' => sub { configure( aki => "engine:\n  base_url: $foreign\n" ) }, sub { unconfigure('aki') } ],
  );
  my @parents = (
    [ 'LANGERTHA_ENGINE_AKI_API_KEY' => sub { Langertha::Engine::AKI->new } ],
    [ 'constructor key' => sub { Langertha::Engine::AKI->new( api_key => $sentinel ) } ],
  );

  for my $move (@moves) {
    my ( $moved_by, $move_it, $undo ) = @$move;
    for my $parent (@parents) {
      my ( $origin, $build ) = @$parent;
      local $ENV{LANGERTHA_ENGINE_AKI_API_KEY} = $sentinel;

      subtest "$method, parent moved by $moved_by, $origin: the face keeps aki.io" => sub {
        $move_it->();
        my $native = $build->();
        is( $native->url, $foreign, 'the native engine has the moved url' );
        my $engine = $native->$method( model => 'm' );
        is( $engine->url, $face->{class}->builtin_url, 'the face keeps its built-in url' );
        my $request = eval { $engine->chat('hi') };
        like( $@, qr/requires LANGERTHA_AKI_API_KEY/, 'without a key of its own the face croaks' );
        ok( !$request || wire($request) !~ /\Q$sentinel\E/, 'the proxy key is in no request to aki.io' );
        $undo->();
      };

      subtest "$method, parent moved by $moved_by, $origin: LANGERTHA_AKI_API_KEY for aki.io" => sub {
        $move_it->();
        local $ENV{LANGERTHA_AKI_API_KEY} = $aki_io_key;
        my $wire = wire( $build->()->$method( model => 'm' )->chat('hi') );
        like( $wire, qr/\Q$aki_io_key\E/, 'the face sends the aki.io key' );
        unlike( $wire, qr/\Q$sentinel\E/, 'not the proxy key' );
        $undo->();
      };

      subtest "$method, parent moved by $moved_by, $origin: the caller passes url" => sub {
        $move_it->();
        my $engine = $build->()->$method( model => 'm', url => 'http://caller-host.example.invalid/v1' );
        like( wire( $engine->chat('hi') ), qr/\Q$sentinel\E/, "the caller's url gets the native key" );
        $undo->();
      };

      subtest "$method, parent moved by $moved_by, $origin: the caller passes api_key" => sub {
        $move_it->();
        my $wire = wire( $build->()->$method( model => 'm', api_key => 'caller-key' )->chat('hi') );
        like( $wire, qr/caller-key/, "the caller's api_key is used" );
        unlike( $wire, qr/\Q$sentinel\E/, 'the proxy key is not' );
        $undo->();
      };
    }
  }

  subtest "$method, LANGERTHA_ENGINE_AKI_URL = the built-in url: the native key goes along" => sub {
    local $ENV{LANGERTHA_ENGINE_AKI_URL}     = Langertha::Engine::AKI->builtin_url;
    local $ENV{LANGERTHA_ENGINE_AKI_API_KEY} = $sentinel;
    like( wire( Langertha::Engine::AKI->new->$method( model => 'm' )->chat('hi') ), qr/\Q$sentinel\E/,
      'not moved: the face gets the native key' );
  };
}

# k497, the constructor's url: an API key goes only to a host the user named
# for it. AKI->new( url => $proxy, api_key => $key ) names $key for the proxy,
# not for aki.io, yet ->openai / ->anthropic built a face on its built-in
# aki.io url with that key (Bearer / x-api-key to aki.io). The native key goes
# to the face's built-in url only while the native url is aki.io itself
# (canonically: scheme and host in any case, the default port, a trailing
# slash); a url the caller passes for the face still gets it, and an api_key
# the caller passes still wins.
my $proxy = 'https://proxy.example.invalid';

for my $method (qw( openai anthropic )) {
  my $face = $face{$method};

  subtest "$method, constructor url $proxy: the face keeps aki.io" => sub {
    my $engine = Langertha::Engine::AKI->new( url => $proxy, api_key => $sentinel )->$method( model => 'm' );
    is( $engine->url, $face->{class}->builtin_url, 'the face keeps its built-in url' );
    my $request = eval { $engine->chat('hi') };
    like( $@, qr/requires LANGERTHA_AKI_API_KEY/, 'without a key of its own the face croaks' );
    ok( !$request || wire($request) !~ /\Q$sentinel\E/, 'the proxy key is in no request to aki.io' );
  };

  subtest "$method, constructor url $proxy: LANGERTHA_AKI_API_KEY for aki.io" => sub {
    local $ENV{LANGERTHA_AKI_API_KEY} = $aki_io_key;
    my $wire = wire( Langertha::Engine::AKI->new( url => $proxy, api_key => $sentinel )->$method( model => 'm' )->chat('hi') );
    like( $wire, qr/\Q$aki_io_key\E/, 'the face sends the aki.io key' );
    unlike( $wire, qr/\Q$sentinel\E/, 'not the proxy key' );
  };

  subtest "$method, constructor url $proxy: the caller passes url" => sub {
    my $engine = Langertha::Engine::AKI->new( url => $proxy, api_key => $sentinel )
      ->$method( model => 'm', url => 'http://caller-host.example.invalid/v1' );
    like( wire( $engine->chat('hi') ), qr/\Q$sentinel\E/, "the caller's url gets the native key" );
  };

  subtest "$method, constructor url $proxy: the caller passes api_key" => sub {
    my $wire = wire( Langertha::Engine::AKI->new( url => $proxy, api_key => $sentinel )
      ->$method( model => 'm', api_key => 'caller-key' )->chat('hi') );
    like( $wire, qr/caller-key/, "the caller's api_key is used" );
    unlike( $wire, qr/\Q$sentinel\E/, 'the proxy key is not' );
  };

  for my $same ( 'https://aki.io', 'https://aki.io/', 'HTTPS://AKI.IO', 'https://Aki.IO:443/' ) {
    subtest "$method, constructor url '$same' is aki.io: the native key goes along" => sub {
      my $engine = Langertha::Engine::AKI->new( url => $same, api_key => $sentinel )->$method( model => 'm' );
      is( $engine->url, $face->{class}->builtin_url, 'the face keeps its built-in url' );
      like( wire( $engine->chat('hi') ), qr/\Q$sentinel\E/, 'the face gets the native key' );
    };
  }
}

done_testing;
