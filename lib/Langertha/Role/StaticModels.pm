package Langertha::Role::StaticModels;
# ABSTRACT: Role for engines with a hardcoded model list
our $VERSION = '0.507';
use Moose::Role;

=head1 SYNOPSIS

    package My::Engine;
    use Moose;

    extends 'Langertha::Engine::OpenAIBase';

    with 'Langertha::Role::StaticModels';

    sub _build_static_models {[
      { id => 'model-a' },
      { id => 'model-b' },
    ]}

    __PACKAGE__->meta->make_immutable;

=head1 DESCRIPTION

Provides a C<list_models> implementation that returns a hardcoded model
list without making any HTTP requests. Useful for engines whose API does
not offer a C</models> endpoint (e.g. MiniMax).

The consuming class must implement C<_build_static_models> returning an
ArrayRef of HashRefs, each with at least an C<id> key.

=cut

has static_models => (
  is        => 'ro',
  isa       => 'ArrayRef[HashRef]',
  lazy      => 1,
  builder   => '_build_configured_static_models',
  predicate => 'has_static_models',
  clearer   => 'clear_static_models',
);

# The engine's own list (_build_static_models) with the static_models section
# of its configuration files folded over it (Role::Configured, k446).
sub _build_configured_static_models {
  my ( $self ) = @_;
  my $builtin = $self->_build_static_models;
  return $builtin unless $self->can('engine_config');
  return $self->engine_config->merge_list( static_models => $builtin );
}

=attr static_models

ArrayRef of model HashRefs (each with at least an C<id> key). Built by
C<_build_static_models> which the consuming engine must implement.
The C<static_models> section of the engine's configuration files is folded
over that list (C<+static_models> adds ids, C<-static_models> removes them, a
bare C<static_models> replaces the list; see L<Langertha::Config::Engine>).
A list passed to the constructor is taken as it is.

=cut

sub list_models {
  my ($self, %opts) = @_;
  my $models = $self->static_models;
  return $opts{full} ? $models : [map { $_->{id} } @$models];
}

=method list_models

    my $ids  = $engine->list_models;
    my $full = $engine->list_models(full => 1);

Returns the static model list. By default returns an ArrayRef of model
ID strings. Pass C<full =E<gt> 1> for the full model HashRefs.

=cut

=seealso

=over

=item * L<Langertha::Role::Models> - Model selection and caching

=item * L<Langertha::Engine::MiniMax> - Uses this role

=back

=cut

1;
