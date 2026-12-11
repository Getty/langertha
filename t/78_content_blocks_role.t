#!/usr/bin/env perl
# ABSTRACT: Role::ContentBlocks keeps the engines' inline-only overrides, its attributes and the caller's croak line

use strict;
use warnings;
use FindBin (); use lib "$FindBin::Bin/lib"; use Test::ConfigIsolation;  # k464: not your engine configuration

use Test2::Bundle::More;

use Langertha::Engine::OpenAI;
use Langertha::Engine::Gemini;
use Langertha::Engine::OllamaOpenAI;
use Langertha::Engine::Cerebras;
use Langertha::Engine::Moonshot;
use Langertha::Engine::LMStudio;

# k447 step 2: the content-part serialization moved out of Role::Chat into
# Role::ContentBlocks, which Role::Chat composes. Three things must not move
# with it: an engine whose endpoint takes only inline images keeps its own
# _content_inline_images_only (a sub in the engine class beats the role's
# default 0, k267); the inline_image_* attributes stay constructor arguments
# of every chat engine (k279, k337); and a part the wire cannot carry croaks
# at the caller's line, not inside Role::Chat::chat_messages -- the croak now
# comes from another package and goes through Langertha::Config->croak_at_caller,
# which skips every Langertha frame (k477).

my %args = ( api_key => 'k', url => 'http://127.0.0.1:1' );

subtest 'the inline-only engines keep their override' => sub {
  for my $class (qw(
    Langertha::Engine::OllamaOpenAI Langertha::Engine::Cerebras
    Langertha::Engine::Moonshot     Langertha::Engine::LMStudio
  )) {
    is( $class->_content_inline_images_only, 1, "$class inlines images" );
    is( $class->meta->find_method_by_name('_content_inline_images_only')->package_name, $class,
      "$class: its own sub, in the class" );
  }
  is( Langertha::Engine::OpenAI->_content_inline_images_only, 0, 'OpenAI keeps the default 0' );
  is( Langertha::Engine::Gemini->_content_inline_images_only, 0, 'Gemini keeps the default 0' );
};

subtest 'the inline_image_* attributes are constructor arguments of a chat engine' => sub {
  my $filter = sub { 1 };
  my $engine = Langertha::Engine::Gemini->new( %args, model => 'gemini-2.5-flash',
    inline_image_fetch_timeout => 7, inline_image_max_bytes => 9, inline_image_url_filter => $filter );
  is( $engine->inline_image_fetch_timeout, 7, 'inline_image_fetch_timeout' );
  is( $engine->inline_image_max_bytes, 9, 'inline_image_max_bytes' );
  is( $engine->inline_image_url_filter, $filter, 'inline_image_url_filter' );
  my $default = Langertha::Engine::OpenAI->new( %args, model => 'gpt-4o' );
  is_deeply( [ $default->inline_image_fetch_timeout, $default->inline_image_max_bytes, $default->inline_image_url_filter ],
    [ 30, 20_971_520, undef ], 'defaults' );
};

subtest 'a part the wire cannot carry croaks at the caller\'s line' => sub {
  my $engine = Langertha::Engine::Gemini->new( %args, model => 'gemini-2.5-flash' );
  my $line = __LINE__ + 1;
  eval { $engine->chat_messages( { role => 'user', content => [ { type => 'input_audio' } ] } ) };
  like( $@, qr/\ALangertha::Engine::Gemini: a Gemini message content part may be/, 'the croak' );
  like( $@, qr/ at \Q$0\E line $line\.$/, 'reported at the chat_messages call' );
};

done_testing;
