#!/usr/bin/env perl
# ABSTRACT: every method of a Langertha::Error works when called on $@ itself, and leaves $@ the same object (karr k460)
use strict;
use warnings;
use FindBin (); use lib "$FindBin::Bin/lib"; use Test::ConfigIsolation;  # k464: not your engine configuration
use Test2::Bundle::More;
use HTTP::Request;
use HTTP::Response;
use JSON::MaybeXS;
use Scalar::Util qw( refaddr blessed );

use Langertha::Error;
use Langertha::Moment;
use Langertha::RateLimit;
use Langertha::Engine::Virtual;
use Langertha::Virtual::Rules qw( error );

# Why: callers write `say $@->kind;` (the module's own SYNOPSIS) and
# `if ( $@->kind eq 'rate_limit' && $@->is_retryable )`. The invocant is then
# an alias of $@ ($_[0] in Moose's inlined readers), and an eval anywhere under
# a lazy builder (the body decode, the rule compilation, HTTP::Date behind
# retry_after) reset $@: the reader died with 'Can't use string ("") as a HASH
# ref', or the second call of the expression ran on an empty $@. A method of
# the error must neither die nor change $@ for its caller (karr k460).

my $RETRY_DATE = 'Wed, 21 Oct 2099 07:28:00 GMT';

sub fixture_error {
  my $response = HTTP::Response->new( 429, 'Too Many Requests',
    [ 'Content-Type' => 'application/json', 'x-request-id' => 'req-460', 'x-should-retry' => 'true' ],
    JSON::MaybeXS->new( canonical => 1 )->encode( { error => { message => 'Rate limit reached',
      type => 'requests', param => 'model', code => 'rate_limit_exceeded' } } ) );
  $response->request( HTTP::Request->new( POST => 'https://example.invalid/v1/chat/completions',
    [ Authorization => 'Bearer secret' ], '{"model":"m-460"}' ) );
  return Langertha::Error->new(
    message      => 'Test::Engine request failed: 429 Too Many Requests - Rate limit reached',
    what         => 'request',
    engine_class => 'Test::Engine',
    engine_model => 'm-engine',
    response     => $response,
    # An HTTP-date Retry-After: RateLimit parses it with HTTP::Date, which
    # runs evals of its own.
    rate_limit   => Langertha::RateLimit->new( raw => { 'retry-after' => $RETRY_DATE },
      received => Langertha::Moment->from_epoch(1_765_000_000) ),
  );
}

my $virtual = Langertha::Engine::Virtual->new(
  rules            => [ 'Limit' => error( 429, 'Rate limit reached' ) ],
  langfuse_enabled => 0,
);

# Each source dies with a fresh error, so every lazy builder runs on $@.
my %SOURCES = (
  'eval { die $error }'          => sub { die fixture_error() },
  'Virtual simple_chat'          => sub { $virtual->simple_chat('Limit') },
  'Virtual simple_chat_f ->get'  => sub { $virtual->simple_chat_f('Limit')->get },
);

# Every public method of Langertha::Error and the arguments it is called
# with. A method added later and missing here fails the coverage check below.
my %CALLS = (
  ( map { $_ => [] } qw(
      message location what engine_class category engine_model model response has_response
      status body provider_data has_provider_data code type param provider_message metadata
      request_id should_retry rate_limit retry_after kind is_retryable
      has_body has_is_retryable has_kind has_model has_request_id has_should_retry has_status
      classification_rules classification_status clear_rule_cache default_rules as_string TO_JSON
      clear_body clear_is_retryable clear_kind clear_model clear_request_id clear_should_retry clear_status
    ) ),
  compile_rules       => [ Langertha::Error->default_rules ],
  read_provider_error => [ { error => { message => 'm', code => 'c', type => 't' } } ],
  isa                 => ['Langertha::Error'],
  can                 => ['kind'],
);
# Not called through the table: tested on their own below, or not a call on
# an error at all.
my %SEPARATE = map { $_ => 1 } qw( new meta DESTROY throw throw_at PROPAGATE ), '(""', '(bool';

subtest 'the table covers every public method' => sub {
  my @public = sort grep { !/\A_/ && !$CALLS{$_} && !$SEPARATE{$_} }
    map { $_->name } grep { $_->original_package_name eq 'Langertha::Error' }
    Langertha::Error->meta->get_all_methods;
  is_deeply( \@public, [], 'no public method of Langertha::Error is left out' );
};

# LWP stamps every response it hands out with a Client-Date of the current
# second, so two raises of the same failure can differ in that one header
# when they straddle a second boundary. Drop it from the HTTP::Response a
# result holds (also inside an array), so the comparison asks whether it is
# the same response and not what time it was made.
sub without_client_date {
  my ($value) = @_;
  if ( ref $value eq 'ARRAY' ) { without_client_date($_) for @$value }
  elsif ( blessed($value) && $value->isa('HTTP::Response') ) { $value->remove_header('Client-Date') }
  return $value;
}

# Raises with $raise, then runs $call while $@ holds the error (no eval of
# its own around the call, which would clear $@ first). Returns what $call
# gave, what it died with, and the refaddr of $@ before and after.
sub on_dollar_at {
  my ( $raise, $call ) = @_;
  my %out;
  my $ok = eval {
    eval { $raise->(); 1 } and die "the source did not fail\n";
    $out{before} = refaddr $@;
    $out{got}    = without_client_date( [ $call->() ] );
    $out{after}  = refaddr $@;
    $out{ref}    = ref $@;
    1;
  };
  $out{died} = $@ unless $ok;
  return \%out;
}

sub expected_of {
  my ( $raise, $method, @args ) = @_;
  my $error = eval { $raise->(); 1 } ? undef : $@;
  return without_client_date( [ $error->$method(@args) ] );
}

for my $source ( sort keys %SOURCES ) {
  my $raise = $SOURCES{$source};
  subtest $source => sub {
    for my $method ( sort keys %CALLS ) {
      my @args = @{ $CALLS{$method} };
      my $want = expected_of( $raise, $method, @args );

      # Cold: the rules compile again under this call.
      Langertha::Error->clear_rule_cache;
      my $once = on_dollar_at( $raise, sub { $@->$method(@args) } );
      ok( !defined $once->{died}, "\$\@->$method does not die" ) or diag $once->{died};
      ok( defined $once->{after} && $once->{after} == $once->{before}, "\$\@ is the same object after \$\@->$method" );
      is_deeply( $once->{got}, $want, "\$\@->$method gives what it gives on a lexical" )
        unless $method =~ /\Aclear_/;

      Langertha::Error->clear_rule_cache;
      my $twice = on_dollar_at( $raise, sub { ( [ $@->$method(@args) ], [ $@->$method(@args) ] ) } );
      ok( !defined $twice->{died}, "two \$\@->$method in one expression do not die" ) or diag $twice->{died};
      ok( defined $twice->{after} && $twice->{after} == $twice->{before}, "\$\@ is the same object after two \$\@->$method" );
      is_deeply( $twice->{got}, [ $want, $want ], "both give the same" )
        unless $method =~ /\Aclear_/;
    }

    Langertha::Error->clear_rule_cache;
    my $expr = on_dollar_at( $raise, sub { $@->kind eq 'rate_limit' && $@->is_retryable } );
    ok( !defined $expr->{died}, q{$@->kind eq 'rate_limit' && $@->is_retryable does not die} ) or diag $expr->{died};
    is_deeply( $expr->{got}, [1], '... and is true for a retryable 429' );
    ok( defined $expr->{after} && $expr->{after} == $expr->{before}, '... and $@ is the same object' );

    my $text = eval { $raise->(); 1 } ? undef : "$@";
    Langertha::Error->clear_rule_cache;
    my $plain = on_dollar_at( $raise, sub {
      ( "$@", ref $@, ( $@ ? 1 : 0 ), ( !!$@ ? 1 : 0 ), ( $@ eq $text ? 1 : 0 ), ( $@ =~ /429/ ? 1 : 0 ),
        length $@, JSON::MaybeXS->new( convert_blessed => 1, allow_nonref => 1 )->encode($@) );
    } );
    ok( !defined $plain->{died}, 'stringification, ref, boolean, eq, =~, length and TO_JSON on $@ do not die' )
      or diag $plain->{died};
    is_deeply( $plain->{got},
      [ $text, 'Langertha::Error', 1, 1, 1, 1, length $text, JSON::MaybeXS->new( allow_nonref => 1 )->encode($text) ],
      '... and give the text, the class and true' );
    ok( defined $plain->{after} && $plain->{after} == $plain->{before}, '... and $@ is the same object' );
    is( $plain->{ref}, 'Langertha::Error', 'ref $@ is still Langertha::Error afterwards' );
  };
}

subtest 'throw, throw_at, PROPAGATE and a bare die on $@' => sub {
  my $raise = $SOURCES{'eval { die $error }'};

  my $thrown = on_dollar_at( $raise, sub { $@->kind; $@->throw } );
  ok( ref $thrown->{died} && refaddr( $thrown->{died} ) == $thrown->{before}, '$@->throw dies with the same object' );

  my $at = on_dollar_at( $raise, sub { $@->is_retryable; $@->throw_at( 'F', 7 ) } );
  ok( ref $at->{died} && refaddr( $at->{died} ) == $at->{before}, '$@->throw_at dies with the same object' );
  like( "$at->{died}", qr/ at F line 7\.\n\z/, '... located where it was asked to' );

  my $copy = on_dollar_at( $raise, sub { $@->kind; $@->PROPAGATE( 'P', 3 ) } );
  ok( !defined $copy->{died}, '$@->PROPAGATE does not die' ) or diag $copy->{died};
  ok( defined $copy->{after} && $copy->{after} == $copy->{before}, '... and $@ is the same object' );
  like( "$copy->{got}[0]", qr/\t\.\.\.propagated at P line 3\.\n\z/, '... and the copy is propagated' );

  my $bare = on_dollar_at( $raise, sub { $@->kind; die } );
  is( ref $bare->{died}, 'Langertha::Error', 'a bare die after $@->kind re-throws the error' );
  like( "$bare->{died}", qr/\t\.\.\.propagated at /, '... with the propagated line' );
};

subtest 'the class methods leave $@ alone' => sub {
  for my $call (
    [ classification_rules => () ],
    [ compile_rules        => Langertha::Error->default_rules ],
    [ default_rules        => () ],
    [ clear_rule_cache     => () ],
    [ read_provider_error  => '{"error":"x"}' ],
  ) {
    my ( $method, @args ) = @$call;
    Langertha::Error->clear_rule_cache;
    my $out = on_dollar_at( $SOURCES{'eval { die $error }'}, sub { Langertha::Error->$method(@args) } );
    ok( !defined $out->{died} && defined $out->{after} && $out->{after} == $out->{before},
      "Langertha::Error->$method keeps \$\@" );
  }
};

# A subclass is the way to classify by other rules (ADR 0042), so the hooks it
# overrides -- classification_rules, default_rules, read_provider_error -- are
# code Langertha::Error does not control. Whatever they do with $@, a reader
# called on $@ must survive it.
{
  package Test::Error::Hooked;
  use Moose;
  extends 'Langertha::Error';
  sub classification_rules { my ($self) = @_; eval { die "classification_rules\n" }; return $self->compile_rules( $self->default_rules ) }
  sub default_rules { my ($self) = @_; eval { die "default_rules\n" }; return $self->SUPER::default_rules }
  sub read_provider_error { my ( $self, $data ) = @_; eval { die "read_provider_error\n" }; return $self->SUPER::read_provider_error($data) }
  __PACKAGE__->meta->make_immutable;
}

# A subclass whose hook fails: the caller gets the hook's own exception.
{
  package Test::Error::Failing;
  use Moose;
  extends 'Langertha::Error';
  our $FAIL = '';
  sub classification_rules { my ($self) = @_; die "rules broken\n" if $FAIL eq 'rules'; return $self->SUPER::classification_rules }
  sub read_provider_error { my ( $self, $data ) = @_; die { reader => 'broken' } if $FAIL eq 'reader'; return $self->SUPER::read_provider_error($data) }
  __PACKAGE__->meta->make_immutable;
}

sub raise_as {
  my ( $class ) = @_;
  return sub { die $class->new( map { $_ => fixture_error()->$_ } qw( message what engine_class engine_model response rate_limit ) ) };
}

subtest 'a subclass whose hooks run evals' => sub {
  my $raise = raise_as('Test::Error::Hooked');
  for my $method (qw( kind is_retryable code type param provider_message metadata request_id classification_status )) {
    my $want = expected_of( $raise, $method );
    Test::Error::Hooked->clear_rule_cache;
    my $once = on_dollar_at( $raise, sub { $@->$method } );
    ok( !defined $once->{died}, "\$\@->$method does not die" ) or diag $once->{died};
    ok( defined $once->{after} && $once->{after} == $once->{before}, "\$\@ is the same object after \$\@->$method" );
    is_deeply( $once->{got}, $want, "\$\@->$method gives what it gives on a lexical" );

    Test::Error::Hooked->clear_rule_cache;
    my $twice = on_dollar_at( $raise, sub { ( $@->$method, $@->$method ) } );
    ok( !defined $twice->{died}, "two \$\@->$method in one expression do not die" ) or diag $twice->{died};
    ok( defined $twice->{after} && $twice->{after} == $twice->{before}, "\$\@ is the same object after two \$\@->$method" );
    is_deeply( $twice->{got}, [ @$want, @$want ], 'both give the same' );
  }
  Test::Error::Hooked->clear_rule_cache;
  my $expr = on_dollar_at( $raise, sub { $@->kind eq 'rate_limit' && $@->is_retryable } );
  ok( !defined $expr->{died} && $expr->{got}[0], q{$@->kind eq 'rate_limit' && $@->is_retryable on the subclass} )
    or diag $expr->{died};
};

subtest 'an exception thrown by a hook reaches the caller intact' => sub {
  my $raise = raise_as('Test::Error::Failing');
  {
    local $Test::Error::Failing::FAIL = 'rules';
    Test::Error::Failing->clear_rule_cache;
    my $out = on_dollar_at( $raise, sub { $@->kind } );
    is( $out->{died}, "rules broken\n", 'classification_rules dying: $@->kind dies with its text' );
  }
  {
    local $Test::Error::Failing::FAIL = 'reader';
    Test::Error::Failing->clear_rule_cache;
    my $out = on_dollar_at( $raise, sub { $@->code } );
    is_deeply( $out->{died}, { reader => 'broken' }, 'read_provider_error dying with a reference: $@->code dies with it' );
    $out = on_dollar_at( $raise, sub { $@->is_retryable } );
    is_deeply( $out->{died}, { reader => 'broken' }, '... and so does $@->is_retryable' );
  }
  Test::Error::Failing->clear_rule_cache;
};

# The RateLimit an error carries is reached through $@ as well
# ($@->rate_limit->to_hash); an HTTP-date Retry-After is parsed with
# HTTP::Date, which runs evals.
subtest '$@->rate_limit->... keeps $@' => sub {
  my $raise = $SOURCES{'eval { die $error }'};
  my @methods = ( qw( to_hash TO_JSON ), sort grep { !/\A_/ && !/\A(?:new|meta|DESTROY|BUILD\w*)\z/ && !/\A(?:has|clear)_/ }
    map { $_->name } grep { $_->original_package_name eq 'Langertha::RateLimit' } Langertha::RateLimit->meta->get_all_methods );
  my %seen;
  for my $method ( grep { !$seen{$_}++ } @methods ) {
    my $want = expected_of( $raise, 'rate_limit' )->[0]->$method;
    my $once = on_dollar_at( $raise, sub { $@->rate_limit->$method } );
    ok( !defined $once->{died}, "\$\@->rate_limit->$method does not die" ) or diag $once->{died};
    ok( defined $once->{after} && $once->{after} == $once->{before}, "\$\@ is the same object after \$\@->rate_limit->$method" );
    is_deeply( $once->{got}, [$want], "... and gives what it gives on a lexical" );
    my $twice = on_dollar_at( $raise, sub { ( $@->rate_limit->$method, $@->rate_limit->$method ) } );
    ok( defined $twice->{after} && $twice->{after} == $twice->{before}, "\$\@ is the same object after two \$\@->rate_limit->$method" );
  }
};

# Building an error must not touch the caller's $@ either: an error built
# in a handler that still reads $@ afterwards (wrapping the exception it
# caught). The constructor reads the model from the request's JSON body.
subtest 'building an error keeps the $@ the caller is handling' => sub {
  eval { die "the caught failure\n" };
  my $error = fixture_error();
  is( $@, "the caught failure\n", 'Langertha::Error->new( response => ... ) leaves $@ as it was' );
  is( $error->model, 'm-460', '... and read the model from the request body' );
};

done_testing;
