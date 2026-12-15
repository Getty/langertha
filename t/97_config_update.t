#!/usr/bin/env perl
# ABSTRACT: langertha config update writes a safe, generated model catalogue

use strict;
use warnings;
use FindBin (); use lib "$FindBin::Bin/lib"; use Test::ConfigIsolation;  # k464: not your engine configuration

use Test2::Bundle::More;

BEGIN {
  plan skip_all => 'fork-based HTTP::Daemon test not supported on Windows' if $^O eq 'MSWin32';
}

# k446 phases 8–9 (ADR 0032 / ADR 0043): an explicit update may learn a
# provider catalogue, but it must replace only the generated layer, preserve
# the hand layer byte-for-byte, and leave the old generated data intact on any
# bad catalogue or failed metadata probe.  All endpoints below are local.

use lib 't/lib';
use HTTP::Response;
use IPC::Open3 qw( open3 );
use JSON::MaybeXS qw( decode_json encode_json );
use Path::Tiny qw( path );
use Symbol qw( gensym );
use Test::ConfigHome qw( config_home write_config );
use Test::LocalHTTPDaemon;
use YAML::PP;

my $root   = path(__FILE__)->absolute->parent->parent;
my $script = $root->child('bin/langertha');

sub run_cli {
  my (%request) = @_;
  my @include = map { ( '-I', "$_" ) } grep { !ref } @INC;
  local %ENV = (
    PATH            => $ENV{PATH} // '',
    HOME            => $request{home},
    XDG_CONFIG_HOME => path( $request{home} )->child('.config'),
    LANG            => 'C.UTF-8',
    LC_ALL          => 'C.UTF-8',
    %{ $request{environment} // {} },
  );
  my $stderr = gensym;
  my $pid = open3( my $stdin, my $stdout, $stderr,
    $^X, @include, "$script", @{ $request{arguments} } );
  close $stdin;
  my $stdout_text = do { local $/; <$stdout> // '' };
  my $stderr_text = do { local $/; <$stderr> // '' };
  waitpid $pid, 0;
  return { stdout => $stdout_text, stderr => $stderr_text, exit => $? >> 8 };
}

sub json_response {
  my ($data, $status) = @_;
  $status //= 200;
  return HTTP::Response->new( $status, $status == 200 ? 'OK' : 'Internal Server Error',
    [ 'Content-Type' => 'application/json' ], encode_json($data) );
}

sub yaml_data {
  my ($file) = @_;
  # Booleans as JSON booleans, the way Langertha::Config reads the file.
  return YAML::PP->new( boolean => 'JSON::PP' )->load_string( path($file)->slurp_utf8 );
}

sub mode_of { return sprintf '%04o', ( stat "$_[0]" )[2] & 07777 }

sub request_log {
  my ($file) = @_;
  return () unless -e $file;
  return map { decode_json($_) } path($file)->lines;
}

subtest 'a non-probing engine writes a sorted generated catalogue and no hand data' => sub {
  my $home = config_home();
  my $hand = write_config( "$home/.config/langertha/engines/openai.yaml", <<'YAML' );
langertha_engine: 1
learned:
  hand-only: { image_input: true }
YAML
  my $hand_before = $hand->slurp_raw;
  my $log = path($home)->child('requests.jsonl');
  my $server = Test::LocalHTTPDaemon->start( sub {
    my ($request) = @_;
    $log->append( encode_json( { method => $request->method, path => $request->uri->path } ) . "\n" );
    return json_response( { data => [ { id => 'zeta' }, { id => 'alpha' }, { id => 'zeta' }, { id => 'beta' } ] } )
      if $request->uri->path eq '/openai/v1/models';
    return json_response( { error => 'no route' }, 404 );
  } );

  my $run = run_cli(
    home => "$home",
    environment => {
      LANGERTHA_ENGINE_OPENAI_URL     => $server->url . '/openai/v1',
      LANGERTHA_ENGINE_OPENAI_API_KEY => 'local-test-key',
    },
    arguments => [qw( config update OpenAI )],
  );
  is $run->{exit}, 0, 'update exits successfully' or diag $run->{stderr};
  my $generated = path($home)->child('.config/langertha/generated/openai.yaml');
  is $run->{stdout}, "$generated\n", 'success stdout is only the absolute target path';
  is $hand->slurp_raw, $hand_before, 'the hand file is byte-for-byte unchanged';
  ok -e $generated, 'the generated file was created';
  SKIP: {
    skip 'no generated file after failed update', 8 unless -e $generated;
    is_deeply yaml_data($generated), {
      langertha_engine => 1,
      models => { alpha => {}, beta => {}, zeta => {} },
    }, 'generated data is only the schema marker and a deduplicated model map';
    my $yaml = $generated->slurp_utf8;
    cmp_ok index( $yaml, 'alpha:' ), '<', index( $yaml, 'beta:' ), 'models are serialized lexically (alpha before beta)';
    cmp_ok index( $yaml, 'beta:' ),  '<', index( $yaml, 'zeta:' ), 'models are serialized lexically (beta before zeta)';
    is mode_of($generated), '0600', 'generated file is private';
    is mode_of($generated->parent), '0700', 'new generated directory is private';
    is_deeply [ request_log($log) ], [ { method => 'GET', path => '/openai/v1/models' } ],
      'an engine without model metadata makes no probe request';

    my $first = $generated->slurp_raw;
    $run = run_cli(
      home => "$home",
      environment => {
        LANGERTHA_ENGINE_OPENAI_URL     => $server->url . '/openai/v1',
        LANGERTHA_ENGINE_OPENAI_API_KEY => 'local-test-key',
      },
      arguments => [qw( config update OpenAI )],
    );
    is $run->{exit}, 0, 'the same update succeeds again' or diag $run->{stderr};
    is $generated->slurp_raw, $first, 'the generated YAML is deterministic';
  }
};

subtest 'a config-only update uses the command base and only its own configuration' => sub {
  my $home = config_home();
  my $hand = write_config( "$home/.config/langertha/engines/mygateway.yaml", <<'YAML' );
langertha_engine: 1
extends: OpenAI
YAML
  my $hand_before = $hand->slurp_raw;
  my $log = path($home)->child('requests.jsonl');
  my $server = Test::LocalHTTPDaemon->start( sub {
    my ($request) = @_;
    $log->append( encode_json( { path => $request->uri->path, authorization => scalar $request->header('Authorization') } ) . "\n" );
    return json_response( { data => [ { id => 'gateway-b' }, { id => 'gateway-a' } ] } )
      if $request->uri->path eq '/gateway/v1/models';
    return json_response( { error => 'the base configuration must not be used' }, 500 );
  } );

  my $run = run_cli(
    home => "$home",
    environment => {
      LANGERTHA_ENGINE_OPENAI_URL       => $server->url . '/base/v1',
      LANGERTHA_ENGINE_OPENAI_API_KEY   => 'base-key-must-not-be-sent',
      LANGERTHA_ENGINE_MYGATEWAY_URL    => $server->url . '/gateway/v1',
      LANGERTHA_ENGINE_MYGATEWAY_API_KEY => 'own-key',
    },
    arguments => [qw( config update --base OpenAI MyGateway )],
  );
  is $run->{exit}, 0, 'config-only update exits successfully' or diag $run->{stderr};
  my $generated = path($home)->child('.config/langertha/generated/mygateway.yaml');
  is $run->{stdout}, "$generated\n", 'config-only success names its own generated file';
  ok -e $generated, 'the config-only generated file was created';
  SKIP: {
    skip 'no generated file after failed config-only update', 3 unless -e $generated;
    is_deeply yaml_data($generated), {
      langertha_engine => 1,
      models => { 'gateway-a' => {}, 'gateway-b' => {} },
    }, 'the generated file is keyed by the own name';
    is $hand->slurp_raw, $hand_before, 'the config-only hand file is untouched';
    is_deeply [ request_log($log) ], [ {
      path => '/gateway/v1/models', authorization => 'Bearer own-key',
    } ], 'the supplied base constructs the engine, but only own URL and key reach the request';
  }
};

subtest 'a catalogue probe writes only facts it actually received' => sub {
  my $home = config_home();
  my $log = path($home)->child('requests.jsonl');
  my $server = Test::LocalHTTPDaemon->start( sub {
    my ($request) = @_;
    $log->append( encode_json( { path => $request->uri->path } ) . "\n" );
    return json_response( { models => [
      { key => 'vision-model', capabilities => { vision => JSON::MaybeXS::true() } },
      { key => 'text-model',   capabilities => { vision => JSON::MaybeXS::false() } },
      { key => 'unknown-model' },
      { key => 'provider-only', capabilities => { vision => JSON::MaybeXS::true() } },
    ] } ) if $request->uri->path eq '/lm/api/v1/models';
    return json_response( { error => 'no route' }, 404 );
  } );

  my $run = run_cli(
    home => "$home",
    environment => { LANGERTHA_ENGINE_LMSTUDIO_URL => $server->url . '/lm' },
    arguments => [qw( config update LMStudio )],
  );
  is $run->{exit}, 0, 'update with a model_metadata_format exits successfully' or diag $run->{stderr};
  my $generated = path($home)->child('.config/langertha/generated/lmstudio.yaml');
  ok -e $generated, 'the metadata-capable generated file was created';
  SKIP: {
    skip 'no generated file after failed metadata update', 2 unless -e $generated;
    is_deeply yaml_data($generated), {
      langertha_engine => 1,
      models => {
        'text-model' => {}, 'unknown-model' => {}, 'vision-model' => {}, 'provider-only' => {},
      },
      learned => {
        'text-model' => { image_input => JSON::MaybeXS::false() },
        'vision-model' => { image_input => JSON::MaybeXS::true() },
        'provider-only' => { image_input => JSON::MaybeXS::true() },
      },
    }, 'the complete catalogue is written with only provider-delivered image facts';
    is scalar request_log($log), 2, 'the catalogue endpoint is read once to list and once to probe';
  }
};

subtest 'an empty catalogue or a failed probe leaves the old generated file intact' => sub {
  my $home = config_home();
  my $generated = write_config( "$home/.config/langertha/generated/openai.yaml", <<'YAML' );
# Keep every byte of this old generated layer on failure.
langertha_engine: 1
models: { old: {} }
YAML
  my $before = $generated->slurp_raw;
  my $server = Test::LocalHTTPDaemon->start( sub {
    my ($request) = @_;
    return json_response( { data => [] } ) if $request->uri->path eq '/empty/v1/models';
    return json_response( { error => 'no route' }, 404 );
  } );
  my $run = run_cli(
    home => "$home",
    environment => {
      LANGERTHA_ENGINE_OPENAI_URL     => $server->url . '/empty/v1',
      LANGERTHA_ENGINE_OPENAI_API_KEY => 'local-test-key',
    },
    arguments => [qw( config update OpenAI )],
  );
  isnt $run->{exit}, 0, 'an empty model list is an error';
  like $run->{stderr}, qr/(?:model|catalogue).*empty|empty.*(?:model|catalogue)/i,
    'the empty list error says why the update was refused';
  is $generated->slurp_raw, $before, 'the old generated file survives an invalid catalogue';

  my $lm_generated = write_config( "$home/.config/langertha/generated/lmstudio.yaml", <<'YAML' );
langertha_engine: 1
models: { old-lm: {} }
YAML
  my $lm_before = $lm_generated->slurp_raw;
  my $calls = 0;
  my $probe_server = Test::LocalHTTPDaemon->start( sub {
    my ($request) = @_;
    return json_response( { models => [ { key => 'fresh' } ] } )
      if $request->uri->path eq '/probe-fails/api/v1/models' && ++$calls == 1;
    return json_response( { error => 'metadata unavailable' }, 500 )
      if $request->uri->path eq '/probe-fails/api/v1/models';
    return json_response( { error => 'no route' }, 404 );
  } );
  $run = run_cli(
    home => "$home",
    environment => { LANGERTHA_ENGINE_LMSTUDIO_URL => $probe_server->url . '/probe-fails' },
    arguments => [qw( config update LMStudio )],
  );
  isnt $run->{exit}, 0, 'a metadata probe failure is an error';
  like $run->{stderr}, qr/model metadata probe failed: 500/, 'the provider probe failure is reported';
  is $lm_generated->slurp_raw, $lm_before, 'the old generated file survives a failed probe';
};

# The generated file says "the next update replaces this file". An old one the
# engine refuses (a schema version from another Langertha, an edit by hand)
# must not block the update that replaces it; the hand file still counts.
subtest 'a generated file the engine refuses does not block its replacement' => sub {
  my $home = config_home();
  my $generated = write_config( "$home/.config/langertha/generated/openai.yaml", <<'YAML' );
langertha_engine: 2
models: { old: {} }
YAML
  my $hand = write_config( "$home/.config/langertha/engines/openai.yaml", <<'YAML' );
langertha_engine: 1
YAML
  my $log = path($home)->child('requests.jsonl');
  my $server = Test::LocalHTTPDaemon->start( sub {
    my ($request) = @_;
    $log->append( encode_json( { path => $request->uri->path } ) . "\n" );
    return json_response( { data => [ { id => 'fresh' } ] } ) if $request->uri->path eq '/v1/models';
    return json_response( { error => 'no route' }, 404 );
  } );
  my $run = run_cli(
    home => "$home",
    environment => {
      LANGERTHA_ENGINE_OPENAI_URL     => $server->url . '/v1',
      LANGERTHA_ENGINE_OPENAI_API_KEY => 'local-test-key',
    },
    arguments => [qw( config update OpenAI )],
  );
  is $run->{exit}, 0, 'the update replaces a refused generated file' or diag $run->{stderr};
  is_deeply yaml_data($generated), { langertha_engine => 1, models => { fresh => {} } },
    'the refused generated file is replaced by the fresh catalogue';
  is_deeply [ request_log($log) ], [ { path => '/v1/models' } ], 'the request went to the configured url';

  my $broken_hand = write_config( "$home/.config/langertha/engines/openai.yaml", <<'YAML' );
langertha_engine: 2
YAML
  my $before = $generated->slurp_raw;
  $run = run_cli(
    home => "$home",
    environment => {
      LANGERTHA_ENGINE_OPENAI_URL     => $server->url . '/v1',
      LANGERTHA_ENGINE_OPENAI_API_KEY => 'local-test-key',
    },
    arguments => [qw( config update OpenAI )],
  );
  isnt $run->{exit}, 0, 'a refused hand file still stops the update';
  like $run->{stderr}, qr{engines/openai\.yaml: langertha_engine: unsupported version 2},
    'the refused hand file is named';
  unlike $run->{stderr}, qr/ at \S+ line \d+/, 'the error carries no Perl source location';
  is $generated->slurp_raw, $before, 'the generated file is left as it was';
};

# A script reads the one line on stdout as the path of the written file, so it
# must be the path's bytes as the environment gave them: an output encoding
# layer reads those bytes as Latin-1 and encodes them a second time
# (`hömé` came out as `hÃ¶mÃ©`). The same holds for a path in an error.
subtest 'a non-ASCII configuration path is printed as its own bytes' => sub {
  my $temp = config_home();   # held: the directory goes with the object
  my $home = $temp->child("h\xc3\xb6m\xc3\xa9");
  mkdir "$home" or die "mkdir $home: $!";
  chmod 0700, "$home";
  my $server = Test::LocalHTTPDaemon->start( sub {
    my ($request) = @_;
    return json_response( { data => [ { id => 'fresh' } ] } ) if $request->uri->path eq '/v1/models';
    return json_response( { error => 'no route' }, 404 );
  } );
  my %environment = (
    LANGERTHA_ENGINE_OPENAI_URL     => $server->url . '/v1',
    LANGERTHA_ENGINE_OPENAI_API_KEY => 'local-test-key',
  );
  my $run = run_cli( home => "$home", environment => \%environment, arguments => [qw( config update OpenAI )] );
  is $run->{exit}, 0, 'the update under a non-ASCII home succeeds' or diag $run->{stderr};
  my $generated = $home->child('.config/langertha/generated/openai.yaml');
  is $run->{stdout}, "$generated\n", 'stdout is the bytes of the path, not encoded twice';

  write_config( "$home/.config/langertha/engines/openai.yaml", "langertha_engine: 2\n" );
  $run = run_cli( home => "$home", environment => \%environment, arguments => [qw( config update OpenAI )] );
  is $run->{exit}, 1, 'a refused hand file under a non-ASCII home fails';
  my $hand = $home->child('.config/langertha/engines/openai.yaml');
  like $run->{stderr}, qr/\Q$hand\E: langertha_engine: unsupported version 2/,
    'the error names the path with its own bytes';
};

# The read-back runs the checks an engine applies; when they refuse, the
# error must name the file the user knows (the target), not the temporary
# file that is already gone, and the old file must stay.
subtest 'an update refused by a group-writable directory keeps the old file' => sub {
  my $home = config_home();
  my $generated = write_config( "$home/.config/langertha/generated/openai.yaml", <<'YAML' );
langertha_engine: 1
models: { old: {} }
YAML
  my $before = $generated->slurp_raw;
  chmod 0770, $generated->parent->stringify;
  my $server = Test::LocalHTTPDaemon->start( sub {
    my ($request) = @_;
    return json_response( { data => [ { id => 'fresh' } ] } ) if $request->uri->path eq '/v1/models';
    return json_response( { error => 'no route' }, 404 );
  } );
  my $run = run_cli(
    home => "$home",
    environment => {
      LANGERTHA_ENGINE_OPENAI_URL     => $server->url . '/v1',
      LANGERTHA_ENGINE_OPENAI_API_KEY => 'local-test-key',
    },
    arguments => [qw( config update OpenAI )],
  );
  is $run->{exit}, 1, 'the update fails';
  is $run->{stdout}, '', 'no path is printed';
  like $run->{stderr}, qr/\Q$generated\E: refused, the directory \S+ is writable by its group or by others \(mode 0770\)/,
    'the error names the target file and the reason';
  unlike $run->{stderr}, qr/\.openai\.yaml\./, 'the temporary file is not named';
  is $generated->slurp_raw, $before, 'the old generated file is left as it was';
  is_deeply [ sort map { $_->basename } $generated->parent->children ], ['openai.yaml'],
    'no temporary file is left behind';
};

# Exit 2 is "the command line is wrong", distinct from 1 (the update failed):
# usage on stderr, nothing on stdout, nothing written.
subtest 'a wrong command line exits with 2 and the usage' => sub {
  my $home = config_home();
  my $usage = "usage: langertha config update [--base BASE] ENGINE\n";
  for my $arguments (
    [],
    [qw( config )],
    [qw( update OpenAI )],
    [qw( models update OpenAI )],
    [qw( config list OpenAI )],
    [qw( config update )],
    [ 'config', 'update', '' ],
    [qw( config update OpenAI Anthropic )],
    [qw( config update --bogus OpenAI )],
    [qw( config update --base )],
  ) {
    my $shown = join ' ', map { length $_ ? $_ : q{''} } @$arguments;
    my $run = run_cli( home => "$home", arguments => $arguments );
    is $run->{exit}, 2, "exit 2: langertha $shown";
    is $run->{stdout}, '', "nothing on stdout: langertha $shown";
    like $run->{stderr}, qr/\Q$usage\E\z/, "the usage on stderr: langertha $shown";
  }
  ok !-e path($home)->child('.config/langertha/generated'), 'nothing was written';
};

done_testing;
