#!/usr/bin/env perl
# ABSTRACT: Config-only engines - Langertha->engine('Base', 'OwnName', %args): the class, its file, its url, its provider name

use strict;
use warnings;
use FindBin (); use lib "$FindBin::Bin/lib"; use Test::ConfigIsolation;  # k464: not your engine configuration

use Test2::Bundle::More;
use lib 't/lib';
use JSON::MaybeXS ();
use Moose::Util ();
use Test::ConfigHome qw( config_home write_config );
use Test::FreePort qw( free_port );

use Langertha;
use Langertha::Chat;
use Langertha::Config;
use Langertha::Engine::AnthropicBase;
use Langertha::Engine::OpenAI;
use Langertha::Manifest::Builder;
use Langertha::Reasoning::Profile;
use Langertha::Trace::OTLP;
use Langertha::Virtual::Rules qw( answer );

# k446 phase 7 (ADR 0043): a provider that speaks a shipped engine's wire gets
# its own engine without a .pm file - Langertha->engine('OpenAI', 'MyGateway',
# %args) builds the named class Langertha::Engine::Configured::MyGateway
# extending the base. The YAML file describes that class: the own name picks
# the file (engines/mygateway.yaml), the environment prefix
# (LANGERTHA_ENGINE_MYGATEWAY_*), the manifest provider id and the trace
# provider name. The base's file is never read for it ("the YAML is the
# class", the base is code). The key rules live in
# t/15_config_own_engine_keys.t.

my $home = config_home();
local $ENV{HOME}            = "$home";
local $ENV{XDG_CONFIG_HOME} = "$home/.config";
Langertha::Config->clear_cache;

my $dir  = "$home/.config/langertha";
my $json = JSON::MaybeXS->new( canonical => 1 );
sub body { $json->decode( $_[0]->content ) }

sub configure {
  my ( $name, $yaml ) = @_;
  write_config( "$dir/engines/$name.yaml", "langertha_engine: 1\n$yaml" );
  Langertha::Config->clear_cache;
}

sub unconfigure {
  my ($name) = @_;
  unlink "$dir/engines/$name.yaml";
  Langertha::Config->clear_cache;
}

sub warnings_of (&) {
  my ($code) = @_;
  my @warnings;
  local $SIG{__WARN__} = sub { push @warnings, $_[0] };
  $code->();
  return \@warnings;
}

sub dies_like (&$$) {
  my ( $code, $re, $name ) = @_;
  my $ok = eval { $code->(); 1 };
  ok( !$ok, $name ) or return;
  like( $@, $re, "  $name: message" );
}

# ----------------------------------------------------------------------
# Happy path, OpenAI-compatible: file with base_url, defaults, a capability
# rule and a reasoning profile; the key from the own variable.
# ----------------------------------------------------------------------
configure( mygateway => <<'YAML' );
extends: OpenAI
provider_name: my-gateway
engine:
  dialect: openai-chat
  base_url: https://gw.example.invalid/v1
defaults:
  model: gw-model
  response_size: 777
+capabilities:
  - match: gw-model
    image_input: false
+reasoning_profiles:
  - { match: gw-model, like: gpt-5.6-terra }
YAML
{
  local $ENV{LANGERTHA_ENGINE_MYGATEWAY_API_KEY} = 'own-gateway-key';
  my $engine = Langertha->engine( 'OpenAI', 'MyGateway' );
  is( ref $engine, 'Langertha::Engine::Configured::MyGateway', 'the class is Langertha::Engine::Configured::<OwnName>' );
  ok( $engine->isa('Langertha::Engine::OpenAI'), '  extends the base' );
  ok( $engine->meta->is_immutable, '  immutable' );
  is( $engine->config_only_base, 'Langertha::Engine::OpenAI', '  config_only_base names the base' );
  is( Langertha::Engine::OpenAI->config_only_base, undef, '  a shipped engine has none' );
  is( Langertha::Config->engine_class_name($engine), 'Langertha::Engine::Configured::MyGateway', '  engine_class_name' );
  is( Langertha::Config->engine_name($engine), 'mygateway', '  file name mygateway' );
  is( $engine->engine_env_var('API_KEY'), 'LANGERTHA_ENGINE_MYGATEWAY_API_KEY', '  env prefix MYGATEWAY' );
  is( $engine->api_key_env, 'LANGERTHA_ENGINE_MYGATEWAY_API_KEY', '  api_key_env names the own variable' );
  is( $engine->api_key_required, 1, '  a key is required, as for the base' );

  is( $engine->url, 'https://gw.example.invalid/v1', 'url from engine.base_url' );
  is( $engine->model, 'gw-model', 'model from defaults.model' );
  my $request = $engine->chat('hi');
  is( $request->uri->as_string, 'https://gw.example.invalid/v1/chat/completions', '  request goes to the own url' );
  is( $request->header('Authorization'), 'Bearer own-gateway-key', '  with the own key' );
  is( body($request)->{model}, 'gw-model', '  and the own default model' );
  is( body($request)->{max_tokens}, 777, '  and defaults.response_size' );
  ok( !$engine->supports('image_input'), 'the capability rule of the own file applies' );
  ok( Langertha::Engine::OpenAI->new( api_key => 'x', model => 'gw-model' )->supports('image_input'),
    '  (the base alone claims image_input for that id)' );
  ok( $engine->reasoning_profile_for('gw-model')->is_reasoning_model, 'the reasoning profile of the own file applies' );
  ok( !Langertha::Engine::OpenAI->new( api_key => 'x' )->reasoning_profile_for('gw-model')->is_reasoning_model,
    '  (the base alone does not know gw-model)' );
  my $reasoning = Langertha->engine( 'OpenAI', 'MyGateway', reasoning_effort => 'high', temperature => 0.5 );
  my $warnings = warnings_of { ok( !exists body( $reasoning->chat('hi') )->{temperature},
    '  temperature dropped for the reasoning model (ADR 0025 gate reads the own profile)' ) };
  like( "@$warnings", qr/temperature/, '  with the gate warning' );

  my $again = Langertha->engine( 'OpenAI', 'MyGateway', model => 'ctor-model', url => 'https://ctor.example.invalid/v1' );
  is( ref $again, ref $engine, 'the same name and base again reuse the class' );
  is( $again->model, 'ctor-model', '  constructor beats the file' );
  is( $again->url, 'https://ctor.example.invalid/v1', '  constructor url beats engine.base_url' );
  {
    local $ENV{LANGERTHA_ENGINE_MYGATEWAY_URL}   = 'https://env.example.invalid/v1';
    local $ENV{LANGERTHA_ENGINE_MYGATEWAY_MODEL} = 'env-model';
    my $env = Langertha->engine( 'Langertha::Engine::OpenAI', 'MyGateway' );
    is( $env->url, 'https://env.example.invalid/v1', 'LANGERTHA_ENGINE_<OWN>_URL beats engine.base_url' );
    is( $env->model, 'env-model', 'LANGERTHA_ENGINE_<OWN>_MODEL beats defaults.model' );
    is( $env->api_key, 'own-gateway-key', '  the own key still applies' );
  }

  # Provider name: the file's provider_name, in the trace and the manifest.
  is( Langertha::Trace::OTLP->provider_name($engine), 'my-gateway', 'OTLP provider name from provider_name' );
  is( Langertha::Trace::OTLP->provider_name( ref $engine ), 'my-gateway', '  also for the class name' );
  my $otlp = Langertha::Trace::OTLP->new( service_name => 'test' );
  my $payload = $otlp->build_payload( [ {
    trace_id   => '0' x 31 . '1',
    span_id    => '0' x 15 . '1',
    name       => 'chat gw-model',
    kind       => 'client',
    start      => 1_700_000_000,
    attributes => { Langertha::Trace::OTLP->request_attributes($engine) },
  } ] );
  my ($attr) = grep { $_->{key} eq 'gen_ai.provider.name' }
    @{ $payload->{resourceSpans}[0]{scopeSpans}[0]{spans}[0]{attributes} };
  is_deeply( $attr->{value}, { stringValue => 'my-gateway' }, '  in a built OTLP payload' );
  my $manifest = Langertha::Manifest::Builder->from_engine( $engine, models => [ 'gw-model', 'other-model' ] );
  is( $manifest->provider_id, 'my-gateway', 'manifest provider_id from provider_name' );
  my %caps = map { $_->id => $_->capabilities } @{ $manifest->models };
  ok( !$caps{'gw-model'}{image_input}, '  the per-model capability probe (a clone) reads the own rules' );
  ok( $caps{'other-model'}{image_input}, '  and other ids keep the base answer' );
  is( $manifest->endpoints->[0]->dialect, 'openai-chat', '  dialect from the base family' );
}

# ----------------------------------------------------------------------
# Happy path, Anthropic-compatible
# ----------------------------------------------------------------------
configure( myshim => <<'YAML' );
engine:
  dialect: anthropic-compat
  base_url: https://shim.example.invalid
defaults:
  model: shim-model
+capabilities:
  - match: shim-model
    temperature: false
+reasoning_profiles:
  - { match: shim-model, like: claude-opus-4-6 }
YAML
{
  local $ENV{LANGERTHA_ENGINE_MYSHIM_API_KEY} = 'own-shim-key';
  my $engine = Langertha->engine( 'AnthropicBase', 'MyShim' );
  is( ref $engine, 'Langertha::Engine::Configured::MyShim', 'Anthropic-compatible own engine' );
  ok( $engine->isa('Langertha::Engine::AnthropicBase'), '  extends AnthropicBase' );
  my $request = $engine->chat('hi');
  is( $request->uri->as_string, 'https://shim.example.invalid/v1/messages', '  own url' );
  is( $request->header('x-api-key'), 'own-shim-key', '  own key' );
  is( body($request)->{model}, 'shim-model', '  own default model' );
  ok( !$engine->supports('temperature'), '  own capability rule' );
  my $builtin = Langertha::Reasoning::Profile->for_model('claude-opus-4-6');
  is( $engine->reasoning_profile_for('shim-model')->control, $builtin->control, '  own reasoning profile (like:)' );
  is( Langertha::Trace::OTLP->provider_name($engine), 'myshim', '  provider name defaults to the own name, lower-cased' );
  is( Langertha::Manifest::Builder->from_engine($engine)->provider_id, 'myshim', '  manifest provider_id too' );
}

# ----------------------------------------------------------------------
# The base's file does not apply to the own engine, and the own file does
# not apply to the base.
# ----------------------------------------------------------------------
configure( openai => <<'YAML' );
engine:
  base_url: https://openai-file.example.invalid/v1
defaults:
  model: openai-file-model
+capabilities:
  - match: plain-model
    image_input: false
YAML
{
  local $ENV{LANGERTHA_ENGINE_PLAINGW_API_KEY} = 'plain-key';
  my $engine = Langertha->engine( 'OpenAI', 'PlainGw' );
  is( $engine->model, 'gpt-5.6-terra', 'no own file: the base code default model, not the base file' );
  is( $engine->url, 'https://api.openai.com/v1', '  the base code url, not the base file base_url' );
  ok(Langertha->engine( 'OpenAI', 'PlainGw', model => 'plain-model' )->supports('image_input'),
    '  the base file capability rule does not apply' );
  local $ENV{LANGERTHA_ENGINE_OPENAI_API_KEY} = 'openai-key';
  my $openai = Langertha::Engine::OpenAI->new;
  is( $openai->model, 'openai-file-model', 'the base reads its own file' );
  is( $openai->url, 'https://openai-file.example.invalid/v1', '  engine.base_url takes effect for a shipped engine too' );
  my $mygw = Langertha::Engine::OpenAI->new( model => 'gw-model' );
  ok( $mygw->supports('image_input'), '  the own file (mygateway.yaml) does not apply to the base' );
}

# engine.base_url in a shipped engine's file moves its url: the engine's own
# variable (LANGERTHA_OPENAI_API_KEY) is then not sent there (the phase 2 url
# rule, now reached through a file); the url equal to the built-in one keeps it.
{
  local $ENV{LANGERTHA_OPENAI_API_KEY} = 'legacy-openai-key';
  my $ok = eval { Langertha::Engine::OpenAI->new->api_key; 1 };
  ok( !$ok, 'a shipped engine whose file moves the url does not read its legacy variable' );
  like( $@, qr/a configuration file.*LANGERTHA_ENGINE_OPENAI_API_KEY/s, '  and says which variable to set' );
  {
    local $ENV{LANGERTHA_ENGINE_OPENAI_URL} = 'https://api.openai.com/v1';
    is( Langertha::Engine::OpenAI->new->url, 'https://api.openai.com/v1', '  LANGERTHA_ENGINE_OPENAI_URL beats engine.base_url' );
    is( Langertha::Engine::OpenAI->new->api_key, 'legacy-openai-key', '  (the built-in url there: the legacy key applies)' );
  }
  is( Langertha::Engine::OpenAI->new( url => 'https://ctor.example.invalid/v1' )->api_key, 'legacy-openai-key',
    '  a constructor url is the caller\'s choice and beats the file, as before' );
  configure( openai => "engine:\n  base_url: https://API.openai.com:443/v1/\n" );
  is( Langertha::Engine::OpenAI->new->api_key, 'legacy-openai-key', '  a file base_url equal to the built-in url keeps it' );
}
unconfigure('openai');

# ----------------------------------------------------------------------
# Two own names on one base: separate files, variables, provider names.
# ----------------------------------------------------------------------
configure( othergw => "defaults:\n  model: other-model\nengine:\n  base_url: https://other.example.invalid/v1\n" );
{
  local $ENV{LANGERTHA_ENGINE_MYGATEWAY_API_KEY} = 'key-one';
  local $ENV{LANGERTHA_ENGINE_OTHERGW_API_KEY}   = 'key-two';
  my $one = Langertha->engine( 'OpenAI', 'MyGateway' );
  my $two = Langertha->engine( 'OpenAI', 'OtherGw' );
  isnt( ref $one, ref $two, 'two own names on one base: two classes' );
  is( $one->api_key, 'key-one', '  each with its own key' );
  is( $two->api_key, 'key-two', '  each with its own key' );
  is( $two->model, 'other-model', '  each with its own file' );
  is( $one->model, 'gw-model', '  each with its own file' );
  is( Langertha::Trace::OTLP->provider_name($two), 'othergw', '  each with its own provider name' );
}

# ----------------------------------------------------------------------
# Name validation and collisions
# ----------------------------------------------------------------------
dies_like { Langertha->engine('OpenAI') } qr/own name/, 'one argument: croaks asking for an own name';
dies_like { Langertha->engine( 'OpenAI', api_key => 'x' ) } qr/own name/, 'key/value pairs without an own name croak';
dies_like { Langertha->engine( 'OpenAI', 'Gw', 'api_key' ) } qr/own name.*key\/value pairs/, 'odd constructor arguments croak';
for my $bad ( 'my_gw', 'my-gw', 'Foo::Bar', 'a/b', '../x', 'x.yaml', '9lives', '', 'Ab' . ( 'c' x 63 ), "Gw\n", ' Gw' ) {
  ( my $shown = $bad ) =~ s/\n/\\n/g;
  dies_like { Langertha->engine( 'OpenAI', $bad ) } qr/own name/, "own name '$shown' is refused";
}
dies_like { Langertha->engine( 'OpenAI', undef ) } qr/own name/, 'undef own name is refused';
dies_like { Langertha->engine( 'OpenAI', [] ) } qr/own name/, 'a reference as own name is refused';
for my $taken (qw( OpenAI openai Groq OPENAIBASE Remote )) {
  dies_like { Langertha->engine( 'OpenAI', $taken ) } qr/installed engine/, "own name '$taken' collides with an installed engine";
}
{
  package LangerthaX::Engine::InlineOnly;
  use Moose;
  extends 'Langertha::Engine::OpenAI';
  __PACKAGE__->meta->make_immutable;
}
dies_like { Langertha->engine( 'OpenAI', 'InlineOnly' ) } qr/installed engine/, 'a loaded engine class without a file collides too';
dies_like { Langertha->engine( 'Anthropic', 'MyGateway' ) }
  qr/MyGateway.*Langertha::Engine::OpenAI.*Langertha::Engine::Anthropic|MyGateway.*Langertha::Engine::Anthropic.*Langertha::Engine::OpenAI/s,
  'the same own name on a different base croaks naming both';
dies_like { Langertha->engine( 'OpenAI', 'MYGATEWAY' ) } qr/MyGateway/, 'the same name in another case croaks naming the existing spelling';
dies_like { Langertha->engine( 'NoSuchEngineAnywhere', 'Gw2' ) } qr/not found/, 'an unknown base croaks';
{
  package Test::OwnEngine::NotConfigured;
  use Moose;
  __PACKAGE__->meta->make_immutable;
  $INC{'Test/OwnEngine/NotConfigured.pm'} = __FILE__;
}
dies_like { Langertha->engine( 'Test::OwnEngine::NotConfigured', 'NotCfg' ) } qr/reads no configuration/,
  'a base that does not compose Role::Configured is refused';
{
  # Virtual extends Remote: no url, no key, but a file and a name of its own.
  configure( myvirtual => "defaults:\n  model: virtual-file-model\n" );
  my $virtual = Langertha->engine( 'Virtual', 'MyVirtual', langfuse_enabled => 0, fallback => answer('virtual says hi') );
  ok( $virtual->isa('Langertha::Engine::Virtual'), 'Virtual as a base works' );
  is( $virtual->simple_chat('hello'), 'virtual says hi', '  and answers in-process' );
  is( $virtual->model, 'virtual-file-model', '  reading its own file' );
  is( $virtual->api_key_env, undef, '  and no key variable, as the base' );
  is( Langertha::Trace::OTLP->provider_name($virtual), 'myvirtual', '  named by its own name' );

  # Behind a Langertha::Chat with the OTel plugin (endpoint: a closed local
  # port, the batch is read before any export): the span names the own engine.
  my $chat = Langertha::Chat->new(
    engine  => $virtual,
    plugins => [ OTel => { endpoint => 'http://127.0.0.1:' . free_port() . '/v1/traces', headers => {} } ],
  );
  is( $chat->simple_chat('hello'), 'virtual says hi', '  through a Langertha::Chat' );
  my ($otel) = grep { $_->isa('Langertha::Plugin::OTel') } @{ $chat->plugin_instances };
  my ($span) = @{ $json->decode( $otel->_otlp->to_json( $otel->_batch ) )->{resourceSpans}[0]{scopeSpans}[0]{spans} };
  my ($provider) = map { $_->{value}{stringValue} } grep { $_->{key} eq 'gen_ai.provider.name' } @{ $span->{attributes} };
  is( $provider, 'myvirtual', '  the OTel span names the own engine' );
  unconfigure('myvirtual');
}
dies_like { Langertha->engine( 'Langertha::Engine::Configured::MyGateway', 'OnTop' ) } qr/config-only/,
  'an own name on an own name is refused';
ok( !eval { Langertha::Engine::Configured::OnTop->can('new') }, '  and no class was made' );

# ----------------------------------------------------------------------
# extends and engine.dialect are checked against the base
# ----------------------------------------------------------------------
configure( mismatch => "extends: Anthropic\n" );
dies_like { Langertha->engine( 'OpenAI', 'Mismatch', api_key => 'x' ) }
  qr/extends 'Anthropic'.*Langertha::Engine::OpenAI/s, 'extends naming another base croaks naming both';
configure( mismatch => "extends: Langertha::Engine::OpenAI\n" );
ok( eval { Langertha->engine( 'OpenAI', 'Mismatch', api_key => 'x' ); 1 }, 'extends as a full class name of the base' ) or diag $@;
configure( mismatch => "extends: NoSuchEngineAnywhere\n" );
dies_like { Langertha->engine( 'OpenAI', 'Mismatch', api_key => 'x' ) } qr/extends.*NoSuchEngineAnywhere/s, 'an unknown extends croaks';
configure( mismatch => "engine:\n  dialect: anthropic\n" );
dies_like { Langertha->engine( 'OpenAI', 'Mismatch', api_key => 'x' ) } qr/dialect.*anthropic.*openai-chat/s,
  'a dialect the base does not speak croaks';
configure( openai => "engine:\n  dialect: anthropic\n" );
dies_like { Langertha::Engine::OpenAI->new( api_key => 'x' ) } qr/dialect.*anthropic.*openai-chat/s,
  '  also in a shipped engine file';
configure( openai => "engine:\n  dialect: openai-chat\nextends: Anthropic\n" );
ok( eval { Langertha::Engine::OpenAI->new( api_key => 'x' ); 1 }, '  the right dialect passes; extends is informational for a coded engine' ) or diag $@;
unconfigure('openai');
unconfigure('mismatch');

# ----------------------------------------------------------------------
# A shipped engine's provider_name stays inert (coded engines keep their
# table value), and shipped engines keep theirs.
# ----------------------------------------------------------------------
configure( openai => "provider_name: not-openai\n" );
{
  my $openai = Langertha::Engine::OpenAI->new( api_key => 'x' );
  is( Langertha::Trace::OTLP->provider_name($openai), 'openai', 'a shipped engine file provider_name is inert for the trace' );
  is( Langertha::Manifest::Builder->from_engine($openai)->provider_id, 'openai', '  and for the manifest' );
}
unconfigure('openai');

# ----------------------------------------------------------------------
# whisper, runtime roles, clone, clear_cache, class-name round trip
# ----------------------------------------------------------------------
{
  local $ENV{LANGERTHA_ENGINE_MYGATEWAY_API_KEY} = 'own-gateway-key';
  my $engine = Langertha->engine( 'OpenAI', 'MyGateway' );
  is( $engine->whisper->api_key, 'own-gateway-key', 'whisper gets the own key' );
  is( $engine->whisper->url, 'https://gw.example.invalid/v1', '  and the own url' );

  my $clone = $engine->meta->clone_object($engine);
  is( ref $clone, ref $engine, 'clone_object stays in the generated class' );

  {
    package Test::OwnEngine::Role;
    use Moose::Role;
  }
  Moose::Util::apply_all_roles( $engine, 'Test::OwnEngine::Role' );
  isnt( ref $engine, 'Langertha::Engine::Configured::MyGateway', 'a runtime role reblesses into an anonymous class' );
  is( Langertha::Config->engine_class_name($engine), 'Langertha::Engine::Configured::MyGateway', '  engine_class_name is still the own class' );
  is( $engine->api_key_env, 'LANGERTHA_ENGINE_MYGATEWAY_API_KEY', '  api_key_env too' );
  is( Langertha::Trace::OTLP->provider_name($engine), 'my-gateway', '  provider name too' );
  is( $engine->config_only_base, 'Langertha::Engine::OpenAI', '  config_only_base too' );

  is( Langertha->resolve_engine_class('Langertha::Engine::Configured::MyGateway'),
    'Langertha::Engine::Configured::MyGateway', 'the generated class name resolves in this process' );
  is( ref Langertha->new_engine('Langertha::Engine::Configured::MyGateway'), 'Langertha::Engine::Configured::MyGateway',
    '  new_engine builds it' );

  configure( mygateway => "defaults:\n  model: reloaded-model\n" );
  my $reloaded = Langertha->engine( 'OpenAI', 'MyGateway' );
  is( ref $reloaded, 'Langertha::Engine::Configured::MyGateway', 'after clear_cache the class persists' );
  is( $reloaded->model, 'reloaded-model', '  and a new instance reads the file again' );
  is( $reloaded->url, 'https://api.openai.com/v1', '  (no base_url any more: the base url)' );
  is( Langertha::Trace::OTLP->provider_name($reloaded), 'mygateway', '  (no provider_name any more: the own name)' );
}

# ----------------------------------------------------------------------
# A configuration file never makes Perl load a module: extends and every
# free-text value name an installed but unloaded module (review of phase 7).
# ----------------------------------------------------------------------
{
  my $module = 'Text::Abbrev';
  ( my $file = "$module.pm" ) =~ s{::}{/}g;
  ok( !exists $INC{$file}, "precondition: $module is installed but not loaded" );
  configure( loadgw => <<"YAML" );
extends: $module
YAML
  dies_like { Langertha->engine( 'OpenAI', 'LoadGw', api_key => 'x' ) } qr/extends.*\Q$module\E.*Langertha::Engine::OpenAI/s,
    'extends naming a module that is not the base croaks';
  ok( !exists $INC{$file}, '  without loading it' );
  configure( loadgw => <<"YAML" );
extends: OpenAI
provider_name: text.abbrev
engine:
  base_url: https://load.example.invalid/v1
defaults:
  model: $module
  embedding_model: $module
  transcription_model: $module
  image_model: $module
  response_size: { $module: 5, default: 6 }
+static_models: [ $module ]
models:
  $module: { context_window: 10 }
learned:
  $module: { image_input: true }
+capabilities:
  - { match: $module, image_input: false }
+reasoning_profiles:
  - { match: $module, like: gpt-5.6-terra }
-capabilities: [ $module ]
YAML
  my $engine = quietly( sub { Langertha->engine( 'OpenAI', 'LoadGw', api_key => 'x' ) } );
  quietly( sub {
    $engine->chat('hi');
    $engine->supports('image_input');
    $engine->get_response_size;
    $engine->reasoning_profile_for($module);
    $engine->engine_config->merge_map( models  => {} );
    $engine->engine_config->merge_map( learned => {} );
    $engine->engine_config->merge_list( static_models => [] );
    Langertha::Trace::OTLP->provider_name($engine);
  } );
  ok( !exists $INC{$file}, '  every free-text key read and used: still not loaded' );
  configure( loadgw => "+reasoning_profiles:\n  - { match: x, like: $module }\n" );
  dies_like { Langertha->engine( 'OpenAI', 'LoadGw', api_key => 'x' ) } qr/like/, 'like naming a module croaks';
  ok( !exists $INC{$file}, '  without loading it' );
  unconfigure('loadgw');
}

# ----------------------------------------------------------------------
# A hand-written subclass of an own-name engine IS that own-name engine:
# its file, environment prefix, key and provider name (review of phase 7).
# ----------------------------------------------------------------------
{
  my $own = Langertha::Config->own_engine_class( 'Langertha::Engine::OpenAI', 'MyGateway' );
  Moose::Meta::Class->create( 'Hand::OpenAI', superclasses => [$own] )->make_immutable;
  configure( mygateway => "provider_name: my-gateway\ndefaults:\n  model: own-file-model\n" );
  configure( openai => "defaults:\n  model: openai-file-model\n" );
  local $ENV{LANGERTHA_ENGINE_OPENAI_API_KEY}    = 'sentinel-engine-openai';
  local $ENV{LANGERTHA_OPENAI_API_KEY}           = 'sentinel-legacy-openai';
  local $ENV{LANGERTHA_ENGINE_MYGATEWAY_API_KEY} = 'own-gateway-key';
  my $hand = Hand::OpenAI->new;
  is( Langertha::Config->engine_class_name($hand), $own, 'a subclass of an own-name engine names the own-name class' );
  is( $hand->engine_env_var('API_KEY'), 'LANGERTHA_ENGINE_MYGATEWAY_API_KEY', '  its environment prefix' );
  is( $hand->api_key, 'own-gateway-key', '  its key' );
  is( $hand->model, 'own-file-model', '  its file' );
  is( Langertha::Trace::OTLP->provider_name($hand), 'my-gateway', '  its provider name' );
  unconfigure('openai');
  unconfigure('mygateway');
}

# ----------------------------------------------------------------------
# own_engine_class guards (review of phase 7)
# ----------------------------------------------------------------------
{
  Moose::Meta::Class->create( 'Langertha::Engine::Configured::PreMade', superclasses => ['Langertha::Engine::OpenAI'] );
  dies_like { Langertha->engine( 'OpenAI', 'PreMade', api_key => 'x' ) } qr/exists already/,
    'a package of the generated name made by other means is not redefined';
  ok( !exists $INC{'Langertha/Engine/Scaleway.pm'}, 'precondition: Scaleway is not loaded' );
  dies_like { Langertha::Config->own_engine_class( 'Langertha::Engine::Scaleway', 'NotLoadedBase' ) } qr/not loaded/,
    'an unloaded base croaks saying so';
  ok( !exists $INC{'Langertha/Engine/Scaleway.pm'}, '  and is not loaded by it' );
}

# ----------------------------------------------------------------------
# The croaks point at the caller's line, not at Class::MOP (review).
# ----------------------------------------------------------------------
{
  configure( mismatch => "engine:\n  dialect: anthropic\n" );
  my $line = __LINE__ + 1;
  my $ok = eval { Langertha->engine( 'OpenAI', 'Mismatch', api_key => 'x' ); 1 };
  like( $@, qr/ at \Q$0\E line $line\.$/m, 'the dialect croak points at the ->engine line' );
  unconfigure('mismatch');
  my $keyless = Langertha->engine( 'OpenAI', 'KeylessGw' );
  $line = __LINE__ + 1;
  $ok = eval { $keyless->api_key; 1 };
  like( $@, qr/LANGERTHA_ENGINE_KEYLESSGW_API_KEY.* at \Q$0\E line $line\.$/m, 'the own-key croak points at the caller' );
}

sub quietly {
  my ($code) = @_;
  local $SIG{__WARN__} = sub { };
  return $code->();
}

done_testing;
