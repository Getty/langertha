package Langertha::Role::Configured;
# ABSTRACT: Engine configuration from files and the environment
our $VERSION = '0.507';
use Moose::Role;
use URI;
use Langertha::Config;
use Langertha::Config::Engine;
use Langertha::Manifest::Builder;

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
L<Langertha::Role::StaticModels>), C<capabilities>,
C<reasoning_profiles>, C<learned> (provider facts, see
L<Langertha::Role::Capabilities/engine_capabilities>), C<verification> (see
L</verification_level>), C<engine.base_url> (the url when neither the
constructor nor C<LANGERTHA_ENGINE_E<lt>NAMEE<gt>_URL> sets one; only in the
hand-written file, a generated file with an C<engine> section is refused),
C<engine.dialect> (checked: a file for another wire makes C<new> croak),
C<LANGERTHA_ENGINE_E<lt>NAMEE<gt>_URL> and
C<LANGERTHA_ENGINE_E<lt>NAMEE<gt>_API_KEY>; for a config-only engine
(L<Langertha/Config-only engines>) also C<extends> (must name its base) and
C<provider_name> (see L</configured_provider_name>). For an engine with a
class of its own C<extends> and C<provider_name> have no effect. The other
keys of the file (C<engine.auth>, C<models>) are validated and have no effect
yet.

=head2 Capability rules

The C<capabilities> rules follow the engine's own per-model table
(L<Langertha::Role::Capabilities/model_capability_corrections>); the later
matching rule wins, so a rule of the hand file beats one of the generated
file, which beats the engine's own.

To add or correct the rule for one model, use C<+capabilities>. A B<bare>
C<capabilities:> replaces B<every> built-in
per-model capability rule of that engine, not only the ones for the models
it names - including the rules that switch features per model generation
(Gemini's C<thinking_budget>, C<reasoning_effort> and C<cached_content> per
generation, Anthropic's forced-tool and C<temperature> rules, every
C<image_input> allowlist). Every model then gets the flags of the composed
roles plus what the file's own rules say. No warning is given for the bare
form. That includes the no-claim rows of the self-hosted engines and
gateways (vLLM, VLLMHook, SGLang, HuggingFace, Replicate, NousResearch,
AKIAnthropic, and the probing ones such as Ollama, LlamaCpp, LM Studio and
OpenRouter): their C<image_input> is a catch-all built-in row, so after a
bare C<capabilities:> they claim C<image_input> for B<every> model (see
L<Langertha::Role::ImageInput>). To claim it for the models you know, write
C<+capabilities>.

C<-capabilities> drops the rules named by their C<match>
string: an engine's exact-id rule by the id, a C<qr//> rule as C</pattern/>
followed by its flags (C</pattern/i>), see
L<Langertha::Config::Engine/match_string>. An entry that names no rule of
the layers below removes nothing and warns once, listing the names it could
have used.

Settings for a table the engine does not have (C<defaults.response_size> on
an engine without L<Langertha::Role::ResponseSize>, such as Whisper) are
ignored with one warning when the engine is built.

A capability rule can clear any flag and claim any flag the model may have,
but not one the engine's wire cannot carry: a flag no composed role provides
(and no rule of the engine's own table grants), one the engine clears for its
whole endpoint, or a tool-result media flag the current tool wire has no
native form for. Such a claim is ignored with one warning naming the file and
the rule. A fact learned from the provider's model metadata
(L<Langertha::Role::Capabilities/probe_model_capabilities_f>) still wins over
a rule for the model it describes.

=head2 Response sizes

    defaults:
      response_size:
        kimi-k3: 50000
        /^kimi-/: 20000
        default: 10000

C<defaults.response_size> is a number (the size for every model) or a map.
A key is an exact model id, a C</pattern/> or C</pattern/i> (the rules of
L<Langertha::Config::Engine/match>), or the word C<default>; a model that is
really called C<default> is written C</^default$/>. For the engine's model
the exact id wins, else the matching pattern with the longest pattern text
(between the slashes; slashes and flags do not count), else C<default>.
Two matching patterns of the same length: the lexically smaller key is used,
with one warning naming both and their files - never an error at request
time. Without an answer from the files the engine's own per-model size
applies (L<Langertha::Role::ResponseSize/model_response_size_defaults>),
then its default. An explicit C<response_size> wins over everything, a
per-request C<max_tokens> too.

The hand file's map overrides the generated file's map key by key and keeps
its other keys; a plain number in a file sets its C<default> only. That holds
for a bare C<defaults:> as for C<+defaults:>: C<defaults> always merges key by
key, so a hand file that names only C<model> keeps the generated sizes
(L<Langertha::Config::Engine/Merge operators>). C<-defaults: [response_size]>
drops the whole map of the files below; to replace it, write that removal
and the new C<defaults: { response_size: ... }> in the same file.

=head2 Reasoning profiles

The C<reasoning_profiles> rules (see
L<Langertha::Config::Engine/reasoning_profiles>) give a model id a reasoning
profile on this engine class only - another engine class, and a direct
L<Langertha::Reasoning::Profile/for_model> call, are not affected. The first
matching rule wins: the hand file's rules, then the generated file's, then
the built-in rows; an id no rule matches gets the built-in profile.

To add or correct the profile of one model, use C<+reasoning_profiles>. A
B<bare> C<reasoning_profiles:> replaces B<every> built-in profile row of
that engine, not only the ones for the models it names: an id the file does
not name gets the provider default (the profile of an unlisted id). A known
reasoning model then loses its classification and its effort ladder - on the
OpenAI engines a C<temperature> goes on the wire again where it was dropped,
and efforts the model rejects are no longer dropped. No warning is given for
the bare form. C<-reasoning_profiles> drops built-in rows by their
C</pattern/> (L<Langertha::Config::Engine/match_string>).

The profile decides what the reasoning control puts on the wire (which
levels pass, the thinking toggle, the Gemini level, Ollama's C<think>), and,
on the OpenAI engines, whether a C<temperature> is dropped while reasoning
is active. It does not add a capability: where the engine clears
C<reasoning_effort> for a model, a C<capabilities> rule is needed too. The
thinking toggle of a profile (C<thinking_on>) takes effect only on the
engines whose endpoint speaks it (MiniMax, Moonshot and their Anthropic
faces). An engine that sends no reasoning control (no
L<Langertha::Role::ReasoningEffort>, and not the native Ollama engine) ignores
the rules with one warning when it is built.

=head2 API keys

L</api_key_from_env> is the one place an engine reads its key from the
environment. C<LANGERTHA_ENGINE_E<lt>NAMEE<gt>_API_KEY> wins over the
engine's own variable (C<LANGERTHA_OPENAI_API_KEY>, ...), with a warning
when both are set and differ. When the engine's C<url> came from the
environment or a configuration file (C<engine.base_url>) and is not the
engine's built-in url, the engine's own variable is B<not> used: only
C<LANGERTHA_ENGINE_E<lt>NAMEE<gt>_API_KEY> or a constructor C<api_key>, so a
url someone else set cannot receive the key meant for the provider. "Not the
built-in url" means any difference after canonicalization (scheme and host
case, default port, a trailing slash), the path included. An engine that
needs a key then croaks naming the variable to set, at the first use of the
key (the key is built lazily: C<new> succeeds, the first request or the first
read of C<api_key> croaks); one whose key is optional sends none and warns. A C<url> passed to the constructor is the
caller's own choice and changes nothing. A program that reads the engine's
own variable itself asks L</url_is_moved> on the class before it builds the
engine, and then leaves that key out.

C<LANGERTHA_ENGINE_E<lt>NAMEE<gt>_URL> passes the check a file's
C<engine.base_url> passes (L<Langertha::Config::Engine/url_problem>: http or
https with a host, no userinfo, query or fragment), or C<new> croaks at the
caller's line naming the variable (C<0> is no url either). A url passed to
the constructor is not checked.

A config-only engine (L<Langertha/Config-only engines>) reads only
C<LANGERTHA_ENGINE_E<lt>OWNNAMEE<gt>_API_KEY> or a constructor C<api_key>,
whatever its url - the base's built-in url included. No variable its base
reads (C<LANGERTHA_OPENAI_API_KEY>, the shared C<LANGERTHA_AKI_API_KEY>,
C<LANGERTHA_ENGINE_OPENAI_API_KEY>, ...) is ever used for it; a fixed
placeholder of the base (LM Studio's C<lmstudio>, Whisper's C<whisper>) stays.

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
  my ( $url, $source ) = $class->_configured_url($args);
  @{$args}{qw( url _url_source )} = ( $url, $source ) if defined $source;
  return $args;
};

# The url the configuration gives when the constructor arguments $args set
# none, and where it comes from: LANGERTHA_ENGINE_<NAME>_URL ('env'), else
# engine.base_url of the class's files ('file', below the environment, k446
# phase 7); an empty list when neither does. The file is loaded here only
# when neither the constructor nor the environment set the url. Read by
# BUILDARGS and by url_is_moved on the class (k483): one place decides.
# The environment's url passes the check of a file's engine.base_url, or
# croaks at the caller's line naming the variable (k493).
sub _configured_url {
  my ( $self, $args ) = @_;
  return if exists $args->{url};
  my $url = $self->_engine_env('URL');
  if ( defined $url ) {
    my $problem = Langertha::Config::Engine->url_problem( $self->engine_env_var('URL'), $url );
    Langertha::Config->croak_at_caller( ( ref $self || $self ) . ": $problem" ) if defined $problem;
    return ( $url, 'env' );
  }
  my $base_url = Langertha::Config->instance->engine_config( ref $self || $self,
    config_file => $args->{config_file} )->engine_settings->{base_url};
  return defined $base_url ? ( $base_url, 'file' ) : ();
}

sub BUILD {}

# Loaded at construction: a broken file fails at new, not mid-request.
after BUILD => sub {
  my ( $self ) = @_;
  my $config = $self->engine_config;
  # Rules for a table this engine does not have would be ignored: say so,
  # once per configuration, here at construction (cheaper than on every
  # lookup, and the engine's role set is known now).
  # A reasoning profile is read by the engines that send a reasoning control:
  # Role::ReasoningEffort's serializer, or the native Ollama engine's own.
  my %has_table = (
    capabilities       => $self->does('Langertha::Role::Capabilities'),
    reasoning_profiles => $self->can('reasoning_kwargs_for') || $self->can('_ollama_reasoning_kwargs'),
  );
  for my $section (qw( capabilities reasoning_profiles )) {
    next if $has_table{$section};
    for my $source ( $config->rule_sources($section) ) {
      $config->carp_once( join( "\0", $source, $section ),
        "Langertha::Config: $source: " . ref($self) . " has no $section table; its $section rules are ignored" );
    }
  }
  unless ( $self->does('Langertha::Role::ResponseSize') ) {
    for my $source ( $config->response_size_sources ) {
      $config->carp_once( join( "\0", $source, 'response_size' ),
        "Langertha::Config: $source: " . ref($self) . ' has no response size; its defaults.response_size is ignored' );
    }
  }
  $self->_check_configured_class($config);
  return;
};

# engine.dialect and extends say what the file was written for; a file
# written for another wire is a mistake to report at new, not a request to
# send (k446 phase 7). engine.auth stays inert.
sub _check_configured_class {
  my ( $self, $config ) = @_;
  my $class = Langertha::Config->engine_class_name($self);
  my $files = join ', ', @{ $config->sources };
  my $dialect = $config->engine_settings->{dialect};
  if ( defined $dialect ) {
    my $speaks = Langertha::Manifest::Builder->dialect_for_engine($self);
    Langertha::Config->croak_at_caller( "Langertha::Config: $files: engine.dialect is '$dialect', but $class speaks "
      . ( defined $speaks ? "'$speaks'" : 'no manifest dialect' ) )
      unless defined $speaks && $speaks eq $dialect;
  }
  # extends is checked for a config-only engine, whose base is chosen in the
  # caller's code; for an engine with a class of its own the class says what
  # it extends, and the key is informational. Compared as names only: a
  # string from a file never makes Perl load a module (the base is loaded).
  my $extends = $config->extends_class;
  my $base = $self->config_only_base;
  if ( defined $extends && defined $base ) {
    Langertha::Config->croak_at_caller( "Langertha::Config: $files: extends '$extends', but $class was made with the base $base" )
      unless grep { $_ eq $base } $extends, "Langertha::Engine::$extends", "LangerthaX::Engine::$extends";
  }
  return;
}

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
C<transcription_model>, C<image_model>; C<response_size> is the map of
L</configured_response_size>, read that instead): for C<model>
C<LANGERTHA_ENGINE_E<lt>NAMEE<gt>_MODEL> first, then the files. C<undef> when
nothing is configured, and the engine's own default applies. A constructor
argument is never looked up here: it always wins.

=cut

sub configured_rules {
  my ( $self, $name, $builtin ) = @_;
  return $self->engine_config->fold_rules( $name, $builtin );
}

=method configured_rules

    my $rules = $engine->configured_rules( capabilities => \@builtin );

The engine's own rules (C<\@builtin>, see
L<Langertha::Config::Engine/fold_rules>) with the C<capabilities> rules of
its configuration files folded in, later wins: built-in, generated file,
hand file. The one place the consuming seam
(L<Langertha::Role::Capabilities/engine_capabilities>) reads the files'
rules.

=cut

sub configured_response_size {
  my ( $self, $model ) = @_;
  return $self->engine_config->response_size_for($model);
}

=method configured_response_size

    my $size = $engine->configured_response_size('kimi-k3');

The size C<defaults.response_size> of the configuration files gives
C<$model> (see L</Response sizes>), C<undef> when they give none. Read by
L<Langertha::Role::ResponseSize/get_response_size>.

=cut

sub reasoning_profile_for {
  my ( $self, $model ) = @_;
  return $self->engine_config->reasoning_profile_for($model);
}

=method reasoning_profile_for

    my $profile = $engine->reasoning_profile_for( $engine->chat_model );

The L<Langertha::Reasoning::Profile> this engine uses for C<$model>: the
C<reasoning_profiles> rules of its configuration files first, then the
built-in registry (L<Langertha::Config::Engine/reasoning_profile_for>).
Without such rules it is L<Langertha::Reasoning::Profile/for_model>, the
same object. The one place an engine resolves a reasoning profile: the
reasoning serializers (L<Langertha::Role::ReasoningEffort>, the native
Ollama engine), the temperature gate of the OpenAI engines and the
per-request model check of L<Langertha::Role::Chat> ask here.

=cut

sub config_only_base { undef }

=method config_only_base

    my $base = $engine->config_only_base;   # Langertha::Engine::OpenAI, or undef

For a config-only engine (L<Langertha/Config-only engines>) the engine class it extends;
C<undef> for every engine with a class of its own.

=cut

sub configured_provider_name {
  my ( $self ) = @_;
  return undef unless defined $self->config_only_base;
  # A class call reads a refused file as no file; what it caught stays here,
  # not in the caller's $@.
  my $config = do {
    local $@;
    ref $self ? $self->engine_config
      : eval { Langertha::Config->instance->engine_config($self) };
  };
  my $name = $config ? $config->provider_name : undef;
  return $name // Langertha::Config->engine_name($self);
}

=method configured_provider_name

    my $name = $engine->configured_provider_name;   # my-gateway, or undef

For a config-only engine the provider name it reports in traces
(L<Langertha::Trace::OTLP/provider_name>) and as the manifest's
C<provider_id> (L<Langertha::Manifest::Builder>): its file's
C<provider_name>, else its own name lower-cased. C<undef> for an engine with
a class of its own, whose provider name stays the built-in one (a
C<provider_name> in its file has no effect). Called on the class, a refused
configuration file counts as no file and the own name is returned; building
an instance with that file croaks.

=cut

my %VERIFICATION_LEVEL = map { $_ => 1 } qw( live documentation-derived unverified );

sub verification_level {
  my ( $self ) = @_;
  # The files only (generated, then hand); never the environment or the
  # constructor: the level describes the knowledge behind the engine class,
  # not one instance's setup (ADR 0043 decision 15). A class call reads a
  # refused file as no file; what it caught stays here, not in the caller's $@.
  my $config = do {
    local $@;
    ref $self ? $self->engine_config
      : eval { Langertha::Config->instance->engine_config($self) };
  };
  my $level = $config ? $config->verification : undef;
  return $level if defined $level;
  $level = $self->builtin_verification_level;
  Langertha::Config->croak_at_caller( ( ref $self || $self ) . ": builtin_verification_level returned '"
    . ( $level // 'undef' ) . q{', not live, documentation-derived or unverified} )
    unless defined $level && $VERIFICATION_LEVEL{$level};
  return $level;
}

=method verification_level

    my $level = $engine->verification_level;             # live
    Langertha::Engine::TSystems->verification_level;       # documentation-derived

How the engine's knowledge of its provider was verified (ADR 0043):

=over

=item * C<live> - the wire behavior was checked against the real provider;

=item * C<documentation-derived> - it follows the provider's documentation and
was not checked live (L<Langertha::Engine::TSystems>, the Hermes models of
L<Langertha::Engine::NousResearch>);

=item * C<unverified> - neither (L<Langertha::Engine::Replicate>, and every
config-only engine, L<Langertha/Config-only engines>).

=back

The C<verification> value of the engine's configuration files wins (the hand
file over the generated one), else L</builtin_verification_level>. Neither the
environment nor a constructor argument changes it. Works on the class and on
an instance; on an instance it is evaluated for its C<chat_model> where the
engine's wire depends on the model (NousResearch). Called on the class, a
refused configuration file counts as no file and the built-in level is
returned; building an instance with that file croaks. The manifest builder
publishes it per model (L<Langertha::Manifest::Builder/Verification>).

=cut

sub builtin_verification_level {
  my ( $self ) = @_;
  return defined $self->config_only_base ? 'unverified' : 'live';
}

=method builtin_verification_level

The level the engine class claims without a configuration file: C<unverified>
for a config-only engine, else C<live>. An engine whose knowledge was not
checked live overrides it.

=cut

sub api_key_from_env {
  my ( $self, $legacy ) = @_;
  # Key isolation (k446 phase 7): a config-only engine never reads a variable
  # of its base - not LANGERTHA_<BASE>_API_KEY, not the base's
  # LANGERTHA_ENGINE_<BASE>_API_KEY - only its own.
  $legacy = undef if $self->config_only_base;
  my $class   = ref $self || $self;
  my $own_var = $self->engine_env_var('API_KEY');
  my $own     = $self->_engine_env('API_KEY');
  my $raw     = defined $legacy && $legacy ne $own_var ? $ENV{$legacy} : undef;
  my $old     = defined $raw && length $raw ? $raw : undef;
  if ( defined $own ) {
    Langertha::Config->carp_at_caller("$class: $own_var and $legacy are both set and differ; $own_var is used")
      if defined $old && $old ne $own;
    return $own;
  }
  # Unset or empty: exactly what the variable held before k446.
  return $raw unless defined $old;
  return $old unless $self->_url_is_foreign;
  my $message = "$class: the url comes from " . $self->_url_source_name
    . " and is not the engine's built-in url, so $legacy is not sent to it;"
    . " set $own_var or pass api_key";
  # The key is built lazily, under Moose's reader: name the caller's line (k469).
  Langertha::Config->croak_at_caller($message) if $self->can('api_key_required') && $self->api_key_required;
  Langertha::Config->carp_at_caller($message);
  return undef;
}

=method api_key_from_env

    sub _build_api_key {
      my ( $self ) = @_;
      return $self->api_key_from_env('LANGERTHA_OPENAI_API_KEY')
        || Langertha::Config->croak_at_caller(
          "".(ref $self)." requires LANGERTHA_OPENAI_API_KEY or api_key set" );
    }

The key an engine reads from the environment: C<LANGERTHA_ENGINE_E<lt>NAMEE<gt>_API_KEY>,
else the engine's own variable C<$legacy> (C<undef> for an engine that has
none) - unless the url came from the environment or a file and differs from
the built-in one (see L</API keys>): then a required key croaks (when the
key is first used, not in C<new>) and an optional one is C<undef> with a
warning. Returns C<undef> when nothing is set.
Every C<_build_api_key> in the distribution goes through it.

=cut

sub _url_source_name {
  my ( $self ) = @_;
  return $self->_url_source eq 'env' ? $self->engine_env_var('URL') : 'a configuration file';
}

sub _url_is_foreign {
  my ( $self ) = @_;
  return 0 unless $self->_has_url_source;
  return $self->_moved_url( $self->url, $self->_url_source );
}

# The key isolation rule (ADR 0043 decision 5): a url from the environment or
# a file that is not the built-in one after canonicalization. Shared by the
# instance (_url_is_foreign) and the class (url_is_moved), k483.
sub _moved_url {
  my ( $self, $url, $source ) = @_;
  return 0 unless defined $source && ( $source eq 'env' || $source eq 'file' );
  my $builtin = $self->builtin_url;
  return 1 unless defined $builtin;
  return $self->_canonical_url($url) eq $self->_canonical_url($builtin) ? 0 : 1;
}

sub url_is_moved {
  my ( $self, @args ) = @_;
  if ( ref $self ) {
    Langertha::Config->croak_at_caller( ref($self) . '->url_is_moved takes no arguments on an instance;'
      . ' it answers for the url the engine was built with' ) if @args;
    return $self->_url_is_foreign;
  }
  Langertha::Config->croak_at_caller("$self->url_is_moved takes the constructor arguments as key/value pairs or a hash reference")
    unless ( @args == 1 && ref $args[0] eq 'HASH' ) || !( @args % 2 );
  my $args = @args == 1 ? $args[0] : {@args};
  # new loads the class's configuration whatever sets the url, and croaks on
  # a refused file: so does the question, rather than answer as without it.
  Langertha::Config->instance->engine_config( $self, config_file => $args->{config_file} );
  return $self->_moved_url( $self->_configured_url($args) );
}

=method url_is_moved

    # Before construction: would core move the url of this engine?
    my $moved = Langertha::Engine::OpenAI->url_is_moved(%args);
    my $moved = Langertha::Engine::OpenAI->url_is_moved(\%args);

    # After it: was the url of this engine moved?
    my $moved = $engine->url_is_moved;

C<1> when the engine's url comes from C<LANGERTHA_ENGINE_E<lt>NAMEE<gt>_URL>
or from C<engine.base_url> in its configuration file and is not its
L</builtin_url> after canonicalization (see L</API keys>), else C<0>. That is
the case in which L</api_key_from_env> does not read the engine's own
variable (C<LANGERTHA_OPENAI_API_KEY>, ...): a program that reads that
variable itself must then not pass its value as C<api_key> either.

Called on the class, C<%args> are the constructor arguments the caller is
about to pass, and the answer is the one C<new> with them would give, for
the environment and files as they are now: a C<url> among them is the
caller's choice and never moved, a C<config_file> names the file that is
read. The other arguments are ignored. A configuration file that would make
C<new> croak (refused, unreadable, invalid), or a
C<LANGERTHA_ENGINE_E<lt>NAMEE<gt>_URL> it would refuse, makes this croak too.
Called on
an instance, it answers for the url the engine was built with, and takes no
arguments.

For a config-only engine (L<Langertha/Config-only engines>) ask its class
(L<Langertha::Config/own_engine_class>): its own variable and file count,
never its base's. Such an engine reads no variable of its base at any url.

=cut

sub _canonical_url {
  my ( $self, $url ) = @_;
  my $canonical = URI->new("$url")->canonical->as_string;
  $canonical =~ s{/+\z}{};
  return $canonical;
}

sub builtin_url {
  my ( $self ) = @_;
  my $attribute = $self->meta->find_attribute_by_name('url') or return undef;
  # A code default or a builder is called on the invocant, the class name
  # on a class call (k483: a class call returned the CODE ref).
  return $attribute->default($self) if $attribute->has_default;
  if ( $attribute->has_builder ) {
    my $builder = $attribute->builder;
    return $self->$builder;
  }
  return undef;
}

=method builtin_url

    Langertha::Engine::OpenAI->builtin_url;   # https://api.openai.com/v1
    $engine->builtin_url;                      # the same, whatever url it has

The url the engine class itself defaults to, C<undef> for an engine whose
url is always given (the self-hosted ones). The same string on the class
and on an instance, whatever url the instance has: a code default or a
builder of the C<url> attribute is called with the class name on a class
call, so one that needs an instance cannot answer there.

=cut

=seealso

=over

=item * L<Langertha::Config> - where the files are, which are refused

=item * L<Langertha::Config::Engine> - the schema and the merge operators

=back

=cut

1;
