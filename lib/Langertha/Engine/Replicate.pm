package Langertha::Engine::Replicate;
# ABSTRACT: Replicate API
our $VERSION = '0.507';
use Moose;
use Carp qw( croak );
use Langertha::Config ();

extends 'Langertha::Engine::OpenAIBase';

with 'Langertha::Role::Tools';

=head1 SYNOPSIS

    use Langertha::Engine::Replicate;

    my $replicate = Langertha::Engine::Replicate->new(
        api_key => $ENV{REPLICATE_API_TOKEN},
        model   => 'meta/llama-4-maverick',
    );

    print $replicate->simple_chat('Hello from Perl!');

    # Streaming
    $replicate->simple_chat_stream(sub {
        print shift->content;
    }, 'Write a Perl haiku');

=head1 DESCRIPTION

Replicate hosts thousands of open-source models with pay-per-use pricing.
This engine speaks the OpenAI C</chat/completions> wire format and, by
default, POSTs to C<https://api.replicate.com/v1/chat/completions>.

B<Unverified against the hosted API.> Replicate's official OpenAPI document
(C<https://api.replicate.com/openapi.json>, checked 2026-09-25) lists no
C</chat/completions> path, only C</predictions>, C</models/{owner}/{name}/predictions>,
C</deployments/...> and similar, and its documentation index
(C<https://replicate.com/docs/llms.txt>) has no OpenAI-compatibility page. The
OpenAI-compatible examples on Replicate model pages are for a Cog container run
locally. The project has no Replicate key, so whether the hosted endpoint
answers has never been tested. To talk to a locally run Cog container or an
OpenAI-compatible proxy in front of Replicate, set C<url> to that server's
base URL (for example C<http://localhost:5000/v1>).

Model names use C<owner/model> format (e.g., C<meta/llama-4-maverick>,
C<meta/llama-4-scout>). No default model is set; C<model> must be specified
explicitly.

Chat, streaming, and MCP tool calling use the OpenAI wire format as above.
Embeddings and transcription are not supported through this interface.

Get your API token at L<https://replicate.com/account/api-tokens> and set
C<LANGERTHA_REPLICATE_API_KEY> in your environment.

B<THIS API IS WORK IN PROGRESS>

=cut

has '+url' => (
  lazy => 1,
  default => sub { 'https://api.replicate.com/v1' },
);

sub _build_api_key {
  my ( $self ) = @_;
  return $self->api_key_from_env('LANGERTHA_REPLICATE_API_KEY')
    || Langertha::Config->croak_at_caller( "".(ref $self)." requires LANGERTHA_REPLICATE_API_KEY or api_key set" );
}

sub default_model { croak "".(ref $_[0])." requires model to be set" }

sub _build_supported_operations {[qw(
  createChatCompletion
)]}

# Replicate's OpenAPI (api.replicate.com/openapi.json) has no chat/completions
# path, so nothing documents parallel_tool_calls: clear parallel_tool_use
# (karr k242, docs only; the endpoint question itself is karr k243).
around engine_capabilities => sub {
  my ( $orig, $self, @rest ) = @_;
  my $caps = $self->$orig(@rest);
  delete $caps->{parallel_tool_use};
  return $caps;
};

# image_input (k266, ADR 0019): a gateway: the model behind it is unknown to the
# client, so no claim. A layer-3 catch-all, not a layer-2
# clear: the wire carries images, so a configuration file that knows the
# model can claim it (k446, Q46).
sub model_capability_corrections {
  return ( qr/\A/ => { image_input => 0 } );
}

# Neither documented (no chat/completions in the OpenAPI document) nor
# tested (no key, karr k243), see VERIFICATION.
sub builtin_verification_level { 'unverified' }

=head1 VERIFICATION

This engine is B<unverified>: Replicate's own API documentation does not
describe the C</chat/completions> endpoint it talks to, and the project has no
key to test it (see L</DESCRIPTION>).
L<Langertha::Role::Configured/verification_level> answers C<unverified>; a
C<verification> value in the engine's configuration file changes that.

=cut

__PACKAGE__->meta->make_immutable;

=seealso

=over

=item * L<https://www.replicatestatus.com/> - Replicate service status

=item * L<https://replicate.com/explore> - Browse available models

=item * L<Langertha::Role::OpenAICompatible> - OpenAI API format role

=back

=cut

1;
