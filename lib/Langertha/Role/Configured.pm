package Langertha::Role::Configured;
# ABSTRACT: Engine configuration from files and the environment
our $VERSION = '0.507';
use Moose::Role;
use Carp qw( carp croak );
use URI;
use Langertha::Config;

=head1 SYNOPSIS

    # ~/.config/langertha/engines/openai.yaml
    #   langertha_engine: 1
    #   defaults:
    #     model: gpt-5.6-luna

    my $openai = Langertha::Engine::OpenAI->new;          # model gpt-5.6-luna
    my $other  = Langertha::Engine::OpenAI->new(
      config_file => '/etc/langertha/openai.yaml',        # instead of engines/openai.yaml
    );

    # Or from the environment
    #   LANGERTHA_ENGINE_OPENAI_MODEL=gpt-5.6-luna
    #   LANGERTHA_ENGINE_OPENAI_URL=https://proxy.example.com/v1
    #   LANGERTHA_ENGINE_OPENAI_API_KEY=...

=head1 DESCRIPTION

Composed by L<Langertha::Engine::Remote>, so every engine has it. It reads
the configuration of the engine's class (L<Langertha::Config>,
L<Langertha::Config::Engine>) when the engine is built - a broken file makes
C<new> croak, not a later request - and applies the layers, later wins:

=over

=item 1. built-in data in the engine code;

=item 2. the generated file;

=item 3. the hand-written file (or C<config_file>, or
C<LANGERTHA_ENGINE_E<lt>NAMEE<gt>_CONFIG>);

=item 4. the environment, C<LANGERTHA_ENGINE_E<lt>NAMEE<gt>_E<lt>PARAMETERE<gt>>
with C<E<lt>NAMEE<gt>> the last segment of the class name upper-cased
(C<LangerthaX::Engine::CustomXXXX> reads C<LANGERTHA_ENGINE_CUSTOMXXXX_*>);

=item 5. the constructor arguments.

=back

What takes effect in this release: C<defaults.model> (and
C<LANGERTHA_ENGINE_E<lt>NAMEE<gt>_MODEL>), C<defaults.embedding_model>,
C<defaults.transcription_model>, C<defaults.image_model>,
C<defaults.response_size>, C<static_models> (on engines with
L<Langertha::Role::StaticModels>), C<LANGERTHA_ENGINE_E<lt>NAMEE<gt>_URL> and
C<LANGERTHA_ENGINE_E<lt>NAMEE<gt>_API_KEY>. Every other section of the file
is validated and has no effect yet.

=head2 API keys

L</api_key_from_env> is the one place an engine reads its key from the
environment. C<LANGERTHA_ENGINE_E<lt>NAMEE<gt>_API_KEY> wins over the
engine's own variable (C<LANGERTHA_OPENAI_API_KEY>, ...), with a warning
when both are set and differ. When the engine's C<url> came from the
environment (or, in a later release, a configuration file) and is not the
engine's built-in url, the engine's own variable is B<not> used: only
C<LANGERTHA_ENGINE_E<lt>NAMEE<gt>_API_KEY> or a constructor C<api_key>, so a
url someone else set cannot receive the key meant for the provider. "Not the
built-in url" means any difference after canonicalization (scheme and host
case, default port, a trailing slash), the path included. An engine that
needs a key then croaks naming the variable to set; one whose key is
optional sends none and warns. A C<url> passed to the constructor is the
caller's own choice and changes nothing.

=cut

has config_file => (
  is        => 'ro',
  isa       => 'Maybe[Str]',
  predicate => 'has_config_file',
);

=attr config_file

Absolute path of a configuration file that takes the place of the
hand-written C<engines/E<lt>nameE<gt>.yaml> for this engine. Optional.

=cut

has engine_config => (
  is         => 'ro',
  isa        => 'Langertha::Config::Engine',
  init_arg   => undef,
  lazy_build => 1,
);

sub _build_engine_config {
  my ( $self ) = @_;
  return Langertha::Config->instance->engine_config( ref $self, config_file => $self->config_file );
}

=attr engine_config

The engine class's L<Langertha::Config::Engine>, loaded when the engine is
built. Read-only.

=cut

# Where url came from when it was not the constructor's: env (or file, once
# a configuration file may set it).
has _url_source => (
  is        => 'ro',
  isa       => 'Str',
  predicate => '_has_url_source',
);

around BUILDARGS => sub {
  my ( $orig, $class, @args ) = @_;
  my $args = $class->$orig(@args);
  unless ( exists $args->{url} ) {
    my $url = $ENV{ Langertha::Config->env_var( $class, 'URL' ) };
    if ( defined $url && length $url ) {
      $args->{url} = $url;
      $args->{_url_source} = 'env';
    }
  }
  return $args;
};

sub BUILD {}

# Loaded at construction: a broken file fails at new, not mid-request.
after BUILD => sub {
  my ( $self ) = @_;
  $self->engine_config;
  return;
};

sub engine_env_name {
  my ( $self ) = @_;
  return Langertha::Config->env_name( ref $self || $self );
}

=method engine_env_name

    Langertha::Engine::OpenAI->engine_env_name;   # OPENAI

=cut

sub engine_env_var {
  my ( $self, $parameter ) = @_;
  return Langertha::Config->env_var( ref $self || $self, $parameter );
}

=method engine_env_var

    $engine->engine_env_var('API_KEY');   # LANGERTHA_ENGINE_OPENAI_API_KEY

=cut

sub _engine_env {
  my ( $self, $parameter ) = @_;
  my $value = $ENV{ $self->engine_env_var($parameter) };
  return defined $value && length $value ? $value : undef;
}

sub config_default {
  my ( $self, $key ) = @_;
  if ( $key eq 'model' ) {
    my $model = $self->_engine_env('MODEL');
    return $model if defined $model;
  }
  return $self->engine_config->default($key);
}

=method config_default

    my $model = $engine->config_default('model');

The configured default for C<$key> (C<model>, C<embedding_model>,
C<transcription_model>, C<image_model>, C<response_size>): for C<model>
C<LANGERTHA_ENGINE_E<lt>NAMEE<gt>_MODEL> first, then the files. C<undef> when
nothing is configured, and the engine's own default applies. A constructor
argument is never looked up here: it always wins.

=cut

sub api_key_from_env {
  my ( $self, $legacy ) = @_;
  my $class   = ref $self || $self;
  my $own_var = $self->engine_env_var('API_KEY');
  my $own     = $self->_engine_env('API_KEY');
  my $raw     = defined $legacy && $legacy ne $own_var ? $ENV{$legacy} : undef;
  my $old     = defined $raw && length $raw ? $raw : undef;
  if ( defined $own ) {
    carp "$class: $own_var and $legacy are both set and differ; $own_var is used"
      if defined $old && $old ne $own;
    return $own;
  }
  # Unset or empty: exactly what the variable held before k446.
  return $raw unless defined $old;
  return $old unless $self->_url_is_foreign;
  my $message = "$class: the url comes from " . $self->_url_source_name
    . " and is not the engine's built-in url, so $legacy is not sent to it;"
    . " set $own_var or pass api_key";
  croak $message if $self->can('api_key_required') && $self->api_key_required;
  carp $message;
  return undef;
}

=method api_key_from_env

    sub _build_api_key {
      my ( $self ) = @_;
      return $self->api_key_from_env('LANGERTHA_OPENAI_API_KEY')
        || croak "".(ref $self)." requires LANGERTHA_OPENAI_API_KEY or api_key set";
    }

The key an engine reads from the environment: C<LANGERTHA_ENGINE_E<lt>NAMEE<gt>_API_KEY>,
else the engine's own variable C<$legacy> (C<undef> for an engine that has
none) - unless the url came from the environment or a file and differs from
the built-in one (see L</API keys>): then a required key croaks and an
optional one is C<undef> with a warning. Returns C<undef> when nothing is set.
Every C<_build_api_key> in the distribution goes through it.

=cut

sub _url_source_name {
  my ( $self ) = @_;
  return $self->_url_source eq 'env' ? $self->engine_env_var('URL') : 'a configuration file';
}

sub _url_is_foreign {
  my ( $self ) = @_;
  return 0 unless $self->_has_url_source;
  my $source = $self->_url_source;
  return 0 unless $source eq 'env' || $source eq 'file';
  my $builtin = $self->builtin_url;
  return 1 unless defined $builtin;
  return $self->_canonical_url( $self->url ) eq $self->_canonical_url($builtin) ? 0 : 1;
}

sub _canonical_url {
  my ( $self, $url ) = @_;
  my $canonical = URI->new("$url")->canonical->as_string;
  $canonical =~ s{/+\z}{};
  return $canonical;
}

sub builtin_url {
  my ( $self ) = @_;
  my $attribute = $self->meta->find_attribute_by_name('url') or return undef;
  return $attribute->default( ref $self ? $self : undef ) if $attribute->has_default;
  if ( $attribute->has_builder && ref $self ) {
    my $builder = $attribute->builder;
    return $self->$builder;
  }
  return undef;
}

=method builtin_url

The url the engine class itself defaults to, C<undef> for an engine whose
url is always given (the self-hosted ones).

=cut

=seealso

=over

=item * L<Langertha::Config> - where the files are, which are refused

=item * L<Langertha::Config::Engine> - the schema and the merge operators

=back

=cut

1;
