package Langertha::Stream::Aggregate;
# ABSTRACT: Reduce a stream's chunks and assemble streamed OpenAI tool calls, without an engine
our $VERSION = '0.507';
use strict;
use warnings;
use Carp qw( croak );
use Langertha::ToolCall;

=head1 SYNOPSIS

    use Langertha::Stream::Aggregate;

    # Over the Langertha::Stream::Chunk objects of one finished stream
    my $calls    = Langertha::Stream::Aggregate->tool_calls( \@chunks );
    my $thinking = Langertha::Stream::Aggregate->thinking( \@chunks );
    my $usage    = Langertha::Stream::Aggregate->usage( \@chunks );

    # Chat-Completions tool-call deltas, one decoded SSE payload at a time
    my %state;   # one per stream
    for my $data (@decoded_payloads) {
        my $choice = $data->{choices}[0] or next;
        my @calls  = Langertha::Stream::Aggregate->openai_tool_call_deltas(
            \%state, $choice->{delta}{tool_calls}, $choice->{finish_reason} );
        # @calls: finished Langertha::ToolCall objects, on the finishing payload only
    }

=head1 DESCRIPTION

The parts of stream handling that need no engine: reducing the
L<Langertha::Stream::Chunk>s of a stream to its tool calls, thinking and
usage, and assembling the C<delta.tool_calls> fragments of a Chat-Completions
stream into L<Langertha::ToolCall> objects. Every chat engine's
L<Langertha::Role::Chat/aggregate_tool_calls>,
L<Langertha::Role::Chat/aggregate_thinking> and
L<Langertha::Role::Chat/aggregate_usage> are these methods, and
L<Langertha::Role::OpenAICompatible/parse_stream_chunk> assembles its tool
calls with L</openai_tool_call_deltas>.

For code that handles streams without an engine (sibling distributions such
as a proxy translating one stream protocol into another). It loads
L<Langertha::ToolCall> (and so L<Moose>), but no engine, HTTP client or
OpenAPI specification. All methods are class methods and keep no state of
their own; per-stream state is the caller's HashRef.

=cut

sub tool_calls {
  my ( $class, $chunks ) = @_;
  return [] unless ref($chunks) eq 'ARRAY';
  my @tcs;
  for my $c (@$chunks) {
    next unless eval { $c->has_tool_calls };
    push @tcs, @{ $c->tool_calls };
  }
  return \@tcs;
}

=method tool_calls

    my $tool_calls = Langertha::Stream::Aggregate->tool_calls( \@chunks );

Returns an ArrayRef of the L<Langertha::ToolCall> objects the chunks carry,
in stream order; an empty ArrayRef when none carries any or C<\@chunks> is not
an ArrayRef. A chunk that is not a L<Langertha::Stream::Chunk> is skipped.
Each dialect's stream parser puts every finished call on exactly one chunk, so
no call is seen twice.

=cut

sub thinking {
  my ( $class, $chunks ) = @_;
  return undef unless ref($chunks) eq 'ARRAY';
  my $thinking = '';
  my $seen = 0;
  for my $c (@$chunks) {
    my $t = eval { $c->has_thinking ? $c->thinking : undef };
    next unless defined $t;
    $thinking .= $t;
    $seen = 1;
  }
  return $seen ? $thinking : undef;
}

=method thinking

    my $thinking = Langertha::Stream::Aggregate->thinking( \@chunks );

Returns the C<thinking> text of every chunk that carries one, concatenated in
stream order, or C<undef> when none did (or C<\@chunks> is not an ArrayRef).

=cut

# Every dialect reports cumulative usage, but not always on the final chunk:
# the OpenAI include_usage frame arrives after it (karr k298). The last chunk
# that carries usage has the stream's totals.
sub usage {
  my ( $class, $chunks ) = @_;
  return undef unless ref($chunks) eq 'ARRAY';
  my $usage;
  for my $c (@$chunks) {
    my $u = eval { $c->has_usage ? $c->usage : undef };
    $usage = $u if ref $u eq 'HASH';
  }
  return $usage;
}

=method usage

    my $usage = Langertha::Stream::Aggregate->usage( \@chunks );

Returns the C<usage> HashRef of the last chunk that carries one, or C<undef>
when none did (or C<\@chunks> is not an ArrayRef). Streamed usage is
cumulative, so that is the whole stream's usage; it may arrive on a
content-less chunk after the final one (OpenAI's C<include_usage> frame).

=cut

# A streamed tool call arrives as delta.tool_calls fragments keyed by
# `index`: the first carries id, type and function.name, the rest append to
# function.arguments, and fragments of parallel calls interleave. Assemble
# them per index in this stream's state and deliver the finished calls on the
# chunk that carries finish_reason -- read by the same
# ToolCall->extract('openai', ...) chat_response uses, so a streamed and a
# non-streamed reply of one response yield the same calls. The calls leave the
# state as they are delivered, so none arrives twice. A fragment without
# `index` (servers that stream whole calls) is keyed by its id, and only by
# its position when it has neither; an empty-string finish_reason is no
# finish and flushes nothing. A stream that ends without a finish_reason is
# reported by Role::OpenAICompatible::_finish_stream_state. -- karr k221
sub openai_tool_call_deltas {
  my ( $class, $state, $delta_calls, $finish_reason ) = @_;
  croak "$class->openai_tool_call_deltas needs the stream's state HashRef"
    unless ref $state eq 'HASH';
  my $pending = $state->{openai_tool_calls} //= {};
  my $order   = $state->{openai_tool_order} //= [];
  if ( ref $delta_calls eq 'ARRAY' ) {
    for my $pos ( 0 .. $#$delta_calls ) {
      my $fragment = $delta_calls->[$pos];
      next unless ref $fragment eq 'HASH';
      my $key = defined $fragment->{index}     ? "index:$fragment->{index}"
              : length( $fragment->{id} // '' ) ? "id:$fragment->{id}"
              :                                   "pos:$pos";
      my $call = $pending->{$key} //= do {
        push @$order, $key;
        { type => 'function', function => { arguments => '' } };
      };
      $call->{id} = $fragment->{id} if !length( $call->{id} // '' ) && length( $fragment->{id} // '' );
      my $fn = ref $fragment->{function} eq 'HASH' ? $fragment->{function} : {};
      $call->{function}{name} = $fn->{name}
        if !length( $call->{function}{name} // '' ) && length( $fn->{name} // '' );
      if ( ref $fn->{arguments} ) { $call->{function}{arguments} = $fn->{arguments} }
      elsif ( defined $fn->{arguments} ) { $call->{function}{arguments} .= $fn->{arguments} }
    }
  }
  my @tool_calls;
  if ( length( $finish_reason // '' ) && @$order ) {
    my @calls = map { $pending->{$_} } @$order;
    %$pending = ();
    @$order   = ();
    @tool_calls = Langertha::ToolCall->extract( 'openai',
      { choices => [ { message => { tool_calls => \@calls } } ] } );
  }
  return @tool_calls;
}

=method openai_tool_call_deltas

    my @calls = Langertha::Stream::Aggregate->openai_tool_call_deltas(
        \%state, $delta->{tool_calls}, $choice->{finish_reason} );

Feeds one Chat-Completions stream payload's C<delta.tool_calls> fragments
(an ArrayRef, or C<undef> when the payload has none) into C<\%state>, one
HashRef per stream; anything but a HashRef croaks, since fragments kept in a
throwaway hash would never come back. A C<$delta_tool_calls> that is not an
ArrayRef is ignored: nothing is accumulated from it. Fragments are assembled
per C<index>; a fragment without C<index> is keyed by its C<id>, and by its
position only when it has neither.
The first non-empty C<id> and C<function.name> win, string C<arguments>
fragments are appended, a non-string C<arguments> replaces them.

When C<$finish_reason> is a non-empty string of any value and calls are
pending, returns them as L<Langertha::ToolCall> objects in the order they
were first seen, read by L<Langertha::ToolCall/extract> with the C<openai> format exactly as a
non-streamed reply is, and removes them from C<\%state>. Otherwise returns an
empty list. A call whose C<arguments> are not valid JSON comes back with
C<arguments_undecodable> set, as from L<Langertha::ToolCall/extract>.

This method does not look for errors: a C<finish_reason> of C<error> delivers
the pending calls like any other. A caller checks the payload first (a
top-level or C<choices[0]> C<error> object, C<finish_reason> C<error>), as
L<Langertha::Role::OpenAICompatible/parse_stream_chunk> does before it calls
this method.

C<\%state> keeps the pending calls under C<openai_tool_calls> and
C<openai_tool_order> (both created on the first call). Calls still pending
when a stream ends without a finish were never delivered; dropping or
reporting them is the caller's decision (an engine carps, see
L<Langertha::Role::OpenAICompatible/_finish_stream_state>).

=cut

=seealso

=over

=item * L<Langertha::Stream::Chunk> - The chunks these methods read

=item * L<Langertha::ToolCall> - The tool calls they return

=item * L<Langertha::Role::Chat> - C<aggregate_*>, the engine methods that delegate here

=item * L<Langertha::Role::OpenAICompatible/parse_stream_chunk> - The engine's stream parser

=back

=cut

1;
