#!/usr/bin/env perl
# ABSTRACT: HuggingFace sends its key to the Hub listing only for the built-in router or a hub_url the caller named

use strict;
use warnings;
use FindBin (); use lib "$FindBin::Bin/lib"; use Test::ConfigIsolation;  # k464: not your engine configuration

use Test2::Bundle::More;

use HTTP::Response;
use Langertha::Engine::HuggingFace;

# k492: list_models asks the Hub (hub_url, https://huggingface.co by default)
# whatever the engine's url is, and the OpenAI-compatible update_request put
# the engine's Bearer key on that request too. With url pointed at a proxy
# (constructor, or LANGERTHA_ENGINE_HUGGINGFACE_URL with
# LANGERTHA_ENGINE_HUGGINGFACE_API_KEY) the key named for the proxy went to
# huggingface.co, also through `langertha config update huggingface`. The
# line: a key goes only to a host the user named. The Hub listing is public,
# so it goes without Authorization unless the engine talks to the built-in
# router (then the key is a huggingface.co token) or the caller passed
# hub_url himself.

my $sentinel = 'hf_SENTINEL_k492';
my $proxy    = 'https://proxy.example.invalid/v1';
my $mirror   = 'https://hub-mirror.example.invalid';

# Records what list_models sends, instead of sending it; answers with an
# empty listing.
{
  package Local::CaptureUA;
  use parent 'LWP::UserAgent';
  sub request {
    my ( $self, $request ) = @_;
    push @{ $self->{local_captured} }, $request;
    return HTTP::Response->new( 200, 'OK', [ 'Content-Type' => 'application/json' ], '[]' );
  }
  sub requests { @{ $_[0]{local_captured} || [] } }
}

# The request list_models sends, after asking it to list.
sub sent_listing {
  my (%args) = @_;
  my $ua = Local::CaptureUA->new;
  my $engine = Langertha::Engine::HuggingFace->new( model => 'org/m', user_agent => $ua, %args );
  $engine->list_models( force_refresh => 1 );
  my ($request) = $ua->requests;
  return ( $engine, $request );
}

subtest 'constructor url elsewhere: the Hub listing goes without the key' => sub {
  my ( $engine, $request ) = sent_listing( url => $proxy, api_key => $sentinel );
  is( $request->uri->host, 'huggingface.co', 'the listing asks huggingface.co' );
  ok( !defined $request->header('Authorization'), 'no Authorization header' );
  unlike( $request->as_string, qr/\Q$sentinel\E/, 'the key is nowhere in it' );
  unlike( $engine->list_models_request->as_string, qr/\Q$sentinel\E/, 'nor in list_models_request' );
  like( $engine->chat('hi')->as_string, qr/Bearer \Q$sentinel\E/, 'the proxy still gets its key for chat' );
};

subtest 'LANGERTHA_ENGINE_HUGGINGFACE_URL elsewhere: the Hub listing goes without the key' => sub {
  local $ENV{LANGERTHA_ENGINE_HUGGINGFACE_URL}     = $proxy;
  local $ENV{LANGERTHA_ENGINE_HUGGINGFACE_API_KEY} = $sentinel;
  my ( $engine, $request ) = sent_listing();
  is( $engine->url, $proxy, 'the moved url' );
  is( $request->uri->host, 'huggingface.co', 'the listing asks huggingface.co' );
  ok( !defined $request->header('Authorization'), 'no Authorization header' );
  unlike( $request->as_string, qr/\Q$sentinel\E/, 'the key is nowhere in it' );
};

subtest 'moved url, only LANGERTHA_HUGGINGFACE_API_KEY: the public listing needs no key' => sub {
  local $ENV{LANGERTHA_ENGINE_HUGGINGFACE_URL} = $proxy;
  local $ENV{LANGERTHA_HUGGINGFACE_API_KEY}    = $sentinel;
  my ( $engine, $request ) = eval { sent_listing() };
  is( $@, '', 'listing does not croak about the withheld key' );
  ok( $request && !defined $request->header('Authorization'), 'no Authorization header' );
};

subtest 'control: the built-in router gets its key on the Hub too' => sub {
  my ( undef, $request ) = sent_listing( api_key => $sentinel );
  is( $request->uri->host, 'huggingface.co', 'the listing asks huggingface.co' );
  is( $request->header('Authorization'), "Bearer $sentinel", 'with the key' );
};

subtest 'control: the built-in url passed by hand (trailing slash) is the built-in one' => sub {
  my ( undef, $request ) = sent_listing( url => 'https://router.huggingface.co/v1/', api_key => $sentinel );
  is( $request->header('Authorization'), "Bearer $sentinel", 'with the key' );
};

subtest 'control: LANGERTHA_ENGINE_HUGGINGFACE_URL = the built-in url' => sub {
  local $ENV{LANGERTHA_ENGINE_HUGGINGFACE_URL}     = Langertha::Engine::HuggingFace->builtin_url;
  local $ENV{LANGERTHA_ENGINE_HUGGINGFACE_API_KEY} = $sentinel;
  my ( undef, $request ) = sent_listing();
  is( $request->header('Authorization'), "Bearer $sentinel", 'with the key' );
};

subtest 'control: a hub_url the caller passes gets the key' => sub {
  my ( undef, $request ) = sent_listing( url => $proxy, hub_url => $mirror, api_key => $sentinel );
  is( $request->uri->host, 'hub-mirror.example.invalid', 'the named hub' );
  is( $request->header('Authorization'), "Bearer $sentinel", 'with the key' );
};

subtest 'control: hub_url passed as the default, url elsewhere' => sub {
  my ( undef, $request ) = sent_listing( url => $proxy, hub_url => 'https://huggingface.co', api_key => $sentinel );
  is( $request->header('Authorization'), "Bearer $sentinel", 'named by the caller: with the key' );
};

done_testing;
