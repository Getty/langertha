package Langertha::Request::SyncHTTP;
# ABSTRACT: Synchronous LWP-backed HTTP client satisfying the async do_request contract
our $VERSION = '0.507';
use Moose;
use Future;

has user_agent => (
  is => 'ro',
  required => 1,
);

=attr user_agent

The synchronous HTTP client used to run the request, normally an
L<LWP::UserAgent>. Any object with a
C<< ->request($http_request [, $content_cb]) >> method that returns an
L<HTTP::Response> satisfies the contract. Required.

=cut

sub do_request {
  my ( $self, %args ) = @_;
  my $request   = $args{request};
  my $on_header = $args{on_header};

  if ($on_header) {
    my ( $chunk_handler, $header_seen, $callback_error );
    my $received = 0;
    my $response = $self->user_agent->request($request, sub {
      my ( $data, $header_response ) = @_;
      $received += length $data;
      my $ok = eval {
        unless ($header_seen) {
          $header_seen   = 1;
          $chunk_handler = $on_header->($header_response);
        }
        $chunk_handler->($data) if $chunk_handler;
        1;
      };
      return if $ok;
      # Remember the original exception (objects survive), then die again so
      # LWP stops reading the body.
      $callback_error = $@ || "streaming callback died\n";
      die $callback_error;
    });

    # LWP catches a die in the content callback (and a mid-body read failure)
    # and records it as X-Died on an otherwise successful-looking response.
    # Fail like Net::Async::HTTP does instead of resolving a truncated stream.
    return Future->fail( $callback_error, http => $response, $request )
      if defined $callback_error;
    if ( defined( my $died = $response->header('X-Died') ) ) {
      $died .= "\n" unless $died =~ /\n\z/;
      # No byte within LWP's timeout (Net::HTTP::Methods dies "read timeout")
      # after the stream began: what Net::Async::HTTP reports as a
      # stall_timeout, so name it the same (k454 review).
      return Future->fail( $died, ( $died =~ /\Aread timeout\b/ ? 'stall_timeout' : 'http' ), $response, $request );
    }
    # The content callback saw the body of a success; any other body LWP
    # accumulated on the response.
    $received = length ${ $response->content_ref } unless $header_seen;

    # LWP never runs the content callback for a non-success response (the
    # body is accumulated on the response instead), nor for an internal error
    # (connection refused, DNS, timeout) or an empty body. Net::Async::HTTP
    # calls on_header for every response and hands it the body, so do the
    # same here once the request is done.
    my $ok = eval {
      unless ($header_seen) {
        $header_seen   = 1;
        $chunk_handler = $on_header->($response);
        my $body = $response->content;
        $chunk_handler->($body) if $chunk_handler && defined $body && length $body;
      }
      1;
    };
    return Future->fail( $@ || "streaming callback died\n", http => $response, $request )
      unless $ok;
    # A body cut off before its Content-Length fails here: after the caller
    # saw the headers and the bytes that came (its status and rate limit come
    # from there), before the end-of-body signal, the order Net::Async::HTTP
    # keeps (k455 review).
    if ( defined( my $short = $self->_short_body_error( $response, $received, $request ) ) ) {
      return Future->fail( $short, http => $response, $request );
    }
    $ok = eval {
      $chunk_handler->(undef) if $chunk_handler;   # the async end-of-body signal
      1;
    };
    return Future->fail( $@ || "streaming callback died\n", http => $response, $request )
      unless $ok;
    return Future->done($response);
  }

  my $response = $self->user_agent->request($request);
  if ( defined( my $short = $self->_short_body_error( $response, length ${ $response->content_ref }, $request ) ) ) {
    return Future->fail( $short, http => $response, $request );
  }
  return Future->done($response);
}

# LWP (Net::HTTP) stops reading a Content-Length body at EOF and returns what
# came as if it were all of it: no X-Died, no Client-Aborted (karr k455).
# Net::Async::HTTP fails the request ("Connection closed while awaiting
# body"), so the shim compares the length itself and fails with the same text
# plus the byte count, ending in a newline like the shim's other failure
# texts. LWP keeps a Content-Encoding body encoded, so the length compares with
# the bytes on the wire, gzip included. Only a response that came from the
# network is compared (LWP sets Client-Peer on it, cut off or not): a
# user_agent that builds its responses itself (a mock, a replay) may carry a
# Content-Length that does not match. Not compared: a body LWP already
# marked (X-Died, Client-Aborted: the stream path above fails on X-Died, and
# a caller that capped the body, such as Langertha::Content::Image's
# max_size, reads the marker itself), a chunked body (the chunked framing wins over a
# Content-Length; LWP moves the header to Client-Transfer-Encoding), and the
# answers that have no body whatever they announce (HEAD, 1xx, 204, 304).
# Returns the failure text, or nothing when the body is whole.
sub _short_body_error {
  my ( $self, $response, $received, $request ) = @_;
  return unless defined $response->header('Client-Peer');
  return if defined $response->header('X-Died') || defined $response->header('Client-Aborted');
  return if defined $response->header('Transfer-Encoding') || defined $response->header('Client-Transfer-Encoding');
  my $length = $response->header('Content-Length');
  return unless defined $length && $length =~ /\A\s*(\d+)\s*\z/;
  $length = $1;
  return if $received >= $length;
  return if $response->code =~ /\A(?:1\d\d|204|304)\z/;
  my $sent = $response->request // $request;
  return if $sent && uc( $sent->method ) eq 'HEAD';
  return "Connection closed while awaiting body ($received of $length bytes of its Content-Length arrived)\n";
}

=method do_request

    my $future = $client->do_request( request => $http_request );

    my $future = $client->do_request(
      request   => $http_request,
      on_header => sub {
        my ($response) = @_;
        return sub { my ($data) = @_; ... };   # per-chunk, undef at end
      },
    );

Runs C<$http_request> synchronously through L</user_agent> and returns an
already-complete L<Future> resolving to the L<HTTP::Response>. No event loop
is involved: because the future is already ready, any C<await> on it (or
C<< ->get >>) resolves immediately, so the whole C<_f> chain runs
synchronously and sequentially.

When an C<on_header> callback is given the request streams: L<LWP::UserAgent>'s
per-chunk content callback is bridged to the contract — C<on_header> is called
once with the L<HTTP::Response> (headers) and returns a chunk-sub, which then
receives each body chunk as LWP reads it from the socket and finally C<undef>
once to signal end-of-body. Delivery is incremental (the first chunk reaches
the caller before the body has finished arriving, so time-to-first-token is
real) but blocking: the calling thread waits inside the request until the
stream ends.

LWP runs the content callback only for a successful response. For a
non-success status, and for an LWP-internal error response (connection
refused, DNS failure, timeout), the shim still calls C<on_header> once with
the response and hands the chunk-sub the accumulated body, then C<undef> —
the same sequence L<Net::Async::HTTP> produces, so the caller's
C<< $response->is_success >> check fires the same way on both backends.

If the chunk-sub (or C<on_header>) dies, or LWP aborts reading the body
mid-stream (recorded in its C<X-Died> header), the returned future B<fails>
with that exception and no C<undef> end signal is sent: a truncated stream is
never resolved as a success.

A body that ends before its C<Content-Length> (the connection closed early)
fails the future too, on both paths, with the category C<http> and the text
L<Net::Async::HTTP> fails with, C<Connection closed while awaiting body>,
followed by the byte count and a newline: C<Connection closed while awaiting
body (I<received> of I<length> bytes of its Content-Length arrived)>. LWP
itself returns such a body as if it were complete. When streaming, C<on_header>
and the chunk-sub have seen the headers and the bytes that arrived before the
future fails, and no C<undef> end signal follows, as on L<Net::Async::HTTP>.
Only a response that came from the network (LWP sets C<Client-Peer> on it) is
compared, so a L</user_agent> that builds its responses itself is not held to
their C<Content-Length>. A body LWP marked itself (C<X-Died>,
C<Client-Aborted>, e.g. stopped at C<max_size>) is left to the handling above;
a chunked body, C<HEAD>, C<1xx>, C<204> and C<304> are not compared.

This is the drop-in fallback backend for the async C<do_request> contract
(L<Langertha::Role::AsyncHTTP>): HTTP error statuses (4xx/5xx) B<resolve>
with the response — they do not fail the future — so the caller checks
C<< $response->is_success >>, exactly as with L<Net::Async::HTTP>.

=cut

__PACKAGE__->meta->make_immutable;

=seealso

=over

=item * L<Langertha::Role::AsyncHTTP> - Backend selection that falls back to this shim

=item * L<Langertha::Role::HTTP> - Provides the C<user_agent> this shim runs over

=back

=cut

1;
