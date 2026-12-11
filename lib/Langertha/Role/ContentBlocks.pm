package Langertha::Role::ContentBlocks;
# ABSTRACT: A chat message's content parts in the engine's content_format, with the inline-image fetch settings
our $VERSION = '0.507';
use Moose::Role;
use Langertha::Config ();
use Scalar::Util qw( blessed );

# The wire the parts are serialized for; Role::Chat declares it (default
# openai), dialect roles and engines override it.
requires 'content_format';

# The croaks here are raised for Langertha::Role::Chat::chat_messages and
# Langertha::Chat, under wrappers such as an around simple_chat: croak_at_caller
# skips every Langertha frame, so they name the caller's line -- karr k477.

# Internal wire truth, deliberately not a capability flag (karr k267): true on
# engines whose endpoint rejects remote image URLs (base64 / data: URLs only).
# URL-sourced Content::Image blocks are then inlined -- fetched, as to_gemini
# always does -- before serialization, and a failed fetch croaks before any
# request is sent.
sub _content_inline_images_only { 0 }

sub normalize_content_blocks {
  my ( $self, $msg ) = @_;
  my $content = $msg->{content};
  return $msg unless ref $content eq 'ARRAY';

  my $needs_convert = 0;
  for my $b (@$content) {
    if ( blessed($b) && $b->does('Langertha::Content') ) {
      $needs_convert = 1;
      last;
    }
  }
  my $fmt    = $self->content_format;
  # Gemini has no string-or-array content field: every array becomes parts,
  # Content object or not (karr k269). Ollama native content is a string: a
  # text-part array is joined, never sent as an array (karr k331).
  return $msg unless $needs_convert || $fmt eq 'gemini' || $fmt eq 'ollama';

  my $method = "to_$fmt";
  my $role   = $msg->{role} // 'user';
  # Only the URL-capable formats take the inline switch; gemini / ollama /
  # lmstudio always inline.
  my @opt = ( $self->_content_inline_images_only
      && ( $fmt eq 'openai' || $fmt eq 'responses' ) ) ? ( inline => 1 ) : ();

  # Ollama native /api/chat: content is a string, images a sibling base64 array.
  if ( $fmt eq 'ollama' ) {
    my ( @text, @images );
    for my $part (@$content) {
      if ( blessed($part) && $part->does('Langertha::Content') ) {
        push @images, $self->_content_block( $part, $method );
      }
      elsif ( !ref $part ) {
        push @text, $part;
      }
      elsif ( ref $part eq 'HASH' && ( $part->{type} // '' ) eq 'text' && defined $part->{text} ) {
        push @text, $part->{text};
      }
      elsif ( my $img = $self->_image_url_part_image($part) ) {
        push @images, $self->_content_block( $img, $method );
      }
      else {
        Langertha::Config->croak_at_caller( ref($self).": Ollama native /api/chat takes a string message content; "
          . "a content part may be a string, a { type => 'text' } or { type => 'image_url' } hash "
          . "or a Langertha::Content object" );
      }
    }
    return { %$msg, content => join( "\n", @text ),
      ( @images || $msg->{images} )
        ? ( images => [ @{ $msg->{images} // [] }, @images ] ) : () };
  }

  my $text_type = $fmt ne 'responses' ? 'text'
                : $role eq 'assistant' ? 'output_text'
                :                        'input_text';

  my @blocks = map {
    if ( blessed($_) && $_->does('Langertha::Content') ) {
      $self->_content_block( $_, $method, @opt );
    }
    elsif ( !ref $_ ) {
      $fmt eq 'gemini'
        ? { text => $_ }
        : { type => $text_type, text => $_ };
    }
    elsif ( $fmt eq 'gemini' ) {
      $self->_gemini_part( $_, $method );
    }
    else {
      $_;
    }
  } @$content;

  if ( $fmt eq 'gemini' ) {
    return { role => ( $role eq 'assistant' ? 'model' : $role ), parts => \@blocks };
  }
  return { %$msg, content => \@blocks };
}

=method normalize_content_blocks

    my $wire_msg = $engine->normalize_content_blocks(
        { role => 'user', content => [ 'Describe this:', $image ] } );

Returns one message HashRef in this engine's C<content_format>: the
L<Langertha::Content> objects in an ArrayRef C<content> become the wire's
blocks (Gemini: C<parts>; Ollama native: a string plus a sibling C<images>
array), plain string parts become text blocks. A message whose content is not
an ArrayRef, or holds nothing to convert on a wire that keeps arrays as they
are, comes back unchanged (the same HashRef). Croaks on a part the wire
cannot carry. This is the per-message step of L<Langertha::Role::Chat/chat_messages>; official for
wrappers of an engine, such as L<Langertha::Chat>, that build their own
message list.

=cut

# One hash part of a Gemini message. A part without `type` is already native
# (text, inline_data / inlineData, fileData / file_data, functionCall, ...) and
# passes through; the OpenAI-style text and image_url parts are translated, an
# image through Content::Image so it gets the same inline_data a Content object
# gets. Any other typed part has no Gemini counterpart and croaks (karr k269).
sub _gemini_part {
  my ( $self, $part, $method ) = @_;
  return $part unless ref $part eq 'HASH' && defined $part->{type};
  my $type = $part->{type};
  return { text => $part->{text} } if $type eq 'text' && defined $part->{text};
  if ( my $img = $self->_image_url_part_image($part) ) {
    return $self->_content_block( $img, $method );
  }
  Langertha::Config->croak_at_caller( ref($self).": a Gemini message content part may be a string, a native Gemini part, "
    . "a { type => 'text' } or { type => 'image_url' } hash or a Langertha::Content object; "
    . "got type '$type'" );
}

# The Langertha::Content::Image for an OpenAI-style { type => 'image_url' }
# hash part (a data URL becomes base64), or undef for any other part. Shared by
# the wires without an image_url part of their own (gemini, ollama).
sub _image_url_part_image {
  my ( $self, $part ) = @_;
  return undef unless ref $part eq 'HASH' && ( $part->{type} // '' ) eq 'image_url';
  my $url = ref $part->{image_url} eq 'HASH' ? $part->{image_url}{url} : $part->{image_url};
  return undef unless defined $url && length $url;
  require Langertha::Content::Image;
  return $url =~ m{\Adata:([^;,]+);base64,(.*)\z}s
    ? Langertha::Content::Image->from_base64( $2, media_type => $1 )
    : Langertha::Content::Image->from_url($url);
}

# Serializes one Langertha::Content block. A URL-only image that has to be
# inlined (fetched) and cannot be says so in the engine's name before any
# request is built (karr k267).
sub _content_block {
  my ( $self, $block, $method, @opt ) = @_;
  my %opt = @opt;
  # The serializers fetch through ensure_base64 without arguments (30s); fetch
  # first with the engine's timeout instead (karr k279).
  my $prefetch = $block->isa('Langertha::Content::Image')
    && $block->has_url && !$block->has_base64
    && ( $opt{inline} || $method =~ /\Ato_(?:gemini|ollama|lmstudio)\z/ );
  my $out;
  return $out if eval {
    $block->ensure_base64( timeout => $self->inline_image_fetch_timeout,
      $self->_inline_image_fetch_limits ) if $prefetch;
    $out = $block->$method(@opt);
    1;
  };
  my $err = $@;
  Langertha::Config->croak_at_caller( $self->_inline_image_error($err) )
    if $block->can('has_url') && $block->has_url && !$block->has_base64;
  die $err;
}

sub _inline_image_error {
  my ( $self, $err ) = @_;
  $err =~ s/ at \S+ line \d+.*//s;
  $err =~ s/\s+\z//;
  return ref($self).": this endpoint takes only inline images (base64 or a data: URL) "
    . "and the image URL could not be inlined ($err); pass the image as base64 "
    . "or from a local file instead";
}

has inline_image_fetch_timeout => (
  isa => 'Int',
  is => 'ro',
  default => 30,
);

=attr inline_image_fetch_timeout

Seconds each URL image fetch may take on an engine that has to inline images
(see L<Langertha::Role::Chat/content_format>) before the call fails with the engine-named
inline-image error. Defaults to C<30>.

On the C<_f> paths it is enforced on the event loop of the async backend
(L<Langertha::Role::AsyncHTTP/async_loop>; the error says C<timed out after
30s>), and C<0> disables it; on the synchronous LWP fallback, or with an
injected client without a C<loop>, the client's own timeout applies instead
(for the fallback, the C<user_agent>'s). When the synchronous methods build the
request, it is the LWP timeout of L<Langertha::Content::Image/ensure_base64>
(the error then carries LWP's C<read timeout> status), and C<0> leaves LWP's
own default of 180 seconds, because LWP cannot run without a timeout.

=cut

has inline_image_max_bytes => (
  isa => 'Int',
  is => 'ro',
  default => 20_971_520,
);

=attr inline_image_max_bytes

The most bytes a URL image fetch may download on an engine that has to inline
images (see L<Langertha::Role::Chat/content_format>). Defaults to C<20971520> (20 MiB), about the
largest inline image providers take; C<0> removes the cap. Enforced on every
backend: a C<Content-Length> over the cap stops the fetch before the body, and
a body that grows past it stops the download (L<Net::Async::HTTP> closes the
connection, LWP stops reading). The call then fails with the engine-named
inline-image error carrying

    Langertha::Content::Image image at <url> exceeds inline_image_max_bytes (<n>)

on the synchronous and the C<_f> paths alike.
See L<Langertha::Content::Image/ensure_base64>.

=cut

has inline_image_url_filter => (
  isa => 'Maybe[CodeRef]',
  is => 'ro',
);

=attr inline_image_url_filter

    inline_image_url_filter => Langertha::Content::Image->deny_private_hosts,
    inline_image_url_filter => sub { my ($uri) = @_; $uri->host eq 'img.example.com' },

Optional code reference that decides which image URLs an engine that has to
inline images may fetch, against server-side request forgery when image URLs
come from untrusted input (a gateway forwarding its clients' messages). It gets
a L<URI> object and returns true to allow the fetch. It runs on the image URL
before any request and on every redirect hop before that hop is requested; a
refusal fails the call with the engine-named inline-image error. Unset by
default: every C<http> and C<https> URL is fetched.
L<Langertha::Content::Image/deny_private_hosts> returns a filter that refuses
loopback, link-local, private, carrier-grade NAT and cloud metadata addresses;
read its DNS-rebinding caveat. Only the fetches Langertha makes are filtered:
engines that pass an image URL through to the provider (OpenAI, Anthropic)
leave the fetch to the provider.

=cut

# The ensure_base64(_f) options for the two attributes above (karr k337).
sub _inline_image_fetch_limits {
  my ($self) = @_;
  return ( max_bytes => $self->inline_image_max_bytes,
    url_filter => $self->inline_image_url_filter );
}

=head1 DESCRIPTION

Infrastructure role, not a capability (ADR 0016): turns the content parts of
one chat message (strings, hand-written blocks, L<Langertha::Content> objects)
into the blocks of the engine's
L<Langertha::Role::Chat/content_format>, fetching a URL image first where the
wire takes only inline images, under the three C<inline_image_*> attributes.
Composed by L<Langertha::Role::Chat>, so every chat engine has
L</normalize_content_blocks> and the attributes. An engine whose endpoint
takes only inline images (base64 or C<data:> URLs) on the C<openai> or
C<responses> wire overrides C<_content_inline_images_only> to return true
(OllamaOpenAI, Cerebras, Moonshot). LMStudio sets it too, without effect: its own
C<lmstudio> content format always inlines.

=seealso

=over

=item * L<Langertha::Role::Chat> - Composes this role; L<Langertha::Role::Chat/chat_messages> calls L</normalize_content_blocks> per message

=item * L<Langertha::Content::Image> - The image content object

=item * L<Langertha::Content> - The content interface

=back

=cut

1;
