package Test::ConfigIsolation;
# ABSTRACT: Every test file runs without the developer's own engine configuration

use strict;
use warnings;

use File::Temp ();

# Engines read $XDG_CONFIG_HOME/langertha (else ~/.config/langertha, else on
# Windows %APPDATA%\langertha) and the LANGERTHA_ENGINE_<NAME>_* variables
# when they are built (ADR 0043). A test run - prove, dzil test, make test
# while cpanm installs Langertha on a user's machine - must not see the
# configuration of whoever runs it (k464). Loaded by every t/*.t (held by
# t/00_config_isolation.t), it acts once, when it is loaded:
#
# - XDG_CONFIG_HOME becomes a fresh empty directory, removed at exit. An
#   absolute XDG_CONFIG_HOME is looked at first, so neither HOME nor APPDATA
#   is consulted; both stay as they are (local::lib and PERL5LIB live there).
# - every LANGERTHA_ENGINE_* variable is deleted, and every legacy
#   LANGERTHA_<NAME>_API_KEY: an exported key turns "no key" assertions
#   (croaks, no Authorization header, the lmstudio default) into failures.
# - every LANGFUSE_* variable (Role::Langfuse and Plugin::Langfuse read
#   LANGFUSE_PUBLIC_KEY, LANGFUSE_SECRET_KEY and LANGFUSE_URL): exported keys
#   switch tracing on where t/72_langfuse.t and t/94_plugin_langfuse.t expect
#   it off. The whole prefix, so a variable read later is covered too.
#
# TEST_LANGERTHA_* (the live-test switches) stay untouched. OTEL_* stay too:
# Plugin::OTel reads them only when a test attaches it, and those tests set
# their own. Tests that want a configuration, a key or a Langfuse setting set
# it on top, with their own `local $ENV{...}` at run time
# (t/lib/Test/ConfigHome.pm).

our $CONFIG_HOME = File::Temp::tempdir( 'langertha-test-config-XXXXXX', TMPDIR => 1, CLEANUP => 1 );
chmod 0700, $CONFIG_HOME;

$ENV{XDG_CONFIG_HOME} = $CONFIG_HOME;
delete $ENV{$_} for grep { /\ALANGERTHA_ENGINE_/ || /\ALANGERTHA_[A-Z0-9]+_API_KEY\z/ || /\ALANGFUSE_/ } keys %ENV;

1;
