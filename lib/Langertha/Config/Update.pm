package Langertha::Config::Update;
# ABSTRACT: Writes an engine's generated configuration file from what its provider reports
our $VERSION = '0.507';
use Moose;
use Carp qw( croak );
use JSON::MaybeXS ();
use Path::Tiny qw( path );
use YAML::PP;
use Langertha::Config;
use Langertha::Config::Engine;
use Langertha::ModelProbe;

=head1 SYNOPSIS

    # From the shell
    #   langertha config update OpenAI
    #   langertha config update --base OpenAI MyGateway

    use Langertha::Config::Update;

    my $engine = Langertha->new_engine('OpenAI');
    my $file   = Langertha::Config::Update->new->update($engine);
    # ~/.config/langertha/generated/openai.yaml

=head1 DESCRIPTION

The work behind C<langertha config update> (ADR 0043): it asks an engine's
provider which models it serves and writes the answer into the engine's
B<generated> file, C<generated/E<lt>nameE<gt>.yaml> in the configuration
directory (L<Langertha::Config/Where the files are>). It runs only when
called; nothing in Langertha calls it on its own.

What the file gets:

=over

=item * C<models> - every model id the provider's model list names, each as
an empty entry (the list is data for you and for tools; it changes no
behavior of the engine);

=item * C<learned> - only on an engine that reads its provider's model
metadata (L<Langertha::Role::Capabilities/probe_model_capabilities_f>):
the facts the provider stated for a model (C<image_input>), and nothing for a
model it said nothing about.

=back

The engine reads the generated C<learned> facts as facts it learned from the
provider, below a fact it probes itself and below everything you write by
hand: a C<capabilities> rule or a C<learned> entry of the hand-written file
always wins (L<Langertha::Role::Capabilities/engine_capabilities>). The
hand-written file is never written, and no key ever goes into the file.

The generated file is replaced as a whole, atomically, mode C<0600> (a
directory it has to create gets C<0700>). An empty model list, a failed
request, a failed metadata probe or a model id the schema refuses leaves the
old file as it was. The file is written sorted, so the same answer gives the
same bytes.

=cut

has config => (
  is      => 'ro',
  isa     => 'Langertha::Config',
  lazy    => 1,
  builder => '_build_config',
);

sub _build_config { Langertha::Config->instance }

=attr config

The L<Langertha::Config> that says where the generated file lies; the
per-process instance by default.

=cut

sub update {
  my ( $self, $engine ) = @_;
  my $target = $self->config->generated_file($engine);
  croak 'Langertha::Config::Update: no configuration directory (XDG_CONFIG_HOME and HOME give none)'
    unless defined $target;
  my $data = $self->catalogue($engine);
  $self->write_generated( $target, $data );
  return $target;
}

=method update

    my $file = Langertha::Config::Update->new->update($engine);

Reads the catalogue (L</catalogue>) and writes it to the engine's generated
file (L</write_generated>). Returns the file's path. Croaks, leaving the old
file as it was, when anything fails.

=cut

sub catalogue {
  my ( $self, $engine ) = @_;
  my $class = Langertha::Config->engine_class_name($engine);
  croak "$class has a fixed model list in its code, not one its provider reports;"
    . ' there is nothing to update (edit static_models in its hand-written file instead)'
    if $engine->can('does') && $engine->does('Langertha::Role::StaticModels');
  croak "$class cannot list its provider's models"
    unless $engine->can('list_models')
      && !( $engine->can('can_operation') && !$engine->can_operation('listModels') );

  my $ids = $engine->list_models( force_refresh => 1 );
  my %models = map { $_ => {} } grep { defined && !ref && length } @{ $ids || [] };
  croak "$class: the provider's model list is empty; the generated file is left as it was"
    unless %models;

  my %learned;
  my $format = $engine->model_metadata_format;
  if ( defined $format ) {
    # One request for a catalogue document; a per-model document is asked
    # about every listed model.
    my $facts = Langertha::ModelProbe->is_catalogue($format)
      ? $engine->probe_model_capabilities( models => 'all' )
      : $engine->probe_model_capabilities( models => [ sort keys %models ] );
    for my $id ( keys %$facts ) {
      for my $capability ( keys %{ $facts->{$id} } ) {
        $learned{$id}{$capability} = $facts->{$id}{$capability} ? JSON::MaybeXS::true() : JSON::MaybeXS::false();
      }
    }
  }

  return {
    langertha_engine => Langertha::Config::Engine::SCHEMA_VERSION(),
    models           => \%models,
    %learned ? ( learned => \%learned ) : (),
  };
}

=method catalogue

    my $data = $updater->catalogue($engine);
    # { langertha_engine => 1, models => { $id => {} }, learned => { $id => { image_input => true } } }

What the provider reports, as the data of a generated file: the model list
(L<Langertha::Role::Models>' C<list_models>, fetched fresh) and, on an engine
with a model metadata format, the probed facts (L<Langertha::ModelProbe>;
C<< models => 'all' >> for a catalogue document, else every listed model).
Croaks for an engine with a fixed model list in its code
(L<Langertha::Role::StaticModels>) or without a model list, for an empty
list, and when a request or the probe fails.

=cut

sub write_generated {
  my ( $self, $target, $data ) = @_;
  $target = path($target);
  my $base = $self->config->resolved_config_dir;
  # The data must be a valid generated file before a byte is written.
  my $expected = Langertha::Config::Engine->validate_layer( $data, "$target", origin => 'generated' );
  my $text = '# Written by langertha config update. Do not edit: the next update'
    . " replaces this file.\n# Your own settings go into the hand-written file (engines/).\n"
    . YAML::PP->new( schema => ['Core'], boolean => 'JSON::PP' )->dump_string($data);

  $self->_private_dirs( $target->parent );
  my $temp = Path::Tiny->tempfile( TEMPLATE => '.' . $target->basename . '.XXXXXX', DIR => $target->parent->stringify );
  chmod 0600, "$temp" or croak "Langertha::Config::Update: cannot chmod $temp: $!";
  {
    my $handle = $temp->filehandle( '>', ':raw:encoding(UTF-8)' );
    print {$handle} $text or croak "Langertha::Config::Update: cannot write $temp: $!";
    close $handle or croak "Langertha::Config::Update: cannot write $temp: $!";
  }
  # Read back the way an engine will read it - the file and directory checks,
  # the safe YAML loader, the schema - and compare: what is renamed into
  # place is a file the engine loads to exactly this data.
  # A refusal names the temporary file, which is gone with $temp: name the
  # file the user knows instead.
  my $loaded;
  unless ( eval { $loaded = $self->config->load_file( "$temp", defined $base ? ( base => $base ) : (), origin => 'generated' ); 1 } ) {
    ( my $reason = "$@" ) =~ s/\Q$temp\E/$target/g;
    $reason =~ s/ at \S+ line \d+\.?\s*\z//;
    croak "Langertha::Config::Update: $target not replaced: $reason";
  }
  my $json = JSON::MaybeXS->new( canonical => 1, convert_blessed => 1 );
  croak "Langertha::Config::Update: $target not replaced: the new file does not read back as written"
    unless $json->encode($loaded) eq $json->encode($expected);
  $temp->move("$target");
  return "$target";
}

=method write_generated

    $updater->write_generated( $file, $data );

Writes C<$data> (the shape L</catalogue> returns) to C<$file>: validated
against the schema of a generated file first
(L<Langertha::Config::Engine/The generated file>),
written to a C<0600> temporary file next to it, read back through
L<Langertha::Config/load_file> (the same checks an engine applies), then
renamed over C<$file>. Missing directories are created with mode C<0700>.
Croaks, leaving C<$file> as it was, on any failure.

=cut

# Creates the missing directories down to $dir, each 0700 whatever the umask.
sub _private_dirs {
  my ( $self, $dir ) = @_;
  my @missing;
  for ( my $walk = path($dir); !-d $walk; $walk = $walk->parent ) {
    unshift @missing, $walk;
    last if $walk->is_rootdir;
  }
  for my $new (@missing) {
    mkdir "$new" or croak "Langertha::Config::Update: cannot create $new: $!";
    chmod 0700, "$new" or croak "Langertha::Config::Update: cannot chmod $new: $!";
  }
  return;
}

__PACKAGE__->meta->make_immutable;

=seealso

=over

=item * L<Langertha::Config> - where the generated file lies

=item * L<Langertha::Config::Engine> - the schema of the file

=item * L<Langertha::ModelProbe> - the model metadata documents

=back

=cut

1;
