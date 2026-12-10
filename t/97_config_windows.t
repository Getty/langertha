#!/usr/bin/env perl
# ABSTRACT: Langertha::Config on Windows - files load without the owner and mode checks, %APPDATA% as the last directory

use strict;
use warnings;
use FindBin (); use lib "$FindBin::Bin/lib"; use Test::ConfigIsolation;  # k464: not your engine configuration

use Test2::Bundle::More;
use lib 't/lib';
use Path::Tiny qw( path );
use Test::ConfigHome qw( config_home write_config );

use Langertha::Config;
use Langertha::Engine::OpenAI;

# k446, maintainer answer Q45d (2026-12-10): on Windows (MSWin32) a
# configuration file is loaded; the POSIX owner and mode checks are skipped,
# because Perl's stat there cannot say who owns a file or who may write it
# (the ACL decides). Everything else stays: never from the current
# directory, explicit paths absolute, the size cap, the YAML safety. Without
# HOME (usual on Windows) the directory is %APPDATA%\langertha.
#
# The platform is simulated by overriding Langertha::Config::_on_windows, the
# one place that asks. This test runs on Unix; it is NOT a test on real
# Windows, where nothing of this has been run.

my $home = config_home();
local $ENV{HOME}            = "$home";
local $ENV{XDG_CONFIG_HOME} = "$home/xdg";
local $ENV{LANGERTHA_OPENAI_API_KEY} = 'test-openai-key';

my $config = Langertha::Config->instance;
$config->clear_cache;

sub on_windows (&) {
  my ( $code ) = @_;
  no warnings 'redefine';
  local *Langertha::Config::_on_windows = sub { 1 };
  $config->clear_cache;
  return $code->();
}

ok( !Langertha::Config->_on_windows, 'this run is not on Windows' ) if $^O ne 'MSWin32';

# A group- and world-writable file in a world-writable directory, owned by
# "another user": refused here, loaded on Windows.
my $file = write_config( "$home/loose/openai.yaml", "langertha_engine: 1\ndefaults:\n  model: windows-model\n" );
chmod 0777, "$home/loose";
chmod 0666, "$file";
{
  no warnings 'redefine';
  local *Langertha::Config::_effective_uid = sub { 1 + ( stat "$file" )[4] };
  $config->clear_cache;
  ok( !eval { Langertha::Engine::OpenAI->new( config_file => "$file" ); 1 }, 'not on Windows: refused' );
  like( $@, qr/writable by its group or by others|owned by another user/, '  by the mode or owner check' );
  on_windows {
    my $engine = eval { Langertha::Engine::OpenAI->new( config_file => "$file" ) };
    ok( $engine, 'on Windows: the same file loads' ) or diag $@;
    is( $engine && $engine->model, 'windows-model', '  and takes effect' );
  };
}

# What stays on Windows
on_windows {
  ok( !eval { Langertha::Engine::OpenAI->new( config_file => 'openai.yaml' ); 1 }, 'on Windows: a relative path is refused' );
  like( $@, qr/config_file must be an absolute path/, '  message' );
  my $big = write_config( "$home/big/openai.yaml", "langertha_engine: 1\n" . ( '#' x ( 1024 * 1024 ) ) . "\n" );
  ok( !eval { $config->load_file("$big"); 1 }, 'on Windows: the size cap stays' );
  like( $@, qr/larger than 1048576 bytes/, '  message' );
  my $tagged = write_config( "$home/tag/openai.yaml", "langertha_engine: 1\ndefaults: !!perl/hash:Foo { model: a }\n" );
  ok( !eval { $config->load_file("$tagged"); 1 }, 'on Windows: YAML tags are still refused' );
  like( $@, qr/tags \(!name\) are not allowed/, '  message' );
  ok( !eval { $config->load_file("$home/loose"); 1 }, 'on Windows: a directory is not a file' );
  like( $@, qr/not a regular file/, '  message' );
};

# The device/inode comparison between the checked path and the open handle
# guards the owner and mode checks, so it goes with them: on Windows the
# handle's stat need not agree with the path's. Simulated by swapping the
# file between the check and the open; off Windows that is refused.
{
  my $target = write_config( "$home/swap/openai.yaml", "langertha_engine: 1\ndefaults:\n  model: before\n" );
  my $swap = sub {
    my $other = write_config( "$home/swap/other.yaml", "langertha_engine: 1\ndefaults:\n  model: swapped\n" );
    rename "$other", "$target" or die "rename: $!";
  };
  no warnings 'redefine';
  local *Langertha::Config::_before_open = sub { $swap->() };
  $config->clear_cache;
  ok( !eval { $config->load_file("$target"); 1 }, 'not on Windows: a file swapped after the check is refused' );
  like( $@, qr/changed between the check and the read/, '  message' );
  on_windows {
    my $layer = eval { $config->load_file("$target") };
    ok( $layer, 'on Windows: the device/inode comparison is skipped' ) or diag $@;
  };
}

# ----------------------------------------------------------------------
# The configuration directory: XDG_CONFIG_HOME, else HOME, else (Windows)
# APPDATA
# ----------------------------------------------------------------------
{
  local $ENV{APPDATA} = "$home/AppData/Roaming";
  is( $config->resolved_config_dir, "$home/xdg/langertha", 'XDG_CONFIG_HOME first' );
  on_windows { is( $config->resolved_config_dir, "$home/xdg/langertha", '  on Windows too' ) };
  delete local $ENV{XDG_CONFIG_HOME};
  on_windows { is( $config->resolved_config_dir, "$home/.config/langertha", 'then HOME, on Windows too' ) };
  delete local $ENV{HOME};
  is( $config->resolved_config_dir, undef, 'without HOME: no directory, APPDATA is ignored off Windows' );
  on_windows {
    is( $config->resolved_config_dir, "$home/AppData/Roaming/langertha", 'on Windows: APPDATA\\langertha' );
  };
  local $ENV{APPDATA} = 'relative';
  on_windows { is( $config->resolved_config_dir, undef, '  a relative APPDATA is ignored' ) };
}

$config->clear_cache;
done_testing;
