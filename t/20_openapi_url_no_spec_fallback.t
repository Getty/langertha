#!/usr/bin/env perl
# ABSTRACT: Role::OpenAPI takes the spec's server only for an engine without url, never for a false one

use strict;
use warnings;
use FindBin (); use lib "$FindBin::Bin/lib"; use Test::ConfigIsolation;  # k464: not your engine configuration

use Test2::Bundle::More;

use Langertha;
use Langertha::Engine::DeepSeek;
use Langertha::Engine::Groq;
use Langertha::Engine::Mistral;

# k491: get_operation built the request url as `$self->url || server_url`,
# the server of the bundled OpenAPI spec. Langertha::Spec::OpenAI is shared
# by every OpenAIBase, TranscriptionBase and Virtual engine, so a url that is
# defined but false - '' from the constructor, '0' from
# LANGERTHA_ENGINE_<NAME>_URL (only an empty value is ignored there) - sent
# a Groq or DeepSeek key to api.openai.com, a host the caller never chose.
# The spec's server is the fallback for an engine that has no url at all;
# a url that is there but unusable fails here, before any request exists.
# The environment's 0 is refused earlier still, at new (k493).

my $sentinel = 'sk-SENTINEL-k491';

sub quietly {
  my ($code) = @_;
  local $SIG{__WARN__} = sub { };
  return $code->();
}

my $file = __FILE__;

subtest "Groq->new(url => '')" => sub {
  my $groq = Langertha::Engine::Groq->new( url => '', api_key => $sentinel, model => 'm' );
  my $line = __LINE__; my $request = eval { $groq->chat('hi') };
  like( $@, qr/Langertha::Engine::Groq.*url/, 'building the request croaks about the url' );
  # The croak names the caller's line, not one inside Langertha (it named
  # Role/OpenAICompatible.pm before), as the other caller croaks do (k477).
  like( $@, qr/ at \Q$file\E line $line\.$/, "the croak names the caller's line" );
  ok( !$request, 'no request is built' );
  ok( !$request || $request->uri !~ /api\.openai\.com/, 'nothing addressed to api.openai.com' );
  $line = __LINE__; eval { $groq->simple_chat('hi') };
  like( $@, qr/which is no url.* at \Q$file\E line $line\.$/, "simple_chat: the croak names the caller's line" );
  my $mistral = Langertha::Engine::Mistral->new( url => '', api_key => $sentinel, model => 'm' );
  $line = __LINE__; eval { $mistral->embedding('hi') };
  like( $@, qr/which is no url.* at \Q$file\E line $line\.$/, "embedding: the croak names the caller's line" );
};

for my $key_source ( 'constructor api_key', 'LANGERTHA_ENGINE_DEEPSEEK_API_KEY' ) {
  subtest "LANGERTHA_ENGINE_DEEPSEEK_URL=0, $key_source" => sub {
    local $ENV{LANGERTHA_ENGINE_DEEPSEEK_URL} = '0';
    local $ENV{LANGERTHA_ENGINE_DEEPSEEK_API_KEY} = $sentinel;
    # Since k493 the environment's url is checked like engine.base_url: 0
    # is no http url, so not even an engine exists that could send the key.
    my $deepseek = eval { Langertha::Engine::DeepSeek->new(
      $key_source eq 'constructor api_key' ? ( api_key => $sentinel ) : (),
    ) };
    like( $@, qr/\ALangertha::Engine::DeepSeek: LANGERTHA_ENGINE_DEEPSEEK_URL: must be an http or https URL/,
      'new croaks naming the variable' );
    ok( !$deepseek, 'no engine, so no request to api.openai.com or anywhere' );
  };
}

# Every shipped engine that builds its requests from an OpenAPI spec, every
# operation it may perform: a false url never resolves to the spec's server.
my @classes = grep { /\ALangertha::Engine::/ } @{ Langertha->available_engine_classes };
Langertha->resolve_engine_class($_) for @classes;
my @spec_engines = grep { $_->does('Langertha::Role::OpenAPI') } @classes;
ok( @spec_engines > 20, 'shipped engines with an OpenAPI spec (' . scalar(@spec_engines) . ')' );

for my $class (@spec_engines) {
  for my $false ( '', '0' ) {
    my $engine = quietly( sub { $class->new( url => $false, api_key => $sentinel, model => 'm' ) } );
    my $ops = $engine->openapi_operations;
    my @ids = grep { $engine->can_operation($_) } sort keys %{ $ops->{operations} };
    my @resolved;
    for my $id (@ids) {
      my ( undef, $url ) = eval { $engine->get_operation($id) };
      push @resolved, "$id -> $url" if defined $url;
    }
    ok( @ids && !@resolved, "$class, url '$false': none of " . scalar(@ids) . ' operations resolves' )
      or diag join "\n", @resolved[ 0 .. ( $#resolved > 4 ? 4 : $#resolved ) ];
  }
}

# Control: the spec's server is still the url of an engine that has none.
# No shipped engine is one (Engine::Remote requires url), but the role
# allows it, and a composer outside core may rely on it.
{
  package Local::SpecServerEngine;
  use Moose;
  has url => ( is => 'ro', isa => 'Maybe[Str]' );
  sub json { }
  sub openapi_file { ( yaml => 'unused' ) }
  sub openapi_spec_class { 'Langertha::Spec::OpenAI' }
  sub generate_http_request { }
  with 'Langertha::Role::OpenAPI';
  __PACKAGE__->meta->make_immutable;
}

subtest 'url undef: the spec server' => sub {
  my $engine = Local::SpecServerEngine->new;
  my $server = $engine->openapi_operations->{server_url};
  ok( defined $server && length $server, "the spec names a server ($server)" );
  my ( $method, $url ) = $engine->get_operation('createChatCompletion');
  is( $method, 'POST', 'createChatCompletion is a POST' );
  is( $url, $server . '/chat/completions', 'addressed to the spec server' );
};

subtest 'control: a real url is used as it is' => sub {
  my $groq = Langertha::Engine::Groq->new( url => 'http://127.0.0.1:9/openai/v1', api_key => $sentinel, model => 'm' );
  is( $groq->chat('hi')->uri->as_string, 'http://127.0.0.1:9/openai/v1/chat/completions', 'the given url' );
};

done_testing;
