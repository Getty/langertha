package Langertha::Role::ResponseSize;
# ABSTRACT: Role for an engine where you can specify the response size (in tokens)
our $VERSION = '0.507';
use Moose::Role;

has response_size => (
  isa => 'Int',
  is => 'ro',
  predicate => 'has_response_size',
);

=attr response_size

Maximum number of tokens to generate in the response. Optional. When not set,
the engine uses its own C<default_response_size> if available, or omits the
parameter from the request.

=cut

sub get_response_size {
  my ( $self ) = @_;
  return $self->response_size if $self->has_response_size;
  # defaults.response_size of the configuration files (k446, Q49): its model
  # keys, else its default -- a later layer than every size in the engine
  # code, the per-model ones included.
  my $configured = $self->can('configured_response_size')
    ? $self->configured_response_size( $self->_response_size_model ) : undef;
  return $configured if defined $configured;
  my $rule = $self->_model_response_size_rule;
  return $rule->{values}{size} if $rule;
  return $self->default_response_size if $self->can('default_response_size');
  return;
}

=method get_response_size

    my $size = $engine->get_response_size;

Returns the effective response size: the explicit C<response_size> if set,
otherwise the configured C<defaults.response_size> for the current
C<chat_model> (its exact id, longest matching pattern, then its C<default>;
L<Langertha::Role::Configured>), otherwise the per-model
default from L</model_response_size_defaults>, otherwise the engine's
C<default_response_size>, otherwise C<undef>.

=cut

# Default: no per-model defaults. Engines override with an ordered list of
# ( $matcher => $tokens ) pairs, matched against chat_model like
# Role::Capabilities' model_capability_corrections (ADR 0019 k225 Update).
sub model_response_size_defaults { return () }

# The model the sizes are looked up for. Guarded like the capability walk:
# an engine without a default model (Groq) croaks building chat_model; with
# no model nothing but a catch-all entry matches.
sub _response_size_model {
  my ( $self ) = @_;
  return '' unless $self->can('chat_model');
  return ( $self->can('_capability_model') ? $self->_capability_model : $self->chat_model ) // '';
}

# The last of the engine's own rows matching chat_model (later wins).
sub _model_response_size_rule {
  my ( $self ) = @_;
  my @pairs = $self->model_response_size_defaults;
  my @rules;
  while ( @pairs >= 2 ) {
    my ( $matcher, $tokens ) = splice @pairs, 0, 2;
    push @rules, { matcher => $matcher, values => { size => $tokens } };
  }
  return unless @rules && $self->can('chat_model');
  my $model = $self->_response_size_model;
  my $found;
  for my $rule (@rules) {
    my $matcher = $rule->{matcher};
    my $hit = ref $matcher eq 'Regexp' ? ( $model =~ $matcher )
            :                            ( $model eq $matcher );
    $found = $rule if $hit;   # later matching entries win
  }
  return $found;
}

=method model_response_size_defaults

    sub model_response_size_defaults {
      return ( qr/\Akimi-k3(?!\d)/ => 16000 );
    }

Per-model default response size, used only when the caller set no
C<response_size>. Returns an B<ordered> list of C<< ( $matcher => $tokens ) >>
pairs; C<$matcher> is an exact model id (C<eq>) or a C<qr//> matched against
C<chat_model>, and later matching entries win. A matching entry replaces the
engine's C<default_response_size> for that model; it never overrides an
explicit C<response_size> or a per-request C<max_tokens>. The default returns
an empty list. The C<defaults.response_size> of the engine's configuration
files (L<Langertha::Config::Engine/response_size_for>) wins over these rows.

=cut

=seealso

=over

=item * L<Langertha::Role::ContextSize> - Limit total context tokens

=item * L<Langertha::Role::Temperature> - Sampling temperature

=back

=cut

1;