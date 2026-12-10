#!/usr/bin/env perl
# ABSTRACT: a 200 that is no usable answer throws a Langertha::Error, text unchanged (karr k454)
use strict;
use warnings;
use FindBin (); use lib "$FindBin::Bin/lib"; use Test::ConfigIsolation;  # k464: not your engine configuration
use Test2::Bundle::More;

use HTTP::Request;
use HTTP::Response;
use IO::Compress::Gzip qw( gzip $GzipError );
use JSON::MaybeXS;
use Scalar::Util qw( blessed );
use Langertha::Engine::AKI;
use Langertha::Engine::Gemini;
use Langertha::Engine::Ollama;
use Langertha::Engine::OpenAI;
use Langertha::Engine::vLLM;

# Why (karr k454, ADR 0042): phase 1 threw the object for a non-2xx answer
# and for an `error` a chat parser found in a 200 body. The other ways a 200
# fails a call still croaked a plain text: an embedding without a vector, an
# image call without an image (both often carrying the provider's own error,
# k290), AKI's native "API error", a chat body without choices / candidates,
# a body that is not JSON (a proxy's HTML page), a body over
# response_max_bytes. The maintainer's rule is that every failed provider call
# throws the object, so a caller tests one class. The texts stay byte for byte
# what they were (holmgang and others match them).

my $json = JSON::MaybeXS->new( utf8 => 1, canonical => 1 );

sub ok200 {
  my ( $body, %headers ) = @_;
  my $response = HTTP::Response->new( 200, 'OK', [ 'Content-Type' => 'application/json', %headers ],
    ref $body ? $json->encode($body) : $body );
  $response->request( HTTP::Request->new( POST => 'http://provider.invalid/v1/x',
    [ Authorization => 'Bearer sk-SECRET' ], '{"model":"m-req"}' ) );
  return $response;
}

sub thrown {
  my ( $name, $code, %want ) = @_;
  subtest $name => sub {
    my $err = eval { $code->(); 1 } ? undef : $@;
    ok( blessed($err) && $err->isa('Langertha::Error'), 'a Langertha::Error' )
      or return diag( 'got: ' . ( defined $err ? "$err" : 'no error' ) );
    like( "$err", $want{text}, 'the text it always had' );
    like( $err->location, qr/\A at \S+ line \d+\.\n\z/, '... with the croak location' );
    is( $err->what, $want{what} // 'response', 'what' );
    is( $err->status, exists $want{status} ? $want{status} : 200, 'status' );
    is( $err->kind, $want{kind} // 'unknown', 'kind' );
    is( $err->provider_message, $want{provider_message}, 'provider message' ) if exists $want{provider_message};
    is( $err->model, 'm-req', 'model from the request' ) unless $want{transport};
  };
}

my $oai = Langertha::Engine::OpenAI->new( api_key => 'k', model => 'gpt-x' );

thrown( 'not JSON', sub { $oai->parse_response( ok200('<html>proxy says no</html>') ) },
  text => qr/\ALangertha::Engine::OpenAI response is not valid JSON: <html>proxy says no<\/html> at /,
  provider_message => undef );
thrown( 'no choices', sub { $oai->chat_response( ok200( { id => 'x', choices => [] } ) ) },
  text => qr/\ALangertha::Engine::OpenAI response contained no choices at /, provider_message => undef );
thrown( 'embedding: no data array, with the provider error',
  sub { $oai->embedding_response( ok200( { error => { message => 'emb broke', code => 'server_error' } } ), 'hi' ) },
  text => qr/\ALangertha::Engine::OpenAI embedding response missing 'data' array \(error: emb broke\) at /,
  provider_message => 'emb broke' );
thrown( 'embedding: no vector',
  sub { $oai->embedding_response( ok200( { object => 'list', data => [ { index => 0 } ] } ), 'hi' ) },
  text => qr/\ALangertha::Engine::OpenAI embedding response contained no vector at /, provider_message => undef );
thrown( 'embedding: vectors for fewer inputs',
  sub { $oai->embedding_response( ok200( { data => [ { index => 0, embedding => [1] } ] } ), [ 'a', 'b' ] ) },
  text => qr/\ALangertha::Engine::OpenAI embedding response returned 1 vectors for 2 inputs at / );
thrown( 'image: no image, with the provider error',
  sub { $oai->image_response( ok200( { data => [], error => { message => 'img broke', code => 'content_policy_violation' } } ) ) },
  text => qr/\ALangertha::Engine::OpenAI image response contained no image \(error: img broke\) at /,
  kind => 'content_filter', provider_message => 'img broke' );

my $ollama = Langertha::Engine::Ollama->new( url => 'http://ollama.invalid', model => 'm' );
thrown( 'Ollama embedding: no vector',
  sub { $ollama->embedding_response( ok200( { error => 'model not loaded' } ), 'hi' ) },
  text => qr/\ALangertha::Engine::Ollama embedding response contained no vector \(error: model not loaded\) at /,
  provider_message => 'model not loaded' );

my $gemini = Langertha::Engine::Gemini->new( api_key => 'k', model => 'gemini-2.5-flash' );
thrown( 'Gemini embedding: no vector',
  sub { $gemini->embedding_response( ok200( { error => { message => 'gem broke' } } ), 'hi' ) },
  text => qr/\ALangertha::Engine::Gemini embedding response contained no vector \(error: gem broke\) at /,
  provider_message => 'gem broke' );
thrown( 'Gemini: no candidates', sub { $gemini->chat_response( ok200( { candidates => [] } ) ) },
  text => qr/\ALangertha::Engine::Gemini response contained no candidates at / );

my $aki = Langertha::Engine::AKI->new( api_key => 'k', model => 'm' );
thrown( 'AKI: API error', sub { $aki->chat_response( ok200( { success => JSON::MaybeXS::false, error => 'aki broke' } ) ) },
  text => qr/\ALangertha::Engine::AKI API error: aki broke at /, provider_message => 'aki broke' );

# A body over response_max_bytes is refused before it is read: kind transport,
# as the same refusal on Net::Async::HTTP reaches the caller.
{
  my $zeros = "\0" x 100_000;
  gzip( \$zeros => \my $bomb ) or die $GzipError;
  my $vllm = Langertha::Engine::vLLM->new( url => 'http://vllm.invalid/v1', model => 'm', response_max_bytes => 1000 );
  my $response = HTTP::Response->new( 200, 'OK', [ 'Content-Encoding' => 'gzip', 'Content-Type' => 'text/plain' ], $bomb );
  thrown( 'response_max_bytes', sub { $vllm->transcription_result($response) },
    text => qr/\ALangertha::Engine::vLLM response body exceeds response_max_bytes \(1000\) at /,
    kind => 'transport', transport => 1, status => undef );
}

done_testing;
