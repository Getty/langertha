#!/usr/bin/env perl
# ABSTRACT: image_input is claimable from a configuration file on the self-hosted engines and gateways that make no claim of their own

use strict;
use warnings;
use FindBin (); use lib "$FindBin::Bin/lib"; use Test::ConfigIsolation;  # k464: not your engine configuration

use Test2::Bundle::More;
use lib 't/lib';
use JSON::MaybeXS;
use Module::Runtime qw( use_module );
use Test::ConfigHome qw( config_home write_config );

use Langertha::Config;
use Langertha::Content::Image;

# k446, maintainer answer Q46 (2026-12-10): vLLM, SGLang, HuggingFace,
# Replicate, NousResearch and AKIAnthropic make no image_input claim because
# the client cannot know (or nobody verified) what the model behind them
# sees - not because the wire cannot carry an image. The no-claim was a
# layer-2 delete, which a configuration file cannot answer over (the claim
# was dropped with "the engine clears it for its whole endpoint"). It is a
# layer-3 catch-all row now (the k270 pattern of the probing engines), so a
# user who knows the served model is a vision model can say so in a file.
# Without a file every answer is the same as before.

my $home = config_home();
local $ENV{HOME}            = "$home";
local $ENV{XDG_CONFIG_HOME} = "$home/.config";
my $dir  = "$home/.config/langertha";
my $json = JSON::MaybeXS->new->canonical(1);

my @ENGINES = qw( vLLM VLLMHook SGLang HuggingFace Replicate NousResearch AKIAnthropic );

sub configure {
  my ( $name, $yaml ) = @_;
  write_config( "$dir/engines/" . lc($name) . '.yaml', "langertha_engine: 1\n$yaml" );
  Langertha::Config->clear_cache;
}
sub unconfigure { Path::Tiny::path($dir)->remove_tree; Langertha::Config->clear_cache }

sub engine {
  my ( $name, $model ) = @_;
  # A local address nothing listens on: nothing here sends a request.
  return use_module("Langertha::Engine::$name")
    ->new( api_key => 'dummy', url => 'http://127.0.0.1:9/v1', model => $model );
}

sub warnings_of {
  my ( $code ) = @_;
  my @warnings;
  local $SIG{__WARN__} = sub { push @warnings, @_ };
  $code->();
  return @warnings;
}

my $img = Langertha::Content::Image->from_base64( 'iVBORw0KGgo=', media_type => 'image/png' );

for my $name (@ENGINES) {
  unconfigure();
  ok( !engine( $name, 'my-vision' )->supports('image_input'), "$name: no file, no claim" );
  my $before = engine( $name, 'my-vision' )->engine_capabilities;

  configure( $name, "+capabilities:\n  - { match: my-vision, image_input: true }\n" );
  my $engine;
  my @warnings = warnings_of( sub {
    $engine = engine( $name, 'my-vision' );
    ok( $engine->supports('image_input'), "$name: a +capabilities rule claims image_input" );
  } );
  is_deeply( \@warnings, [], '  without an "ignored claim" warning' ) or diag @warnings;
  ok( !engine( $name, 'other-model' )->supports('image_input'), '  for the model it names only' );

  # The claim changes image_input and nothing else: tool_result_images
  # follows ADR 0039's dependency rules (AKIAnthropic keeps its k359 clear;
  # the OpenAI-wire engines have no native tool-result image form).
  my $after = $engine->engine_capabilities;
  my %changed = map { $_ => 1 } grep { !!$before->{$_} ne !!$after->{$_} } keys %{ { %$before, %$after } };
  is_deeply( [ sort keys %changed ], ['image_input'], '  only image_input changes' );
  ok( !$after->{tool_result_images}, '  tool_result_images stays off' );

  # The image goes on the wire natively, as it does without the claim (the
  # flag is advisory and never blocks an image).
  my $body = $json->decode( $engine->chat_request(
    $engine->chat_messages( { role => 'user', content => [ 'what is this?', $img ] } ) )->content );
  my $content = $body->{messages}[-1]{content};
  my ($part) = grep { ref $_ eq 'HASH' && ( $_->{type} // '' ) =~ /\Aimage/ } @{ ref $content eq 'ARRAY' ? $content : [] };
  ok( $part, '  the image is a native image part of the request' )
    or diag $json->encode($body);
}
unconfigure();

# A bare capabilities: removes every built-in rule, the no-claim row too: the
# engine then claims image_input for every model (documented in
# Role::ImageInput and Role::Configured, k446 review).
for my $name (@ENGINES) {
  configure( $name, "capabilities:\n  - { match: unrelated, tools_native: false }\n" );
  ok( engine( $name, 'any-model' )->supports('image_input'), "$name: a bare capabilities claims image_input for every model" );
}
unconfigure();

done_testing;
