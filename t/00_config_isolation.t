#!/usr/bin/env perl
# ABSTRACT: every test file loads Test::ConfigIsolation, so no test reads the runner's own engine configuration
use strict;
use warnings;
use FindBin (); use lib "$FindBin::Bin/lib"; use Test::ConfigIsolation;  # k464: not your engine configuration

use Test2::Bundle::More;
use File::Find ();
use File::Spec ();
use Path::Tiny qw( path );

# Engines read $XDG_CONFIG_HOME/langertha and LANGERTHA_ENGINE_* when they are
# built (ADR 0043). prove, dzil test and above all `make test` while cpanm
# installs Langertha on a user's machine would otherwise run the suite against
# that user's configuration: tests failing (install refused) or passing for
# the wrong reason (k464). The helper only protects the files that load it,
# so this test fails naming every file that does not - a new test cannot
# forget the line - and checks in a child perl that the helper really clears
# what it promises to clear, and nothing else.

my $t_dir = $FindBin::Bin;
my $line  = 'use FindBin (); use lib "$FindBin::Bin/lib"; use Test::ConfigIsolation;  # k464: not your engine configuration';

# The scan holds the source tree only. In a built distribution the bundle's
# ExtraTests moves generated author and release tests (t/author-*.t,
# t/release-*.t) into t/; they never carry the line and are not ours to edit,
# and a red guard there would refuse every installation.
SKIP: {
  skip 'not a git checkout (a built distribution): the scan for the line runs in the source tree only', 2
    unless -e File::Spec->catfile( $t_dir, File::Spec->updir, '.git' );

  my @tests;
  File::Find::find( { no_chdir => 1, wanted => sub { push @tests, $_ if /\.t\z/ && -f $_ } }, $t_dir );
  @tests = sort @tests;
  cmp_ok( scalar @tests, '>', 1, 'test files found under ' . $t_dir );

  my @missing;
  for my $file (@tests) {
    open my $fh, '<', $file or die "$file: $!";
    my $text = do { local $/; <$fh> };
    # At column 0, outside a comment; before any Langertha module is loaded.
    my $at   = $text =~ /^[^#\n]*\buse Test::ConfigIsolation\b/m ? $-[0] : undef;
    my $lang = $text =~ /^\s*(?:use|require)\s+Langertha\b/m ? $-[0] : undef;
    push @missing, File::Spec->abs2rel( $file, $t_dir )
      unless defined $at && ( !defined $lang || $at < $lang );
  }
  is_deeply( \@missing, [], 'every t/**/*.t loads Test::ConfigIsolation before any Langertha module' )
    or diag( 'add this line after `use warnings;` in each file named above:' . "\n  " . $line );
}

# What the helper did to this process.
my $home = $Test::ConfigIsolation::CONFIG_HOME;
ok( defined $home && -d $home, 'a configuration home of its own exists' );
is( $ENV{XDG_CONFIG_HOME}, $home, 'XDG_CONFIG_HOME points at it' );
ok( File::Spec->file_name_is_absolute( $ENV{XDG_CONFIG_HOME} ), 'as an absolute path: HOME and APPDATA are not consulted' );
opendir my $dh, $home or die "$home: $!";
is_deeply( [ grep { !/\A\.\.?\z/ } readdir $dh ], [], 'it is empty' );

require Langertha::Config;
is( Langertha::Config->resolved_config_dir, path($home)->child('langertha')->stringify,
  'Langertha::Config looks in the empty home' );

# What the helper does to a runner's environment: a child perl loads it with
# dummy values set (none of them a TEST_LANGERTHA_* switch) and reports what
# is left.
{
  my %cleared = (
    LANGERTHA_ENGINE_X_MODEL => 'dummy-model',
    LANGERTHA_ENGINE_X_URL   => 'http://127.0.0.1:1',
    LANGERTHA_FOO_API_KEY    => 'dummy-legacy-key',
    LANGFUSE_PUBLIC_KEY      => 'pk-dummy',
    LANGFUSE_SECRET_KEY      => 'sk-dummy',
    LANGFUSE_URL             => 'http://127.0.0.1:1',
  );
  # Near misses of the patterns, and unrelated variables: kept as they are.
  my %kept = (
    LANGERTHA_NO_TIME          => 'dummy',
    LANGERTHA_FOO_API_KEY_NOTE => 'dummy',
    MY_LANGERTHA_ENGINE_X      => 'dummy',
    MY_LANGFUSE_URL            => 'dummy',
    OPENAI_API_KEY             => 'dummy-openai',
    OTEL_SERVICE_NAME          => 'dummy-service',
  );
  my $foreign_xdg = File::Spec->catdir( File::Spec->rootdir, 'k464-not-a-config-home' );
  local @ENV{ keys %cleared } = values %cleared;
  local @ENV{ keys %kept }    = values %kept;
  local $ENV{XDG_CONFIG_HOME} = $foreign_xdg;

  my $report = 'for my $name (sort keys %ENV) { next unless $name =~ /LANGERTHA|LANGFUSE|OPENAI|OTEL|XDG/;'
    . ' print $name, "=", $ENV{$name}, "\n" } print "XDG_IS_DIR=", ( -d $ENV{XDG_CONFIG_HOME} ? 1 : 0 ), "\n";';
  open my $child, '-|', $^X, '-I' . File::Spec->catdir( $t_dir, 'lib' ), '-MTest::ConfigIsolation', '-e', $report
    or die "cannot start $^X: $!";
  my %seen = map { chomp; split /=/, $_, 2 } <$child>;
  close $child;
  is( $?, 0, 'the child perl loads the helper' );

  is_deeply( [ grep { exists $seen{$_} } sort keys %cleared ], [],
    'LANGERTHA_ENGINE_*, legacy LANGERTHA_<NAME>_API_KEY and LANGFUSE_* are deleted' );
  is_deeply( { map { $_ => $seen{$_} } keys %kept }, \%kept, 'near misses and unrelated variables are kept' );
  isnt( $seen{XDG_CONFIG_HOME}, $foreign_xdg, 'XDG_CONFIG_HOME is replaced' );
  ok( defined $seen{XDG_CONFIG_HOME} && File::Spec->file_name_is_absolute( $seen{XDG_CONFIG_HOME} ),
    'by an absolute path' );
  is( $seen{XDG_IS_DIR}, 1, 'that exists in the child' );
}

done_testing;
