#!/usr/bin/env perl
# ABSTRACT: Role::Chat's helpers that other files call are public, documented, and the old private names are gone

use strict;
use warnings;
use FindBin (); use lib "$FindBin::Bin/lib"; use Test::ConfigIsolation;  # k464: not your engine configuration

use Test2::Bundle::More;

use Path::Tiny qw( path );
use Langertha::Role::Chat;

# k447 step 1: the Role::Chat methods that other files call -- the request
# builders of the envelope roles and engines, Role::Tools, Role::ReasoningEffort
# and Langertha::Chat -- were private by name only. They are the official
# surface for engine authors and engine wrappers now: defined on Role::Chat
# under the public name, documented with =method, and on every chat engine.
# No sibling distribution called any of the old names, so no alias was kept:
# an old name answering again would mean a second spelling crept back in.

my %renamed = (
  _langertha_carp            => 'langertha_carp',
  _gate_tool_choice          => 'gate_tool_choice',
  _parallel_tool_calls_kwarg => 'parallel_tool_calls_kwarg',
  _url_model                 => 'url_model',
  _warn_model_override       => 'warn_model_override',
  _system_messages           => 'system_messages',
  _normalize_content_blocks  => 'normalize_content_blocks',
  _can_stream                => 'can_stream',
  _stream_response           => 'aggregate_response',
);

my $role_meta = Langertha::Role::Chat->meta;

# k447 step 2: the warning and the request-control helpers live in roles of
# their own that Role::Chat composes; the rest stay in Role::Chat. A method is
# documented where it is defined.
my %defined_in = (
  langertha_carp            => 'Langertha::Role::Warnings',
  gate_tool_choice          => 'Langertha::Role::ChatControls',
  parallel_tool_calls_kwarg => 'Langertha::Role::ChatControls',
  normalize_content_blocks  => 'Langertha::Role::ContentBlocks',
);

for my $old ( sort keys %renamed ) {
  my $new  = $renamed{$old};
  my $home = $defined_in{$new} // 'Langertha::Role::Chat';
  ok( $role_meta->has_method($new), "Role::Chat has $new" );
  ok( !$role_meta->has_method($old), "Role::Chat no longer has $old" );
  my $method = $role_meta->get_method($new);
  is( $method && $method->original_package_name, $home, "$new is defined in $home" );
  ( my $file = "$home.pm" ) =~ s{::}{/}g;
  # The checkout holds "=method NAME"; the built dist (what smokers test) holds
  # the "=head2 NAME" Pod::Weaver turned it into. Either is the documented name.
  like( path( $INC{$file} )->slurp_utf8, qr/^=(?:method|head2) \Q$new\E$/m,
    "$new is documented as a method in $home" );
}

for my $role (qw( Langertha::Role::Warnings Langertha::Role::ChatControls Langertha::Role::ContentBlocks )) {
  ok( Langertha::Role::Chat->meta->does_role($role), "Role::Chat composes $role" );
}

# The stream aggregator is named like its neighbours aggregate_usage /
# aggregate_thinking / aggregate_tool_calls; a <x>_response method parses an
# HTTP::Response, so stream_response was never the public name.
ok( !$role_meta->has_method('stream_response'), 'Role::Chat has no stream_response' );

# Every chat engine carries the public names, and none answers to an old one.
my @engines;
for my $file ( sort( path( $INC{'Langertha/Role/Chat.pm'} )->parent(2)->child('Engine')->children(qr/\.pm\z/) ) ) {
  my $class = 'Langertha::Engine::' . $file->basename('.pm');
  my $loaded = eval "require $class; 1";    ## no critic (ProhibitStringyEval)
  ok( $loaded, "$class loads" ) or diag $@;
  next unless $loaded;
  push @engines, $class if $class->does('Langertha::Role::Chat');
}
cmp_ok( scalar @engines, '>=', 30, 'the chat engines were found' );

for my $class (@engines) {
  my @missing = grep { !$class->can($_) } values %renamed;
  my @old     = grep { $class->can($_) } keys %renamed;
  is_deeply( \@missing, [], "$class has every public name" );
  is_deeply( \@old,     [], "$class answers to no old private name" );
}

done_testing;
