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
  my $rule = $self->_model_response_size_rule;
  # A response_sizes rule of a configuration file names its models, so it is
  # more specific than the file's defaults.response_size and wins for them
  # (k446 phase 4).
  return $rule->{values}{size} if $rule && defined $rule->{source};
  # defaults.response_size of the configuration files (k446): a later layer
  # than every default in the engine code, the per-model ones included.
  my $configured = $self->can('config_default') ? $self->config_default('response_size') : undef;
  return $configured if defined $configured;
  return $rule->{values}{size} if $rule;
  return $self->default_response_size if $self->can('default_response_size');
  return;
}

=method get_response_size

    my $size = $engine->get_response_size;

Returns the effective response size: the explicit C<response_size> if set,
otherwise the size of a C<response_sizes> rule of the configuration files
(L<Langertha::Role::Configured>) that matches the current C<chat_model>,
otherwise the configured C<defaults.response_size>, otherwise the per-model
default from L</model_response_size_defaults>, otherwise the engine's
C<default_response_size>, otherwise C<undef>.

=cut

# Default: no per-model defaults. Engines override with an ordered list of
# ( $matcher => $tokens ) pairs, matched against chat_model like
# Role::Capabilities' model_capability_corrections (ADR 0019 k225 Update).
sub model_response_size_defaults { return () }

# The last rule matching chat_model (later wins): the engine's own rows, then
# the response_sizes rules of its configuration files (built-in, generated,
# hand; ADR 0043, k446), folded at this one seam. A rule from a file carries
# its source.
sub _model_response_size_rule {
  my ( $self ) = @_;
  my @pairs = $self->model_response_size_defaults;
  my @builtin;
  while ( @pairs >= 2 ) {
    my ( $matcher, $tokens ) = splice @pairs, 0, 2;
    push @builtin, { matcher => $matcher, values => { size => $tokens } };
  }
  my $rules = $self->can('configured_rules') ? $self->configured_rules( response_sizes => \@builtin ) : \@builtin;
  return unless @$rules && $self->can('chat_model');
  # Guarded like the capability walk: an engine without a default model
  # (Groq) croaks building chat_model; with no model nothing but a
  # catch-all rule matches.
  my $model = ( $self->can('_capability_model') ? $self->_capability_model : $self->chat_model ) // '';
  my $found;
  for my $rule (@$rules) {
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
an empty list. The C<response_sizes> rules of the engine's configuration files
(L<Langertha::Config::Engine>) follow these rows and win over them.

=cut

=seealso

=over

=item * L<Langertha::Role::ContextSize> - Limit total context tokens

=item * L<Langertha::Role::Temperature> - Sampling temperature

=back

=cut

1;