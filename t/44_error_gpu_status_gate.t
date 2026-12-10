#!/usr/bin/env perl
# ABSTRACT: the GPU prose rule of Langertha::Error's built-in retryable rules applies only on a 500, 502, 503 or 504 (karr k460)
use strict;
use warnings;
use FindBin (); use lib "$FindBin::Bin/lib"; use Test::ConfigIsolation;  # k464: not your engine configuration
use Test2::Bundle::More;
use HTTP::Response;
use HTTP::Status ();
use JSON::MaybeXS;

use Langertha::Error;

# Why: a broken GPU (CUDA, out of memory, device lost, HIP, ROCm) stays
# broken, so the rule marks such a failure not retryable -- but that is a
# server failure, and the servers report it with a 5xx. On any other status
# the same words say something else (a 429 or a 400 whose text mentions
# memory), and the prose must not overrule what the status, the code or the
# type decide. Maintainer decision 2026-12-10: the rule applies on 500, 502,
# 503 and 504 only (karr k460). The status the rule sees is
# classification_status (ADR 0042): HTTP's status, except for an error inside
# a 200 body or an open stream, where the provider's own three-digit code in
# its error object counts. A failure inside a 200 body or an open stream
# without such a code is a server-side failure by construction (the request
# was accepted), so the rule applies there too (review of k460): such an
# error has classification_status 200 (in a body) or undef (in a stream), and
# the rules see both as 200.

my $GPU     = 'CUDA out of memory. Tried to allocate 2.00 GiB';
my $NEUTRAL = 'the worker stopped';

sub http_error {
  my ( $status, $error ) = @_;
  return Langertha::Error->new( message => 'E request failed', response => HTTP::Response->new(
    $status, HTTP::Status::status_message($status) // 'Error',
    [ 'Content-Type' => 'application/json' ], encode_json( { error => $error } ) ) );
}

sub body_error {
  my ( $status, $error ) = @_;
  return Langertha::Error->new( message => 'E response', what => 'response',
    response => HTTP::Response->new( $status, 'OK', [ 'Content-Type' => 'application/json' ], '{}' ),
    provider_data => { error => $error } );
}

sub stream_error {
  my ( undef, $error ) = @_;
  return Langertha::Error->new( message => 'E stream', what => 'stream', provider_data => { error => $error } );
}

subtest 'fires on 500, 502, 503, 504' => sub {
  for my $status ( 500, 502, 503, 504 ) {
    my %error = ( type => 'InternalServerError' );
    is( http_error( $status, { %error, message => $NEUTRAL } )->is_retryable, 1, "a $status is retryable" );
    is( http_error( $status, { %error, message => $GPU } )->is_retryable, 0, "... but not with the GPU message" );
  }
};

# Inside a 200 body or an open stream, without a three-digit provider code:
# the request was accepted, the server failed -- the rule fires, also where a
# retryable code or type would say otherwise.
for my $case (
  [ '200 body, code server_error',      \&body_error,   200,   { code => 'server_error' } ],
  [ '200 body, type api_error',         \&body_error,   200,   { type => 'api_error' } ],
  [ 'stream, code server_error',        \&stream_error, undef, { code => 'server_error' } ],
  [ 'stream, type api_error',           \&stream_error, undef, { type => 'api_error' } ],
  [ 'stream, type overloaded_error',    \&stream_error, undef, { type => 'overloaded_error' } ],
) {
  my ( $name, $make, $status, $error ) = @$case;
  subtest "fires on $name" => sub {
    my $neutral = $make->( $status, { %$error, message => $NEUTRAL } );
    my $gpu     = $make->( $status, { %$error, message => $GPU } );
    is( $gpu->classification_status, $status, 'classification_status is '.( $status // 'undef' ) );
    is( $neutral->is_retryable, 1, 'retryable with a neutral message' );
    is( $gpu->is_retryable, 0, 'not with the GPU message' );
  };
}

# Off those statuses the GPU message changes nothing: the verdict is the
# one the same error gives with a neutral message. type api_error (a
# retryable type) makes a wrongly firing rule visible on 400 and 422.
for my $case (
  [ '400',                                \&http_error,   400,   { type => 'api_error' },        1 ],
  [ '404',                                \&http_error,   404,   { type => 'api_error' },        0 ],
  [ '422',                                \&http_error,   422,   { type => 'api_error' },        1 ],
  [ '429',                                \&http_error,   429,   {},                             1 ],
  [ '200 body with code 429',             \&body_error,   200,   { code => 429 },                1 ],
  [ 'stream with code 429',               \&stream_error, undef, { code => 429 },                1 ],
) {
  my ( $name, $make, $status, $error, $want ) = @$case;
  subtest "does not fire on $name" => sub {
    is( $make->( $status, { %$error, message => $NEUTRAL } )->is_retryable, $want, 'verdict with a neutral message' );
    is( $make->( $status, { %$error, message => $GPU } )->is_retryable, $want, 'the same with the GPU message' );
  };
}

# A 200 or a stream has no server status of its own; the provider's
# three-digit code in its error object stands in for it (ADR 0042).
subtest 'a provider 3-digit code stands in for a 200 / stream status' => sub {
  my $in_200 = body_error( 200, { code => 503, message => $GPU } );
  is( $in_200->classification_status, 503, 'a 200 body with code 503 is classified as 503' );
  is( $in_200->is_retryable, 0, '... and the GPU rule fires' );
  is( body_error( 200, { code => 503, message => $NEUTRAL } )->is_retryable, 1, '... where a neutral one is retryable' );

  my $in_stream = stream_error( undef, { code => 502, message => $GPU } );
  is( $in_stream->classification_status, 502, 'a stream error with code 502 is classified as 502' );
  is( $in_stream->is_retryable, 0, '... and the GPU rule fires' );

};

subtest '429 with "out of memory" stays a retryable rate limit; 400 with CUDA follows the status' => sub {
  my $limit = http_error( 429, { message => 'Rate limit: out of memory budget for this minute' } );
  is( $limit->kind, 'rate_limit', '429 + out of memory: kind rate_limit' );
  is( $limit->is_retryable, 1, '... retryable' );
  my $bad = http_error( 400, { message => 'CUDA kernels are not available for this model', type => 'invalid_request_error' } );
  is( $bad->kind, 'unknown', '400 + CUDA: kind from the status rules (none match)' );
  is( $bad->is_retryable, 0, '... not retryable, as any unknown 400' );
};

subtest 'the gate is data in default_rules' => sub {
  my ($rule) = grep { ref $_->{match}{message} && grep { /cuda/ } @{ $_->{match}{message} } }
    @{ Langertha::Error->default_rules->{retryable} };
  ok( $rule, 'the GPU rule is there' );
  is_deeply( $rule->{match}{status}, [ 200, 500, 502, 503, 504 ], 'gated on status 200 (in a body or a stream), 500, 502, 503, 504' );
};

done_testing;
