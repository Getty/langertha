#!/usr/bin/env perl
# ABSTRACT: Langertha::Stream::Aggregate reduces chunks and assembles streamed OpenAI tool calls without an engine

use strict;
use warnings;
use FindBin (); use lib "$FindBin::Bin/lib"; use Test::ConfigIsolation;  # k464: not your engine configuration

use Test2::Bundle::More;

use Path::Tiny qw( path );
use Langertha::Stream::Aggregate;
use Langertha::Stream::Chunk;
use Langertha::ToolCall;

# k447 step 2 / k440: a process that only translates a stream (skeid's Ollama
# protocol) loaded Engine::OpenAIBase -- an HTTP client, the OpenAPI spec,
# ~400 modules -- to assemble Chat-Completions tool-call deltas. The reducers
# and the delta assembly need no engine; this module holds them, and the
# engine methods (Role::Chat aggregate_*, Role::OpenAICompatible
# parse_stream_chunk) delegate to it, so both paths give the same calls.

my $AGG = 'Langertha::Stream::Aggregate';

subtest 'loading the module pulls in no engine, HTTP client or chat role' => sub {
  my $lib = path( $INC{'Langertha/Stream/Aggregate.pm'} )->parent(3)->stringify;
  open my $fh, '-|', $^X, "-I$lib", '-MLangertha::Stream::Aggregate', '-e',
    'print "$_\n" for sort keys %INC' or die "cannot run $^X: $!";
  chomp( my @loaded = <$fh> );
  close $fh;
  is( $?, 0, 'the module loads on its own' );
  my %inc = map { $_ => 1 } @loaded;
  ok( $inc{'Langertha/Stream/Aggregate.pm'}, 'the subprocess loaded the module' );
  ok( !$inc{$_}, "$_ is not loaded" ) for qw(
    Langertha/Engine/OpenAIBase.pm
    Langertha/Role/Chat.pm
    Langertha/Role/OpenAICompatible.pm
    Langertha/Response.pm
    LWP/UserAgent.pm
    HTTP/Request.pm
    OpenAPI/Modern.pm
  );
};

sub chunk { Langertha::Stream::Chunk->new( content => '', @_ ) }

subtest 'reducers' => sub {
  my $tc1 = Langertha::ToolCall->new( name => 'a', arguments => { x => 1 }, id => 'c1' );
  my $tc2 = Langertha::ToolCall->new( name => 'b', arguments => {}, id => 'c2' );
  my @chunks = (
    chunk( content => 'Hel', thinking => 'think ' ),
    chunk( content => 'lo', usage => { input_tokens => 1 } ),
    chunk( tool_calls => [$tc1] ),
    chunk( is_final => 1, thinking => 'more', tool_calls => [$tc2], usage => { input_tokens => 2 } ),
    chunk( usage => { input_tokens => 3, output_tokens => 4 } ),   # include_usage frame after the final one
  );
  is_deeply( $AGG->tool_calls( \@chunks ), [ $tc1, $tc2 ], 'tool calls in stream order' );
  is( $AGG->thinking( \@chunks ), 'think more', 'thinking concatenated' );
  is_deeply( $AGG->usage( \@chunks ), { input_tokens => 3, output_tokens => 4 },
    'usage of the last chunk that carries one, also after the final chunk' );

  my @plain = ( chunk( content => 'x' ), 'not a chunk' );
  is_deeply( $AGG->tool_calls( \@plain ), [], 'no tool calls: empty ArrayRef' );
  is( $AGG->thinking( \@plain ), undef, 'no thinking: undef' );
  is( $AGG->usage( \@plain ), undef, 'no usage: undef' );
  is_deeply( $AGG->tool_calls('nope'), [], 'tool_calls of a non-ArrayRef' );
  is( $AGG->thinking(undef), undef, 'thinking of a non-ArrayRef' );
  is( $AGG->usage( {} ), undef, 'usage of a non-ArrayRef' );
};

subtest 'openai_tool_call_deltas: split, parallel, index gap, flush once' => sub {
  my %state;
  my @got = $AGG->openai_tool_call_deltas( \%state, undef, undef );
  is( scalar @got, 0, 'nothing pending, nothing delivered' );
  is_deeply( \%state, { openai_tool_calls => {}, openai_tool_order => [] },
    'the state keys exist after the first call' );

  my @payloads = (
    [ [ { index => 0, id => 'call_a', type => 'function', function => { name => 'get_weather', arguments => '' } } ], undef ],
    [ [ { index => 2, id => 'call_b', type => 'function', function => { name => 'get_time', arguments => '{"tz":' } } ], undef ],
    [ [ { index => 0, function => { arguments => '{"city":"Ber' } } ], undef ],
    [ [ { index => 2, function => { arguments => '"UTC"}' } } ], '' ],    # empty finish: no flush
    [ [ { index => 0, function => { arguments => 'lin"}' } } ], undef ],
  );
  for my $p (@payloads) {
    my @calls = $AGG->openai_tool_call_deltas( \%state, @$p );
    is( scalar @calls, 0, 'no call before a finish_reason' );
  }
  my @calls = $AGG->openai_tool_call_deltas( \%state, undef, 'tool_calls' );
  is_deeply( [ map { [ $_->id, $_->name, $_->arguments ] } @calls ],
    [ [ 'call_a', 'get_weather', { city => 'Berlin' } ], [ 'call_b', 'get_time', { tz => 'UTC' } ] ],
    'both calls, assembled, in first-seen order' );

  my @extracted = Langertha::ToolCall->extract( 'openai', { choices => [ { message => { tool_calls => [
    { id => 'call_a', type => 'function', function => { name => 'get_weather', arguments => '{"city":"Berlin"}' } },
    { id => 'call_b', type => 'function', function => { name => 'get_time',    arguments => '{"tz":"UTC"}' } },
  ] } } ] } );
  is_deeply( \@calls, \@extracted, 'the same objects ToolCall->extract makes of the non-streamed reply' );

  is_deeply( \%state, { openai_tool_calls => {}, openai_tool_order => [] }, 'delivered calls leave the state' );
  is( scalar( () = $AGG->openai_tool_call_deltas( \%state, undef, 'stop' ) ), 0, 'and never arrive twice' );
};

subtest 'openai_tool_call_deltas: fragments without index, undecodable arguments' => sub {
  my %state;
  $AGG->openai_tool_call_deltas( \%state, [
    { id => 'w1', function => { name => 'one', arguments => '{"a":1}' } },
    { function => { name => 'two', arguments => '{"b":' } },
  ], undef );
  my @calls = $AGG->openai_tool_call_deltas( \%state, [], 'stop' );
  is_deeply( [ map { $_->name } @calls ], [qw( one two )], 'keyed by id, then by position' );
  ok( !$calls[0]->arguments_undecodable, 'whole arguments decode' );
  ok( $calls[1]->arguments_undecodable, 'cut-off arguments are flagged' );
};

subtest 'openai_tool_call_deltas: state must be a HashRef' => sub {
  # Without one, fragments spread over several payloads would land in a
  # throwaway hash and never come back: a silent wrong result.
  for my $bad ( undef, [], 'state' ) {
    my $line = __LINE__ + 1;
    eval { $AGG->openai_tool_call_deltas( $bad, [ { index => 0, function => { name => 'f' } } ], undef ) };
    like( $@, qr/openai_tool_call_deltas needs the stream's state HashRef/,
      'croaks for ' . ( defined $bad ? ( ref $bad || "'$bad'" ) : 'undef' ) );
    like( $@, qr/ at \Q$0\E line $line\.$/, 'reported at the caller\'s line' );
  }
};

subtest 'openai_tool_call_deltas: any finish delivers, a non-array is ignored' => sub {
  my %state;
  $AGG->openai_tool_call_deltas( \%state, [ { index => 0, id => 'e', function => { name => 'f', arguments => '{}' } } ], undef );
  my @calls = $AGG->openai_tool_call_deltas( \%state, undef, 'error' );
  is_deeply( [ map { $_->name } @calls ], ['f'],
    "finish_reason 'error' delivers the pending call: errors are the caller's check" );

  my %other;
  is( scalar( () = $AGG->openai_tool_call_deltas( \%other, { index => 0, function => { name => 'f' } }, undef ) ), 0,
    'a HashRef in place of the fragment list returns nothing' );
  is_deeply( \%other, { openai_tool_calls => {}, openai_tool_order => [] }, 'and accumulates nothing' );
  is( scalar( () = $AGG->openai_tool_call_deltas( \%other, 'x', 'stop' ) ), 0, 'nor does a string' );
};

subtest 'the engine methods are these methods' => sub {
  require Langertha::Engine::OpenAI;
  my $engine = Langertha::Engine::OpenAI->new( api_key => 'dummy', url => 'http://127.0.0.1:1/v1' );
  my $tc = Langertha::ToolCall->new( name => 'a', arguments => {} );
  my @chunks = ( chunk( content => 'x', thinking => 't', usage => { input_tokens => 5 } ), chunk( tool_calls => [$tc] ) );
  is_deeply( $engine->aggregate_tool_calls( \@chunks ), $AGG->tool_calls( \@chunks ), 'aggregate_tool_calls' );
  is( $engine->aggregate_thinking( \@chunks ), $AGG->thinking( \@chunks ), 'aggregate_thinking' );
  is_deeply( $engine->aggregate_usage( \@chunks ), $AGG->usage( \@chunks ), 'aggregate_usage' );

  my %state;
  $engine->parse_stream_chunk( { choices => [ { delta => { tool_calls => [
    { index => 0, id => 'c', function => { name => 'f', arguments => '{"k":' } } ] } } ] }, undef, \%state );
  my $final = $engine->parse_stream_chunk( { choices => [ { delta => { tool_calls => [
    { index => 0, function => { arguments => '2}' } } ] }, finish_reason => 'stop' } ] }, undef, \%state );
  is_deeply( [ map { [ $_->id, $_->name, $_->arguments ] } @{ $final->tool_calls } ], [ [ 'c', 'f', { k => 2 } ] ],
    'parse_stream_chunk delivers the assembled call' );
  is( $final->finish_reason, 'tool_calls', 'and reports tool_calls for a stop that carries calls' );
};

done_testing;
