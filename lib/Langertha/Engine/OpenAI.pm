package Langertha::Engine::OpenAI;
# ABSTRACT: OpenAI API
our $VERSION = '0.507';
use Moose;
use Langertha::Config ();
use Langertha::Engine::TranscriptionBase;
use Langertha::Reasoning::Profile;
use Langertha::ToolChoice;

extends 'Langertha::Engine::OpenAIBase';

# StreamUsage: stream_options.include_usage is in the chat completions API
# reference (ADR 0038).
with map { 'Langertha::Role::'.$_ } qw(
  Embedding
  Transcription
  ImageGeneration
  Tools
  StreamUsage
);

=head1 SYNOPSIS

    use Langertha::Engine::OpenAI;

    my $openai = Langertha::Engine::OpenAI->new(
        api_key      => $ENV{OPENAI_API_KEY},
        model        => 'gpt-5.6-terra',
        system_prompt => 'You are a helpful assistant',
        temperature  => 0.7,
    );

    my $response = $openai->simple_chat('Say something nice');
    print $response;

    # Embeddings
    my $vector = $openai->simple_embedding('Some text to embed');

    # Transcription (Whisper)
    my $text = $openai->simple_transcription('/path/to/audio.mp3');

    # Async with Future::AsyncAwait
    use Future::AsyncAwait;

    async sub ask_gpt {
        my $response = await $openai->simple_chat_f('What is Perl?');
        say $response;
        my $vector = await $openai->simple_embedding_f('Some text to embed');
    }

=head1 DESCRIPTION

Provides access to OpenAI's APIs, including GPT models, embeddings, and
Whisper transcription. Composes L<Langertha::Role::OpenAICompatible> for the
standard OpenAI API format.

Popular models: C<gpt-6-astra> (GPT-6 flagship — 1.05M-token context, 128K max
output, text+image input, knowledge cutoff 2026-04-30), C<gpt-5.6-terra>
(default, balances intelligence and cost — the GPT-5.6 successor of the former
mini tier), C<gpt-5.6> (Sol, frontier), C<gpt-5.6-luna> (cost-sensitive,
successor of the former nano tier), C<text-embedding-3-large> (embeddings),
C<gpt-transcribe> (transcription, default), C<gpt-image-2.6-flare> (image
generation, default; C<gpt-image-2> is shut down on 2027-02-10).

The non-reasoning chat models (C<gpt-4*>, C<gpt-3.5*>, C<chatgpt-*>,
C<gpt-5-chat-latest> and the C<gpt-5.N-chat> ids) take no reasoning effort:
C<< supports('reasoning_effort') >> is false for them and a configured
C<reasoning_effort> is left out of the request without a warning, as are
C<thinking_enabled> and C<thinking_budget>. L<Langertha::Engine::OpenAIResponses>
inherits this.

=head2 Tools on the gpt-6 models

Chat Completions limits function calling on part of the gpt-6 generation, so
this engine refuses such a request with a croak before it is sent, rather than
passing on the provider's HTTP 400. It never changes the reasoning effort for
you.

=over 4

=item * C<gpt-6-astra> and C<gpt-6.1-sol> do no function calling on Chat
Completions. A request with C<tools> croaks; use
L<Langertha::Engine::OpenAIResponses> for tools on these models. This engine
does not claim C<tools_native>, the C<tool_choice_*> flags or
C<parallel_tool_use> for them (L<Langertha::Engine::OpenAIResponses> does), so
C<chat_f> sends a forced named tool as a C<json_schema> C<response_format>
with a synthetic tool call, and a C<tool_choice> of C<none> withholds the
tools instead of croaking. A configuration rule that claims C<tools_native>
back for such a model (a proxy that takes tools there, see
L<Langertha::Manual::Configuration/capabilities>) lifts the croak: the tools
are sent.

=item * C<gpt-6-luna> and C<gpt-6-sol> do function calling on Chat Completions
only at C<reasoning_effort> C<none>. A request with C<tools> croaks unless its
effort resolves to C<none>: a per-request C<reasoning_effort> (C<chat_f>)
beats the engine's, and C<< thinking_enabled =E<gt> 0 >> counts as C<none>.
B<No effort at all also croaks>: the model's server default then applies, and
that default reasons. Set C<< reasoning_effort =E<gt> 'none' >> on the engine
or per request, or use L<Langertha::Engine::OpenAIResponses> for tools at
another effort.

=back

The check sits in L<Langertha::Role::OpenAICompatible/chat_request> and
L<Langertha::Role::OpenAICompatible/chat_stream_request>, so it covers
C<chat_f>, C<chat_stream_realtime_f> and the C<chat_with_tools_f> loop alike.
Only a non-empty C<tools> list counts. The check matches the base model id and
a dated snapshot of it (C<gpt-6-sol-2026-12-01>), not other variants. It
follows C<chat_model>: a per-request C<model> that the check treats
differently is named in the warning of
L<Langertha::Role::Chat/warn_model_override>.
L<Langertha::Engine::OpenAIResponses> is not affected. These limits come from OpenAI's documentation (checked
2026-12-09) and are not verified against the live API. In particular, it is
unverified whether tools without an explicit effort are really rejected on
C<gpt-6-luna> / C<gpt-6-sol>, and whether C<max> is accepted only on the
Responses API there. On these two models Langertha sends C<max> only on the
Responses API.

Dynamic model listing is supported via L<Langertha::Role::Models/list_models>.
Results are cached for C<models_cache_ttl> seconds (default: 3600).

Get your API key at L<https://platform.openai.com/> and set
C<LANGERTHA_OPENAI_API_KEY> in your environment.

B<THIS API IS WORK IN PROGRESS>

=cut

has compatibility_for_engine => (
  is => 'ro',
  predicate => 'has_compatibility_for_engine',
);

=attr compatibility_for_engine

Optional identifier of the engine this instance is acting as a compatibility
shim for. Used internally when one engine is accessed via another's OpenAI
endpoint.

=cut

has '+url' => (
  lazy => 1,
  default => sub { 'https://api.openai.com/v1' },
);

sub _build_api_key {
  my ( $self ) = @_;
  return $self->api_key_from_env('LANGERTHA_OPENAI_API_KEY')
    || Langertha::Config->croak_at_caller( "".(ref $self)." requires LANGERTHA_OPENAI_API_KEY or api_key set" );
}

sub default_model { 'gpt-5.6-terra' }

# OpenAI removes whisper-1 on 2027-02-26; its successor gpt-transcribe exists
# only on OpenAI, so only this engine (and its whisper handle) defaults to it
# (k308, k313).
sub default_transcription_model { 'gpt-transcribe' }

# image_input (k266, ADR 0019 k266 Update): every modern OpenAI chat model is a
# vision model (llm-advisor, docs only, 2026-09-25), so the family keeps the
# role-derived flag and only the text-only legacy / non-chat ids clear it.
# OpenAIResponses inherits this table.
sub model_capability_corrections {
  my ( $self ) = @_;
  return (
    qr/\A(?:gpt-3\.5|o1-mini|o3-mini|text-embedding|whisper|tts-|dall-e|gpt-image|gpt-realtime|gpt-audio)/
                                                     => { image_input => 0 },
    qr/-(?:audio|realtime|transcribe|tts)(?:-|\z)/   => { image_input => 0 },
    'gpt-4'                                          => { image_input => 0 },
    qr/\Agpt-4-0(?:314|613)/                         => { image_input => 0 },
    qr/\Agpt-4-32k/                                  => { image_input => 0 },
    qr/\Agpt-4-(?:\d{4}-preview|turbo-preview)\z/    => { image_input => 0 },
    qr/\Ao1-preview/                                 => { image_input => 0 },
    qr/\Agpt-oss/                                    => { image_input => 0 },
    qr/\A(?:davinci|babbage)/                        => { image_input => 0 },
    # reasoning_effort (k462): the non-reasoning chat models reject the field
    # ("400 Unsupported parameter: 'reasoning.effort' is not supported with this
    # model"; OpenAI docs, llm-advisor 2026-12-10, not live-verified), so a
    # configured effort is dropped silently through the reasoning_kwargs_for
    # gate, as on MiniMax / Kimi K2. Same set the Reasoning::Profile
    # classifies non-reasoning (ADR 0023): gpt-4* (gpt-4o, gpt-4.1, gpt-4-turbo),
    # gpt-3.5*, chatgpt-*, and the gpt-5-chat / single-digit gpt-5.N-chat
    # carve-outs. A multi-digit gpt-5.NN-chat stays an unknown id (k196 guard).
    qr/\A(?:gpt-4|gpt-3\.5|chatgpt-|gpt-5(?:\.\d)?-chat)/ => { reasoning_effort => 0 },
    # Tools (k392): gpt-6-astra and gpt-6.1-sol do no function calling on Chat
    # Completions (OpenAI docs, llm-advisor 2026-12-09, not live-verified), so
    # every tools request croaks there (_chat_completions_tools_refusal) and the
    # flags are not claimed. OpenAIResponses claims them back for the same ids,
    # its wire is where these models do tools. gpt-6-luna / gpt-6-sol keep the
    # flags: their limit depends on the effort, which a flag cannot carry.
    $self->_no_chat_completions_tools_models => { map { $_ => 0 } $self->_chat_completions_tool_caps },
  );
}

# The model ids that do no function calling on Chat Completions (k392): the
# base id plus an optional dated snapshot, nothing else -- an undocumented
# variant (gpt-6-astra-pro) stays an unknown id. Shared by the layer-3 row
# above, the guard and OpenAIResponses' claim-back.
sub _no_chat_completions_tools_models { qr/\Agpt-6(?:-astra|\.1-sol)(?:-\d{4}-\d{2}-\d{2})?\z/ }

# The model ids that do function calling on Chat Completions only at
# reasoning_effort 'none' (k392); the same id shape as the
# Langertha::Reasoning::Profile row that gives them 'none'.
sub _chat_completions_tools_at_none_models { qr/\Agpt-6-(?:luna|sol)(?:-\d{4}-\d{2}-\d{2})?\z/ }

# The capability flags a tools request needs (the Role::Tools set plus
# parallel_tool_use, whose parallel_tool_calls needs a tools list too).
sub _chat_completions_tool_caps {
  return qw( tools_native tool_choice_auto tool_choice_any tool_choice_none tool_choice_named
    parallel_tool_use );
}

# The completion-length body key diverges by OpenAI model within the shared
# openai wire format: the gpt-5.x and gpt-6 reasoning lines dropped max_tokens
# entirely — gpt-5.x verified live 2026-08-13 (gpt-5.1 / gpt-5.6-terra reject it
# with HTTP 400 "Use 'max_completion_tokens' instead"); gpt-6 confirmed against
# the Chat Completions API reference (max_tokens "is now deprecated in favor of
# max_completion_tokens, and is not compatible with o-series models", extended
# to the gpt-5 / gpt-6 reasoning family — developers.openai.com, 2026-09-14) —
# while gpt-4.x / gpt-4o still accept it. Match the gpt-5 and gpt-6 families by
# anchored prefix, so gpt-5, gpt-5.1, gpt-5.6-*, gpt-6-astra etc. all hit the
# new key; unknown future ids keep the old key (the safe default for every
# other engine in the OpenAI-compatible family).
sub _max_tokens_key {
  my ( $self ) = @_;
  my $model = $self->can('chat_model') ? ( $self->chat_model // '' ) : '';
  return $model =~ /\Agpt-[56]/ ? 'max_completion_tokens' : 'max_tokens';
}

# k155: OpenAI reasoning models 400 on a non-default temperature while reasoning
# is active -- "Unsupported value: 'temperature' does not support 0.7 with this
# model. Only the default (1) value is supported." (live-verified 2026-09-17
# against /v1/chat/completions on gpt-5.6-terra + gpt-5.6). The rejection is
# EFFORT-AWARE, not a flat per-model capability clear: at reasoning_effort=none
# (where the model accepts it) the same call returns 200, so clearing the
# temperature capability wholesale would wrongly drop the valid effort=none path.
# It also fires on the NO-EFFORT path for a model whose server-side default effort
# is a reasoning level -- so this predicate resolves the effort INCLUDING that
# default, via the Profile's default_reasoning_off signal (k185): the
# gpt-5.1/5.2/5.4 line defaults to reasoning-OFF (reasoning_tokens=0 with no
# effort) and keeps a non-default temperature there, while gpt-5.5/5.6, gpt-6, the
# o-series and legacy gpt-5 default to reasoning-ON. It is consumed READ-ONLY by
# the shared _temperature_kwargs gate in Role::OpenAICompatible /
# Role::ResponsesCompatible; OpenAIResponses inherits it and runs on the
# 'responses' wire. Non-reasoning OpenAI models (gpt-4o, gpt-4.1, gpt-5-chat,
# gpt-5.N-chat, any unknown id) are classified by the Profile and keep their
# temperature; every other OpenAI-compatible engine never reaches this predicate
# (they do not define it).
sub _temperature_rejected_by_reasoning {
  my ( $self, $controls ) = @_;
  my $model = $self->can('chat_model') ? ( $self->chat_model // '' ) : '';
  # The engine's profile: a configuration file's reasoning_profiles rule
  # can make a model a reasoning model here (k446).
  my $profile = $self->_reasoning_profile_of($model);
  # Which OpenAI models HAVE reasoning (and thus can reject temperature) is
  # Profile wire-truth (karr k186, ADR 0023): the o-series, gpt-5 / gpt-5.N
  # except every -chat id, and gpt-6. Non-reasoning models and unknown ids are
  # classified non-reasoning there, so their temperature is kept.
  return 0 unless $profile->is_reasoning_model;
  # Resolved reasoning effort: a per-request control (chat_f, karr #46) beats the
  # engine attribute; neither set means the model's server-side default applies.
  # Resolved by the same layering the serializer uses, so an off switch
  # (thinking_enabled => 0, karr k382) reads as effort 'none' here too.
  return $self->_reasoning_active_at( $profile, $self->_resolved_reasoning_effort($controls) );
}

# The reasoning effort a request resolves to, or undef when neither the request
# nor the engine sets one (the model's server-side default then applies). Shared
# by the temperature gate (ADR 0025) and the Chat Completions tools guard
# (k392), so both read the same effort the serializer is handed.
sub _resolved_reasoning_effort {
  my ( $self, $controls ) = @_;
  my %reasoning = $self->_reasoning_controls_for( %{ $controls // {} } );
  return $reasoning{effort};
}

# Whether reasoning is active on $profile's model at the resolved $effort
# (undef = the server default). Shared by the temperature gate (ADR 0025) and
# the tools guard (k392).
sub _reasoning_active_at {
  my ( $self, $profile, $effort ) = @_;
  # No explicit effort: the model's server-side default effort applies. For most
  # reasoning models that default is a reasoning level (temperature rejected), but
  # the gpt-5.1/5.2/5.4 line defaults to reasoning-OFF, so a non-default
  # temperature is honored there. The Profile carries which is which
  # (default_reasoning_off, ADR 0023 wire-truth; live k185 2026-09-19).
  if ( !defined $effort ) {
    return 0 if $profile->default_reasoning_off;
    return 1;
  }
  # Explicit effort=none disables reasoning (temperature accepted) only where the
  # model's wire actually accepts 'none' as the disable value -- a read-only
  # consult of the same Langertha::Reasoning::Profile effort table the serializer
  # uses (ADR 0023). A model that cannot be disabled (gpt-6-astra; gpt-6-luna /
  # gpt-6-sol take none since k392) drops a 'none' effort
  # server-side and keeps reasoning on, so temperature stays rejected there.
  if ( $effort eq 'none' ) {
    return 0 if $profile->effort_accepted_on( $self->reasoning_wire_format, 'none' );
  }
  return 1;
}

# k392: Chat Completions function calling on the gpt-6 generation (OpenAI
# reasoning guide, llm-advisor 2026-11-06, re-validated 2026-12-09;
# documentation-derived, NOT live-verified). gpt-6-astra and gpt-6.1-sol do no
# function calling on Chat Completions -- tools need the Responses API.
# gpt-6-luna and gpt-6-sol do it only at reasoning_effort 'none'. Both croak
# before the request instead of the provider's 400; the effort is never forced
# to 'none' on the caller's behalf.
#
# The guard wraps the two OpenAICompatible request builders, because they are
# the one place every tools request of this engine passes: chat_f and
# chat_stream_realtime_f build through them, and so does the chat_with_tools_f
# loop (build_tool_chat_request), which never consults the ADR 0024 exclusion
# rules -- and those rules do not see the resolved effort either. It holds for
# the `openai` tool wire only: on `hermes` the tools ride the prompt, and
# OpenAIResponses (which inherits from this class) builds its requests in
# Role::ResponsesCompatible. Only a non-empty `tools` list counts (an empty one
# puts no tool on the wire), as in Role::Chat::_chat_tools_requested.
#
# The luna/sol effort is resolved like the temperature gate's (ADR 0025): a
# per-request control beats the engine attribute, thinking_enabled => 0 reads
# as 'none', and no effort means the server default, which their profile row
# counts as reasoning -- so tools without an explicit 'none' croak too. Whether
# the server really rejects that case is not live-verified.
around [qw( chat_request chat_stream_request )] => sub {
  my ( $orig, $self, $messages, %extra ) = @_;
  $self->_check_chat_completions_tools( \%extra );
  return $self->$orig( $messages, %extra );
};

sub _check_chat_completions_tools {
  my ( $self, $extra ) = @_;
  my $refusal = $self->_chat_completions_tools_refusal(
    $extra->{tools}, $extra->{tool_choice}, $extra->{controls} ) // return;
  Langertha::Config->croak_at_caller($refusal);
}

# The guard's decision: the croak text when this engine refuses a Chat
# Completions request with $tools (and $tool_choice, under the per-request
# $controls) for its chat_model, else undef. Read-only, so the k247 override
# warning can compare it for another model (_model_scoped_wire_decisions).
sub _chat_completions_tools_refusal {
  my ( $self, $tools, $tool_choice, $controls ) = @_;
  return unless $self->tool_wire_format eq 'openai';
  return unless ref $tools eq 'ARRAY' && @$tools;
  my $model = $self->chat_model // '';
  if ( $model =~ $self->_no_chat_completions_tools_models ) {
    # The capability decides, not the id alone: a configuration rule that
    # claims tools_native back (a proxy or deployment that takes tools there,
    # ADR 0043) is honoured, so supports() and the guard never disagree.
    return if $self->supports('tools_native');
    # A tool_choice 'none' this model does not support (the layer-3 row clears
    # it) withholds the tools in Role::ChatControls::gate_tool_choice, which the
    # builder runs after this guard -- so no tool reaches the wire.
    my $tc = defined $tool_choice ? Langertha::ToolChoice->from_hash($tool_choice) : undef;
    return if $tc && $tc->type eq 'none' && !$self->supports('tool_choice_none');
    return "".( ref $self ).": model '".$model."' does no function calling on Chat "
      . "Completions (OpenAI: tools on this model need the Responses API); use "
      . "Langertha::Engine::OpenAIResponses for tools";
  }
  return unless $model =~ $self->_chat_completions_tools_at_none_models;
  my $effort = $self->_resolved_reasoning_effort($controls);
  return unless $self->_reasoning_active_at( $self->_reasoning_profile_of($model), $effort );
  my $resolved = defined $effort ? "reasoning_effort '".$effort."'"
    : "no reasoning_effort (the model's server default reasons)";
  return "".( ref $self ).": model '".$model."' does function calling on Chat "
    . "Completions only at reasoning_effort 'none', and this request has ".$resolved
    . "; pass reasoning_effort => 'none' (on the engine or per request), or use "
    . "Langertha::Engine::OpenAIResponses for tools";
}

# The guard follows chat_model like every model-scoped wire decision, so a
# per-request `model` it would treat differently is named by
# Role::Chat::warn_model_override (k247). $opts are the request's options;
# its reasoning controls sit there under their own names.
around _model_scoped_wire_decisions => sub {
  my ( $orig, $self, $features, $opts, @rest ) = @_;
  my %decision = $self->$orig( $features, $opts, @rest );
  $decision{'Chat Completions tools guard'} = defined $self->_chat_completions_tools_refusal(
    $opts->{tools}, $opts->{tool_choice}, $opts ) ? 1 : 0
      if $features->{tools} && ref $opts eq 'HASH';
  return %decision;
};

has whisper => (
  is => 'ro',
  isa => 'Langertha::Engine::TranscriptionBase',
  lazy_build => 1,
);

sub _build_whisper {
  my ($self) = @_;
  # Same settings as $self->simple_transcription would use. -- karr k293
  return Langertha::Engine::TranscriptionBase->new(
    api_key             => $self->api_key,
    url                 => $self->url,
    transcription_model => $self->transcription_model,
    user_agent_agent    => $self->user_agent_agent,
    $self->has_user_agent_timeout ? ( user_agent_timeout => $self->user_agent_timeout ) : (),
    defined $self->connect_address ? ( connect_address => $self->connect_address ) : (),
    error_class         => $self->error_class,
  );
}

=attr whisper

Lazy-built L<Langertha::Engine::TranscriptionBase> instance bound to
this engine's C<api_key>, C<url>, C<transcription_model> (C<gpt-transcribe>
unless set), C<user_agent_agent>, C<user_agent_timeout> and
L<Langertha::Role::HTTP/connect_address>, so it
transcribes exactly as C<< $openai->simple_transcription >> does.
Useful when you have an OpenAI engine handy and want a focused
transcription handle without re-stating credentials:

    my $text = $openai->whisper->simple_transcription('/path/audio.mp3');

The transcription engine is fully independent: configure it directly
(C<temperature>, C<language>, etc.) via the returned object, or
construct your own L<Langertha::Engine::TranscriptionBase> if you need
a different model or endpoint.

=cut

__PACKAGE__->meta->make_immutable;

=seealso

=over

=item * L<https://status.openai.com/> - OpenAI service status

=item * L<https://platform.openai.com/docs> - Official OpenAI documentation

=item * L<Langertha::Role::OpenAICompatible> - OpenAI API format role composed by this engine

=item * L<Langertha::Role::Tools> - MCP tool calling interface

=item * L<Langertha::Engine::DeepSeek> - DeepSeek (via OpenAICompatible role)

=item * L<Langertha::Engine::Groq> - Groq (via OpenAICompatible role)

=item * L<Langertha::Engine::Mistral> - Mistral (via OpenAICompatible role)

=item * L<Langertha::Engine::vLLM> - vLLM inference server (via OpenAICompatible role)

=item * L<Langertha::Engine::NousResearch> - Nous Research (via OpenAICompatible role)

=item * L<Langertha::Engine::Perplexity> - Perplexity Sonar (via OpenAICompatible role)

=back

=cut

1;
