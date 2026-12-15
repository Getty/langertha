package Langertha::Config::Engine;
# ABSTRACT: The validated, immutable configuration of one engine class
our $VERSION = '0.507';
use Moose;
use Carp qw( carp croak );
use Moose::Util::TypeConstraints qw( find_type_constraint );
use B ();
use Scalar::Util qw( refaddr );
use JSON::MaybeXS ();
use Langertha::Reasoning::Profile;
use Langertha::Role::Capabilities ();

with 'Langertha::Manifest::Validation';

=head1 SYNOPSIS

    use Langertha::Config;

    # Normally built for you: every engine carries its own as engine_config
    my $config = $engine->engine_config;

    my $model  = $config->default('model');                  # undef when no file sets it
    my $models = $config->merge_list( static_models => $builtin_list );

    # Validate one parsed file by hand (croaks naming the source and the key)
    my $layer = Langertha::Config::Engine->validate_layer( $data, '/path/x.yaml' );

=head1 DESCRIPTION

The configuration of one engine B<class> (never of an instance), read from
the files L<Langertha::Config> finds for it and merged in layer order:
the generated file below the hand-written one. Built-in data in the engine
code lies below both, the environment and the constructor above both; those
layers are applied where the value is used, not here.

A file is plain data and is validated strictly, like the provider manifest
(L<Langertha::Manifest>):

=over

=item * the schema marker C<langertha_engine: 1> is required; any other
version croaks before anything else is checked;

=item * an unknown key at any level croaks naming the file and the key; a
secret-shaped key (C<api_key>, C<token>, C<password>, ...) croaks saying that
secrets never go into a configuration file;

=item * every value has a fixed type; URLs carry no credentials, query or
fragment.

=back

=head2 The schema

    langertha_engine: 1
    extends: OpenAI                   # config-only engines: must name the base
    provider_name: my-gateway         # config-only engines: trace / manifest name
    verification: unverified          # live | documentation-derived | unverified
    engine:
      dialect: openai-chat            # checked against the engine's wire
      base_url: https://llm.example.com/v1   # the url, below ENV and constructor; hand file only
      auth: api_key                   # inert
    defaults:
      model: my-model
      embedding_model: my-embedder
      transcription_model: my-whisper
      image_model: my-painter
      response_size:                  # or one number for every model
        my-model: 8192                # exact id
        /^my-/: 4096                  # pattern, the longest matching one wins
        default: 2048                 # every other model
    +static_models:
      - id: my-model
      - my-other-model                # a plain string is an id
    models:                           # data only (langertha config update writes the ids)
      my-model:
        context_window: 131072
        price: { input_per_million: 1, output_per_million: 2 }
    +capabilities:
      - match: /^my-model/i
        image_input: true
    +reasoning_profiles:
      - { match: my-model, like: gpt-5.6-terra }
    learned:                          # provider facts (langertha config update writes them)
      my-model: { image_input: true }

C<defaults>, C<static_models>, C<capabilities>, C<reasoning_profiles>,
C<learned> (L</learned_facts>), C<verification>
(L<Langertha::Role::Configured/verification_level>), C<engine.base_url> and
C<engine.dialect> have an effect in this release, and for a config-only engine
(L<Langertha/Config-only engines>) C<extends> and C<provider_name> too (see
L<Langertha::Role::Configured>). C<engine.auth> and C<models> - and
C<extends> and C<provider_name> in the file of an engine with a class of its
own - are parsed, validated and stored, and do B<nothing> yet.

C<defaults.response_size> is a number (the size for every model) or a map
whose keys are an exact model id, a C</pattern/> (see L</match>) or the word
C<default>; a model really called C<default> is written C</^default$/>.
A quoted C<"*"> is refused: write C<default>. See
L<Langertha::Role::Configured/Response sizes> for how a size is chosen, and
L</response_size_for>.

Two sections of earlier drafts are refused with a message saying where the
setting went: C<errors> (error classification is code: override
C<classification_rules> in an own subclass of L<Langertha::Error> and pass
it to the engine as L<Langertha::Role::HTTP/error_class>) and
C<response_sizes> (now C<defaults.response_size>), with or without C<+> or
C<->.

=head2 The generated file

The generated file (C<generated/E<lt>nameE<gt>.yaml>, written by
L<Langertha::Config::Update>) never carries C<engine>, C<extends> or
C<provider_name>, in any form: what the engine is and where it talks is said
by hand, never by data a provider reported. Such a file is refused like any
invalid one (L</validate_layer> with C<< origin => 'generated' >>). Every
other section is allowed there and lies below the hand-written file.

=head2 Merge operators

Every list and map section (C<defaults>, C<engine>, C<static_models>,
C<models>, C<capabilities>, C<reasoning_profiles>, C<learned>) takes three
forms of its key:

=over

=item * C<+key> adds to the value of the layer below. This is the normal case.

=item * C<-key> removes entries from the value of the layer below: a list of
names. An entry's name is its C<id> (C<static_models>, C<models>,
C<learned>), its C<match> string as written (the rule lists; a built-in
C<qr//> rule or reasoning profile row as C</pattern/flags>, see
L</match_string>) or the key (C<defaults>, C<engine>). A name that matches
nothing below (built-in data included) warns once, naming the file, the entry
and the names it could have used - for every list and map section. A
C<-defaults> / C<-engine> key never warns: a typo there croaks at load, and a
key no file below sets falls back to the engine's own value, which is what
the removal asks for (so C<-defaults: [response_size]> is quiet without a
generated file).

=item * a bare C<key> replaces the whole value of the layer below. For the
rule lists and C<static_models> that includes the built-in data of the
engine: a bare C<capabilities:> replaces every built-in per-model capability
rule of the engine, also the ones that switch features per model generation
(Gemini's generations, Anthropic's forced-tool rules), so every model is left
with the flags of the composed roles and the file's rules. To add or correct
one model's rule, write C<+capabilities>.

=item * C<defaults> and C<engine> are the exception: they hold single values
and always merge key by key, so a bare C<defaults:> and C<+defaults:> do the
same - they change only the keys they name, and every key they leave out
stays as the layer below has it (the generated file, then the engine's own
value). Only C<-defaults: [key]> takes a key away; the engine's own value
applies then. A bare C<defaults:> may stand together with C<-defaults:> in
one file (the removal first); with C<+defaults:> it is refused, as it would
say the same twice. C<defaults.response_size> is merged key by key too: a
later file's map replaces the same keys of the map below and keeps the
others, a plain number replaces only its C<default>. To drop the generated
file's per-model sizes, write C<-defaults: [response_size]> and, in the same
file, the new C<defaults: { response_size: ... }>.

=back

C<+key> and C<-key> may stand together (removal first, then addition); a bare
C<key> together with C<+key> or C<-key> croaks (for C<defaults> and C<engine>
see above). A list item written as
C<- models:> where the key C<-models:> was meant gets a message saying so.

=head2 reasoning_profiles

    +reasoning_profiles:
      - { match: my-model, like: gpt-5.6-terra }   # behaves like gpt-5.6-terra
      - match: /^my-r/
        like: gpt-5.6-terra
        levels_by_wire: { openai: [low, high], responses: [low, high] }
      - match: my-local
        control: effort
        wire_format: openai
        levels: [none, low, medium]
        is_reasoning_model: true

A rule gives the matching model ids a L<Langertha::Reasoning::Profile> on
this engine class only (see L</reasoning_profile_for>). C<like> names a
model id the built-in registry knows; the rule starts from that model's
profile. The other keys are the profile's fields and set it over the
C<like> base: C<control>, C<wire_format>, C<levels>, C<levels_by_wire>,
C<ollama_levels>, C<can_disable>, C<default_reasoning_off>,
C<is_reasoning_model>, C<disable_form>, C<thinking_on>, C<is_gemini3>,
C<budget_min>, C<budget_max>, C<off_value>, C<dynamic_value>, C<source>.
Without C<like>, C<control> and C<wire_format> are required. A field the
C<like> base has set can be changed, not removed. The resolved profile must
be one the serializers can send (L</profile_problems>): an effort profile
needs a level other than C<none> (with C<is_gemini3> a Gemini level) and no
budget fields, a budget profile C<wire_format: gemini> and no levels,
C<budget_min> not above C<budget_max>, C<off_value> C<0>.

Every field is data. The behavior of a profile - the Gemini level map, the
GPT-OSS level map, the thinking toggle, the per-wire ladder checks - is code
that reads the fields; it cannot be written, it follows from the fields (or
is inherited whole with C<like>). C<model_match> is the rule's C<match>. A
C<like> id no built-in row matches, a value outside its vocabulary, or a
method name given as a field croaks when the file is loaded, naming the
file and the rule.

The table is read first match wins; the rules of the files come before the
built-in rows (hand file, generated file, built-in). Write
C<+reasoning_profiles> to add one model: a bare C<reasoning_profiles:>
removes every built-in profile row of the engine, so a known reasoning
model the file does not name loses its classification and ladder (on the
OpenAI engines its C<temperature> goes on the wire again), without a
warning. A model's reasoning
profile does not change its capabilities: where the engine's own table clears
C<reasoning_effort> (or C<thinking_budget>) for a model, add a
C<capabilities> rule as well, as the built-in rows do.

=head2 match

A rule's C<match> is an exact model id, or C</re/> for a regular expression
(C</re/i> case-insensitive; C<i> is the only flag, and inline flag groups
such as C<(?i)>, C<(?x:...)> or C<(?^...)> are refused). At most 256
characters; code blocks such as C<(?{ ... })> are refused.

The owner of a configuration file is trusted: a pattern is length-capped and
can never run code, but it is not protected against catastrophic
backtracking - a pattern written to be slow is slow on every model id it is
matched against.

=cut

use constant SCHEMA_VERSION => 1;
use constant MATCH_MAX      => 256;
# The upper bound of a size or window: the int32 maximum, which provider
# token-count fields and Moose's Int on 32-bit perls share.
use constant INT_MAX        => 2_147_483_647;

# The closed key set, in the order errors and dumps name them.
my @SECTIONS = qw(
  langertha_engine extends provider_name verification engine defaults
  static_models models capabilities reasoning_profiles learned
);
# Sections an earlier draft of the schema had (k446): refused with a message
# that says where the setting went.
my %RETIRED_SECTION = (
  errors => 'error classification is not configurable in an engine file; it is code: '
    . 'override classification_rules in an own subclass of Langertha::Error and construct the engine'
    . " with error_class => 'My::Error'",
  response_sizes => 'the response_sizes rule list is gone; write the sizes as defaults.response_size, '
    . "a number or a map of model id, /pattern/ or default to the size, e.g.\n"
    . "  defaults:\n    response_size:\n      kimi-k3: 9000\n      /^kimi-/: 4096\n      default: 2048",
);
my %SCALAR_SECTION = map { $_ => 1 } qw( langertha_engine extends provider_name verification );
my %VALUE_MAP_SECTION = (
  defaults => [qw( model embedding_model transcription_model image_model response_size )],
  engine   => [qw( dialect base_url auth )],
);
my %LIST_SECTION = (
  static_models      => 'id',
  capabilities       => 'match',
  reasoning_profiles => 'match',
);
my %MAP_SECTION = map { $_ => 1 } qw( models learned );
my %KNOWN_SECTION = map { $_ => 1 } @SECTIONS;
# What the engine is and where it talks: never from the generated file, which
# holds what a provider reported (k494). A url from there would decide where
# the user's key goes, and the user never named it.
my %NOT_GENERATED = map { $_ => 1 } qw( engine extends provider_name );
my %VERIFICATION = map { $_ => 1 } qw( live documentation-derived unverified );
my @PRICE_KEYS = qw( input_per_million output_per_million cached_input_per_million cache_write_per_million );
my @LEARNED_CAPS = qw( image_input );

# Unknown keys whose words look like a secret get their own message: no
# configuration file carries credentials, they come from the environment or
# the constructor.
my %SECRET_WORD = map { $_ => 1 } qw(
  key keys apikey secret secrets token password passwd passphrase
  credential credentials bearer
);

my %PROFILE_TYPE = (
  like                  => 'string',
  source                => 'string',
  control               => 'Langertha::Reasoning::Control',
  disable_form          => 'Langertha::Reasoning::DisableForm',
  thinking_on           => 'Langertha::Reasoning::ThinkingOn',
  wire_format           => 'Langertha::Reasoning::Wire',
  levels                => 'levels',
  ollama_levels         => 'levels',
  levels_by_wire        => 'levels_by_wire',
  can_disable           => 'bool',
  default_reasoning_off => 'bool',
  is_reasoning_model    => 'bool',
  is_gemini3            => 'bool',
  budget_min            => 'int',
  budget_max            => 'int',
  off_value             => 'int',
  dynamic_value         => 'int',
);

has engine_class => ( is => 'ro', isa => 'Str', required => 1 );

=attr engine_class

The engine class this configuration describes.

=cut

has sources => ( is => 'ro', isa => 'ArrayRef[Str]', default => sub { [] } );

=attr sources

The files this configuration was read from, lowest layer first (the
generated file before the hand-written one). Empty when no file exists.

=cut

has _layers => ( is => 'ro', isa => 'ArrayRef[HashRef]', init_arg => 'layers', default => sub { [] } );

# Which file each layer is: 'generated' (written by langertha config update)
# or 'hand' (written by the user: engines/<name>.yaml, config_file,
# LANGERTHA_ENGINE_<NAME>_CONFIG). A layer without an origin counts as
# hand-written: user configuration is never overridden by generated or
# probed data (k446 phase 8).
has _origins => ( is => 'ro', isa => 'ArrayRef[Str]', init_arg => 'origins', default => sub { [] } );

sub layer_origin {
  my ( $self, $index ) = @_;
  my $origin = $self->_origins->[$index] // 'hand';
  return $origin eq 'generated' ? 'generated' : 'hand';
}

=attr origins

Constructor argument: one entry per layer, C<generated> or C<hand>, saying
which file the layer was read from. A layer without an entry is a hand-written
one. L<Langertha::Config> sets it.

=method layer_origin

    my $origin = $config->layer_origin(0);   # generated | hand

Which file the layer C<$index> (lowest first, as L</sources>) was read from:
C<generated> for the file C<langertha config update> writes, C<hand> for
every file a user wrote.

=cut

around BUILDARGS => sub {
  my ( $orig, $class, @args ) = @_;
  my $args = $class->$orig(@args);
  # Detached from the caller: nothing outside can change a built config.
  $args->{layers} = $class->_json_clone( 'layers', $args->{layers} ) if exists $args->{layers};
  return $args;
};

sub _error {
  my ( $class, $message ) = @_;
  die "$message\n";
}

#### Validation

sub validate_layer {
  my ( $class, $data, $source, %opt ) = @_;
  $source //= 'configuration';
  my $layer = eval { $class->_validate_layer( $data, %opt ) };
  return $layer if $layer;
  ( my $message = "$@" ) =~ s/\s+\z//;
  croak "Langertha::Config: $source: $message";
}

=method validate_layer

    my $layer = Langertha::Config::Engine->validate_layer( $data, $source );
    my $layer = Langertha::Config::Engine->validate_layer( $data, $source, origin => 'generated' );

Validates one parsed file (C<$data>, a HashRef) and returns it in the
normalized form the constructor's C<layers> takes. Croaks with
C<Langertha::Config: $source: E<lt>keyE<gt>: E<lt>reasonE<gt>> on the first
violation. With C<< origin => 'generated' >> the file is the generated one
(L</The generated file>), and C<engine>, C<extends> and C<provider_name> are
violations too.

=cut

sub url_problem {
  my ( $class, $what, $url ) = @_;
  return if eval { $class->_check_url( $what, $url ); 1 };
  ( my $problem = "$@" ) =~ s/\s+\z//;
  return $problem;
}

=method url_problem

    my $problem = Langertha::Config::Engine->url_problem( $what, $url );

C<undef> when C<$url> passes the check a file's C<engine.base_url> passes
(an http or https URL with a host, printable ASCII, no userinfo, query or
fragment), else the reason, starting with C<$what: >.
L<Langertha::Role::Configured> checks C<LANGERTHA_ENGINE_E<lt>NAMEE<gt>_URL>
with it.

=cut

sub _validate_layer {
  my ( $class, $data, %opt ) = @_;
  my $generated = ( $opt{origin} // '' ) eq 'generated';
  if ( ref $data eq 'ARRAY' ) {
    $class->_error( 'the document is a list, not a mapping'
      . ( grep( { ref $_ eq 'HASH' && grep { /\A[+-]?\w+\z/ } keys %$_ } @$data )
        ? q{ -- a line like '- models:' is a list item; to remove entries write the key '-models:' (no space)}
        : '' ) );
  }
  $class->_error('the document must be a mapping') unless ref $data eq 'HASH';

  # The version first: a file of another schema version may carry keys this
  # one does not know, and the useful error is then the version.
  my $version = $data->{langertha_engine};
  $class->_error(q{the schema marker 'langertha_engine: 1' is missing}) unless defined $version;
  $class->_error('langertha_engine: must be the number 1')
    unless $class->_is_whole_number($version);
  $class->_error( "langertha_engine: unsupported version $version (this Langertha reads "
    . SCHEMA_VERSION . ')' )
    unless $version == SCHEMA_VERSION;

  my ( %scalar, %ops, %form );
  for my $key ( sort keys %$data ) {
    my $shown = $class->_display($key);
    $class->_error( "key '$shown': write '$1$2' without the space (a '- $2:' line is a list item)" )
      if $key =~ /\A([+-])\s+(\w+)\z/;
    my ( $op, $name ) = $key =~ /\A([+-]?)(.*)\z/s;
    $class->_error("key '$shown': $RETIRED_SECTION{$name}") if $RETIRED_SECTION{$name};
    unless ( $KNOWN_SECTION{$name} ) {
      $class->_error( "key '$shown': secrets never go into a configuration file; "
        . 'set LANGERTHA_ENGINE_<NAME>_API_KEY or pass api_key to the constructor' )
        if $class->_is_secret_key($name);
      $class->_error("unknown key '$shown'");
    }
    $class->_error( "key '$shown': $name is never set by the generated file (langertha config update writes"
      . ' models and learned); what the engine is and where it talks goes into the hand-written file (engines/)' )
      if $generated && $NOT_GENERATED{$name};
    if ( $SCALAR_SECTION{$name} ) {
      $class->_error("key '$shown': $name is a single value and takes no + or - operator") if $op;
      $scalar{$name} = $class->_scalar_value( $name, $data->{$key} );
      next;
    }
    $form{$name}{ $op eq '' ? 'bare' : $op } = 1;
    $ops{$name}{ $op eq '' ? 'bare' : $op } = $data->{$key};
  }

  my %sections;
  for my $name ( grep { $ops{$_} } @SECTIONS ) {
    # defaults and engine merge key by key in both forms (Q45a): a bare key
    # replaces nothing, so it may stand with -key (removal first); with +key
    # it would say the same thing twice.
    if ( $VALUE_MAP_SECTION{$name} ) {
      $class->_error("$name: a bare '$name' and '+$name' mean the same; write one of them")
        if $form{$name}{bare} && $form{$name}{'+'};
    }
    else {
      $class->_error("$name: a bare '$name' replaces the layer below and cannot stand with '+$name' or '-$name'")
        if $form{$name}{bare} && ( $form{$name}{'+'} || $form{$name}{'-'} );
    }
    my %section = ( replace => $form{$name}{bare} && !$VALUE_MAP_SECTION{$name} ? 1 : 0 );
    if ( exists $ops{$name}{'-'} ) {
      $section{remove} = $class->_remove_names( $name, $ops{$name}{'-'} );
    }
    my $add = exists $ops{$name}{bare} ? $ops{$name}{bare} : $ops{$name}{'+'};
    my $what = exists $ops{$name}{bare} ? $name : "+$name";
    $section{add} = $class->_section_value( $name, $what, $add ) if exists $ops{$name}{bare} || exists $ops{$name}{'+'};
    $sections{$name} = \%section;
  }
  delete $scalar{langertha_engine};
  return { scalars => \%scalar, sections => \%sections };
}

sub _is_secret_key {
  my ( $class, $name ) = @_;
  ( my $split = $name ) =~ s/([a-z0-9])([A-Z])/$1_$2/g;
  return scalar grep { $SECRET_WORD{$_} } grep { length } split /[_\-.\s]+/, lc $split;
}

sub _scalar_value {
  my ( $class, $name, $value ) = @_;
  return $value if $name eq 'langertha_engine';
  my $text = $class->_text( $name, $value );
  if ( $name eq 'extends' ) {
    $class->_error( "extends: must be an engine class name, got '" . $class->_display($text) . q{'} )
      unless $text =~ /\A[A-Za-z_]\w*(?:::\w+)*\z/;
  }
  elsif ( $name eq 'provider_name' ) {
    $class->_error( "provider_name: must match [a-z][a-z0-9._-]* (max 64), got '" . $class->_display($text) . q{'} )
      unless $text =~ /\A[a-z][a-z0-9._-]{0,63}\z/;
  }
  elsif ( $name eq 'verification' ) {
    $class->_error( "verification: must be live, documentation-derived or unverified, got '"
      . $class->_display($text) . q{'} )
      unless $VERIFICATION{$text};
  }
  return $text;
}

# A non-empty single-line string (a number is taken as its text).
sub _text {
  my ( $class, $what, $value ) = @_;
  $class->_error("$what: must be a string")
    if !defined $value || ref $value || JSON::MaybeXS::is_bool($value);
  $class->_error("$what: must not be empty") unless length $value;
  $class->_error("$what: must not contain control characters") if $value =~ /[\x00-\x1f\x7f]/;
  return "$value";
}

# A size or window: an integer as YAML wrote it (not 1e3, not 1.0, not a
# value past what a native integer holds exactly, which YAML::PP turns into a
# float), from 1 to INT_MAX. The integer flag is read before any numeric use
# of the value can add it.

sub _positive_int {
  my ( $class, $what, $value ) = @_;
  my $integer = defined $value && !ref $value && ( B::svref_2object( \$value )->FLAGS & B::SVp_IOK() );
  $class->_error( "$what: must be a positive whole number from 1 to " . INT_MAX )
    unless $integer && $class->_is_whole_number($value) && $value > 0 && $value <= INT_MAX;
  return 0 + $value;
}

sub _hash {
  my ( $class, $what, $value ) = @_;
  $class->_error("$what: must be a mapping") unless ref $value eq 'HASH';
  return $value;
}

sub _list {
  my ( $class, $what, $value ) = @_;
  $class->_error("$what: must be a list") unless ref $value eq 'ARRAY';
  return $value;
}

sub _check_keys {
  my ( $class, $what, $hash, @allowed ) = @_;
  my %allowed = map { $_ => 1 } @allowed;
  for my $key ( sort keys %$hash ) {
    next if $allowed{$key};
    my $shown = $class->_display($key);
    $class->_error( "$what: key '$shown': secrets never go into a configuration file" )
      if $class->_is_secret_key($key);
    $class->_error("$what: unknown key '$shown'");
  }
  return;
}

sub _remove_names {
  my ( $class, $name, $value ) = @_;
  my $what = "-$name";
  my @names = @{ $class->_list( $what, $value ) };
  for my $i ( 0 .. $#names ) {
    my $item = $class->_text( "$what\[$i]", $names[$i] );
    if ( $VALUE_MAP_SECTION{$name} ) {
      $class->_check_keys( $what, { $item => 1 }, @{ $VALUE_MAP_SECTION{$name} } );
    }
    elsif ( ( $LIST_SECTION{$name} // '' ) eq 'match' ) {
      $class->_match_or_error( "$what\[$i]", $item );
    }
    $names[$i] = $item;
  }
  return \@names;
}

sub _section_value {
  my ( $class, $name, $what, $value ) = @_;
  my $method = '_section_' . $name;
  return $class->$method( $what, $value );
}

sub _section_defaults {
  my ( $class, $what, $value ) = @_;
  my $hash = $class->_hash( $what, $value );
  $class->_check_keys( $what, $hash, @{ $VALUE_MAP_SECTION{defaults} } );
  my %out;
  for my $key ( sort keys %$hash ) {
    $out{$key} = $key eq 'response_size'
      ? $class->_response_size_value( "$what.$key", $hash->{$key} )
      : $class->_text( "$what.$key", $hash->{$key} );
  }
  return \%out;
}

# defaults.response_size (k446, Q49): a number, which is the default for
# every model, or a map of exact model id, /pattern/ or the word default to a
# size. Stored as a map either way.
sub _response_size_value {
  my ( $class, $what, $value ) = @_;
  return { default => $class->_positive_int( $what, $value ) } unless ref $value;
  $class->_error("$what: must be a positive whole number or a mapping of model id, /pattern/ or default to a size")
    unless ref $value eq 'HASH';
  $class->_error("$what: names no model and no default") unless %$value;
  my %out;
  for my $key ( sort keys %$value ) {
    my $shown = $class->_display($key);
    $class->_error("$what: key '$shown' is not a pattern; write default for the size of every other model")
      if $key eq '*';
    $class->_match_or_error( "$what key '$shown'", $key );
    $out{$key} = $class->_positive_int( "$what.$shown", $value->{$key} );
  }
  return \%out;
}

sub _section_engine {
  my ( $class, $what, $value ) = @_;
  my $hash = $class->_hash( $what, $value );
  $class->_check_keys( $what, $hash, @{ $VALUE_MAP_SECTION{engine} } );
  my %out;
  for my $key ( sort keys %$hash ) {
    my $text = $class->_text( "$what.$key", $hash->{$key} );
    if   ( $key eq 'base_url' ) { $class->_check_url( "$what.base_url", $text ) }
    else                        { $class->_check_token( "$what.$key", $text ) }
    $out{$key} = $text;
  }
  return \%out;
}

sub _section_static_models {
  my ( $class, $what, $value ) = @_;
  my @entries = @{ $class->_list( $what, $value ) };
  my ( @out, %seen );
  for my $i ( 0 .. $#entries ) {
    my $entry = $entries[$i];
    my $id;
    if ( ref $entry eq 'HASH' ) {
      $class->_check_keys( "$what\[$i]", $entry, 'id' );
      $id = $class->_text( "$what\[$i].id", $entry->{id} );
    }
    else {
      $id = $class->_text( "$what\[$i]", $entry );
    }
    $class->_error( "$what: duplicate id '" . $class->_display($id) . q{'} ) if $seen{$id}++;
    push @out, { id => $id };
  }
  return \@out;
}

sub _section_models {
  my ( $class, $what, $value ) = @_;
  my $hash = $class->_hash( $what, $value );
  my %out;
  for my $id ( sort keys %$hash ) {
    my $path = "$what." . $class->_display($id);
    $class->_text( $path, $id );
    my $entry = $class->_hash( $path, $hash->{$id} );
    $class->_check_keys( $path, $entry, qw( context_window price ) );
    my %model;
    $model{context_window} = $class->_positive_int( "$path.context_window", $entry->{context_window} )
      if exists $entry->{context_window};
    if ( exists $entry->{price} ) {
      my $price = $class->_hash( "$path.price", $entry->{price} );
      $class->_check_keys( "$path.price", $price, @PRICE_KEYS );
      for my $key ( sort keys %$price ) {
        $class->_error("$path.price.$key: must be a number, 0 or more")
          unless $class->_is_number( $price->{$key} ) && $price->{$key} >= 0;
        $model{price}{$key} = 0 + $price->{$key};
      }
    }
    $out{$id} = \%model;
  }
  return \%out;
}

sub _section_learned {
  my ( $class, $what, $value ) = @_;
  my $hash = $class->_hash( $what, $value );
  my %out;
  for my $id ( sort keys %$hash ) {
    my $path = "$what." . $class->_display($id);
    $class->_text( $path, $id );
    my $entry = $class->_hash( $path, $hash->{$id} );
    $class->_check_keys( $path, $entry, @LEARNED_CAPS );
    $out{$id}{$_} = $class->_bool( "$path.$_", $entry->{$_} ) ? JSON::MaybeXS::true() : JSON::MaybeXS::false()
      for sort keys %$entry;
  }
  return \%out;
}

sub _rules {
  my ( $class, $what, $value, $fields ) = @_;
  my @rules = @{ $class->_list( $what, $value ) };
  my @out;
  for my $i ( 0 .. $#rules ) {
    my $path = "$what\[$i]";
    my $rule = $class->_hash( $path, $rules[$i] );
    $class->_error("$path: match is required") unless exists $rule->{match};
    my $match = $class->_text( "$path.match", $rule->{match} );
    $class->_match_or_error( "$path.match", $match );
    my %out = ( match => $match );
    $class->$fields( $path, $rule, \%out );
    push @out, \%out;
  }
  return \@out;
}

sub _section_capabilities {
  my ( $class, $what, $value ) = @_;
  my @caps = Langertha::Role::Capabilities::_capability_names();
  return $class->_rules( $what, $value, sub {
    my ( $class, $path, $rule, $out ) = @_;
    $class->_check_keys( $path, $rule, 'match', @caps );
    my @set = grep { $_ ne 'match' } sort keys %$rule;
    $class->_error("$path: names no capability") unless @set;
    $out->{$_} = $class->_bool( "$path.$_", $rule->{$_} ) ? JSON::MaybeXS::true() : JSON::MaybeXS::false()
      for @set;
  } );
}

sub _section_reasoning_profiles {
  my ( $class, $what, $value ) = @_;
  return $class->_rules( $what, $value, sub {
    my ( $class, $path, $rule, $out ) = @_;
    for my $key ( sort keys %$rule ) {
      next if $key eq 'match' || $PROFILE_TYPE{$key};
      $class->_error("$path: 'model_match' is set by match; leave it out") if $key eq 'model_match';
      # The profile's behavior (the Gemini level map, the toggle, the
      # per-wire checks) is code that reads the fields; it cannot be given,
      # only inherited with like:.
      $class->_error( "$path: '" . $class->_display($key) . "' is code in Langertha::Reasoning::Profile, "
        . 'not a field; it follows from the fields (inherit a whole profile with like:)' )
        if $key =~ /\A[a-z]\w*\z/ && Langertha::Reasoning::Profile->can($key);
    }
    $class->_check_keys( $path, $rule, 'match', sort keys %PROFILE_TYPE );
    for my $key ( grep { $_ ne 'match' } sort keys %$rule ) {
      $out->{$key} = $class->_profile_value( "$path.$key", $PROFILE_TYPE{$key}, $rule->{$key} );
    }
    if ( defined $out->{like} ) {
      my $like = Langertha::Reasoning::Profile->for_model( $out->{like} );
      $class->_error( "$path.like: '" . $class->_display( $out->{like} ) . q{' names no built-in reasoning }
        . 'profile (it resolves to the provider default); name a model id a built-in row matches' )
        if $like == Langertha::Reasoning::Profile->for_model('');
    }
    else {
      $class->_error("$path: needs like: or both control and wire_format")
        unless defined $out->{control} && defined $out->{wire_format};
    }
    # Everything else the constructor would refuse, and every combination a
    # serializer cannot send, croaks now, at load time, naming the rule --
    # not at the first request. The checks run on the resolved profile
    # (like: base plus the rule's fields).
    my $profile = eval { $class->build_profile( $out, 'validation' ) };
    unless ($profile) {
      ( my $reason = "$@" ) =~ s/\s+at \S+ line \d+.*\z//s;
      $class->_error("$path: not a valid reasoning profile: $reason");
    }
    my @problems = $class->profile_problems($profile);
    $class->_error( "$path: not a valid reasoning profile: " . join( '; ', @problems ) ) if @problems;
  } );
}

# What the serializers of Langertha::Reasoning need from a profile; each
# check names the failure it prevents. Every built-in row passes them
# (t/15_config_reasoning_profiles.t).
my @BUDGET_FIELDS = qw( budget_min budget_max off_value dynamic_value );
my %GEMINI_LEVEL  = map { $_ => 1 } qw( minimal low medium high );

sub profile_problems {
  my ( $class, $profile ) = @_;
  my @problems;
  my $control = $profile->control;
  my $turns_on = sub { scalar grep { $_ ne 'none' } @{ $_[0] } };
  if ( $control eq 'effort' ) {
    # to_anthropic sends only an effort in levels: with none (or nothing)
    # there, no effort can turn reasoning on.
    push @problems, 'control effort needs a level other than none in levels'
      unless $turns_on->( $profile->levels );
    # to_openai / to_responses send only an effort of the wire's set.
    for my $wire ( sort keys %{ $profile->levels_by_wire } ) {
      push @problems, "levels_by_wire.$wire needs a level other than none"
        unless $turns_on->( $profile->levels_by_wire->{$wire} );
    }
    # A budget is never read on an effort profile (BUILD refuses a budget).
    for my $field (@BUDGET_FIELDS) {
      my $has = "has_$field";
      push @problems, "control effort takes no $field" if $profile->$has;
    }
  }
  # to_gemini clamps the effort onto the levels of a Gemini 3/4 family; with
  # no Gemini level there it has nothing to send.
  push @problems, 'is_gemini3 needs a Gemini thinkingLevel (minimal, low, medium, high) in levels'
    if $control eq 'effort' && $profile->is_gemini3 && !grep { $GEMINI_LEVEL{$_} } @{ $profile->levels };
  if ( $control eq 'budget' ) {
    # Only to_gemini carries thinkingBudget; every effort croaks on a budget
    # profile, so its levels would never be read.
    push @problems, 'control budget needs wire_format gemini (only the gemini wire carries thinkingBudget)'
      unless $profile->wire_format eq 'gemini';
    push @problems, 'control budget takes no levels' if @{ $profile->levels };
    push @problems, 'control budget takes no levels_by_wire' if %{ $profile->levels_by_wire };
  }
  push @problems, 'budget_min ' . $profile->budget_min . ' is above budget_max ' . $profile->budget_max
    if $profile->has_budget_min && $profile->has_budget_max && $profile->budget_min > $profile->budget_max;
  # The off switch becomes thinkingBudget off_value, and a budget other than
  # 0 contradicts thinking_enabled => 0 (Langertha::Reasoning).
  push @problems, 'off_value must be 0 (thinking off is thinkingBudget 0)'
    if $profile->has_off_value && $profile->off_value != 0;
  return @problems;
}

=method profile_problems

    my @problems = Langertha::Config::Engine->profile_problems($profile);

What a L<Langertha::Reasoning::Profile> carries that the reasoning
serializers (L<Langertha::Reasoning>) cannot send; empty when nothing. An
effort profile needs a level other than C<none> in C<levels> and in each
C<levels_by_wire> list, no budget fields, and with C<is_gemini3> a Gemini
level (C<minimal>, C<low>, C<medium>, C<high>); a budget profile needs
C<wire_format: gemini> and no C<levels> / C<levels_by_wire>;
C<budget_min> is not above C<budget_max>; C<off_value> is C<0>. A
C<reasoning_profiles> rule whose resolved profile has a problem croaks when
the file is loaded. Every built-in row passes.

=cut

sub build_profile {
  my ( $class, $rule, $source ) = @_;
  my %fields = map {
    my $value = $rule->{$_};
    $_ => JSON::MaybeXS::is_bool($value) ? ( $value ? 1 : 0 )
        : ref $value eq 'ARRAY'          ? [@$value]
        : ref $value eq 'HASH'           ? { map { $_ => [ @{ $value->{$_} } ] } keys %$value }
        :                                  $value
  } grep { $_ ne 'match' && $_ ne 'like' } keys %$rule;
  my $match = $class->compile_match( $rule->{match} );
  my $like  = defined $rule->{like} ? Langertha::Reasoning::Profile->for_model( $rule->{like} ) : undef;
  $fields{source} //= $source . ": reasoning_profiles '" . $rule->{match} . q{'}
    . ( $like ? ' like ' . $rule->{like} . ( length $like->source ? ' (' . $like->source . ')' : '' ) : '' );
  return $like
    ? $like->meta->clone_object( $like, %fields, model_match => $match )
    : Langertha::Reasoning::Profile->new( %fields, model_match => $match );
}

=method build_profile

    my $profile = Langertha::Config::Engine->build_profile(
      { match => 'my-model', like => 'gpt-5.6-terra', levels => [qw( low high )] },
      '/path/openai.yaml',
    );

Builds the L<Langertha::Reasoning::Profile> of one C<reasoning_profiles>
rule: the profile the built-in registry resolves for C<like> (when given),
with the rule's fields set over it, or a profile from the fields alone
(which then need C<control> and C<wire_format>). C<model_match> is the
compiled C<match>; C<source> defaults to the file and the rule. A field the
C<like> base has set can be changed, not removed.

=cut

sub _profile_value {
  my ( $class, $what, $type, $value ) = @_;
  return $class->_text( $what, $value ) if $type eq 'string';
  return $class->_bool( $what, $value ) ? JSON::MaybeXS::true() : JSON::MaybeXS::false() if $type eq 'bool';
  if ( $type eq 'int' ) {
    $class->_error("$what: must be a whole number") unless $class->_is_whole_number($value);
    return 0 + $value;
  }
  if ( $type eq 'levels' ) {
    my @levels = @{ $class->_list( $what, $value ) };
    return [ map { $class->_enum( "$what\[$_]", 'Langertha::Reasoning::Level', $levels[$_] ) } 0 .. $#levels ];
  }
  if ( $type eq 'levels_by_wire' ) {
    my $hash = $class->_hash( $what, $value );
    my %out;
    for my $wire ( sort keys %$hash ) {
      $class->_enum( "$what key", 'Langertha::Reasoning::Wire', $wire );
      $out{$wire} = $class->_profile_value( "$what.$wire", 'levels', $hash->{$wire} );
    }
    return \%out;
  }
  return $class->_enum( $what, $type, $value );
}

sub _enum {
  my ( $class, $what, $type, $value ) = @_;
  my $text = $class->_text( $what, $value );
  my $constraint = find_type_constraint($type);
  $class->_error( "$what: '" . $class->_display($text) . "' is not one of " . join( ', ', @{ $constraint->values } ) )
    unless $constraint->check($text);
  return $text;
}

#### match

sub compile_match {
  my ( $self, $match ) = @_;
  my $compiled = eval { $self->_match_or_error( 'match', $match ) };
  return $compiled if defined $compiled;
  ( my $message = "$@" ) =~ s/\s+\z//;
  croak "Langertha::Config: $message";
}

=method compile_match

    my $matcher = Langertha::Config::Engine->compile_match('/^gpt-5/i');   # qr//
    my $exact   = Langertha::Config::Engine->compile_match('gpt-5');       # 'gpt-5'

Turns a C<match> string into what a rule compares against the model id: the
string itself for an exact id, a C<qr//> for C</re/> or C</re/i>. Croaks on
anything else: another flag, an inline flag group (C<(?i)>, C<(?x:...)>,
C<(?^...)>), an empty or over-long pattern (more than 256 characters), a code block (C<(?{ })>, C<(??{ })>, C<(*{ })>) or a pattern that
does not compile. Patterns are compiled without C<use re 'eval'>.

=cut

sub _match_or_error {
  my ( $class, $what, $match ) = @_;
  my $text = $class->_text( $what, $match );
  $class->_error( "$what: longer than " . MATCH_MAX . ' characters' ) if length $text > MATCH_MAX;
  return $text unless substr( $text, 0, 1 ) eq '/';
  my ( $pattern, $flags ) = $text =~ m{\A/(.+)/([A-Za-z]*)\z}s
    or $class->_error( "$what: '" . $class->_display($text) . q{' starts with '/' but is not /pattern/ or /pattern/i} );
  $class->_error( "$what: flag '$flags' is not allowed, only i" ) unless $flags eq '' || $flags eq 'i';
  $class->_error("$what: code blocks are not allowed in a pattern") if $pattern =~ /\(\s*[?*]\s*\??\s*\{/;
  # Inline flag groups ((?i), (?x:...), (?^...), (?-i)) would get past the
  # "i is the only flag" rule; /re/i is the one way to set a flag.
  $class->_error("$what: inline flags such as (?i) or (?x:...) are not allowed; write /pattern/i")
    if $pattern =~ /(?<!\\)\(\?(?:\^[a-zA-Z]*|[a-zA-Z]+(?:-[a-zA-Z]*)?|-[a-zA-Z]+)[:)]/;
  my $regex = eval { $flags eq 'i' ? qr/$pattern/i : qr/$pattern/ };
  unless ($regex) {
    ( my $reason = "$@" ) =~ s/\s+at \S+ line \d+\.?\s*\z//s;
    $class->_error( "$what: not a valid pattern: $reason" );
  }
  return $regex;
}

#### Merged view

sub is_empty {
  my ( $self ) = @_;
  return @{ $self->_layers } ? 0 : 1;
}

=method is_empty

True when no file was found for the engine class.

=cut

sub _scalar {
  my ( $self, $name ) = @_;
  my $value;
  for my $layer ( @{ $self->_layers } ) {
    $value = $layer->{scalars}{$name} if exists $layer->{scalars}{$name};
  }
  return $value;
}

sub extends_class { $_[0]->_scalar(q{extends}) }
sub provider_name { $_[0]->_scalar('provider_name') }
sub verification  { $_[0]->_scalar('verification') }

=method extends_class

=method provider_name

=method verification

The single values, the highest layer that sets one wins; C<undef> when no
file sets it. C<extends> and C<provider_name> take effect for a config-only
engine only (L<Langertha::Role::Configured/configured_provider_name>);
C<verification> is read by L<Langertha::Role::Configured/verification_level>.

=cut

# The per-key maps (defaults, engine): folded over the file layers only; a
# key no layer leaves set falls through to the engine's own value.
sub _value_map {
  my ( $self, $name ) = @_;
  my %value;
  for my $layer ( @{ $self->_layers } ) {
    my $section = $layer->{sections}{$name} or next;
    # defaults and engine are never replaced whole, bare or not (Q45a):
    # validate_layer never sets replace for them.
    delete @value{ @{ $section->{remove} || [] } };
    my %add = %{ $section->{add} || {} };
    # defaults.response_size merges key by key: a hand file's map replaces
    # the same keys of the generated file's map and keeps the others (Q49).
    $add{response_size} = { %{ ref $value{response_size} ? $value{response_size} : {} },
      %{ $add{response_size} } } if ref $add{response_size} eq 'HASH';
    %value = ( %value, %add );
  }
  return \%value;
}

sub defaults        { $_[0]->_value_map('defaults') }
sub engine_settings { $_[0]->_value_map('engine') }

=method defaults

    my $defaults = $config->defaults;   # { model => ..., response_size => ... }

The merged C<defaults> section, a fresh HashRef: only the keys a file sets.

=method engine_settings

The merged C<engine> section (C<dialect>, C<base_url>, C<auth>), a fresh
HashRef. C<base_url> and C<dialect> take effect (see
L<Langertha::Role::Configured>), C<auth> has none in this release.

=cut

sub default {
  my ( $self, $key ) = @_;
  return $self->defaults->{$key};
}

=method default

    my $model = $config->default('model');

One key of L</defaults>, or C<undef> when no file sets it.

=cut

# defaults.response_size with the file each key came from, folded like
# defaults (k446, Q49): a bare defaults or -defaults: [response_size] starts
# over, a later layer's keys replace the same keys below.
has _response_sizes => ( is => 'ro', init_arg => undef, lazy => 1, builder => '_build_response_sizes' );

sub _build_response_sizes {
  my ( $self ) = @_;
  my ( %by_key, @sources );
  my @layers = @{ $self->_layers };
  for my $i ( 0 .. $#layers ) {
    my $section = $layers[$i]{sections}{defaults} or next;
    %by_key = () if grep { $_ eq 'response_size' } @{ $section->{remove} || [] };
    my $sizes = ( $section->{add} || {} )->{response_size} or next;
    my $source = $self->sources->[$i] // 'configuration';
    push @sources, $source;
    $by_key{$_} = { size => $sizes->{$_}, source => $source } for keys %$sizes;
  }
  my ( %exact, @patterns, $default );
  for my $key ( sort keys %by_key ) {
    my $entry = { %{ $by_key{$key} }, key => $key };
    if    ( $key eq 'default' )             { $default = $entry }
    elsif ( substr( $key, 0, 1 ) eq '/' ) {
      my ($body) = $key =~ m{\A/(.*)/[a-z]*\z}s;
      push @patterns, { %$entry, matcher => $self->compile_match($key), body_length => length $body };
    }
    else                                    { $exact{$key} = $entry }
  }
  return { exact => \%exact, patterns => \@patterns, default => $default, sources => \@sources };
}

sub response_size_for {
  my ( $self, $model ) = @_;
  $model //= '';
  my $sizes = $self->_response_sizes;
  return $sizes->{exact}{$model}{size} if $sizes->{exact}{$model};
  # The longest pattern body wins (slashes and flags do not count), then the
  # lexically smaller key.
  my @hits = sort { $b->{body_length} <=> $a->{body_length} || $a->{key} cmp $b->{key} }
    grep { $model =~ $_->{matcher} } @{ $sizes->{patterns} };
  if (@hits) {
    # Two equally long patterns hitting one model is most likely a slip in
    # the file. Whether two patterns can match one id is not decidable when
    # the file is read, and a request must not die for it: warn once.
    $self->carp_once( join( "\0", 'response_size tie', $hits[0]{key}, $hits[1]{key} ),
      "Langertha::Config: defaults.response_size patterns '$hits[0]{key}' ($hits[0]{source}) and '"
      . "$hits[1]{key}' ($hits[1]{source}) are equally long and both match model '$model'; "
      . "'$hits[0]{key}' (the lexically smaller key) is used" )
      if @hits > 1 && $hits[0]{body_length} == $hits[1]{body_length};
    return $hits[0]{size};
  }
  return $sizes->{default} ? $sizes->{default}{size} : undef;
}

=method response_size_for

    my $size = $config->response_size_for('kimi-k3');

The C<defaults.response_size> of the files for C<$model>: the exact id, else
the C</pattern/> key with the longest pattern that matches (the text between
the slashes; slashes and flags do not count), then the lexically smaller
key, else C<default>, else C<undef> (and the engine's own sizes apply). Two
matching patterns of the same length warn once, naming both and their files,
and the lexically smaller key is used. Keys merge across the files one by
one, the hand file's over the generated file's, in the bare and in the C<+>
form; a plain number is the C<default> key.

=cut

sub response_size_sources { @{ $_[0]->_response_sizes->{sources} } }

=method response_size_sources

The files (lowest layer first) whose C<defaults> set C<response_size>.

=cut

sub merge_list {
  my ( $self, $name, $builtin, %opt ) = @_;
  my $key = $LIST_SECTION{$name} or croak "Langertha::Config::Engine: $name is not a list section";
  my $order = $opt{order} // 'later_wins';
  croak "Langertha::Config::Engine: order must be later_wins or first_wins"
    unless $order eq 'later_wins' || $order eq 'first_wins';
  # [ entry, layer ] pairs; the built-in data is layer -1.
  my @state = map { [ $_, -1 ] } @{ $builtin || [] };
  my $index = 0;
  for my $layer ( @{ $self->_layers } ) {
    my $section = $layer->{sections}{$name};
    if ($section) {
      @state = () if $section->{replace};
      my %gone = map { $_ => 1 } @{ $section->{remove} || [] };
      $self->_warn_removes_nothing( $name, $index, \%gone, [ map { $_->[0]{$key} // '' } @state ] );
      @state = grep { !$gone{ $_->[0]{$key} // '' } } @state;
      for my $entry ( @{ $self->_json_clone( $name, $section->{add} || [] ) } ) {
        if ( $key eq 'id' ) {
          # An id is unique: a later entry replaces an earlier one in place.
          my ($same) = grep { ( $state[$_][0]{id} // '' ) eq $entry->{id} } 0 .. $#state;
          if ( defined $same ) { $state[$same] = [ $entry, $index ]; next }
        }
        push @state, [ $entry, $index ];
      }
    }
    $index++;
  }
  if ( $order eq 'first_wins' ) {
    # Highest layer first, each layer in its own order.
    @state = map { $state[$_] } sort { $state[$b][1] <=> $state[$a][1] || $a <=> $b } 0 .. $#state;
  }
  return [ map { $_->[0] } @state ];
}

=method merge_list

    my $models = $config->merge_list( static_models => \@builtin );
    my $rules  = $config->merge_list( capabilities => \@builtin, order => 'first_wins' );

Folds a list section over C<\@builtin> (the engine's own data) and returns a
fresh ArrayRef: per layer, a bare key starts over, C<-key> drops the named
entries, C<+key> appends (a C<static_models> entry with an id that is
already there replaces that entry in place). C<order> says how the consumer
reads the list: C<later_wins> (the default) keeps the order built-in,
generated, hand; C<first_wins> returns hand, generated, built-in, each in
its own order, so the rule of the highest layer is met first.

=cut

sub merge_map {
  my ( $self, $name, $builtin ) = @_;
  croak "Langertha::Config::Engine: $name is not a map section" unless $MAP_SECTION{$name};
  my %value = %{ $self->_json_clone( $name, $builtin || {} ) };
  my @layers = @{ $self->_layers };
  for my $index ( 0 .. $#layers ) {
    my $section = $layers[$index]{sections}{$name} or next;
    %value = () if $section->{replace};
    my %gone = map { $_ => 1 } @{ $section->{remove} || [] };
    $self->_warn_removes_nothing( $name, $index, \%gone, [ sort keys %value ] );
    delete @value{ keys %gone };
    %value = ( %value, %{ $self->_json_clone( $name, $section->{add} || {} ) } );
  }
  return \%value;
}

=method merge_map

    my $models = $config->merge_map( models => \%builtin );

Folds a map section (C<models>, C<learned>) over C<\%builtin> like
L</merge_list>: a bare key starts over, C<-key> deletes ids, C<+key> sets
them (an entry replaces the one below as a whole). Returns a fresh HashRef.

=cut

# The learned section, folded over the file layers like merge_map, with the
# origin of the layer each model's entry finally came from (k446 phase 8): the
# generated file's facts lie below a fact the engine probed itself, the hand
# file's above it (Langertha::Role::Capabilities/engine_capabilities).
has _learned_by_origin => ( is => 'ro', init_arg => undef, lazy => 1, builder => '_build_learned_by_origin' );

sub _build_learned_by_origin {
  my ( $self ) = @_;
  my %entry;
  my @layers = @{ $self->_layers };
  for my $index ( 0 .. $#layers ) {
    my $section = $layers[$index]{sections}{learned} or next;
    %entry = () if $section->{replace};
    my %gone = map { $_ => 1 } @{ $section->{remove} || [] };
    $self->_warn_removes_nothing( learned => $index, \%gone, [ sort keys %entry ] );
    delete @entry{ keys %gone };
    my $add = $section->{add} || {};
    for my $id ( keys %$add ) {
      $entry{$id} = {
        origin => $self->layer_origin($index),
        facts  => { map { $_ => ( $add->{$id}{$_} ? 1 : 0 ) } keys %{ $add->{$id} } },
      };
    }
  }
  my %by_origin = ( generated => {}, hand => {} );
  $by_origin{ $entry{$_}{origin} }{$_} = $entry{$_}{facts} for keys %entry;
  return \%by_origin;
}

sub learned_facts {
  my ( $self, $origin ) = @_;
  croak "Langertha::Config::Engine: learned_facts takes generated or hand, got '" . ( $origin // 'undef' ) . q{'}
    unless defined $origin && ( $origin eq 'generated' || $origin eq 'hand' );
  my $facts = $self->_learned_by_origin->{$origin};
  return { map { $_ => { %{ $facts->{$_} } } } keys %$facts };
}

=method learned_facts

    my $below = $config->learned_facts('generated');   # { $model_id => { image_input => 1 } }
    my $above = $config->learned_facts('hand');

The C<learned> section of the files, folded like L</merge_map> (a bare key
starts over, C<-learned> removes model ids, C<+learned> sets a model's facts
as a whole), split by the file each model's entry finally came from: the
generated file's facts, or the hand file's. Facts are C<1> or C<0>. A fresh
HashRef. L<Langertha::Role::Capabilities/engine_capabilities> applies the
generated facts below a fact the engine probed or imported itself, and the
hand file's above it.

=cut

# Compiled rule layers per section (k446 phase 4): the configuration is
# immutable, so each section's rules are compiled once, on first use, and held
# by this object. Langertha::Config->clear_cache drops the object from the
# registry and with it this cache; an engine built before keeps both.
has _rule_cache => ( is => 'ro', isa => 'HashRef', init_arg => undef, default => sub { {} } );
has _carped     => ( is => 'ro', isa => 'HashRef', init_arg => undef, default => sub { {} } );

sub _compiled_rule_layers {
  my ( $self, $name ) = @_;
  croak "Langertha::Config::Engine: $name is not a rule section"
    unless ( $LIST_SECTION{$name} // '' ) eq 'match';
  return $self->_rule_cache->{$name} //= do {
    my @compiled;
    my @layers = @{ $self->_layers };
    for my $i ( 0 .. $#layers ) {
      my $section = $layers[$i]{sections}{$name} or next;
      # sources parallels the layers when Langertha::Config built this
      # object; a hand-built one may have none.
      my $source = $self->sources->[$i] // 'configuration';
      push @compiled, {
        source  => $source,
        replace => $section->{replace},
        remove  => { map { $_ => 1 } @{ $section->{remove} || [] } },
        add     => [ map {
          my $rule = $_;
          my %values = map {
            $_ => JSON::MaybeXS::is_bool( $rule->{$_} ) ? ( $rule->{$_} ? 1 : 0 ) : $rule->{$_}
          } grep { $_ ne 'match' } keys %$rule;
          {
            match   => $rule->{match},
            matcher => $self->compile_match( $rule->{match} ),
            values  => \%values,
            source  => $source,
            origin  => $self->layer_origin($i),
            # A profile rule's object is built here, once per configuration
            # and rule: the same id resolves to the same object on every
            # call (refaddr-stable, ADR 0043 decision 10).
            ( $name eq 'reasoning_profiles' ? ( profile => $self->build_profile( $rule, $source ) ) : () ),
          };
        } @{ $section->{add} || [] } ],
      };
    }
    \@compiled;
  };
}

sub rule_sources {
  my ( $self, $name ) = @_;
  return map { $_->{source} } @{ $self->_compiled_rule_layers($name) };
}

=method rule_sources

    my @files = $config->rule_sources('capabilities');

The files (lowest layer first) that name the rule section C<$name> in any
form; empty when none does.

=cut

sub fold_rules {
  my ( $self, $name, $builtin, %opt ) = @_;
  my $order = $opt{order} // 'later_wins';
  croak "Langertha::Config::Engine: order must be later_wins or first_wins"
    unless $order eq 'later_wins' || $order eq 'first_wins';
  my $layers = $self->_compiled_rule_layers($name);
  return $builtin unless @$layers;
  # [ rule, layer ] pairs; the built-in rules are layer -1.
  my @rules = map { [ $_, -1 ] } @$builtin;
  my $index = 0;
  for my $layer (@$layers) {
    @rules = () if $layer->{replace};
    my $gone = $layer->{remove};
    if (%$gone) {
      my %kept = map { refaddr($_) => 1 }
        $self->_remove_rules( $name, $layer->{source}, $gone, [ map { $_->[0] } @rules ] );
      @rules = grep { $kept{ refaddr( $_->[0] ) } } @rules;
    }
    push @rules, map { [ $_, $index ] } @{ $layer->{add} };
    $index++;
  }
  # A first-wins table reads the highest layer first, each in its own order.
  @rules = map { $rules[$_] } sort { $rules[$b][1] <=> $rules[$a][1] || $a <=> $b } 0 .. $#rules
    if $order eq 'first_wins';
  return [ map { $_->[0] } @rules ];
}

=method fold_rules

    my $rules = $config->fold_rules( capabilities => [
      { matcher => qr/\Akimi-k2\./, values => { tool_choice_any => 0 } },   # built-in
    ] );

    my $profiles = $config->fold_rules( reasoning_profiles => \@builtin, order => 'first_wins' );

Folds a rule section over the engine's own rules (C<\@builtin>, each a
HashRef with C<matcher> - an exact id or a C<qr//> - and C<values>) in the
later-wins order: built-in, generated file, hand file; with
C<< order =E<gt> 'first_wins' >> the result is read the other way round:
hand file, generated file, built-in, each in its own order. Per layer a bare key
starts over, C<-key> drops the rules whose C<match> string it names, C<+key>
appends. A built-in rule's C<match> string is its id, or C</pattern/> (with
its flags) for a C<qr//> - see L</match_string>. A rule from a file carries
C<match>, C<matcher> (compiled once per configuration), C<values> (JSON
booleans as C<1> / C<0>) and C<source>, the file it came from; a built-in rule
is returned as given. Returns C<\@builtin> itself when no file names the
section, else a fresh ArrayRef.

=cut

# Drops the rules a -key entry names; an entry that names no rule of the
# layers below warns once, listing the names it could have used (the user
# has to type a built-in rule's spelling exactly).
sub _remove_rules {
  my ( $self, $name, $source, $gone, $rules ) = @_;
  my @names = map { $_->{match} // $self->match_string( $_->{matcher} ) } @$rules;
  my %found;
  my @kept;
  for my $i ( 0 .. $#$rules ) {
    if ( $gone->{ $names[$i] } ) { $found{ $names[$i] } = 1; next }
    push @kept, $rules->[$i];
  }
  for my $entry ( sort grep { !$found{$_} } keys %$gone ) {
    $self->carp_once( join( "\0", $source, "-$name", $entry ),
      "Langertha::Config: $source: -$name entry '$entry' names no rule of "
      . $self->engine_class . ' and removes nothing; the rules below it are named: '
      . ( @names ? join( ', ', map { "'$_'" } @names ) : '(none)' ) );
  }
  return @kept;
}

# The -key entries of one layer that name nothing below it warn once,
# listing the names below (k446, like _remove_rules for the rule tables).
# Not used for defaults and engine: their entries are checked against the
# closed key set at load, and a key no file below sets falls back to the
# engine's code value - which is what the removal asks for.
sub _warn_removes_nothing {
  my ( $self, $name, $index, $gone, $below ) = @_;
  return unless %$gone;
  my %present = map { $_ => 1 } @$below;
  my $source = $self->sources->[$index] // 'configuration';
  for my $entry ( sort grep { !$present{$_} } keys %$gone ) {
    $self->carp_once( join( "\0", $source, "-$name", $entry ),
      "Langertha::Config: $source: -$name entry '$entry' names nothing of "
      . $self->engine_class . ' and removes nothing; the entries below it are: '
      . ( @$below ? join( ', ', map { "'$_'" } @$below ) : '(none)' ) );
  }
  return;
}

sub match_string {
  my ( $self, $matcher ) = @_;
  return $matcher unless ref $matcher eq 'Regexp';
  my ( $pattern, $flags ) = re::regexp_pattern($matcher);
  return '/' . $pattern . '/' . $flags;
}

=method match_string

    Langertha::Config::Engine->match_string( qr/\Akimi-k3(?!\d)/ );   # '/\Akimi-k3(?!\d)/'

The C<match> string that names a built-in rule in C<-capabilities> or
C<-reasoning_profiles>: an exact id as it is, a C<qr//> as C</pattern/> followed
by its flags.

=cut

# The folded profile table (k446 phase 5): built once per configuration, on
# first use. undef when no file names reasoning_profiles, so the resolver
# hands the lookup to the registry unchanged.
has _profile_rules => ( is => 'ro', init_arg => undef, lazy => 1, builder => '_build_profile_rules' );

sub _build_profile_rules {
  my ( $self ) = @_;
  return undef unless @{ $self->_compiled_rule_layers('reasoning_profiles') };
  my @builtin = map { { matcher => $_->model_match, profile => $_ } } Langertha::Reasoning::Profile->registry;
  return $self->fold_rules( reasoning_profiles => \@builtin, order => 'first_wins' );
}

sub reasoning_profile_for {
  my ( $self, $model ) = @_;
  $model //= '';
  my $rules = $self->_profile_rules;
  return Langertha::Reasoning::Profile->for_model($model) unless $rules;
  for my $rule (@$rules) {
    my $matcher = $rule->{matcher};
    return $rule->{profile}
      if ref $matcher eq 'Regexp' ? $model =~ $matcher : $model eq $matcher;
  }
  return Langertha::Reasoning::Profile->for_model('');
}

=method reasoning_profile_for

    my $profile = $config->reasoning_profile_for('my-model');

The L<Langertha::Reasoning::Profile> of C<$model> for this engine class.
Without a C<reasoning_profiles> section in any file it is
L<Langertha::Reasoning::Profile/for_model>, the same object. With one, the
first matching rule wins, read in this order: the hand file's rules, the
generated file's, then the built-in rows the files left
(L<Langertha::Reasoning::Profile/registry>); an id nothing matches gets the
provider default, C<< for_model('') >>. A bare C<reasoning_profiles:>
replaces every built-in row, so then only the file's rules and the provider
default remain. Each rule's profile is built once per configuration
(L</build_profile>), so the same id always resolves to the same object.

=cut

sub carp_once {
  my ( $self, $key, $message ) = @_;
  return if $self->_carped->{$key}++;
  carp $message;
  return;
}

=method carp_once

    $config->carp_once( $key, $message );

Warns C<$message> the first time C<$key> is seen by this configuration, and
never again (until L<Langertha::Config/clear_cache> gives new engines a fresh
configuration).

=cut

__PACKAGE__->meta->make_immutable;

=seealso

=over

=item * L<Langertha::Config> - finds, loads and caches the files

=item * L<Langertha::Role::Configured> - where an engine applies them

=item * L<Langertha::Manifest> - the provider manifest, whose vocabulary the C<engine> section reuses

=back

=cut

1;
