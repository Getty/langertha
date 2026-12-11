#!/usr/bin/env perl
# ABSTRACT: Role::Tools warns, never dies, on a class that composes it without Role::Chat

use strict;
use warnings;
use FindBin (); use lib "$FindBin::Bin/lib"; use Test::ConfigIsolation;  # k464: not your engine configuration

use Test2::Bundle::More;

# karr k476. Two Role::Tools warnings -- a tool call dropped because its
# arguments were cut off by the token limit (tool_loop_calls, k324) and a tool
# name two MCP servers offer (_tool_loop_tools, k332) -- called
# $self->langertha_carp unguarded. That method comes from Role::Warnings, which
# only Role::Chat (and Role::ChatControls) compose, so a class composing
# Role::Tools alone (test engines in langertha-raider, hand-rolled mocks) died
# with "Can't locate object method langertha_carp" instead of warning and
# going on. Both sites now fall back to a plain carp, as the role's other
# warnings do; on a real chat engine the warning is unchanged.

use Langertha::Engine::OpenAI;

{
  package ToolsOnly;
  use Moose;
  with 'Langertha::Role::Tools';
  has chat_model => ( is => 'ro', default => 'mock-model' );
  sub _build_tool_wire_format { 'openai' }
  __PACKAGE__->meta->make_immutable;
}

my $openai = Langertha::Engine::OpenAI->new( api_key => 'k', model => 'gpt-x' );

my $cut_body = { id => 'c1', choices => [ { index => 0, finish_reason => 'length',
  message => { role => 'assistant', content => undef, tool_calls => [
    { id => 'call_ok',  type => 'function', function => { name => 'echo', arguments => '{"m":"a"}' } },
    { id => 'call_cut', type => 'function', function => { name => 'echo', arguments => '{"m":"b' } },
  ] } } ] };

my $dropped_text = qr/: dropped 1 tool call\(s\) with truncated arguments \(finish_reason length\): echo; raise response_size at \Q${\ __FILE__ }\E line (\d+)\.\n\z/;
my $duplicate_text = qr/: tool 'search' is offered by MCP server 1 \(MCP::One\) and MCP server 2 \(MCP::Two\); using the first at /;

sub warnings_of {
  my ($code) = @_;
  my @warnings;
  local $SIG{__WARN__} = sub { push @warnings, @_ };
  my @out = eval { $code->() };
  return ( $@, \@warnings, @out );
}

my $duplicate = [ [ bless( {}, 'MCP::One' ), [ { name => 'search' }, { name => 'echo' } ] ],
                  [ bless( {}, 'MCP::Two' ), [ { name => 'search' } ] ] ];

subtest 'Role::Tools alone: a truncated call is dropped with a warning' => sub {
  my $engine = ToolsOnly->new;
  ok( !$engine->can('langertha_carp'), 'the class has no langertha_carp' );
  my $reply = $openai->tool_loop_response($cut_body);
  my ( $err, $warnings, $calls ) = warnings_of( sub { $engine->tool_loop_calls($reply) } ); my $line = __LINE__;
  is( $err, '', 'does not die' );
  is_deeply( [ map { $_->id } @{ $calls || [] } ], ['call_ok'], 'the complete call runs' );
  is( scalar @$warnings, 1, 'one warning' );
  like( $warnings->[0], qr/\AToolsOnly$dropped_text/, 'naming the drop, at the caller' );
  is( ( $warnings->[0] =~ $dropped_text )[0], $line, 'on the calling line' );
};

subtest 'Role::Tools alone: a tool name two servers offer warns' => sub {
  my $engine = ToolsOnly->new;
  my ( $err, $warnings, $tools, $map ) = warnings_of( sub { $engine->_tool_loop_tools(@$duplicate) } );
  is( $err, '', 'does not die' );
  is_deeply( [ map { $_->{name} } @{ $tools || [] } ], [qw( search echo )], 'search is declared once' );
  is( ref $map->{search}, 'MCP::One', 'and runs on the first server' );
  is( scalar @$warnings, 1, 'one warning' );
  like( $warnings->[0], qr/\AToolsOnly$duplicate_text/, 'naming both servers' );
};

subtest 'a chat engine: the warnings are unchanged' => sub {
  my $reply = $openai->tool_loop_response($cut_body);
  my @lines;
  my ( $err, $warnings ) = warnings_of( sub {
    for ( 1 .. 2 ) { $openai->tool_loop_calls($reply); push @lines, __LINE__ }
  } );
  is( $err, '', 'does not die' );
  is( scalar @$warnings, 2, 'every call warns: no once-key' );
  like( $warnings->[$_], qr/\ALangertha::Engine::OpenAI$dropped_text/, "warning $_: the text" ) for 0, 1;
  is( ( $warnings->[$_] =~ $dropped_text )[0], $lines[$_], "warning $_: the calling line" ) for 0, 1;

  ( $err, $warnings ) = warnings_of( sub { $openai->_tool_loop_tools(@$duplicate) for 1 .. 2 } );
  is( $err, '', 'the duplicate does not die' );
  is( scalar @$warnings, 2, 'the duplicate warns every time' );
  like( $warnings->[0], qr/\ALangertha::Engine::OpenAI$duplicate_text/, 'naming both servers' );
};

done_testing;
