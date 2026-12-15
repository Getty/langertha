package Langertha::Role::OpenAPI;
# ABSTRACT: Role for APIs with OpenAPI definition
our $VERSION = '0.507';
use Moose::Role;

use Carp qw( croak );
use Langertha::Config ();
use Log::Any qw( $log );
use Module::Runtime qw( use_module );
use OpenAPI::Modern;
use Path::Tiny;
use YAML::PP;

requires qw(
  openapi_file
  generate_http_request
  url
  json
);

has openapi_operations => (
  is => 'ro',
  isa => 'HashRef',
  lazy_build => 1,
);
sub _build_openapi_operations {
  my ( $self ) = @_;
  # Fast path: the generated Langertha::Spec::* class, loaded on first use only.
  if ( my $spec_class = $self->openapi_spec_class ) {
    return use_module($spec_class)->data;
  }
  # Slow path: parse YAML + OpenAPI::Modern
  my $oam = $self->openapi;
  my $data = $oam->openapi_document->get('/');
  my %operations;
  my $paths = $data->{paths} || {};
  for my $path (keys %$paths) {
    for my $method (keys %{$paths->{$path}}) {
      next unless ref $paths->{$path}{$method} eq 'HASH';
      my $op = $paths->{$path}{$method};
      my $operation_id = $op->{operationId} or next;
      my $ct;
      if ($op->{requestBody} && $op->{requestBody}{content}) {
        $ct = 'application/json' if $op->{requestBody}{content}{'application/json'};
        $ct //= 'multipart/form-data' if $op->{requestBody}{content}{'multipart/form-data'};
      }
      $operations{$operation_id} = {
        method       => uc($method),
        path         => $path,
        defined $ct ? (content_type => $ct) : (),
      };
    }
  }
  my $server_url = $data->{servers}[0]{url} if $data->{servers};
  return { server_url => $server_url, operations => \%operations };
}

=attr openapi_operations

HashRef of pre-computed OpenAPI operation data. Contains C<server_url> and
an C<operations> sub-hash mapping each C<operationId> to its HTTP method,
path, and content type. Built lazily from the class L</openapi_spec_class>
names; without one, from the engine's C<openapi_file> through the expensive
YAML parsing / OpenAPI::Modern construction.

=cut

sub openapi_spec_class { undef }

=method openapi_spec_class

    sub openapi_spec_class { 'Langertha::Spec::OpenAI' }

The generated C<Langertha::Spec::*> class (see C<maint/generate_spec_data.pl>)
whose C<data> method holds the engine's pre-computed L</openapi_operations>.
It is loaded on first use, not when the engine compiles. Defaults to C<undef>,
which builds the operations from C<openapi_file> instead; that fallback
currently yields an empty operations table. Engines override it to name their
spec; a subclass overrides it again to swap the spec.

=cut

has openapi => (
  is => 'ro',
  lazy_build => 1,
);
sub _build_openapi {
  my ( $self ) = @_;
  my ( $format, $file ) = $self->openapi_file;
  croak "".(ref $self)." can only do format yaml for the OpenAPI spec currently" unless $format eq 'yaml';
  my $yaml = $file;
  return OpenAPI::Modern->new(
    openapi_uri => $yaml,
    openapi_schema => YAML::PP->new(boolean => 'JSON::PP')->load_string(path($yaml)->slurp_utf8),
  );
}

=attr openapi

The L<OpenAPI::Modern> instance loaded from the engine's C<openapi_file>. Built
lazily on first use. Only used as fallback when no L</openapi_spec_class> is
set, and the operations table built from it currently comes out empty. Only
YAML format OpenAPI specs are currently supported.

=cut

has supported_operations => (
  is => 'ro',
  isa => 'ArrayRef[Str]',
  lazy_build => 1,
);
sub _build_supported_operations {
  my ( $self ) = @_;
  return [];
}

=attr supported_operations

ArrayRef of C<operationId> strings that this engine instance supports. When
non-empty, only listed operations are permitted; all others croak. Defaults to
an empty ArrayRef (all operations allowed). Used to restrict engines that run in
a limited compatibility mode.

=cut

sub can_operation {
  my ( $self, $operation_id ) = @_;
  return 1 unless scalar @{$self->supported_operations} > 0;
  my %so = map { $_, 1 } @{$self->supported_operations};
  return $so{$operation_id};
}

=method can_operation

    if ($engine->can_operation('createChatCompletion')) { ... }

Returns true if the given C<$operation_id> is supported by this engine. Always
returns true when C<supported_operations> is empty (unrestricted mode).

=cut

sub get_operation {
  my ( $self, $operation_id ) = @_;
  croak "".(ref $self)." runs in compatibility mode and is unable to perform this OpenAPI operation"
    unless ($self->can_operation($operation_id));
  my $ops = $self->openapi_operations;
  my $op = $ops->{operations}{$operation_id}
    or croak "".(ref $self).": operationId '$operation_id' not found in spec";
  # The spec's server is the url of an engine that has none. A url that is
  # there but false ('' or '0' from the constructor; the environment's is
  # refused at new, k493) is unusable, never a reason to send the engine's
  # key to the spec's host (k491).
  my $url = $self->url;
  Langertha::Config->croak_at_caller( "".(ref $self)." has the url '$url', which is no url; set a url"
    . " (the OpenAPI spec's server is not used in its place)" ) if defined $url && !$url;
  $url = $ops->{server_url} unless defined $url;
  return ( $op->{method}, $url.$op->{path}, $op->{content_type} );
}

=method get_operation

    my ($method, $url, $content_type) = $engine->get_operation($operation_id);

Looks up an operation by C<$operation_id> in the OpenAPI spec and returns the
HTTP method, full URL, and content type as a three-element list. Croaks if the
operation is not in C<supported_operations>.

The URL is the operation's path on the engine's C<url>. Only an engine
without a C<url> (C<undef>) is addressed to the server the spec names. A
C<url> that is set but false (C<''> or C<0>) croaks: the request is never
sent, with the engine's key, to the spec's server in its place.
(C<LANGERTHA_ENGINE_E<lt>NAMEE<gt>_URL=0> already croaks when the engine is
built, see L<Langertha::Role::Configured/API keys>.)

=cut

sub generate_request {
  my ( $self, $operation_id, $response_call, %args ) = @_;
  my ( $method, $url, $content_type ) = $self->get_operation($operation_id);
  $log->debugf("[%s] %s %s (%s)", ref $self, $method, $url, $operation_id);
  $args{content_type} = $content_type if defined $content_type;
  return $self->generate_http_request( $method, $url, $response_call, %args );
}

=method generate_request

    my $request = $engine->generate_request($operation_id, $response_call, %args);

Generates an HTTP request for the named OpenAPI C<$operation_id>. Resolves the
method, URL, and content type from the spec, then delegates to
L<Langertha::Role::HTTP/generate_http_request>.

=cut

=seealso

=over

=item * L<Langertha::Role::HTTP> - HTTP request building (required by this role)

=item * L<Langertha::Role::Models> - Model management (typically composed alongside this role)

=item * L<OpenAPI::Modern> - OpenAPI spec handling

=back

=cut

1;
