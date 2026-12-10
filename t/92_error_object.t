#!/usr/bin/env perl
# ABSTRACT: Langertha::Error is the exception of a failed provider call and stringifies exactly like the croak/die text it replaced (karr k389)
use strict;
use warnings;
use FindBin (); use lib "$FindBin::Bin/lib"; use Test::ConfigIsolation;  # k464: not your engine configuration
use Test2::Bundle::More;
use Future;
use Future::AsyncAwait;
use JSON::MaybeXS;
use Scalar::Util qw( refaddr );

use Langertha::Error;

# Why: ~236 test assertions in core and langertha-holmgang's regexes read the
# failure text, and raider/knarr strip its " at FILE line N." by regex. The
# object only adds structure; "$err" must be byte for byte what croak or die
# produced at the same place (karr k389, maintainer decision 2026-12-09).

{
  package Test::Site;
  use Carp qw( croak );
  sub croaks { croak 'boom' }
  sub throws { Langertha::Error->throw( message => 'boom' ) }
  sub inner_croaks { $_[0]->croaks }
  sub inner_throws { $_[0]->throws }
  sub dies { die 'boom' } sub throws_at { Langertha::Error->new( message => 'boom' )->throw_at( __FILE__, __LINE__ ) }
}

sub caught { my ($code) = @_; local $@; eval { $code->(); 1 } ? undef : $@ }

subtest 'throw locates like croak' => sub {
  my @got = map { caught($_) } sub { Test::Site->croaks }, sub { Test::Site->throws };
  is( ref $got[1], 'Langertha::Error', 'throw dies with the object' );
  is( "$got[1]", $got[0], 'same text as croak from the same place' );
  like( $got[0], qr/\Aboom at \S+ line \d+\.\n\z/, 'and that text names the caller' );

  @got = map { caught($_) } sub { Test::Site->inner_croaks }, sub { Test::Site->inner_throws };
  is( "$got[1]", $got[0], 'frames of the throwing package are skipped as croak skips them' );

  open my $fh, '<', \"one\ntwo\n" or die;
  my $line = <$fh>;
  @got = map { caught($_) } sub { Test::Site->croaks }, sub { Test::Site->throws };
  is( "$got[1]", $got[0], 'after a filehandle read too (whatever Carp makes of it)' );
  close $fh;
};

subtest 'throw_at locates like die' => sub {
  my @got = map { caught($_) } sub { Test::Site->dies }, sub { Test::Site->throws_at };
  is( "$got[1]", $got[0], 'same text as die on the same line' );

  open my $fh, '<', \"one\n" or die;
  my $line = <$fh>;
  @got = map { caught($_) } sub { Test::Site->dies }, sub { Test::Site->throws_at };
  is( "$got[1]", $got[0], 'filehandle part included like die' );
  close $fh;
};

subtest 'a bare die re-throw propagates like a string' => sub {
  my ( $string, $object ) = map { caught($_) } sub { eval { die "boom\n" }; die }, sub { eval { Langertha::Error->new( message => 'boom' )->throw_at( 'X', 1 ) }; die };
  ( my $want = $string ) =~ s/\Aboom\n//;
  is( ref $object, 'Langertha::Error', 'still the object' );
  is( "$object", "boom at X line 1.\n$want", 'with the "...propagated at" line a string gets' );
};

subtest 'string behaviour' => sub {
  my $err = caught( sub { Langertha::Error->new( message => 'E request failed: 429 x' )->throw_at( 'F', 7 ) } );
  my $text = "E request failed: 429 x at F line 7.\n";
  ok( $err eq $text, 'eq' );
  ok( $err =~ /request failed: 429/, '=~' );
  ok( !!$err, 'true in boolean context' );
  is( length $err, length $text, 'length' );
  is( $err->message, 'E request failed: 429 x', 'message has no location' );
  is( $err->as_string, $text, 'as_string' );

  my $again = caught( sub { die $err } );
  ok( refaddr($again) == refaddr($err) && "$again" eq $text, 'die $err re-throws the same object, text unchanged' );
  is( caught( sub { die "$err" } ), $text, 'die "$err" re-throws the same text (it ends in a newline)' );

  my $failed = caught( sub { Future->fail($err)->get } );
  ok( refaddr($failed) == refaddr($err), 'Future->fail($err)->get dies with the same object' );

  my $f = (async sub { die $err })->();
  ok( refaddr( ( $f->failure )[0] ) == refaddr($err), 'die in an async sub fails the Future with the object' );
  my $awaited = caught( sub { (async sub { await $f })->()->get } );
  ok( refaddr($awaited) == refaddr($err), 'await re-throws it unchanged' );
};

subtest 'rules are plain data' => sub {
  my $rules = Langertha::Error->default_rules;
  my $json = JSON::MaybeXS->new( canonical => 1 );
  my $copy = $json->decode( $json->encode($rules) );
  is_deeply( $copy, $rules, 'default_rules survive a JSON round trip (no code, no regex objects)' );
  my $compiled = Langertha::Error->compile_rules($copy);
  is( ref $compiled->{kind}[0]{match}{code}, 'ARRAY', 'compiled' );
  ok( ( grep { $_->{match}{message} } @{ $compiled->{kind} } ), 'with message patterns' );
  is( ref( ( grep { $_->{match}{message} } @{ $compiled->{kind} } )[0]{match}{message}[0] ), 'Regexp',
    'compiled to regexes on load' );
  my @kinds = map { $_->{kind} } @{ $rules->{kind} };
  my ($first_prose) = grep { $rules->{kind}[$_]{match}{message} } 0 .. $#kinds;
  my ($last_code)   = grep { $rules->{kind}[$_]{match}{code} || $rules->{kind}[$_]{match}{type} } reverse 0 .. $#kinds;
  ok( $last_code < $first_prose, 'machine-readable codes come before prose' );

  for my $bad (
    [ { kind => [ { match => { colour => 'x' }, kind => 'quota' } ] }, qr/unknown match key 'colour'/ ],
    [ { kind => [ { match => { code => 'x' }, kind => 'nope' } ] },    qr/unknown kind 'nope'/ ],
    [ { retryable => [ { match => { code => 'x' }, retryable => 2 } ] }, qr/retryable must be 0 or 1/ ],
    [ { kind => [ { match => { code => sub {} }, kind => 'quota' } ] }, qr/must be a string/ ],
  ) {
    ok( !eval { Langertha::Error->compile_rules( $bad->[0] ); 1 }, 'bad rules croak' );
    like( $@, $bad->[1], '... saying why' );
  }
};

subtest 'a bare die re-throw leaves the shared object alone' => sub {
  my $err = caught( sub { Langertha::Error->new( message => 'boom' )->throw_at( 'X', 1 ) } );
  my $f = Future->fail($err);
  my $rethrown = caught( sub { eval { $f->get }; die } );
  like( "$rethrown", qr/\t\.\.\.propagated at /, 'the re-throw carries the propagated line' );
  is( "$err", "boom at X line 1.\n", 'the original keeps its text' );
  is( '' . ( $f->failure )[0], "boom at X line 1.\n", 'so does the Future\'s stored failure' );
  ok( refaddr($rethrown) != refaddr($err), 'the re-throw is a copy' );
};

subtest 'JSON' => sub {
  my $err = caught( sub { Langertha::Error->new( message => 'E failed' )->throw_at( 'F', 2 ) } );
  is( JSON::MaybeXS->new( convert_blessed => 1, canonical => 1 )->encode( { error => $err } ),
    '{"error":"E failed at F line 2.\\n"}', 'convert_blessed writes the error text (TO_JSON)' );
  # Cpanel::JSON::XS would stringify the overload even without TO_JSON,
  # JSON::PP would not: TO_JSON makes every backend agree.
  is( $err->TO_JSON, "$err", 'TO_JSON is the string form' );
  # Without convert_blessed no backend calls TO_JSON: every JSON::MaybeXS
  # backend refuses a blessed reference by default (checked with
  # Cpanel::JSON::XS and JSON::PP), as encode_json does. Encode "$@" there.
  ok( !eval { JSON::MaybeXS->new->encode( { error => $err } ); 1 }, 'a default encoder refuses the object ...' );
  like( $@, qr/encountered object/, '... saying so' );
  ok( !eval { JSON::MaybeXS::encode_json( { error => $err } ); 1 }, 'so does encode_json' );
  is( JSON::MaybeXS->new->encode( { error => "$err" } ), '{"error":"E failed at F line 2.\\n"}', 'the string form encodes' );
};

subtest 'compile_rules refuses what a configuration file can get wrong' => sub {
  for my $bad (
    [ { kinds => [] }, qr/unknown top-level key 'kinds'/ ],
    [ { kind => [ { match => { code => 'x' }, kind => 'quota', retryable => 0 } ] }, qr/kind rule 1 carries both kind and retryable/ ],
    [ { retryable => [ { match => { code => 'x' }, retryable => 1 }, { match => { code => 'y' }, retryable => 0, kind => 'quota' } ] },
      qr/retryable rule 2 carries both/ ],
    [ { kind => [ { match => { code => 'x' }, kind => 'quota', note => 'hi' } ] }, qr/kind rule 1 has an unknown key 'note'/ ],
    [ { kind => [ { match => { code => 'x' }, kind => 'quota' }, { match => { message => 'unclosed (' }, kind => 'quota' } ] },
      qr/kind rule 2: bad message pattern 'unclosed \('/ ],
  ) {
    ok( !eval { Langertha::Error->compile_rules( $bad->[0] ); 1 }, 'croaks' );
    like( $@, $bad->[1], '... naming the problem' );
  }
};

{
  package Test::CountedError;
  use Moose;
  extends 'Langertha::Error';
  our $compiled = 0;
  sub classification_rules { $compiled++; return $_[0]->SUPER::classification_rules }
  __PACKAGE__->meta->make_immutable;
}

subtest 'rules compile once per class' => sub {
  for ( 1 .. 3 ) {
    my $err = Test::CountedError->new( message => 'x', code => 'insufficient_quota' );
    is( $err->kind, 'quota', 'classified' );
    is( $err->is_retryable, 0, 'and not retryable' );
  }
  is( $Test::CountedError::compiled, 1, 'classification_rules ran once for three errors' );
};

{
  package Test::OtherRules;
  use Moose;
  extends 'Langertha::Error';
  our $kind = 'quota';
  sub default_rules { return { kind => [ { match => { code => 'k389_code' }, kind => $kind } ], retryable => [] } }
  __PACKAGE__->meta->make_immutable;
}

subtest 'compiled rules are cached per class, not shared' => sub {
  for my $order ( [qw( Langertha::Error Test::OtherRules )], [qw( Test::OtherRules Langertha::Error )] ) {
    Langertha::Error->clear_rule_cache;
    my %kind = map { $_ => $_->new( message => 'x', code => 'k389_code' )->kind } @$order;
    is( $kind{'Langertha::Error'}, 'unknown', "@$order: the base class does not know the code" );
    is( $kind{'Test::OtherRules'}, 'quota', "@$order: the subclass classifies it by its own rules" );
  }
};

subtest 'clear_rule_cache recompiles' => sub {
  Langertha::Error->clear_rule_cache;
  local $Test::OtherRules::kind = 'quota';
  is( Test::OtherRules->new( message => 'x', code => 'k389_code' )->kind, 'quota', 'first rules' );
  $Test::OtherRules::kind = 'auth';
  is( Test::OtherRules->new( message => 'x', code => 'k389_code' )->kind, 'quota', 'cached until cleared' );
  Langertha::Error->clear_rule_cache;
  is( Test::OtherRules->new( message => 'x', code => 'k389_code' )->kind, 'auth', 'recompiled after clear_rule_cache' );
  Langertha::Error->clear_rule_cache;
};

subtest 'a transport error built by hand' => sub {
  my $err = Langertha::Error->new( message => 'E: request to http://x timed out after 5s', kind => 'transport' );
  is( $err->kind, 'transport', 'kind passed in' );
  ok( !$err->has_response, 'no response' );
  is( $err->status, undef, 'no status' );
  is( $err->is_retryable, 0, 'not retryable unless the builder says so' );
  is( Langertha::Error->new( message => 'x', kind => 'transport', is_retryable => 1 )->is_retryable, 1,
    'is_retryable passed in' );
  ok( !eval { Langertha::Error->new( message => 'x', kind => 'weird' ); 1 }, 'kind is one of the vocabulary' );
};

done_testing;
