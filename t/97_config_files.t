#!/usr/bin/env perl
# ABSTRACT: Langertha::Config - where configuration files are found, which are refused, the cache

use strict;
use warnings;

use Test2::Bundle::More;
use lib 't/lib';
use Cwd qw( getcwd );
use Path::Tiny qw( path );
use Test::ConfigHome qw( config_home write_config );

use Langertha::Config;
use Langertha::Engine::OpenAI;

# k446: a configuration file can change what an engine does, and later
# (phase 7) where it sends a key, so it is read only from the user's own
# configuration directory or an explicit absolute path - never from the
# current directory (a foreign checkout could redirect the url) - and, like
# ssh, never from a file someone else could have written.

my $home = config_home();
local $ENV{HOME}            = "$home";
local $ENV{XDG_CONFIG_HOME} = "$home/xdg";
delete local $ENV{$_} for grep { /\ALANGERTHA_ENGINE_/ } keys %ENV;
local $ENV{LANGERTHA_OPENAI_API_KEY} = 'test-openai-key';

my $config = Langertha::Config->instance;
$config->clear_cache;

# ----------------------------------------------------------------------
# Directory resolution
# ----------------------------------------------------------------------
is( $config->resolved_config_dir, "$home/xdg/langertha", 'XDG_CONFIG_HOME/langertha' );
like( $config->resolved_config_dir, qr/\A\Q$home\E/, 'the resolved directory is under the temporary home' );
{
  delete local $ENV{XDG_CONFIG_HOME};
  is( $config->resolved_config_dir, "$home/.config/langertha", 'without XDG_CONFIG_HOME: ~/.config/langertha' );
  local $ENV{XDG_CONFIG_HOME} = 'relative/xdg';
  is( $config->resolved_config_dir, "$home/.config/langertha", 'a relative XDG_CONFIG_HOME is ignored' );
  local $ENV{HOME} = 'relative-home';
  is( $config->resolved_config_dir, undef, 'a relative HOME gives no directory' );
  local $ENV{HOME} = '';
  is( $config->resolved_config_dir, undef, 'an empty HOME gives no directory' );
}
is( $config->hand_file('Langertha::Engine::OpenAI'), "$home/xdg/langertha/engines/openai.yaml", 'hand file' );
is( $config->generated_file('LangerthaX::Engine::CustomXXXX'), "$home/xdg/langertha/generated/customxxxx.yaml",
  'generated file, last class segment lower-cased' );
is( $config->env_name('LangerthaX::Engine::CustomXXXX'), 'CUSTOMXXXX', 'env name' );
is( $config->env_var( 'Langertha::Engine::vLLM', 'URL' ), 'LANGERTHA_ENGINE_VLLM_URL', 'env var' );

# ----------------------------------------------------------------------
# No file anywhere: an empty configuration
# ----------------------------------------------------------------------
{
  my $engine_config = $config->engine_config('Langertha::Engine::OpenAI');
  ok( $engine_config->is_empty, 'no file: empty configuration' );
  is_deeply( $engine_config->sources, [], '  no sources' );
}

# ----------------------------------------------------------------------
# Never from the current directory
# ----------------------------------------------------------------------
{
  my $cwd = getcwd();
  my $elsewhere = config_home();
  my $yaml = "langertha_engine: 1\ndefaults:\n  model: from-cwd\n";
  write_config( "$elsewhere/$_", $yaml ) for qw(
    openai.yaml engines/openai.yaml langertha/engines/openai.yaml generated/openai.yaml
    .config/langertha/engines/openai.yaml
  );
  chdir "$elsewhere" or die "chdir: $!";
  $config->clear_cache;
  my $engine = Langertha::Engine::OpenAI->new;
  is( $engine->model, 'gpt-5.6-terra', 'files named like a configuration in the current directory are ignored' );
  {
    local $ENV{XDG_CONFIG_HOME} = '.';
    local $ENV{HOME} = '.';
    $config->clear_cache;
    is( Langertha::Engine::OpenAI->new->model, 'gpt-5.6-terra', '  also with HOME and XDG_CONFIG_HOME set to .' );
  }
  {
    local $ENV{LANGERTHA_ENGINE_OPENAI_CONFIG} = 'openai.yaml';
    my $ok = eval { Langertha::Engine::OpenAI->new; 1 };
    ok( !$ok, 'a relative LANGERTHA_ENGINE_<NAME>_CONFIG is refused' );
    like( $@, qr/LANGERTHA_ENGINE_OPENAI_CONFIG must be an absolute path/, '  message' );
  }
  {
    my $ok = eval { Langertha::Engine::OpenAI->new( config_file => 'openai.yaml' ); 1 };
    ok( !$ok, 'a relative config_file is refused' );
    like( $@, qr/config_file must be an absolute path/, '  message' );
  }
  chdir $cwd or die "chdir back: $!";
}

# ----------------------------------------------------------------------
# Hand file, generated file, explicit path
# ----------------------------------------------------------------------
my $hand      = "$home/xdg/langertha/engines/openai.yaml";
my $generated = "$home/xdg/langertha/generated/openai.yaml";
write_config( $generated, "langertha_engine: 1\ndefaults:\n  model: generated-model\n  embedding_model: generated-embed\n" );
$config->clear_cache;
is( Langertha::Engine::OpenAI->new->model, 'generated-model', 'the generated file is read' );
write_config( $hand, "langertha_engine: 1\n+defaults:\n  model: hand-model\n" );
$config->clear_cache;
{
  my $engine = Langertha::Engine::OpenAI->new;
  is( $engine->model, 'hand-model', 'the hand file lies above the generated one' );
  is( $engine->embedding_model, 'generated-embed', '  and adds to it' );
  is_deeply( $engine->engine_config->sources, [ $generated, $hand ], '  sources, lowest first' );
}
{
  my $explicit = write_config( "$home/elsewhere/my-openai.yaml", "langertha_engine: 1\n+defaults:\n  model: explicit-model\n" );
  my $engine = Langertha::Engine::OpenAI->new( config_file => "$explicit" );
  is( $engine->model, 'explicit-model', 'config_file takes the place of the hand file' );
  is( $engine->embedding_model, 'generated-embed', '  the generated file still lies below it' );
  local $ENV{LANGERTHA_ENGINE_OPENAI_CONFIG} = "$explicit";
  is( Langertha::Engine::OpenAI->new->model, 'explicit-model', 'LANGERTHA_ENGINE_<NAME>_CONFIG does the same' );
  is( Langertha::Engine::OpenAI->new( config_file => $hand )->model, 'hand-model', '  config_file wins over it' );
  my $ok = eval { Langertha::Engine::OpenAI->new( config_file => "$home/missing.yaml" ); 1 };
  ok( !$ok, 'an explicit path that does not exist croaks' );
  like( $@, qr/no such file/, '  message' );
}

# ----------------------------------------------------------------------
# A broken file fails at new
# ----------------------------------------------------------------------
{
  my $broken = write_config( "$home/broken/openai.yaml", "langertha_engine: 1\ndefaults:\n  modle: x\n" );
  my $ok = eval { Langertha::Engine::OpenAI->new( config_file => "$broken" ); 1 };
  ok( !$ok, 'an invalid file makes new croak' );
  like( $@, qr/\Q$broken\E: defaults: unknown key 'modle'/, '  naming file and key' );
}

# ----------------------------------------------------------------------
# Refused files: mode and owner
# ----------------------------------------------------------------------
sub refused {
  my ( $file, $like, $name ) = @_;
  $config->clear_cache;
  my $ok = eval { Langertha::Engine::OpenAI->new( config_file => "$file" ); 1 };
  ok( !$ok, "refused: $name" );
  like( $@, $like, "  message: $name" );
}

SKIP: {
  skip 'no POSIX modes on this platform', 12 if $^O eq 'MSWin32';
  my $file = write_config( "$home/perm/openai.yaml", "langertha_engine: 1\n" );
  chmod 0620, "$file";
  refused( $file, qr/the file .* is writable by its group or by others \(mode 0620\)/, 'group-writable file' );
  chmod 0602, "$file";
  refused( $file, qr/writable by its group or by others \(mode 0602\)/, 'world-writable file' );
  chmod 0600, "$file";
  chmod 0770, "$home/perm";
  refused( $file, qr/the directory .* is writable by its group or by others/, 'group-writable directory' );
  chmod 0700, "$home/perm";
  ok( eval { Langertha::Engine::OpenAI->new( config_file => "$file" ); 1 }, 'mode 0600 in a 0700 directory is accepted' )
    or diag $@;

  my $link = path("$home/perm/link.yaml");
  symlink "$file", "$link" or die "symlink: $!";
  chmod 0666, "$file";
  refused( $link, qr/writable by its group or by others/, 'a symlink is checked at its target' );
  chmod 0600, "$file";

  {
    # Another user: anyone but the effective user and root.
    no warnings 'redefine';
    local *Langertha::Config::_effective_uid = sub { 1 + ( stat "$file" )[4] };
    if ( ( stat "$file" )[4] == 0 ) {
      pass('owned by root: a root-owned file is accepted from any user (checked below)');
      pass('  (skipped: the test runs as root)');
    }
    else {
      local $ENV{XDG_CONFIG_HOME} = "$home/none";
      refused( $file, qr/the (?:file|directory) .* is owned by another user/, 'a file owned by another user' );
    }
  }
}

SKIP: {
  skip 'the test runs as root: every file it writes is root-owned', 2 if $> == 0;
  # Under root only root-owned files count: a file a normal user owns could
  # be changed by that user.
  my $file = write_config( "$home/asroot/openai.yaml", "langertha_engine: 1\n" );
  no warnings 'redefine';
  local *Langertha::Config::_effective_uid = sub { 0 };
  refused( $file, qr/the (?:file|directory) .* is owned by another user \(uid $>\)/,
    'running as root: a file owned by a normal user is refused' );
}

# ----------------------------------------------------------------------
# Every directory on the way, the directory of every link, one read
# ----------------------------------------------------------------------
SKIP: {
  skip 'no POSIX modes on this platform', 10 if $^O eq 'MSWin32';
  my $root = config_home();
  my $safe = write_config( "$root/safe/openai.yaml", "langertha_engine: 1\ndefaults:\n  model: linked-model\n" );
  my $engines = "$root/langertha/engines";
  write_config( "$root/langertha/generated/keep.yaml", "langertha_engine: 1\n" );
  mkdir $engines or die "mkdir: $!";
  chmod 0700, $engines;
  symlink "$safe", "$engines/openai.yaml" or die "symlink: $!";
  local $ENV{XDG_CONFIG_HOME} = "$root";
  $config->clear_cache;
  is( Langertha::Engine::OpenAI->new->model, 'linked-model', 'a symlink in a safe engines/ directory is followed' );
  chmod 0777, $engines;
  $config->clear_cache;
  my $ok = eval { Langertha::Engine::OpenAI->new; 1 };
  ok( !$ok, 'a world-writable engines/ directory holding a symlink to a safe file is refused' );
  like( $@, qr/the directory \Q$engines\E is writable by its group or by others/, '  naming that directory' );
  chmod 0700, $engines;
  chmod 0777, "$root/langertha";
  $config->clear_cache;
  $ok = eval { Langertha::Engine::OpenAI->new; 1 };
  ok( !$ok, 'a world-writable langertha/ directory above engines/ is refused' );
  like( $@, qr/the directory \Q$root\E\/langertha is writable/, '  naming it' );
  chmod 0700, "$root/langertha";

  # A link to a link: the directory of the second link is checked too.
  my $hop = config_home();
  symlink "$safe", "$hop/hop.yaml" or die "symlink: $!";
  unlink "$engines/openai.yaml";
  symlink "$hop/hop.yaml", "$engines/openai.yaml" or die "symlink: $!";
  chmod 0777, "$hop";
  $config->clear_cache;
  $ok = eval { Langertha::Engine::OpenAI->new; 1 };
  ok( !$ok, 'the directory holding the second link of a chain is checked' );
  like( $@, qr/the directory \Q$hop\E is writable/, '  naming it' );
  chmod 0700, "$hop";

  # The file is swapped between the check and the read.
  my $evil = write_config( "$root/evil/openai.yaml", "langertha_engine: 1\ndefaults:\n  model: swapped-in\n" );
  {
    no warnings 'redefine';
    local *Langertha::Config::_before_open = sub {
      my ( $self, $target ) = @_;
      rename "$evil", $target or die "rename: $!";
    };
    $config->clear_cache;
    $ok = eval { Langertha::Engine::OpenAI->new; 1 };
  }
  ok( !$ok, 'a file swapped between the check and the read is refused' );
  like( $@, qr/the file changed between the check and the read/, '  message' );
  $config->clear_cache;
}

SKIP: {
  skip 'needs a root-owned /etc/hostname or /etc/passwd', 1
    unless my ($root_file) = grep { -f $_ && ( stat $_ )[4] == 0 && !( ( stat $_ )[2] & 022 ) } '/etc/hostname', '/etc/passwd';
  ok( eval { $config->check_file($root_file); 1 }, "a root-owned file passes the owner check ($root_file)" ) or diag $@;
}

SKIP: {
  skip 'only as root', 1 unless $> == 0;
  my $file = write_config( "$home/rootcase/openai.yaml", "langertha_engine: 1\n" );
  chown 65534, -1, "$file";
  refused( $file, qr/owned by another user/, 'under root a file of another user is refused' );
}

{
  no warnings 'redefine';
  local $^O = 'MSWin32';
  my $ok = eval { $config->check_file($hand); 1 };
  ok( !$ok, 'where the owner cannot be checked (Windows) files are refused' );
  like( $@, qr/the owner of a file cannot be checked on MSWin32/, '  message' );
}

{
  my $big = write_config( "$home/big/openai.yaml", "langertha_engine: 1\n" . ( '#' x ( 1024 * 1024 ) ) . "\n" );
  refused( $big, qr/larger than 1048576 bytes/, 'a file over 1 MiB' );
}

# ----------------------------------------------------------------------
# The cache: per class and path, clear_cache reloads and clears the error rules
# ----------------------------------------------------------------------
{
  $config->clear_cache;
  my $first = Langertha::Engine::OpenAI->new;
  my $second = Langertha::Engine::OpenAI->new;
  ok( $first->engine_config == $second->engine_config, 'one engine class, one cached configuration' );
  write_config( $hand, "langertha_engine: 1\n+defaults:\n  model: edited-model\n" );
  is( Langertha::Engine::OpenAI->new->model, 'hand-model', 'an edited file is not seen before clear_cache' );
  my $cleared = 0;
  {
    no warnings 'redefine';
    my $orig = \&Langertha::Error::clear_rule_cache;
    local *Langertha::Error::clear_rule_cache = sub { $cleared++; $orig->(@_) };
    Langertha::Config->clear_cache;
  }
  is( $cleared, 1, 'clear_cache clears the Langertha::Error rule cache' );
  is( Langertha::Engine::OpenAI->new->model, 'edited-model', '  and the next engine reads the file again' );
  is( $first->model, 'hand-model', '  an engine built before keeps its configuration' );
}

{
  my $other = config_home();
  $config->config_dir("$other/langertha");
  is( $config->resolved_config_dir, "$other/langertha", 'an injected config_dir wins' );
  is( Langertha::Engine::OpenAI->new->model, 'gpt-5.6-terra', '  and setting it clears the cache' );
  $config->config_dir(undef);
  $config->clear_cache;
}

done_testing;
