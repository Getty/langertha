package Langertha::Engine::Cerebras;
# ABSTRACT: Cerebras Inference API
our $VERSION = '0.507';
use Moose;
use Carp qw( croak );
use Langertha::Config ();

extends 'Langertha::Engine::OpenAIBase';

with 'Langertha::Role::Tools';

=head1 SYNOPSIS

    use Langertha::Engine::Cerebras;

    my $cerebras = Langertha::Engine::Cerebras->new(
        api_key => $ENV{CEREBRAS_API_KEY},
        model   => 'gpt-oss-120b',
    );

    print $cerebras->simple_chat('Hello from Perl!');

=head1 DESCRIPTION

Provides access to Cerebras Inference, the fastest AI inference platform.
Composes L<Langertha::Role::OpenAICompatible> with Cerebras's endpoint
(C<https://api.cerebras.ai/v1>) and API key handling.

Cerebras uses custom wafer-scale chips to deliver extremely fast inference
speeds. Shared Inference serves C<gpt-oss-120b> (the default) and
C<qwen-3.8-27b>. C<zai-glm-4.7> is deprecated since 2026-08-17, and
C<gemma-4-31b> left Shared Inference on 2026-09-03 (Dedicated still offers
it).

Supports chat, streaming, and MCP tool calling. Embeddings and transcription
are not supported.

Get your API key at L<https://cloud.cerebras.ai/> and set
C<LANGERTHA_CEREBRAS_API_KEY> in your environment.

B<THIS API IS WORK IN PROGRESS>

=cut

has '+url' => (
  lazy => 1,
  default => sub { 'https://api.cerebras.ai/v1' },
);

sub _build_api_key {
  my ( $self ) = @_;
  return $self->api_key_from_env('LANGERTHA_CEREBRAS_API_KEY')
    || Langertha::Config->croak_at_caller( "".(ref $self)." requires LANGERTHA_CEREBRAS_API_KEY or api_key set" );
}

sub default_model { 'gpt-oss-120b' }

# Image inputs are base64 data URLs only
# (inference-docs.cerebras.ai/capabilities/image-inputs), karr k267.
sub _content_inline_images_only { 1 }

sub _build_supported_operations {[qw(
  createChatCompletion
)]}

# karr #148: the Cerebras API rejects a request that carries both tools and a
# structured-output response_format of EITHER type (json_object or json_schema)
# with an opaque HTTP 400. Its docs make this per-model, but every model it was
# checked against (gpt-oss-120b default, and zai-glm-4.7 before its 2026-08-17
# deprecation) rejects the combination; qwen-3.8-27b, the other Shared
# Inference model, is not separately checked. An all-models matcher (qr//)
# keeps expressing the platform-wide reality on the model-scoped exclusion seam
# (Langertha::Role::Chat) rather than risk the opaque 400 (k399). There is no
# shared gpt-oss base rule (removed k184); this all-models rule is Cerebras's only
# exclusion and refuses both json_object and json_schema alongside tools. Consulted
# by chat_f and chat_stream_realtime_f.
sub model_capability_exclusions {
  return (
    qr// => \&_exclude_tools_with_any_response_format,
  );
}

sub _exclude_tools_with_any_response_format {
  my ( $self, %request ) = @_;
  my $rf   = $request{response_format};
  my $type = ( ref $rf eq 'HASH' ) ? ( $rf->{type} // '' ) : '';
  return unless $request{has_tools}
    && ( $type eq 'json_object' || $type eq 'json_schema' );
  croak "".(ref $self)." cannot combine tools and response_format in one "
    ."request: the Cerebras API rejects this combination with HTTP 400. Send "
    ."tools or response_format, not both (run the tools first, then a second "
    ."structured-output turn).";
}

# image_input (k266, ADR 0019 k266 Update): only the vision models take image
# input (inference-docs.cerebras.ai/capabilities/image-inputs, public preview,
# base64 PNG/JPEG only -- URL images are inlined by _content_inline_images_only;
# llm-advisor, docs only, 2026-09-25). The catch-all first row clears the flag,
# so the default gpt-oss-120b and unknown ids make no claim. gemma-4-31b left
# Shared Inference on 2026-09-03 but Dedicated still serves it, so it stays
# in the allowlist (k399).
sub model_capability_corrections {
  return (
    qr/\A/                                          => { image_input => 0 },
    qr/\A(?:qwen-3\.8-27b|gemma-4-31b|kimi-k2\.7-code)/ => { image_input => 1 },
  );
}

__PACKAGE__->meta->make_immutable;

=seealso

=over

=item * L<https://status.cerebras.ai/> - Cerebras service status

=item * L<https://inference-docs.cerebras.ai/> - Cerebras Inference documentation

=item * L<Langertha::Role::OpenAICompatible> - OpenAI API format role

=back

=cut

1;
