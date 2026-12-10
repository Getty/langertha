package Test::ConfigHome;
# ABSTRACT: Temporary home and configuration files for the Langertha::Config tests

use strict;
use warnings;

use Exporter 'import';
use Path::Tiny qw( path );

our @EXPORT_OK = qw( config_home write_config );

# A fresh home directory (0700) under the system temp dir. The caller sets
# `local $ENV{HOME}` / `local $ENV{XDG_CONFIG_HOME}` to it: a test never reads
# or writes the real home directory.
sub config_home {
  my $home = Path::Tiny->tempdir;
  chmod 0700, "$home";
  return $home;
}

# Writes $text to $file with mode 0600, creating the parent directories with
# mode 0700 (whatever the umask), so the ownership/mode check accepts it.
sub write_config {
  my ( $file, $text ) = @_;
  $file = path($file);
  my @dirs;
  for ( my $dir = $file->parent; !$dir->exists; $dir = $dir->parent ) { unshift @dirs, $dir }
  for my $dir (@dirs) { mkdir "$dir" or die "mkdir $dir: $!"; chmod 0700, "$dir" }
  $file->spew_utf8($text);
  chmod 0600, "$file";
  return $file;
}

1;
