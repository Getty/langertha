package Langertha::Role::Warnings;
# ABSTRACT: Warnings that name the caller's line, optionally once per engine
our $VERSION = '0.507';
use Moose::Role;
use Carp qw( carp );

# Drop warnings (karr k247, ADR 0025): a request builder that leaves a value
# off the wire says so, but the carp fires in a private helper several
# Langertha frames below the caller's chat_f / chat / simple_chat_f call, and
# Carp skips only one frame. For the duration of this one warning every
# Langertha, Moose, Class::MOP, Eval::Closure and Future package on the stack
# is marked Carp-internal, so the message names the first frame outside that
# plumbing: the user's own call site (the rule of Role::AsyncHTTP's
# _caller_location). croak keeps Carp's normal location. Under an event loop
# the stack may hold no user frame; Carp then reports what it finds, it never
# dies.
#
# $once is set when the dropped value comes from an engine attribute: that
# value is the same on every request (and every chat_with_tools_f iteration),
# so it warns once per engine instance per key. A per-request value warns
# every time. The seen-set lives on the instance, never in a global.
has _warned_drops => (
  is       => 'ro',
  isa      => 'HashRef',
  init_arg => undef,
  lazy     => 1,
  default  => sub { {} },
);

# Keep this list equal to $INTERNAL in Langertha::Config (croak_at_caller,
# carp_at_caller), k469.
my $LANGERTHA_INTERNAL = qr/\A(?:Langertha|Moose|Class::MOP|Eval::Closure|Future)(?:::|\z)/;

sub langertha_carp {
  my ( $self, $message, $once ) = @_;
  return if defined $once && $self->_warned_drops->{$once}++;
  my %internal;
  for ( my $level = 0; my ($package) = caller $level; $level++ ) {
    $internal{$package} = 1 if $package =~ $LANGERTHA_INTERNAL;
  }
  local @Carp::Internal{ keys %internal } = (1) x keys %internal;
  carp $message;
  return;
}

=method langertha_carp

    $engine->langertha_carp( ref($engine).": dropping foo -- ..." );
    $engine->langertha_carp( $message, "foo=$value" );   # once per engine

Warns C<$message> with L<Carp/carp>, reported at the first stack frame outside
Langertha, Moose, Class::MOP, Eval::Closure and Future: the caller's own
C<chat_f> / C<simple_chat> line, however deep in the engine the warning was
raised. Under an event loop there may be no such frame; Carp then reports what
it finds, it never dies. With a second argument the warning fires only the
first time that key is seen on this engine instance (for a value that comes
from an engine attribute and is the same on every request); without one it
fires every time. Returns nothing. The one way request builders say they left
a value off the wire (ADR 0025); official for engine authors and roles that
build requests.

=cut

=head1 DESCRIPTION

Infrastructure role, not a capability (ADR 0016): it carries
L</langertha_carp> and the per-instance record of the warnings already given
once. Composed by L<Langertha::Role::Chat> (and through it by every chat
engine) and by L<Langertha::Role::ChatControls>.

=seealso

=over

=item * L<Langertha::Role::Chat> - Composes this role

=item * L<Langertha::Role::ChatControls> - Request controls whose drops warn through it

=back

=cut

1;
