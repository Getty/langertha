#!/usr/bin/env perl
# ABSTRACT: Paged listings stop at the page cap and when the server's cursor does not advance

use strict;
use warnings;
use FindBin (); use lib "$FindBin::Bin/lib"; use Test::ConfigIsolation;  # k464: not your engine configuration

use Test2::Bundle::More;
use JSON::MaybeXS;
use HTTP::Response;
use LWP::UserAgent;
use URI;

use Langertha::Engine::OpenAI;
use Langertha::Engine::Anthropic;
use Langertha::Engine::Gemini;
use Langertha::Request::SyncHTTP;

# k496: list_models on the Anthropic wire (has_more / last_id) and on Gemini
# (nextPageToken), and the cachedContents listing, followed the server's "there
# is more" for as long as the server said so. A buggy or hostile server, or a
# proxy that replays one page, kept the call looping forever. Only the OpenAI
# wire stopped, after 100 pages. Every paged listing now reads at most 100 pages
# and returns what it read, and stops as soon as the cursor is missing or names
# the page it just asked for.
#
# Offline: a scripted LWP::UserAgent answers every request with "more" and
# counts the requests. It gives up by itself after RUNAWAY requests, so a loop
# without the cap fails here instead of hanging the suite.

use constant RUNAWAY  => 1000;
use constant PAGE_CAP => 100;

my $json = JSON::MaybeXS->new->canonical(1)->utf8(1);

{
  package Test::EndlessUA;
  our @ISA = ('LWP::UserAgent');

  # $page->($n, $req) returns the decoded body of the n-th answer (1-based)
  # to request $req; $last->($n, $req) the final one, once RUNAWAY requests
  # have been answered.
  sub new {
    my ( $class, %args ) = @_;
    my $self = LWP::UserAgent::new($class);
    $self->{page} = $args{page};
    $self->{last} = $args{last};
    $self->{seen} = [];
    return $self;
  }

  sub seen { return $_[0]->{seen} }

  sub request {
    my ( $self, $req ) = @_;
    push @{ $self->{seen} }, $req;
    my $n = scalar @{ $self->{seen} };
    my $body = $n >= main::RUNAWAY() ? $self->{last}->($n, $req) : $self->{page}->($n, $req);
    my $res = HTTP::Response->new( 200, 'OK' );
    $res->header( 'Content-Type' => 'application/json' );
    $res->content( $json->encode($body) );
    $res->request($req);
    return $res;
  }
}

# The value of $param in the query of the n-th request (0-based).
sub cursor_of {
  my ( $ua, $n, $param ) = @_;
  return { URI->new( $ua->seen->[$n]->uri )->query_form }->{$param};
}

# --- the wires ------------------------------------------------------------

# Each entry: how to build the engine around a UA, how a page looks with a
# given cursor, the query parameter the cursor goes back in, and how to list.
my %wire = (
  openai => {
    engine => sub {
      Langertha::Engine::OpenAI->new( api_key => 'k', user_agent => $_[0] );
    },
    page => sub {
      my ( $n, $cursor ) = @_;
      return { object => 'list', data => [ { id => "m$n" } ],
        has_more => JSON::MaybeXS::true, last_id => $cursor };
    },
    last  => sub { { object => 'list', data => [], has_more => JSON::MaybeXS::false } },
    param => 'after',
    list  => sub { $_[0]->list_models( force_refresh => 1 ) },
    ids   => sub { @{ $_[0] } },
  },
  anthropic => {
    engine => sub {
      Langertha::Engine::Anthropic->new( api_key => 'k', user_agent => $_[0] );
    },
    page => sub {
      my ( $n, $cursor ) = @_;
      return { data => [ { id => "m$n", type => 'model' } ],
        has_more => JSON::MaybeXS::true, last_id => $cursor };
    },
    last  => sub { { data => [], has_more => JSON::MaybeXS::false } },
    param => 'after_id',
    list  => sub { $_[0]->list_models( force_refresh => 1 ) },
    ids   => sub { @{ $_[0] } },
  },
  gemini => {
    engine => sub {
      Langertha::Engine::Gemini->new( api_key => 'k', user_agent => $_[0] );
    },
    page => sub {
      my ( $n, $cursor ) = @_;
      return { models => [ { name => "models/m$n" } ], nextPageToken => $cursor };
    },
    last  => sub { { models => [] } },
    param => 'pageToken',
    list  => sub { $_[0]->list_models( force_refresh => 1 ) },
    ids   => sub { @{ $_[0] } },
  },
  cached_contents => {
    engine => \&gemini_with_transport,
    page   => \&cached_page,
    last   => sub { { cachedContents => [] } },
    param  => 'pageToken',
    list   => sub { $_[0]->list_cached_contents },
    ids    => sub { map { $_->name } @{ $_[0] } },
  },
  cached_contents_f => {
    engine => \&gemini_with_transport,
    page   => \&cached_page,
    last   => sub { { cachedContents => [] } },
    param  => 'pageToken',
    list   => sub { [ $_[0]->list_cached_contents_f->get ] },
    ids    => sub { map { $_->name } @{ $_[0] } },
  },
);

# The _f listing sends through the async transport; the sync shim over the
# same scripted UA keeps the answers and the count in one place (t/49).
sub gemini_with_transport {
  my ( $ua ) = @_;
  return Langertha::Engine::Gemini->new(
    api_key     => 'k',
    model       => 'gemini-2.5-pro',
    user_agent  => $ua,
    _async_http => Langertha::Request::SyncHTTP->new( user_agent => $ua ),
  );
}

sub cached_page {
  my ( $n, $cursor ) = @_;
  return { cachedContents => [ { name => "cachedContents/c$n", model => 'models/gemini-2.5-pro' } ],
    nextPageToken => $cursor };
}

sub listing {
  my ( $name, $cursor_for ) = @_;
  my $wire = $wire{$name};
  my $ua = Test::EndlessUA->new(
    page => sub { $wire->{page}->( $_[0], $cursor_for->( $_[0] ) ) },
    last => $wire->{last},
  );
  my $engine = $wire->{engine}->($ua);
  my $list = $wire->{list}->($engine);
  return ( $list, $ua, $wire->{param} );
}

# --- a server that always has a next page ---------------------------------

for my $name (qw( openai anthropic gemini cached_contents cached_contents_f )) {
  subtest "$name: a fresh cursor on every page stops at the cap" => sub {
    my ( $list, $ua, $param ) = listing( $name, sub { "cur$_[0]" } );

    is( scalar @{ $ua->seen }, PAGE_CAP,
      'the listing reads exactly the page cap, then stops' );
    is( scalar @$list, PAGE_CAP, 'and returns every entry it read' );
    ok( !defined cursor_of( $ua, 0, $param ), 'the first request carries no cursor' );
    is( cursor_of( $ua, PAGE_CAP - 1, $param ), 'cur' . ( PAGE_CAP - 1 ),
      'the last request replays the cursor of the page before it' );
  };
}

# --- a server (or proxy) that replays the same cursor ---------------------

for my $name (qw( openai anthropic gemini cached_contents cached_contents_f )) {
  subtest "$name: the same cursor again stops the listing" => sub {
    my ( $list, $ua, $param ) = listing( $name, sub { 'stuck' } );

    is( scalar @{ $ua->seen }, 2,
      'one more request with the cursor, then stop when it comes back unchanged' );
    is( scalar @$list, 2, 'both pages read are returned' );
    is( cursor_of( $ua, 1, $param ), 'stuck', 'the second request sent the cursor' );
  };
}

# --- "more", but no cursor to ask for it with -----------------------------

for my $name (qw( openai anthropic gemini cached_contents cached_contents_f )) {
  subtest "$name: an empty cursor ends the listing" => sub {
    my ( $list, $ua ) = listing( $name, sub { '' } );

    is( scalar @{ $ua->seen }, 1, 'an empty cursor is not a next page' );
    is( scalar @$list, 1, 'the one page read is returned' );
  };
}

# --- "0" is a cursor like any other ---------------------------------------

# k496 review: the loops go on while _cursor_advances, which counts "0" as a
# cursor, but the request builders sent it only when it was Perl-true. A
# server whose cursor is "0" got the second request without it and answered
# with page 1 again. Here the page depends on the cursor the request carried:
# none -> page 1 (next "0"), "0" -> page 2 (no next page).

for my $name (qw( openai anthropic gemini cached_contents cached_contents_f )) {
  subtest "$name: a cursor \"0\" is sent and reaches the next page" => sub {
    my $wire = $wire{$name};
    my $ua = Test::EndlessUA->new(
      page => sub {
        my ( $n, $req ) = @_;
        my $sent = { URI->new( $req->uri )->query_form }->{ $wire->{param} };
        return defined $sent && $sent eq '0'
          ? $wire->{page}->( 2, '' )
          : $wire->{page}->( 1, '0' );
      },
      last => $wire->{last},
    );
    my $list = $wire->{list}->( $wire->{engine}->($ua) );

    is( scalar @{ $ua->seen }, 2, 'two requests: page 1, then the page behind "0"' );
    is( cursor_of( $ua, 1, $wire->{param} ), '0', 'the second request carries the cursor "0"' );
    my @ids = $wire->{ids}->($list);
    is( scalar @ids, 2, 'two entries read' );
    isnt( $ids[0], $ids[1], 'page 1 is not read twice' );
  };
}

done_testing;
