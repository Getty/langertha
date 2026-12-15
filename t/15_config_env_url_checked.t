#!/usr/bin/env perl
# ABSTRACT: LANGERTHA_ENGINE_<NAME>_URL is checked like engine.base_url, croaking at new naming the variable

use strict;
use warnings;
use FindBin (); use lib "$FindBin::Bin/lib"; use Test::ConfigIsolation;  # k464: not your engine configuration

use Test2::Bundle::More;

use Langertha::Engine::DeepSeek;

# k493 (ADR 0043): a file's engine.base_url must be an http or https url with
# a host and without userinfo, query or fragment, the places a credential
# hides. LANGERTHA_ENGINE_<NAME>_URL sets the same url one layer higher but
# was taken as it came: https://u:p@host/v1?x=1 built
# POST https://host/v1?x=1/chat/completions, and the value 0 made the OpenAPI
# engines fall back to the spec's server (k491). One rule for both: the
# environment's url is checked when the engine is built (and when the class is
# asked url_is_moved, which reads the same resolver), and a bad one croaks at
# the caller's line naming the variable - before a key can go anywhere. A url
# passed to the constructor is the caller's own and stays unchecked here.

my $var      = 'LANGERTHA_ENGINE_DEEPSEEK_URL';
my $sentinel = 'sk-SENTINEL-k493';
my $file     = __FILE__;

my %bad = (
  'userinfo'          => [ 'https://user:pass@proxy.example.invalid/v1', qr/userinfo/ ],
  'query'             => [ 'https://proxy.example.invalid/v1?x=1',       qr/query/ ],
  'fragment'          => [ 'https://proxy.example.invalid/v1#frag',      qr/fragment/ ],
  'non-http scheme'   => [ 'ftp://proxy.example.invalid/v1',             qr/http or https/ ],
  'no host'           => [ 'https:///v1',                                qr/http or https/ ],
  'the value 0'       => [ '0',                                          qr/http or https/ ],
);

for my $case ( sort keys %bad ) {
  my ( $url, $reason ) = @{ $bad{$case} };
  subtest "$var: $case" => sub {
    local $ENV{$var} = $url;
    local $ENV{LANGERTHA_ENGINE_DEEPSEEK_API_KEY} = $sentinel;
    my $line = __LINE__; my $engine = eval { Langertha::Engine::DeepSeek->new( model => 'm' ) };
    my $err = "$@";
    ok( !$engine, 'new croaks' );
    like( $err, qr/\ALangertha::Engine::DeepSeek: \Q$var\E: /, 'the message names the class and the variable' );
    like( $err, $reason, 'and the reason' );
    like( $err, qr/ at \Q$file\E line $line\.\n\z/, "at the caller's line" );
    unlike( $err, qr/\Q$sentinel\E/, 'the key is not in the message' );

    $line = __LINE__; my $moved = eval { Langertha::Engine::DeepSeek->url_is_moved };
    $err = "$@";
    ok( !defined $moved, 'url_is_moved on the class croaks too' );
    like( $err, qr/\ALangertha::Engine::DeepSeek: \Q$var\E: .* at \Q$file\E line $line\.\n\z/s,
      '  naming the variable, at the caller\'s line' );
  };
}

for my $good (
  'https://proxy.example.invalid/v1',
  'http://127.0.0.1:8080/deepseek/v1',
  'https://proxy.example.invalid/v1/',
  'HTTPS://Proxy.Example.Invalid:443/v1',
) {
  subtest "$var=$good is used" => sub {
    local $ENV{$var} = $good;
    local $ENV{LANGERTHA_ENGINE_DEEPSEEK_API_KEY} = $sentinel;
    my $engine = Langertha::Engine::DeepSeek->new( model => 'm' );
    is( $engine->url, $good, 'the url' );
    is( Langertha::Engine::DeepSeek->url_is_moved, 1, 'url_is_moved answers' );
    like( $engine->chat('hi')->uri->as_string, qr{/chat/completions\z}, 'a request is built' );
  };
}

subtest 'an empty variable still counts as unset' => sub {
  local $ENV{$var} = '';
  is( Langertha::Engine::DeepSeek->new( api_key => $sentinel, model => 'm' )->url,
    Langertha::Engine::DeepSeek->builtin_url, 'the built-in url' );
};

subtest 'a constructor url is not checked here' => sub {
  local $ENV{$var} = 'https://user:pass@proxy.example.invalid/v1';
  my $url = 'https://caller.example.invalid/v1?tenant=1';
  my $engine = Langertha::Engine::DeepSeek->new( url => $url, api_key => $sentinel, model => 'm' );
  is( $engine->url, $url, "the caller's url, the variable not even read" );
  is( Langertha::Engine::DeepSeek->url_is_moved( url => $url ), 0, 'url_is_moved with a url does not read it either' );
};

done_testing;
