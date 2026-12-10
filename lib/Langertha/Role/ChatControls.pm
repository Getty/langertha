package Langertha::Role::ChatControls;
# ABSTRACT: Per-request chat controls and the tool_choice / parallel_tool_calls gates
our $VERSION = '0.507';
use Moose::Role;
use Carp qw( carp );
use JSON::MaybeXS;
use Langertha::ToolChoice;

# The gates ask the capability registry (Langertha::Role::Capabilities, which
# Langertha::Role::Chat composes) and warn through Langertha::Role::Warnings.
requires 'supports';

with 'Langertha::Role::Warnings';

# _warn_control_message_args carps from this package but is called by
# Langertha::Role::Chat::chat_messages: trusting that package keeps the
# warning at the caller of chat_messages, where it was reported while this
# code lived in Role::Chat (k447).
our @CARP_NOT = ('Langertha::Role::Chat');

# Canonical per-request controls (karr #46). chat_f normalizes these like
# messages/tools instead of spreading them as raw target-wire kwargs: each
# engine's chat_request consumes the `controls` hash and places them via the
# same value objects the engine attributes use (Langertha::Reasoning,
# Langertha::PromptCache) or the engine's own placement logic (Ollama options,
# Gemini generationConfig). Unknown keys still pass straight through.
my %CANONICAL_CONTROLS = map { $_ => 1 } qw(
  temperature
  max_tokens
  response_format
  seed
  parallel_tool_use
  reasoning_effort
  thinking_enabled
  thinking_budget
  thinking_display
  prompt_cache
  prompt_cache_ttl
  prompt_cache_key
  prefix_cache_salt
  cache_prompt
  n_cache_reuse
  id_slot
  priority
  return_cached_tokens_details
  extra_key
);

# Removes the canonical per-request controls from %$opts and returns them as
# a HashRef. The engine's chat_request receives the hash under the `controls`
# key and places each control on its wire; unknown keys stay in %$opts and
# pass straight through as before. Called by chat_f and
# chat_stream_realtime_f.
sub _extract_controls {
  my ( $self, $opts ) = @_;
  my %controls;
  for my $key ( keys %CANONICAL_CONTROLS ) {
    $controls{$key} = delete $opts->{$key} if exists $opts->{$key};
  }
  return \%controls;
}

# karr #122: simple_chat / simple_chat_f / chat funnel their positional
# @messages through chat_messages, which turns every non-ref scalar into a
# { role => 'user' } turn. A caller who mistakes those methods for chat_f and
# appends a control as a kwarg tail -- simple_chat($prompt, reasoning_effort =>
# 'high') -- silently sends the control name and its value as extra user
# messages, with no error and no effect (the project hit this twice in its own
# docs). This is a diagnostic only: warn once (never die) when a plain-scalar
# message exactly matches a canonical control name; behaviour is otherwise
# unchanged (the strings still become messages as before). A control name has
# no legitimate use as a whole user turn, so this has no false positives in
# practice. The broader unknown-constructor-arg finding (karr #101) is out of
# scope here.
sub _warn_control_message_args {
  my ( $self, @messages ) = @_;
  my %seen;
  my @hits =
    grep { !$seen{$_}++ }
    grep { defined $_ && !ref $_ && $CANONICAL_CONTROLS{$_} } @messages;
  return unless @hits;
  carp sprintf(
    "%s: message argument(s) %s match a chat_f control name and are being "
      . "sent as plain user message text. Per-request controls such as "
      . "reasoning_effort, temperature and response_format are named "
      . "arguments to chat_f (or engine constructor attributes), not "
      . "simple_chat/chat message arguments.",
    ref $self,
    join( ', ', map { "'$_'" } @hits ),
  );
  return;
}

# Decides a caller's tool_choice against supports('tool_choice_*'), in place,
# for every request builder whose wire field may be missing (karr k239, the
# k233 Responses rule generalized; ADR 0002: field emission follows the
# claimed capability). Returns the Langertha::ToolChoice to serialize when the
# engine supports its kind; the builder calls ->to($fmt) itself, since only it
# knows its envelope. Otherwise the field is deleted: undef or 'auto' (the
# wire default) silently; 'none' withholds the request's tools too, so "call
# no tool" holds without the field, with a carp when there were tools to
# withhold (none without tools is silent, as on the hermes wire, k246); a
# forced choice (any /
# named) with a carp, the model then decides. chat_f's ADR 0005 rewrite runs
# first and has already taken a forced named tool it could reroute. A value
# ToolChoice cannot read (a provider-native choice) stays as given where the
# wire has a tool_choice field at all, and is dropped with a carp where not.
sub gate_tool_choice {
  my ( $self, $extra ) = @_;
  return unless exists $extra->{tool_choice};
  my $has_field = grep { $self->supports("tool_choice_$_") } qw( auto any none named );
  unless ( defined $extra->{tool_choice} ) {
    delete $extra->{tool_choice} unless $has_field;
    return;
  }
  my $tc = Langertha::ToolChoice->from_hash( $extra->{tool_choice} );
  unless ($tc) {
    return if $has_field;
    delete $extra->{tool_choice};
    $self->langertha_carp( "".( ref $self ).": dropping tool_choice -- this engine has no tool_choice "
      . "field and the value is not one Langertha can read; the model decides whether to call a tool" );
    return;
  }
  my $cap = $tc->type eq 'tool' ? 'tool_choice_named' : 'tool_choice_' . $tc->type;
  return $tc if $self->supports($cap);
  delete $extra->{tool_choice};
  if ( $tc->type eq 'none' ) {
    my $tools = delete $extra->{tools};
    $self->langertha_carp( "".( ref $self ).": dropping tool_choice 'none' -- this engine does not "
      . "support('tool_choice_none'); the request's tools are withheld instead" )
        if ref $tools eq 'ARRAY' && @$tools;
    return;
  }
  $self->langertha_carp( "".( ref $self ).": dropping tool_choice '"
    . ( $tc->type eq 'tool' ? 'tool ' . ( $tc->name // '' ) : $tc->type )
    . "' -- this engine does not support('$cap'); the model decides whether to call a tool" )
      unless $tc->type eq 'auto';
  return;
}

=method gate_tool_choice

    if ( my $tc = $engine->gate_tool_choice( \%extra ) ) {
        $extra{tool_choice} = $tc->to( $engine->tool_wire_format );
    }

Decides the C<tool_choice> in C<%$extra> against this engine's
C<tool_choice_*> capabilities (ADR 0002), in place. "Has the field" below
means the engine supports at least one of C<tool_choice_auto>,
C<tool_choice_any>, C<tool_choice_none> and C<tool_choice_named>.

=over 4

=item * No C<tool_choice> key: nothing happens, returns nothing.

=item * C<tool_choice> is C<undef>: left in place when the engine has the
field, otherwise deleted, silently. Returns nothing.

=item * A value L<Langertha::ToolChoice> cannot read (a provider-native
choice): left as given when the engine has the field, otherwise deleted with
a warning. Returns nothing.

=item * A readable value whose kind the engine supports (C<tool_choice_auto>,
C<_any>, C<_none>, or C<_named> for a named tool): left in C<%$extra> as
given, and the L<Langertha::ToolChoice> is returned. The caller serializes it,
since only the request builder knows its envelope.

=item * A readable value whose kind the engine does not support: deleted,
returns nothing. C<auto> goes silently; C<none> also deletes C<tools>, so
"call no tool" holds, and warns only when that list was non-empty; any other
kind (C<any>, a named tool) warns.

=back

Every warning goes through L<Langertha::Role::Warnings/langertha_carp>. Official for engine authors and
envelope roles: every request builder whose wire may lack the field calls it.

=cut

# parallel_tool_use -> parallel_tool_calls, in place, for the Chat Completions
# and Responses builders alike (streaming too, karr k240); Ollama native and
# Gemini call it only for the drop carp (flag cleared, k241). Only when tools are
# present. A per-request control beats the engine attribute; an explicit
# parallel_tool_calls kwarg is the caller's wire intent and wins over both.
# Emitted only where the engine supports('parallel_tool_use') (karr k241, ADR
# 0002); a value the caller set that the gate drops carps (ADR 0025
# drop+carp), nothing set stays silent.
sub parallel_tool_calls_kwarg {
  my ( $self, $extra, $controls ) = @_;
  return unless exists $extra->{tools} && !exists $extra->{parallel_tool_calls};
  my ( $ptu, $from_attr );
  if ( exists $controls->{parallel_tool_use} ) {
    $ptu = $controls->{parallel_tool_use};
  }
  elsif ( $self->can('has_parallel_tool_use') && $self->has_parallel_tool_use ) {
    $ptu       = $self->parallel_tool_use;
    $from_attr = 1;
  }
  return unless defined $ptu;
  unless ( $self->supports('parallel_tool_use') ) {
    $self->langertha_carp( "".( ref $self ).": dropping parallel_tool_use -- this engine does not "
      . "support('parallel_tool_use'); the provider decides how many tool calls a turn has",
      $from_attr ? "parallel_tool_use=$ptu" : undef );
    return;
  }
  $extra->{parallel_tool_calls} = $ptu ? JSON->true : JSON->false;
  return;
}

=method parallel_tool_calls_kwarg

    $engine->parallel_tool_calls_kwarg( \%extra, $controls );

Sets C<< $extra->{parallel_tool_calls} >> to a JSON boolean from the
request's C<parallel_tool_use> control (C<< $controls->{parallel_tool_use} >>)
or, without one, the engine's C<parallel_tool_use> attribute. Only when
C<%$extra> has C<tools> and no C<parallel_tool_calls> of its own (the caller's
explicit value wins). On an engine that does not C<supports('parallel_tool_use')>
nothing is set, and a value that was given warns through L<Langertha::Role::Warnings/langertha_carp>
(an attribute value once per engine). Returns nothing. Official for engine
authors and envelope roles whose wire has a C<parallel_tool_calls> field, or
that need the drop warning.

=cut

=head1 DESCRIPTION

Infrastructure role, not a capability (ADR 0016): the canonical per-request
controls that L<Langertha::Role::Chat/chat_f> takes out of its arguments, the
warning for a control name passed as a message, and the two gates request
builders run before they put C<tool_choice> and C<parallel_tool_calls> on the
wire. Composed by L<Langertha::Role::Chat>, so every chat engine has
L</gate_tool_choice> and L</parallel_tool_calls_kwarg>.

=seealso

=over

=item * L<Langertha::Role::Chat> - Composes this role

=item * L<Langertha::Role::Warnings> - L<Langertha::Role::Warnings/langertha_carp>, which the gates warn through

=item * L<Langertha::ToolChoice> - Canonical tool_choice conversion

=back

=cut

1;
