#!/usr/bin/env perl
# ABSTRACT: The control-name warning and the content-part croaks name the caller's line through every chat entry point

use strict;
use warnings;
use FindBin (); use lib "$FindBin::Bin/lib"; use Test::ConfigIsolation;  # k464: not your engine configuration

use Test2::Bundle::More;

# karr k477. The warning for a control name passed as a message
# (simple_chat($prompt, 'temperature'), karr #122) and the croaks for a message
# content part the wire cannot carry (Gemini, Ollama native) trusted only
# Langertha::Role::Chat through @CARP_NOT, so Carp named the first other
# Langertha frame: Role/Langfuse.pm (the around simple_chat), Role/ThinkTag.pm
# (the stream wrappers) or Chat.pm (Langertha::Chat). That tells the user
# nothing about which of their calls was wrong. Every entry point now reports
# the caller's line. The warning text is unchanged and it still fires on every
# call (no once-key).
#
# Offline: the Virtual engine answers in-process; Gemini and Ollama point at a
# closed local port and croak before any request is built.

use lib 't/lib';
use Test::FreePort qw( free_port );

use Langertha::Chat;
use Langertha::Engine::Gemini;
use Langertha::Engine::Ollama;
use Langertha::Engine::Virtual;
use Langertha::Virtual::Rules qw( answer );

my $file = __FILE__;
my $dead = 'http://127.0.0.1:' . free_port();

sub virtual { Langertha::Engine::Virtual->new( langfuse_enabled => 0, fallback => answer('ok') ) }

# Each entry point is called on one line, whose number the closure returns
# with its result, so the test knows which line the report must name.
my @entry = (
  chat               => sub { my ( $e, @m ) = @_; ( __LINE__, eval { $e->chat(@m) } ) },
  chat_messages      => sub { my ( $e, @m ) = @_; ( __LINE__, eval { $e->chat_messages(@m) } ) },
  chat_f             => sub { my ( $e, @m ) = @_; ( __LINE__, eval { $e->chat_f( messages => [@m] )->get } ) },
  simple_chat        => sub { my ( $e, @m ) = @_; ( __LINE__, eval { $e->simple_chat(@m) } ) },
  simple_chat_f      => sub { my ( $e, @m ) = @_; ( __LINE__, eval { $e->simple_chat_f(@m)->get } ) },
  chat_stream        => sub { my ( $e, @m ) = @_; ( __LINE__, eval { $e->chat_stream(@m) } ) },
  simple_chat_stream => sub { my ( $e, @m ) = @_; ( __LINE__, eval { $e->simple_chat_stream( sub {}, @m ) } ) },
  simple_chat_stream_f
    => sub { my ( $e, @m ) = @_; ( __LINE__, eval { $e->simple_chat_stream_f(@m)->get } ) },
  simple_chat_stream_realtime_f
    => sub { my ( $e, @m ) = @_; ( __LINE__, eval { $e->simple_chat_stream_realtime_f( sub {}, @m )->get } ) },
);

my @chat_entry = (
  'Langertha::Chat simple_chat'
    => sub { my ( $e, @m ) = @_; ( __LINE__, eval { Langertha::Chat->new( engine => $e )->simple_chat(@m) } ) },
  'Langertha::Chat simple_chat_f'
    => sub { my ( $e, @m ) = @_; ( __LINE__, eval { Langertha::Chat->new( engine => $e )->simple_chat_f(@m)->get } ) },
);

my $control_text = "Langertha::Engine::Virtual: message argument(s) 'temperature' match a chat_f control "
  . "name and are being sent as plain user message text. Per-request controls such as "
  . "reasoning_effort, temperature and response_format are named arguments to chat_f (or "
  . "engine constructor attributes), not simple_chat/chat message arguments.";

subtest 'the control-name warning: same text, every call, the caller line' => sub {
  for ( my $i = 0; $i < @entry; $i += 2 ) {
    my ( $name, $call ) = @entry[ $i, $i + 1 ];
    my $engine = virtual();
    my ( @warnings, @lines );
    local $SIG{__WARN__} = sub { push @warnings, $_[0] };
    for ( 1 .. 2 ) {
      my ($line) = $call->( $engine, 'hi', 'temperature' );
      push @lines, $line;
    }
    my @control = grep { /chat_f control name/ } @warnings;
    is( scalar @control, 2, "$name: warns on every call" );
    is( $control[$_], "$control_text at $file line $lines[$_].\n", "$name: call $_, text and line" )
      for 0 .. $#control;
  }
};

my %content_croak = (
  gemini => [ sub { Langertha::Engine::Gemini->new( api_key => 'x', url => $dead, model => 'gemini-2.5-flash' ) },
    qr/\ALangertha::Engine::Gemini: a Gemini message content part may be a string, .*got type 'audio' at /s ],
  ollama => [ sub { Langertha::Engine::Ollama->new( url => $dead, model => 'm' ) },
    qr/\ALangertha::Engine::Ollama: Ollama native \/api\/chat takes a string message content; .* or a Langertha::Content object at /s ],
);

subtest 'a content part the wire cannot carry croaks at the caller line' => sub {
  for my $wire ( sort keys %content_croak ) {
    my ( $build, $text ) = @{ $content_croak{$wire} };
    my @all = ( @entry, @chat_entry );
    for ( my $i = 0; $i < @all; $i += 2 ) {
      my ( $name, $call ) = @all[ $i, $i + 1 ];
      my ($line) = $call->( $build->(), { role => 'user', content => [ { type => 'audio', data => 'x' } ] } );
      my $err = "$@";
      like( $err, $text, "$wire $name: the message" );
      like( $err, qr/ at \Q$file\E line \Q$line\E\.\n\z/, "$wire $name: the caller line" );
    }
  }
};

# The third ContentBlocks croak: an image URL an inline-only wire (Gemini)
# cannot fetch. Only the sync entry points fetch while building; the _f ones
# prefetch through the async backend first and fail with a message that names
# no line, a different path left as it is.
subtest 'an image URL that cannot be inlined croaks at the caller line' => sub {
  my %sync = map { $_ => 1 } qw( chat chat_messages simple_chat chat_stream simple_chat_stream ),
    'Langertha::Chat simple_chat';
  my @all = ( @entry, @chat_entry );
  for ( my $i = 0; $i < @all; $i += 2 ) {
    my ( $name, $call ) = @all[ $i, $i + 1 ];
    next unless $sync{$name};
    my ($line) = $call->( $content_croak{gemini}[0]->(),
      { role => 'user', content => [ { type => 'image_url', image_url => { url => "$dead/x.png" } } ] } );
    my $err = "$@";
    like( $err, qr/\ALangertha::Engine::Gemini: this endpoint takes only inline images .* could not be inlined \(ensure_base64: failed to fetch \Q$dead\E\/x\.png: /s,
      "$name: the message" );
    like( $err, qr/ at \Q$file\E line \Q$line\E\.\n\z/, "$name: the caller line" );
  }
};

done_testing;
