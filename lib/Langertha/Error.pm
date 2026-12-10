package Langertha::Error;
# ABSTRACT: Structured error of a failed provider call, stringifying to the classic error text
our $VERSION = '0.507';
use Moose;
use Carp ();
use HTTP::Request ();
use JSON::MaybeXS ();
use Scalar::Util qw( blessed );
use Moose::Util::TypeConstraints qw( enum );

use overload
  '""'     => sub { $_[0]->as_string },
  bool     => sub { 1 },
  fallback => 1;

=synopsis

    use Langertha::Engine::OpenAI;

    my $engine = Langertha::Engine::OpenAI->new( api_key => $ENV{OPENAI_API_KEY} );

    my $response = eval { $engine->simple_chat('Hello!') };
    if ( my $err = $@ ) {
      print "$err";                      # the same text as before Langertha::Error
      if ( ref $err && $err->isa('Langertha::Error') ) {
        say $err->status;                # 429
        say $err->code;                  # insufficient_quota (the provider's own code)
        say $err->kind;                  # quota
        say $err->is_retryable ? 'retry' : 'give up';   # give up
        say $err->request_id // '-';
        say $err->body;                  # the whole body (see "body")
      }
    }

The C<_f> methods fail their Future with the same object, so C<await>,
C<< ->get >> and C<< ->failure >> hand it over unchanged:

    use Future::AsyncAwait;

    my $response = eval { await $engine->chat_f( messages => \@messages ) };
    if ( ref $@ && $@->isa('Langertha::Error') ) {
      say $@->kind;
      say $@->category // '-';          # timeout, stall_timeout, connect, ... or undef
    }

=cut

=description

The exception of a failed provider call. Where Langertha used to C<croak>
a text, it throws this object, which carries what the text had to shorten or
leave out: the HTTP status, the whole response and body, the provider's own
error code and type (read per wire family, L</read_provider_error>), the
request id, the L<Langertha::RateLimit> recorded before the error, the engine
class and the model. The design is ADR 0042.

B<What a caller sees:>

=over 4

=item * It stringifies to the same text as before, including the C<at FILE
line N.> that C<croak> or C<die> appended (L</throw>, L</throw_at>). Code
that prints it, matches it with C<=~>, compares it with C<eq> or re-throws it
keeps working.

=item * C<ref $@> is C<Langertha::Error> instead of the empty string.

=item * L</response> is a sanitized copy: status, headers and body as
received, but its request is reduced to method and URL, without the
request's headers (so no API key), its content (so no prompt) or credential
query parameters.

=item * A JSON encoder without C<convert_blessed> refuses the object; encode
C<"$@"> there (L</TO_JSON>).

=item * L</kind> and L</is_retryable> are hints, computed from data rules
(L</default_rules>) that are derived from the providers' documentation, not
verified live against every provider. C<unknown> and C<0> mean the rules were
not sure. Look at the error itself (status, code, body) before acting on a
hint. Core never retries by itself.

=back

B<Coverage.> Thrown for a non-2xx answer (chat, streaming, the tool loop,
embedding, transcription, image generation, the model probe,
L<Langertha::Chat>); for an error a provider reports inside a C<200> body or
an open stream (an C<error> object, an SSE C<error> event, an Ollama NDJSON
C<error> line, OpenRouter's C<choices[0].error>, AKI's "API error"); for a
C<200> that is no usable answer (not JSON, no choices or candidates, no
vector, no image); and, as kind C<transport>, for a request that got no
answer (connection refused, DNS, TLS, timeout, stall, a connection dropped in
the middle of the body, a C<connect_address> refusal) and a body refused over
L<Langertha::Role::HTTP/response_max_bytes>, on both backends. The C<_f>
methods fail their Future with the object alone: C<< ->get >>, C<await> and
C<< ->failure >> hand over the object itself, never a L<Future::Exception>
around it, and a category the transport gave is L</category>. Not covered:
L<Langertha::Role::AsyncHTTP/async_request_f> (the raw transport, unchanged),
the C</metrics> scrape (L<Langertha::Role::Runtime::MetricsPoll>), Langfuse
delivery, the fetch of an image URL (L<Langertha::Content::Image>), an
exception of the caller's own (a C<chunk_callback> that dies, which comes back
as it is) and a stream line that is not JSON. Test with
C<< ref $@ && $@->isa('Langertha::Error') >>, not with C<< ref $@ >> alone.

=cut

my @KINDS = qw(
  rate_limit quota overloaded auth not_found context_exceeded no_vision
  content_filter transport unknown
);

=head1 KINDS

C<rate_limit>, C<quota>, C<overloaded>, C<auth>, C<not_found>,
C<context_exceeded>, C<no_vision>, C<content_filter>, C<transport>,
C<unknown>. C<unknown> whenever the signal is not sure. C<transport> is never
derived by the rules; it is passed in, with L</is_retryable>, by whoever
builds an error for a failure without a usable HTTP answer (a refused
connection, a timeout): L<Langertha::Role::HTTP> does for the core engines.
Retryable there: a refused, reset or dropped connection, a timeout, a
temporary DNS failure; not retryable: a TLS failure, a C<connect_address>
refusal, a name that does not resolve, a body that cannot be read, a redirect
L<Langertha::HTTP::Redirect> refused (which keeps its C<3xx> status), anything
not recognised.

=head1 CUSTOMISING THE CLASSIFICATION

The classification is code, not configuration (the engine configuration file
has no section for it). Subclass Langertha::Error, override
L</default_rules> (to add to the built-in rules or replace them),
L</classification_rules> (to build the compiled rules some other way) or
L</read_provider_error> (to read a provider's error body differently), and
construct the engine with L<Langertha::Role::HTTP/error_class>:

    package My::Error;
    use Moose;
    extends 'Langertha::Error';

    # Your rules go first: the first match wins.
    around default_rules => sub {
      my ( $orig, $class, @args ) = @_;
      my $rules = $class->$orig(@args);
      unshift @{ $rules->{kind} },
        { match => { status => 402 }, kind => 'quota' };
      unshift @{ $rules->{retryable} },
        { match => { status => 503, message => '\bmaintenance\b' }, retryable => 0 };
      return $rules;
    };

    __PACKAGE__->meta->make_immutable;

    package main;
    use Langertha::Engine::Virtual;
    use Langertha::Virtual::Rules qw( error );

    my $engine = Langertha::Engine::Virtual->new(
      error_class => 'My::Error',
      rules       => [ pay => error( 402, 'Payment required' ) ],
    );

    eval { $engine->simple_chat('pay') };
    print ref($@), ' kind=', $@->kind, ' retryable=', $@->is_retryable, "\n";
    # My::Error kind=quota retryable=0

The engine throws C<My::Error> on every failure it reports (see
L<Langertha::Role::HTTP/error_class>), and so do the engines derived from it.
What changes is L</kind> and L</is_retryable>: the text is the base class's
text for the same failure, unless the subclass overrides L</as_string> too,
and C<< $@->isa('Langertha::Error') >> still holds. A failure without an HTTP
answer stays kind C<transport>, with L</is_retryable> decided from its cause:
the rules are not asked for it (L</KINDS>). The engine compiles the rules of
its C<error_class> when it is constructed, by calling L</classification_rules>
on the class, so a rule that does not compile fails there, with the rule's
own error, and the rules cannot depend on the data of one error.

=cut

has message => (
  is       => 'ro',
  isa      => 'Str',
  required => 1,
);

=attr message

The error text without the C<at FILE line N.> location: C<< <engine class>
request failed: <status line> - <body> >> and its variants, the body
whitespace-collapsed and cut at C<$Langertha::Role::HTTP::error_body_max_length>
as it always was. The body in full is L</body>. For a transport failure it
is the transport's own text (C<< <engine class>: request to <url> timed out
after Ns >>, L<Net::Async::HTTP>'s C<Connection closed while awaiting body>,
...), without its final newline.

=cut

has location => (
  is      => 'ro',
  isa     => 'Str',
  default => '',
  writer  => '_set_location',
);

=attr location

What C<croak> or C<die> would have appended to L</message>: C<" at FILE line
N.\n"> (plus a C<< , <FH> line N >> part when a filehandle was read, and a
C<\t...propagated at ...> line per bare C<die> re-throw). Set by L</throw> /
L</throw_at>; empty for an error built with C<new> and never thrown. A
transport failure keeps the location its text already had, or C<"\n"> for a
text that ended in a newline, so L</as_string> is that text unchanged.

=cut

has what => (
  is  => 'ro',
  isa => 'Maybe[Str]',
);

=attr what

The label of the failed step: C<request>, C<streaming request> or C<tool chat
request> for a non-2xx answer, C<response> for an error inside a C<200> body,
C<stream> for one inside an open stream.

=cut

has engine_class => (
  is  => 'ro',
  isa => 'Maybe[Str]',
);

=attr engine_class

The class of the engine that made the call (a class name, not the engine, so
a kept error does not keep the engine alive).

=cut

has category => (
  is  => 'ro',
  isa => 'Maybe[Str]',
);

=attr category

The failure category the request's L<Future> carried (L<Future/fail>):
C<timeout> or C<stall_timeout> (L<Langertha::Role::HTTP/user_agent_timeout>),
C<connect>, C<connect_address>, C<http> (L<Net::Async::HTTP>'s own, and an
error inside an open stream). The C<_f> methods fail their Future with this
object alone, so C<< $f->failure >> no longer lists the category beside it:
read it here. The synchronous LWP backend gives the same names where LWP's
text says so without doubt: C<timeout> for its C<read timeout> on a request,
C<stall_timeout> on a stream (before or after the first byte), C<http> for a
stream cut off. C<undef> when there was none (a refused connection, a TLS
failure, LWP's C<Connection timed out>, which the kernel gives too, a non-2xx
answer).

=cut

has engine_model => (
  is  => 'ro',
  isa => 'Maybe[Str]',
);

has model => (
  is         => 'ro',
  isa        => 'Maybe[Str]',
  lazy_build => 1,
);

sub _build_model { $_[0]->engine_model }

# The model and a response that keeps nothing of the request but its method
# and its URL without credentials: an exception travels far (logs, dumps,
# Future failures, collected error lists), and the request carries the API
# key (Authorization, x-api-key, Gemini's ?key=) and the whole prompt.
around BUILDARGS => sub {
  my ( $orig, $class, @args ) = @_;
  my $args = $class->$orig(@args);
  my $response = $args->{response};
  if ( blessed($response) && $response->isa('HTTP::Response') ) {
    unless ( exists $args->{model} ) {
      my $model = $class->_request_model( $response->request );
      $args->{model} = $model if defined $model;
    }
    $args->{response} = $class->_without_request_secrets($response);
  }
  return $args;
};

sub _request_model {
  my ( $class, $request ) = @_;
  return undef unless blessed($request) && $request->can('content');
  my $content = $request->content;
  return undef unless defined $content && length $content && $content =~ /\A\s*\{/;
  local $@;
  my $data = eval { JSON::MaybeXS->new( utf8 => 1 )->decode($content) };
  return ref $data eq 'HASH' && defined $data->{model} && !ref $data->{model} ? "$data->{model}" : undef;
}

# Query parameters that carry a credential (Gemini sends ?key=).
my %SECRET_QUERY = map { $_ => 1 } qw( key api_key apikey access_token token );

# A copy of $response (status, every header, the whole body) whose request --
# and the request of every earlier response of a redirect chain -- is reduced
# to its method and its URL without userinfo and credential parameters: no
# headers, no content.
sub _without_request_secrets {
  my ( $class, $response ) = @_;
  my $copy = $response->clone;
  my $request = $response->request;
  if ( blessed($request) && $request->can('method') ) {
    my $uri = $request->uri ? $request->uri->clone : undef;
    if ( $uri && $uri->can('userinfo') ) {
      $uri->userinfo(undef);
    }
    if ( $uri && $uri->can('query_form') ) {
      my @query = $uri->query_form;
      my @kept;
      while ( my ( $name, $value ) = splice @query, 0, 2 ) {
        push @kept, $name, $value unless $SECRET_QUERY{ lc $name };
      }
      $uri->query_form(@kept);
      $uri->query(undef) unless @kept;
    }
    $copy->request( HTTP::Request->new( $request->method, $uri ) );
  }
  else {
    $copy->request(undef);
  }
  my $previous = $response->previous;
  $copy->previous( $class->_without_request_secrets($previous) )
    if blessed($previous) && $previous->isa('HTTP::Response');
  return $copy;
}

=attr model

The model the failed request asked for: the C<model> of the request's JSON
body (read when the error is built, before the request is dropped), else the
engine's C<chat_model> at the time of the error (L</engine_model>). C<undef>
when neither is known.

=attr engine_model

The engine's C<chat_model> when the error was built, the fallback of
L</model>.

=cut

has response => (
  is        => 'ro',
  isa       => 'Maybe[HTTP::Response]',
  predicate => 'has_response',
);

=attr response

The L<HTTP::Response> that failed, as a copy: its status, every header and the
untruncated body. Its C<request> (and that of every C<previous> response of a
redirect chain) is reduced to the method and the URL, without userinfo and
without the C<key> / C<api_key> / C<apikey> / C<access_token> / C<token>
query parameters, and has no headers and no content: the API key and the
prompt do not travel with the error. C<undef> for an error found inside an
open stream (the stream's response is not at hand there) and for a transport
failure.

=cut

has status => (
  is         => 'ro',
  isa        => 'Maybe[Int]',
  lazy_build => 1,
);

sub _build_status {
  my ( $self ) = @_;
  return undef unless $self->has_response && defined $self->response;
  return $self->response->code;
}

=attr status

The HTTP status of L</response> (C<429>, C<529>, ...), C<200> for an error in
a successful body, C<undef> without a response (an error found inside an
open stream, a transport failure: also on the synchronous backend, where LWP
reports one as its own C<500>).

=cut

has body => (
  is         => 'ro',
  isa        => 'Maybe[Str]',
  lazy_build => 1,
);

sub _build_body {
  my ( $self ) = @_;
  return undef unless $self->has_response && defined $self->response;
  return $self->response->content;
}

=attr body

The whole response body as text (the engine passes it with its
C<Content-Encoding> undone, bounded by
L<Langertha::Role::HTTP/response_max_bytes>), not shortened to the 500
characters of L</message>.

=cut

has provider_data => (
  is        => 'ro',
  predicate => 'has_provider_data',
);

=attr provider_data

The decoded error the provider sent, when it did not come as the body of
L</response>: the C<error> object of a C<200> body, the decoded SSE / NDJSON
error event, OpenRouter's C<choices[0].error>. Without it the error is read
from L</body>.

=cut

has _provider => (
  is         => 'ro',
  isa        => 'HashRef',
  lazy_build => 1,
  init_arg   => undef,
);

sub _build__provider {
  my ( $self ) = @_;
  # read_provider_error is a hook a subclass may override (see _build_kind).
  local $@;
  my $data = $self->has_provider_data ? $self->provider_data : $self->_decoded_body;
  return $self->read_provider_error($data);
}

sub _decoded_body {
  my ( $self ) = @_;
  my $body = $self->body;
  return undef unless defined $body && $body =~ /\A\s*[\[{]/;
  local $@;
  my $data = eval { JSON::MaybeXS->new->decode($body) };
  return $data;
}

for my $field (qw( code type param provider_message metadata )) {
  has $field => (
    is      => 'ro',
    lazy    => 1,
    default => sub { $_[0]->_provider->{$field} },
  );
}

=attr code

The provider's machine-readable error code, read per wire family
(L</read_provider_error>): OpenAI's C<error.code>, Anthropic's
C<error.details.error_code>, Gemini's C<error.status> (C<RESOURCE_EXHAUSTED>),
Mistral's four-digit C<code>, OpenRouter's C<error.code>. C<undef> when the
answer names none.

=attr type

The provider's error type: OpenAI's C<error.type>, Anthropic's C<error.type>
(C<overloaded_error>), Groq's C<error.type>, llama.cpp's C<error.type>
(C<exceed_context_size_error>).

=attr param

OpenAI's C<error.param>, the request field the error is about.

=attr provider_message

The provider's own error message (C<error.message>, or Ollama's bare C<error>
string), unshortened.

=attr metadata

OpenRouter's C<error.metadata> HashRef (C<error_type>, C<provider_code>,
C<raw>, ...), C<undef> elsewhere.

=cut

has request_id => (
  is         => 'ro',
  isa        => 'Maybe[Str]',
  lazy_build => 1,
);

sub _build_request_id {
  my ( $self ) = @_;
  if ( $self->has_response && defined $self->response ) {
    for my $name (qw( request-id x-request-id )) {
      my $value = $self->response->header($name);
      return $value if defined $value && length $value;
    }
  }
  return $self->_provider->{request_id};
}

=attr request_id

The provider's id of the failed request, for a support ticket: the
C<request-id> header (Anthropic), else C<x-request-id> (OpenAI and most
OpenAI-compatible servers; header names are case-insensitive), else a
C<request_id> in the error body.

=cut

has should_retry => (
  is         => 'ro',
  isa        => 'Maybe[Str]',
  lazy_build => 1,
);

sub _build_should_retry {
  my ( $self ) = @_;
  return undef unless $self->has_response && defined $self->response;
  my $value = $self->response->header('x-should-retry');
  return undef unless defined $value;
  $value = lc $value;
  $value =~ s/\A\s+|\s+\z//g;
  return $value eq 'true' || $value eq 'false' ? $value : undef;
}

=attr should_retry

The provider's own retry advice, C<'true'> or C<'false'>: Anthropic's
C<x-should-retry> header. C<undef> when it sent none. It decides
L</is_retryable> before anything else.

=cut

has rate_limit => (
  is  => 'ro',
  isa => 'Maybe[Langertha::RateLimit]',
);

sub retry_after {
  my ( $self ) = @_;
  return undef unless defined $self->rate_limit;
  return $self->rate_limit->retry_after;
}

=attr rate_limit

The L<Langertha::RateLimit> the engine recorded from the failed response
before the error (ADR 0022), the same object as the engine's C<rate_limit>
then; C<undef> when the response carried no rate-limit header.

=method retry_after

The seconds to wait the provider asked for (C<Retry-After> /
C<retry-after-ms>), from L</rate_limit>; C<undef> when it named none.

=cut

has kind => (
  is         => 'ro',
  isa        => enum( [@KINDS] ),
  lazy_build => 1,
);

# The readers of the lazy attributes work on $_[0], which is $@ itself when a
# caller writes $@->kind; an eval under the builder would empty it. The
# builders run code a subclass may override (classification_rules,
# default_rules, read_provider_error), so they localize $@ themselves. An
# exception a hook throws still reaches the caller: die sets $@ after the
# scope is left (perl 5.14 and later).
sub _build_kind {
  my ( $self ) = @_;
  local $@;
  my $rule = $self->_first_rule('kind');
  return $rule ? $rule->{kind} : 'unknown';
}

=attr kind

A hint at the kind of failure, one of L</KINDS>, from the first matching rule
of L</classification_rules>; C<unknown> when no rule matches. Pass it to
C<new> to set it (a transport error does).

=cut

has is_retryable => (
  is         => 'ro',
  isa        => 'Bool',
  lazy_build => 1,
);

sub _build_is_retryable {
  my ( $self ) = @_;
  local $@;
  my $rule = $self->_first_rule('retryable');
  return $rule && $rule->{retryable} ? 1 : 0;
}

=attr is_retryable

A hint whether the same request may succeed later: C<1> or C<0>, from the
first matching rule of the C<retryable> list (the provider's C<x-should-retry>
first, then a kind that cannot work as it is, provider codes, the HTTP
status); C<0> when none matches, so
an unknown C<400> is not retryable. Decided separately from L</kind>: a C<429>
whose code says the quota or the credit is used up is not retryable. Pass it
to C<new> to set it.

=cut

# --- rules -----------------------------------------------------------------

sub default_rules {
  return {
    # First match wins. Provider facts are documentation-derived (the
    # llm-advisor's table on karr k389, 2026-12-09), not live-verified; the
    # prose patterns are seeded from langertha-holmgang's Target.pm. Prose is
    # matched against the provider's own message field only, never the raw
    # body (a body may echo the user's input), and word-anchored.
    kind => [
      # --- machine-readable codes first
      { match => { code => [qw(
          insufficient_quota credit_balance_exhausted billing_hard_limit_reached
          enforced_spend_limit_reached
        )] }, kind => 'quota' },
      # A bad image (OpenAI invalid_image, invalid_image_format, ...) is not a
      # model without vision.
      { match => { code_prefix => 'invalid_image' }, kind => 'unknown' },
      { match => { code => [qw( context_length_exceeded 3059 )] }, kind => 'context_exceeded' },
      { match => { type => 'exceed_context_size_error' }, kind => 'context_exceeded' },
      { match => { code => [qw( rate_limit_exceeded RESOURCE_EXHAUSTED )] }, kind => 'rate_limit' },
      { match => { type => 'rate_limit_error' }, kind => 'rate_limit' },
      { match => { type => 'overloaded_error' }, kind => 'overloaded' },
      { match => { code => 'UNAVAILABLE' }, kind => 'overloaded' },
      { match => { type => [qw( authentication_error permission_error )] }, kind => 'auth' },
      { match => { code => [qw( invalid_api_key UNAUTHENTICATED PERMISSION_DENIED )] }, kind => 'auth' },
      { match => { type => 'not_found_error' }, kind => 'not_found' },
      { match => { code => [qw( model_not_found NOT_FOUND )] }, kind => 'not_found' },
      { match => { code => [qw( content_filter content_policy_violation )] }, kind => 'content_filter' },
      # --- prose second, on the client-error statuses the providers use
      # vLLM ("... is not a multimodal model"), llama.cpp on a 400.
      { match => { status => [ 400, 413, 422 ], message => [
          '\bimage\s+input\s+is\s+not\s+supported\b',
          '\bnot\s+a\s+multimodal\s+model\b',
        ] }, kind => 'no_vision' },
      # llama.cpp without an mmproj answers this with a 500.
      { match => { status => 500, message => '\bimage\s+input\s+is\s+not\s+supported\b' }, kind => 'no_vision' },
      # OpenAI, vLLM, llama.cpp, SGLang, TGI, LiteLLM, Anthropic, generic
      { match => { status => [ 400, 413, 422 ], message => [
          '\bcontext_length_exceeded\b',
          '\bexceed_context_size',
          '\bContextWindowExceeded',
          '\bmaximum\s+context\s+length\b',
          '\bmaximum\s+model\s+length\b',
          '\bmax_model_len\b',
          '\bexceeds?\s+the\s+(?:available\s+)?context\s+(?:size|length|window)\b',
          '\blonger\s+than\s+the\s+model\'?s?\s+context\s+length\b',
          '\btokens\s*\+\s*`?max_new_tokens`?\s+must\s+be\s+<=',
          '\bcontext\s+window\s+(?:exceeded|is\s+too\s+small)\b',
          '\bprompt\s+is\s+too\s+long\b',
          # Gemini (documented 400 wording)
          '\binput\s+token\s+count\b.*\bexceeds\s+the\s+maximum\s+number\s+of\s+tokens\b',
          # vLLM: a prompt that fills the window leaves a negative max_tokens
          # (issue-derived wording)
          '\bmax_tokens\s+must\s+be\s+at\s+least\s+1,\s+got\s+-\d+',
          # SGLang (issue-derived wording)
          '\binput\s+length\s+\(\d+(?:\s+tokens)?\)\s+exceeds\s+the\s+maximum\s+allowed\s+length\b',
        ] }, kind => 'context_exceeded' },
      # --- the HTTP status last
      { match => { status => 429 }, kind => 'rate_limit' },
      { match => { status => 529 }, kind => 'overloaded' },
      { match => { status => 401 }, kind => 'auth' },
      { match => { status => 404 }, kind => 'not_found' },
    ],
    retryable => [
      # The provider's own advice wins (Anthropic x-should-retry).
      { match => { should_retry => 'true' },  retryable => 1 },
      { match => { should_retry => 'false' }, retryable => 0 },
      # A request that cannot work as it is: an exhausted quota or credit (a
      # 429 that keeps failing until someone pays), a prompt over the context
      # window, an image for a model without vision, ...
      { match => { kind => [qw(
          quota context_exceeded no_vision auth not_found content_filter
        )] }, retryable => 0 },
      # A broken GPU stays broken (langertha-holmgang).
      # A server failure, so only on the statuses a server fails with: on any
      # other the same words mean something else (maintainer, 2026-12-10).
      # 200 is a failure inside a 200 body or an open stream without a
      # three-digit provider code (see _facts): the request was accepted, the
      # server failed.
      { match => { status => [ 200, 500, 502, 503, 504 ], message => [
          '\bcuda\b', '\bout\s+of\s+memory\b', '\bdevice\s+lost\b', '\bhipError', '\brocm\s+error\b',
        ] }, retryable => 0 },
      { match => { code => [qw(
          rate_limit_exceeded server_error RESOURCE_EXHAUSTED UNAVAILABLE INTERNAL
          DEADLINE_EXCEEDED 3505 3801
        )] }, retryable => 1 },
      { match => { type => [qw( overloaded_error rate_limit_error api_error )] }, retryable => 1 },
      { match => { status => [ 408, 429, 498, 500, 502, 503, 504, 529 ] }, retryable => 1 },
    ],
  };
}

=method default_rules

    my $rules = Langertha::Error->default_rules;   # { kind => [...], retryable => [...] }

The built-in classification rules as plain data, a fresh copy on every call:
two ordered lists, C<kind> and C<retryable>, the first matching rule of each
decides. A rule is C<< { match => {...}, kind => $kind } >> or
C<< { match => {...}, retryable => 0|1 } >>; all keys of C<match> must match.
Match keys: C<code>, C<type>, C<should_retry> (exact strings) and C<status>
(a number: L</classification_status>, and C<200> for a failure inside an open
stream that names no three-digit status), each a value or an ArrayRef of
alternatives; C<code_prefix> (the
code starts with it); in the C<retryable> list also C<kind> (the decided
L</kind>, so a request that cannot work as it is -- a used-up quota, a prompt
over the context window -- is not retryable whatever its status); C<message>
is a pattern string or an ArrayRef of them, matched case-insensitively
against the provider's own message (L</provider_message>) and never against
the raw body, which may echo the user's input. Machine-readable codes come
first, prose second (gated on the statuses the providers answer with), the
HTTP status last. Plain strings and numbers only, no code references. To
classify by other rules, subclass Langertha::Error and override
L</classification_rules> or L</default_rules>, and give the engine that class
as L<Langertha::Role::HTTP/error_class> (the engine configuration file has no
section for them; see L</CUSTOMISING THE CLASSIFICATION>).

=cut

my %MATCH_KEYS = map { $_ => 1 } qw( code code_prefix type status message should_retry kind );

sub compile_rules {
  my ( $self, $rules ) = @_;
  Carp::croak( ( ref $self || $self ).'->compile_rules needs a HashRef' ) unless ref $rules eq 'HASH';
  for my $key ( sort keys %$rules ) {
    Carp::croak( "rules: unknown top-level key '$key' (kind, retryable)" ) unless $key eq 'kind' || $key eq 'retryable';
  }
  my %kinds = map { $_ => 1 } @KINDS;
  my %compiled = ( kind => [], retryable => [] );
  for my $list (qw( kind retryable )) {
    my $source = $rules->{$list} // [];
    Carp::croak( "rules: $list must be an ArrayRef" ) unless ref $source eq 'ARRAY';
    my $number = 0;
    for my $rule (@$source) {
      $number++;
      my $name = "$list rule $number";
      Carp::croak( "rules: $name must be a HashRef with a match HashRef" )
        unless ref $rule eq 'HASH' && ref $rule->{match} eq 'HASH' && %{ $rule->{match} };
      Carp::croak( "rules: $name carries both kind and retryable" )
        if exists $rule->{kind} && exists $rule->{retryable};
      for my $key ( sort keys %$rule ) {
        Carp::croak( "rules: $name has an unknown key '$key'" ) unless $key eq 'match' || $key eq $list;
      }
      my %match;
      for my $key ( sort keys %{ $rule->{match} } ) {
        Carp::croak( "rules: $name has an unknown match key '$key'" ) unless $MATCH_KEYS{$key};
        Carp::croak( "rules: $name: a kind rule cannot match on kind" ) if $key eq 'kind' && $list eq 'kind';
        my $value = $rule->{match}{$key};
        my @values = ref $value eq 'ARRAY' ? @$value : ($value);
        Carp::croak( "rules: $name: match $key must be a string or an ArrayRef of strings" )
          if !@values || grep { !defined $_ || ref $_ } @values;
        if ( $key eq 'message' ) {
          $match{$key} = [ map {
            my $pattern = $_;
            local $@;
            my $regex = eval { qr/$pattern/i };
            Carp::croak( "rules: $name: bad message pattern '$pattern': $@" ) unless $regex;
            $regex;
          } @values ];
        }
        else {
          $match{$key} = [ map {"$_"} @values ];
        }
      }
      if ( $list eq 'kind' ) {
        Carp::croak( "rules: $name: unknown kind '".( $rule->{kind} // '' )."'" )
          unless defined $rule->{kind} && $kinds{ $rule->{kind} };
        push @{ $compiled{kind} }, { match => \%match, kind => $rule->{kind} };
      }
      else {
        Carp::croak( "rules: $name: retryable must be 0 or 1" )
          unless defined $rule->{retryable} && $rule->{retryable} =~ /\A[01]\z/;
        push @{ $compiled{retryable} }, { match => \%match, retryable => 0 + $rule->{retryable} };
      }
    }
  }
  return \%compiled;
}

=method compile_rules

    my $compiled = Langertha::Error->compile_rules( $rules );

Checks a rule structure of the L</default_rules> shape and compiles its
C<message> patterns; croaks, naming the rule (C<kind rule 3>), on an unknown
top-level, rule or match key, a rule carrying both C<kind> and C<retryable>,
an unknown kind, a bad value or a pattern that does not compile.

=cut

sub classification_rules {
  my ( $self ) = @_;
  return $self->compile_rules( $self->default_rules );
}

=method classification_rules

The compiled rules L</kind> and L</is_retryable> use:
C<< compile_rules(default_rules) >>. A subclass overrides it (or
L</default_rules>) to classify by other rules. It is called once per class;
the result is kept for every later error of that class.

=cut

# Compiled rules per class: compiling runs once, not on every kind /
# is_retryable (a cache, not state: it holds only what classification_rules
# returns for that class).
my %compiled_rules_of;

sub _compiled_rules {
  my ( $self ) = @_;
  my $class = ref $self || $self;
  return $compiled_rules_of{$class} //= $self->classification_rules;
}

sub classification_status {
  my ( $self ) = @_;
  my $status = $self->status;
  return $status if defined $status && $status != 200;
  return $self->_provider->{provider_status} // $status;
}

=method classification_status

The status the rules see: L</status>, except for an error inside a C<200>
body or an open stream (status C<200> or C<undef>), where the three-digit
number the provider put into its error object counts (OpenRouter's
C<error.code>, Gemini's numeric C<error.code>, llama.cpp / vLLM). L</status>
itself keeps reporting what HTTP said. Without such a number it is C<200>
inside a body and C<undef> inside a stream; the C<status> match of the rules
sees both as C<200>.

=cut

# What the status match of the rules sees: classification_status, and 200
# for a failure inside an open stream without a three-digit provider code
# (the stream was opened by a 200; classification_status keeps undef there).
sub _rule_status {
  my ( $self ) = @_;
  my $status = $self->classification_status;
  return $status if defined $status;
  return ( $self->what // '' ) eq 'stream' ? 200 : undef;
}

sub clear_rule_cache {
  %compiled_rules_of = ();
  return;
}

=method clear_rule_cache

Drops the compiled rules of every class, so the next error compiles them again.

=cut

sub _facts {
  my ( $self, $list ) = @_;
  return {
    code         => $self->code,
    code_prefix  => $self->code,
    type         => $self->type,
    status       => $self->_rule_status,
    should_retry => $self->should_retry,
    message      => $self->provider_message,
    $list eq 'retryable' ? ( kind => $self->kind ) : (),
  };
}

sub _first_rule {
  my ( $self, $list ) = @_;
  my $facts = $self->_facts($list);
  RULE: for my $rule ( @{ $self->_compiled_rules->{$list} // [] } ) {
    for my $key ( keys %{ $rule->{match} } ) {
      my $fact = $facts->{$key};
      next RULE unless defined $fact && !ref $fact;
      my $values = $rule->{match}{$key};
      if ( $key eq 'message' ) {
        next RULE unless grep { $fact =~ $_ } @$values;
      }
      elsif ( $key eq 'code_prefix' ) {
        next RULE unless grep { index( $fact, $_ ) == 0 } @$values;
      }
      else {
        next RULE unless grep { $fact eq $_ } @$values;
      }
    }
    return $rule;
  }
  return undef;
}

# --- reading the provider's error ------------------------------------------

sub _plain { defined $_[0] && !ref $_[0] && length $_[0] }

sub read_provider_error {
  my ( $self, $data ) = @_;
  # Gemini may answer with a JSON array holding one error envelope.
  $data = $data->[0] if ref $data eq 'ARRAY';
  return {} unless defined $data;
  # A bare string is the message.
  return { provider_message => "$data" } unless ref $data;
  return {} unless ref $data eq 'HASH';
  my %out;
  # Anthropic names the request in the body, beside the error.
  $out{request_id} = $data->{request_id} if _plain( $data->{request_id} );
  # Mistral (and older vLLM) put the error at the top level, everyone else
  # under `error`.
  my $err = exists $data->{error} ? $data->{error} : $data;
  # Ollama native: {"error":"..."}.
  unless ( ref $err ) {
    $out{provider_message} = "$err" if _plain($err);
    return \%out;
  }
  return \%out unless ref $err eq 'HASH';
  # The same nested once more under `error` (as _body_error_text reads it).
  $err = $err->{error} if ref $err->{error} eq 'HASH';
  $out{provider_message} = $err->{message} if _plain( $err->{message} );
  $out{type}  = $err->{type}  if _plain( $err->{type} );
  $out{param} = $err->{param} if _plain( $err->{param} );
  # Gemini: `status` is the code (RESOURCE_EXHAUSTED), `code` only the HTTP
  # number. Anthropic: no `code`, the fine code in details.error_code.
  if ( _plain( $err->{status} ) && $err->{status} =~ /\A[A-Z_]+\z/ ) {
    $out{code} = $err->{status};
  }
  elsif ( _plain( $err->{code} ) ) {
    $out{code} = "$err->{code}";
  }
  elsif ( ref $err->{details} eq 'HASH' && _plain( $err->{details}{error_code} ) ) {
    $out{code} = $err->{details}{error_code};
  }
  # OpenRouter: error_type, provider_code, raw, ...
  $out{metadata} = $err->{metadata} if ref $err->{metadata} eq 'HASH';
  # The HTTP status a provider repeats in its error object (OpenRouter,
  # Gemini, llama.cpp, vLLM): the status of an error inside a 200 or a stream.
  $out{provider_status} = 0 + $err->{code} if _plain( $err->{code} ) && $err->{code} =~ /\A[1-5][0-9][0-9]\z/;
  return \%out;
}

=method read_provider_error

    my $fields = Langertha::Error->read_provider_error( $decoded_body );

The inbound door for a provider's error: reads the decoded body (or the
error object alone, or a bare string) into C<code>, C<type>, C<param>,
C<provider_message>, C<metadata> and C<request_id>, whichever are there. The
wire families do not collide, so one reader takes all of them:

=over 4

=item * OpenAI and OpenAI-compatible: C<< {error:{message,type,param,code}} >>
(llama.cpp, vLLM and Groq the same, with a number or nothing as C<code>).

=item * Anthropic: C<< {type:"error",error:{type,message,details:{error_code}},request_id} >>.

=item * Gemini: C<< {error:{code:<number>,message,status}} >>, also inside a
one-element array; C<status> is the code.

=item * OpenRouter: C<< {error:{code:<status>,message,metadata:{...}}} >>.

=item * Mistral: C<< {object:"error",message,type,param,code:"3059"} >> at the
top level.

=item * Ollama native: C<< {error:"..."} >>.

=back

=cut

# --- throwing --------------------------------------------------------------

sub throw {
  my ( $self, @args ) = @_;
  my $error = blessed($self) ? $self : $self->new(@args);
  # Carp skips the frames of these packages as it skips its own, so the
  # location is the one croak would have named at the caller.
  local @Carp::CarpInternal{ __PACKAGE__, ref $error } = ( 1, 1 );
  my $located = Carp::shortmess('');
  $error->_set_location($located);
  die $error;
}

=method throw

    Langertha::Error->throw( message => $text, %attributes );
    $error->throw;

Dies with the error after setting its L</location> the way C<croak> would
have: the line of the caller outside the throwing package, the full trace
under C<$Carp::Verbose>. For code that used to C<croak $text>.

=cut

sub throw_at {
  my ( $self, $file, $line, @args ) = @_;
  my $error = blessed($self) ? $self : $self->new(@args);
  $error->_set_location( _die_location( $file, $line ) );
  die $error;
}

=method throw_at

    $error->throw_at( __FILE__, __LINE__ );

Dies with the error after setting its L</location> the way C<die $text> on
that line would have. For code that used to C<die $text>; the caller passes
C<__FILE__> and C<__LINE__> because C<die> names the line of its own
statement even where C<caller> cannot (a lone statement in a block can share
the C<caller> line of the enclosing C<if>).

=cut

# What die appends to a message without a newline: " at FILE line N", the
# last read filehandle's ", <FH> line N" when there is one, and ".\n". The
# filehandle part is taken from die itself, as Carp does.
sub _die_location {
  my ( $file, $line ) = @_;
  my $location = " at $file line $line";
  if ( defined $. ) {
    local $@ = '';
    local $SIG{__DIE__};
    eval { CORE::die };
    $location .= $1 if $@ =~ /^Died at .*(, <.*?> (?:line|chunk) \d+)\.$/;
  }
  return "$location.\n";
}

sub PROPAGATE {
  my ( $self, $file, $line ) = @_;
  # A copy: the object may be held elsewhere (a Future's failure, a list of
  # collected errors), and a string re-thrown this way is a new string too.
  my $copy = $self->meta->clone_object($self);
  $copy->_set_location( $self->location."\t...propagated at $file line $line.\n" );
  return $copy;
}

=method PROPAGATE

Called by a bare C<die> (no arguments) while C<$@> holds the error: returns a
copy with the C<\t...propagated at FILE line N.> line a string would have
got; the original keeps its text.

=cut

sub as_string {
  my ( $self ) = @_;
  return $self->message.$self->location;
}

=method as_string

L</message> followed by L</location>: the text the failure always had. The
object stringifies to it.

=cut

sub TO_JSON {
  my ( $self ) = @_;
  return $self->as_string;
}

=method TO_JSON

The string form (L</as_string>), for a JSON encoder with C<convert_blessed>:
C<< JSON::MaybeXS->new( convert_blessed => 1 )->encode({ error => $@ }) >>
writes the error text as it was before. An encoder without C<convert_blessed>
(the default, and the C<encode_json> function) does not call it; encode
C<"$@"> there.

=cut

=seealso

=over

=item * L<Langertha::Role::HTTP> - builds and throws the error for a non-2xx answer

=item * L<Langertha::RateLimit> - the rate limit recorded before the error

=back

=cut

__PACKAGE__->meta->make_immutable;

1;
