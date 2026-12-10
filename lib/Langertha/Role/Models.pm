package Langertha::Role::Models;
# ABSTRACT: Role for APIs with several models
our $VERSION = '0.507';
use Moose::Role;

requires qw(
  default_model
);

has models => (
  is => 'rw',
  isa => 'ArrayRef[Str]',
  lazy_build => 1,
);
sub _build_models {
  my ( $self ) = @_;
  return $self->list_models() if $self->can('list_models');
  return [ $self->model ];
}

=attr models

ArrayRef of available model name strings. Lazily populated by calling
C<list_models> if the engine supports it, otherwise contains only the
currently selected C<model>.

=cut

has model => (
  is => 'ro',
  isa => 'Maybe[Str]',
  lazy_build => 1,
);
sub _build_model {
  my ( $self ) = @_;
  # LANGERTHA_ENGINE_<NAME>_MODEL, then defaults.model of the configuration
  # files, then the engine's own default (Role::Configured, k446).
  my $configured = $self->can('config_default') ? $self->config_default('model') : undef;
  return $configured // $self->default_model;
}

=attr model

The model name to use for requests. Unset, it is the configured default
(C<LANGERTHA_ENGINE_E<lt>NAMEE<gt>_MODEL>, else C<defaults.model> of the
engine's configuration file, see L<Langertha::Role::Configured>), else the
engine's C<default_model>. Engines that require this role must implement
C<default_model>.

=cut

# Cache configuration
has models_cache_ttl => (
  is => 'ro',
  isa => 'Int',
  default => sub { 3600 }, # 1 hour default
);

=attr models_cache_ttl

Time-to-live in seconds for the models list cache. Defaults to C<3600> (one hour).

=cut

has _models_cache => (
  is => 'rw',
  isa => 'HashRef',
  default => sub { {} },
  traits => ['Hash'],
  handles => {
    _clear_models_cache => 'clear',
  },
);

# Public method to clear the cache
sub clear_models_cache {
  my ($self) = @_;
  $self->_clear_models_cache;
  $self->clear_models;   # the lazy models attribute rebuilds on next access
  return;
}

=method clear_models_cache

    $engine->clear_models_cache;

Clears the internal models list cache and resets the C<models> attribute, so
the next access to C<models> (or C<list_models>) fetches again. A C<models>
list passed to the constructor is dropped as well.

=cut

=seealso

=over

=item * L<Langertha::Role::OpenAPI> - Typically composed alongside this role

=item * L<Langertha::Role::Chat> - Uses C<model> via C<chat_model>

=item * L<Langertha::Role::Embedding> - Uses C<model> via C<embedding_model>

=item * L<Langertha::Role::Transcription> - Uses C<model> via C<transcription_model>

=back

=cut

1;
