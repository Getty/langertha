package Langertha::Engine::HuggingFace;
# ABSTRACT: HuggingFace Inference Providers API
our $VERSION = '0.507';
use Moose;
use Carp qw( croak );
use Langertha::Config ();
use Langertha::Request::HTTP;
use URI;

extends 'Langertha::Engine::OpenAIBase';

# StreamUsage: the chat-completion task specification lists
# stream_options.include_usage (ADR 0038).
with 'Langertha::Role::Tools', 'Langertha::Role::StreamUsage';

=head1 SYNOPSIS

    use Langertha::Engine::HuggingFace;

    my $hf = Langertha::Engine::HuggingFace->new(
        api_key => $ENV{HF_TOKEN},
        model   => 'Qwen/Qwen2.5-7B-Instruct',
    );

    print $hf->simple_chat('Hello from Perl!');

    # Access many models through one API
    my $llama = Langertha::Engine::HuggingFace->new(
        api_key => $ENV{HF_TOKEN},
        model   => 'meta-llama/Llama-3.3-70B-Instruct',
    );

=head1 DESCRIPTION

Provides access to HuggingFace Inference Providers, a unified API gateway
for open-source models hosted on the HuggingFace Hub. The endpoint at
C<https://router.huggingface.co/v1> is 100% OpenAI-compatible.

Model names use C<org/model> format (e.g., C<Qwen/Qwen2.5-7B-Instruct>,
C<meta-llama/Llama-3.3-70B-Instruct>). No default model is set;
C<model> must be specified explicitly.

Supports chat, streaming, and MCP tool calling. Embeddings and transcription
are not supported.

Get your API token at L<https://huggingface.co/settings/tokens> and set
C<LANGERTHA_HUGGINGFACE_API_KEY> in your environment.

B<THIS API IS WORK IN PROGRESS>

=cut

has '+url' => (
  lazy => 1,
  default => sub { 'https://router.huggingface.co/v1' },
);

sub _build_api_key {
  my ( $self ) = @_;
  return $self->api_key_from_env('LANGERTHA_HUGGINGFACE_API_KEY')
    || Langertha::Config->croak_at_caller( "".(ref $self)." requires LANGERTHA_HUGGINGFACE_API_KEY or api_key set" );
}

sub default_model { croak "".(ref $_[0])." requires model to be set" }

sub _build_supported_operations {[qw(
  createChatCompletion
)]}

# The router's chat-completion spec lists tools / tool_choice / tool_prompt but
# not parallel_tool_calls; whether a backend provider honors it varies. Clear
# parallel_tool_use (the flag means the wire documents the field); the raw
# parallel_tool_calls kwarg still reaches a backend that honors it
# (karr k242, docs only).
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

has hub_url => (
  is => 'ro',
  isa => 'Str',
  default => sub { 'https://huggingface.co' },
);

=attr hub_url

Base URL for the HuggingFace Hub API. Default: C<https://huggingface.co>.
Used by C<list_models> to query available inference models.

The Hub listing is public. The engine's C<api_key> goes along to it only when
the engine talks to the built-in router (C<https://router.huggingface.co/v1>,
compared after canonicalization) or when you pass C<hub_url> yourself. With a
C<url> elsewhere - passed to the constructor, from
C<LANGERTHA_ENGINE_HUGGINGFACE_URL> or C<engine.base_url> - the key was named
for that url, and the listing goes to the Hub without C<Authorization> (the
key is not even read).

=cut

# Whether the caller passed hub_url (BUILDARGS sets it, whatever the caller
# put here): a hub the caller named may get the key (k492).
has _hub_url_given => ( is => 'ro', isa => 'Bool', default => 0 );

around BUILDARGS => sub {
  my ( $orig, $class, @args ) = @_;
  my $args = $class->$orig(@args);
  $args->{_hub_url_given} = exists $args->{hub_url} ? 1 : 0;
  return $args;
};

# The key goes to the Hub only with the built-in router, whose key is a
# huggingface.co token, or to a hub_url the caller named. A url elsewhere was
# given its key, not the Hub (k492).
sub _hub_gets_key {
  my ( $self ) = @_;
  return 1 if $self->_hub_url_given;
  return $self->_canonical_url( $self->url ) eq $self->_canonical_url( $self->builtin_url ) ? 1 : 0;
}

sub list_models_request {
  my ($self, %opts) = @_;
  my $url = URI->new($self->hub_url.'/api/models');
  my %params = (
    inference_provider => $opts{inference_provider} // 'all',
    pipeline_tag => $opts{pipeline_tag} // 'text-generation',
    limit => $opts{limit} // 50,
    $opts{search} ? (search => $opts{search}) : (),
    'expand[]' => 'inferenceProviderMapping',
  );
  $url->query_form(%params);
  my $response_call = sub { $self->list_models_response(shift, %opts) };
  return $self->generate_http_request( GET => $url->as_string, $response_call ) if $self->_hub_gets_key;
  # The public listing: built without update_request, so no Authorization and
  # no read of a key a moved url may withhold. hub_url is the default here.
  return Langertha::Request::HTTP->new(
    http           => [ GET => $url->as_string ],
    request_source => $self,
    response_call  => $response_call,
  );
}

=method list_models_request

    my $request = $engine->list_models_request(%opts);

Generates an HTTP GET request for the HuggingFace Hub API models
endpoint with inference provider filtering. Accepts options:
C<search>, C<pipeline_tag> (default: C<text-generation>),
C<inference_provider> (default: C<all>), C<limit> (default: 50).
It carries the engine's key only where L</hub_url> says.

=cut

sub list_models_response {
  my ($self, $response, %opts) = @_;
  my $data = $self->parse_response($response);
  return $data;
}

=method list_models_response

    my $models = $engine->list_models_response($http_response);

Parses the Hub API response. Returns an ArrayRef of model objects
with C<id>, C<pipeline_tag>, C<inferenceProviderMapping>, etc.

=cut

sub list_models {
  my ($self, %opts) = @_;

  # Check cache unless force_refresh or search (searches are not cached)
  unless ($opts{force_refresh} || $opts{search}) {
    my $cache = $self->_models_cache;
    if ($cache->{timestamp} && time - $cache->{timestamp} < $self->models_cache_ttl) {
      return $opts{full} ? $cache->{models} : $cache->{model_ids};
    }
  }

  my $request = $self->list_models_request(%opts);
  my $response = $self->user_agent->request($request);
  my $models = $request->response_call->($response);

  my @model_ids = map { $_->{id} } @$models;

  # Only cache non-search results
  unless ($opts{search}) {
    $self->_models_cache({
      timestamp => time,
      models => $models,
      model_ids => \@model_ids,
    });
  }

  return $opts{full} ? $models : \@model_ids;
}

=method list_models

    # All text-generation models with inference providers
    my $ids = $hf->list_models;

    # Search for specific models
    my $ids = $hf->list_models(search => 'llama');

    # Filter by pipeline tag
    my $ids = $hf->list_models(pipeline_tag => 'text-to-image');

    # Full model objects with provider details
    my $models = $hf->list_models(full => 1);

Queries the HuggingFace Hub API for models available via inference
providers. Only returns models that have at least one active inference
provider. Results are cached for C<models_cache_ttl> seconds (search
results are not cached).

=cut

__PACKAGE__->meta->make_immutable;

=seealso

=over

=item * L<https://huggingface.co/docs/inference-providers/index> - HuggingFace Inference Providers docs

=item * L<https://huggingface.co/models> - Browse available models

=item * L<https://status.huggingface.co/> - HuggingFace service status

=item * L<Langertha::Role::OpenAICompatible> - OpenAI API format role

=back

=cut

1;
