package Langertha::Config;
# ABSTRACT: Finds, checks, loads and caches the configuration files of engine classes
our $VERSION = '0.507';
use Moose;
use Carp qw( croak );
use Encode ();
use Path::Tiny qw( path );
use YAML::PP;
use YAML::PP::Parser;
use Langertha::Config::Engine;

=head1 SYNOPSIS

    use Langertha::Config;

    my $config = Langertha::Config->instance;
    say $config->resolved_config_dir;           # ~/.config/langertha
    say $config->hand_file('Langertha::Engine::OpenAI');
    #   ~/.config/langertha/engines/openai.yaml

    my $engine_config = $config->engine_config('Langertha::Engine::OpenAI');

    # After editing a file in a running process
    Langertha::Config->clear_cache;

=head1 DESCRIPTION

The per-process registry of engine configuration files. A file describes an
engine B<class>, never an instance, and holds no secrets (keys come from the
environment or the constructor). See L<Langertha::Config::Engine> for the
schema and L<Langertha::Role::Configured> for how an engine applies it.

=head2 Where the files are

For an engine class whose last name segment is C<OpenAI> (C<openai>
lower-cased):

=over

=item * C<$XDG_CONFIG_HOME/langertha/engines/openai.yaml> - the hand-written file;

=item * C<$XDG_CONFIG_HOME/langertha/generated/openai.yaml> - the generated file,
layered below the hand-written one;

=back

C<$XDG_CONFIG_HOME> defaults to C<~/.config>. A relative C<XDG_CONFIG_HOME>
is ignored (as the XDG specification says), a relative or empty C<HOME>
leaves no configuration directory at all - except on Windows, where
C<%APPDATA%\langertha> is used then (Windows sets no C<HOME> by default). An explicit path - the engine's
C<config_file> constructor argument, else C<LANGERTHA_ENGINE_E<lt>NAMEE<gt>_CONFIG>
- takes the place of the hand-written file; the generated file still lies
below it. An explicit path must be absolute and must exist.

Nothing is ever read from the current directory.

=head2 Which files are refused

Like ssh, a file is refused (the engine's construction croaks) when the file,
or any directory the lookup walks through - from the C<langertha>
configuration directory down (for an explicit path: its own directory), the
directory holding every symbolic link on the way and the directory the file
finally lies in - is writable by its group or by others, or is owned by
another user. The file is then opened once, and read only if the open handle
is still the file that was checked (device and inode). "Another user" means any owner other than the
effective user and root: a root-owned file is accepted, and a process running
as root accepts only root-owned files.

B<On Windows (C<MSWin32>) the file's permissions are not checked>: neither
the owner nor who may write the file or its directories, because Perl's
C<stat> cannot tell there (the ACL decides). A file another user can write is
loaded. Everything else on this page still applies there. Cygwin and MSYS
perls report POSIX owners and modes and are checked like Unix. Tags, anchors and
aliases, more than one YAML document, bytes that are not UTF-8 and files over
1 MiB are refused as well; a leading byte-order mark is ignored.

=cut

use constant MAX_FILE_SIZE => 1024 * 1024;

has config_dir => (
  is        => 'rw',
  isa       => 'Maybe[Str]',
  predicate => 'has_config_dir',
  trigger   => sub { $_[0]->clear_cache },
);

=attr config_dir

The C<langertha> directory (holding C<engines/> and C<generated/>), set by
hand. Unset, L</resolved_config_dir> derives it from the environment on every
lookup. Setting it clears the cache. Must be absolute.

=cut

has _cache => ( is => 'ro', isa => 'HashRef', default => sub { {} } );

# The registry is per process: one instance, created on first use. A file
# lexical like the other per-process caches in lib/ (Langertha::Error's
# compiled rules, Langertha::Tool's carp-once set, the Reasoning::Profile
# registry); the instance itself holds the state (_cache, config_dir).
# MooseX::Singleton would be a new dependency for one class.
my $instance;

sub instance {
  my ( $class ) = @_;
  return $instance //= $class->new;
}

=method instance

    my $config = Langertha::Config->instance;

The per-process registry every engine uses.

=cut

sub clear_cache {
  my ( $self ) = @_;
  $self = $self->instance unless ref $self;
  %{ $self->_cache } = ();
  return;
}

=method clear_cache

    Langertha::Config->clear_cache;

Forgets every loaded file, so the next engine built reads them again.
Engines already built keep the configuration they were built with.

=cut

sub resolved_config_dir {
  my ( $self ) = @_;
  $self = $self->instance unless ref $self;
  if ( $self->has_config_dir && defined $self->config_dir ) {
    croak 'Langertha::Config: config_dir must be an absolute path' unless path( $self->config_dir )->is_absolute;
    return $self->config_dir;
  }
  my $xdg = $ENV{XDG_CONFIG_HOME};
  my $base;
  if ( defined $xdg && length $xdg && path($xdg)->is_absolute ) {
    $base = path($xdg);
  }
  elsif ( defined $ENV{HOME} && length $ENV{HOME} && path( $ENV{HOME} )->is_absolute ) {
    $base = path( $ENV{HOME} )->child('.config');
  }
  # Windows sets no HOME by default; its per-user configuration lives in
  # %APPDATA% (k446, Q45d).
  elsif ( $self->_on_windows && defined $ENV{APPDATA} && length $ENV{APPDATA} && path( $ENV{APPDATA} )->is_absolute ) {
    $base = path( $ENV{APPDATA} );
  }
  else {
    return undef;
  }
  return $base->child('langertha')->stringify;
}

=method resolved_config_dir

The C<langertha> configuration directory in effect: L</config_dir>, else
C<$XDG_CONFIG_HOME/langertha>, else C<$HOME/.config/langertha>, else on
Windows C<%APPDATA%\langertha>; C<undef> when none of them is an absolute
path.

=cut

sub engine_class_name {
  my ( $self, $class ) = @_;
  $class = ref $class if ref $class;
  my $meta = Class::MOP::class_of($class);
  return $class unless $meta && $meta->can('is_anon_class') && $meta->is_anon_class;
  # A role applied at runtime (Moose::Util::apply_all_roles on an instance)
  # reblesses into an anonymous subclass: the engine is its first named
  # ancestor.
  for my $ancestor ( $meta->linearized_isa ) {
    my $ancestor_meta = Class::MOP::class_of($ancestor);
    return $ancestor unless $ancestor_meta && $ancestor_meta->is_anon_class;
  }
  return $class;
}

=method engine_class_name

    Langertha::Config->engine_class_name($engine);

The engine class an instance or class name stands for: itself, or for an
anonymous class (a role applied at runtime) its first named ancestor.

=cut

sub engine_name {
  my ( $self, $class ) = @_;
  my ($last) = $self->engine_class_name($class) =~ /([^:]+)\z/;
  return lc $last;
}

=method engine_name

    Langertha::Config->engine_name('LangerthaX::Engine::CustomXXXX');   # customxxxx

The last segment of the class name, lower-cased: the file name.

=cut

sub env_name {
  my ( $self, $class ) = @_;
  return uc $self->engine_name($class);
}

=method env_name

    Langertha::Config->env_name('LangerthaX::Engine::CustomXXXX');      # CUSTOMXXXX

The last segment of the class name, upper-cased: the C<E<lt>NAMEE<gt>> in
C<LANGERTHA_ENGINE_E<lt>NAMEE<gt>_E<lt>PARAMETERE<gt>>.

=cut

sub env_var {
  my ( $self, $class, $parameter ) = @_;
  return 'LANGERTHA_ENGINE_' . $self->env_name($class) . '_' . $parameter;
}

=method env_var

    Langertha::Config->env_var( 'Langertha::Engine::OpenAI', 'MODEL' );
    # LANGERTHA_ENGINE_OPENAI_MODEL

=cut

sub _file_in {
  my ( $self, $sub, $class ) = @_;
  my $dir = $self->resolved_config_dir;
  return undef unless defined $dir;
  return path($dir)->child( $sub, $self->engine_name($class) . '.yaml' )->stringify;
}

sub hand_file      { $_[0]->_file_in( engines   => $_[1] ) }
sub generated_file { $_[0]->_file_in( generated => $_[1] ) }

=method hand_file

=method generated_file

    my $path = $config->hand_file('Langertha::Engine::OpenAI');

Where the hand-written / generated file of an engine class is looked for
(whether it exists or not); C<undef> without a configuration directory.

=cut

sub engine_config {
  my ( $self, $class, %opt ) = @_;
  $self = $self->instance unless ref $self;
  $class = $self->engine_class_name($class);
  my $explicit = $opt{config_file};
  my $from = 'config_file';
  unless ( defined $explicit && length $explicit ) {
    my $var = $self->env_var( $class, 'CONFIG' );
    ( $explicit, $from ) = ( $ENV{$var}, $var );
  }
  my $hand;
  if ( defined $explicit && length $explicit ) {
    croak "Langertha::Config: $from must be an absolute path, got '$explicit'"
      unless path($explicit)->is_absolute;
    croak "Langertha::Config: $from: no such file $explicit" unless -e $explicit;
    $hand = "$explicit";
  }
  else {
    my $file = $self->hand_file($class);
    $hand = $file if defined $file && -e $file;
  }
  my $generated = $self->generated_file($class);
  $generated = undef unless defined $generated && -e $generated;

  my $key = join "\0", $class, $generated // '', $hand // '';
  return $self->_cache->{$key} //= Langertha::Config::Engine->new(
    engine_class => $class,
    sources      => [ grep { defined } $generated, $hand ],
    layers       => [
      ( defined $generated ? $self->load_file( $generated, base => $self->resolved_config_dir ) : () ),
      ( defined $hand ? $self->load_file( $hand, defined $explicit && length $explicit ? () : ( base => $self->resolved_config_dir ) ) : () ),
    ],
  );
}

=method engine_config

    my $engine_config = $config->engine_config( $class, config_file => $path );

The L<Langertha::Config::Engine> of C<$class>, from the generated file and
the hand-written one (or C<config_file>, else
C<LANGERTHA_ENGINE_E<lt>NAMEE<gt>_CONFIG>). Cached per class and file paths
until L</clear_cache>; an engine class without files gets an empty one.
Croaks on a refused, unreadable or invalid file.

=cut

sub load_file {
  my ( $self, $file, %opt ) = @_;
  my $text = $self->_read_checked( $file, $opt{base} );
  my $data = $self->_parse_yaml( $file, $text );
  return Langertha::Config::Engine->validate_layer( $data, $file );
}

=method load_file

    my $layer = $config->load_file( $path, base => $config_dir );

Checks (L</check_file>), reads, parses and validates one file; returns the
normalized layer of L<Langertha::Config::Engine/validate_layer>. The file is
opened once and read from that handle, after checking that it is still the
file that was checked (device and inode).

=cut

sub check_file {
  my ( $self, $file, $base ) = @_;
  $file = path($file)->absolute;
  # Every directory the lookup walks through, from the configuration
  # directory (or, for an explicit path, the file's own directory) down.
  my @dirs = ( $file->parent );
  if ( defined $base && path($base)->subsumes($file) ) {
    @dirs = ();
    for ( my $dir = $file->parent; ; $dir = $dir->parent ) {
      unshift @dirs, $dir;
      last if $dir->stringify eq path($base)->absolute->stringify || $dir->is_rootdir;
    }
  }
  for my $dir (@dirs) {
    $self->_follow_links( $file, $dir );
    $self->_check_owner_and_mode( $file, $dir, 'directory' );
  }
  my $target = $self->_follow_links( $file, $file );
  croak "Langertha::Config: $file: not a regular file" unless -f $target;
  $self->_check_owner_and_mode( $file, $target->parent, 'directory' );
  my @stat = $self->_check_owner_and_mode( $file, $target, 'file' );
  croak "Langertha::Config: $file: larger than " . MAX_FILE_SIZE . ' bytes' if $stat[7] > MAX_FILE_SIZE;
  return { target => $target->stringify, dev => $stat[0], ino => $stat[1] };
}

=method check_file

    $config->check_file( $path, $config_dir );

Croaks unless C<$path> may be read as a configuration file: a regular file,
not writable by group or others and owned by the effective user or root
(on Windows: a regular file, nothing else is checked).
The same rules apply to every directory from C<$config_dir> (without it: the
file's own directory) down to the file, to the directory holding every
symbolic link on the way, and to the directory the file finally lies in (see
L</Which files are refused>). Returns what was checked: the C<target> path
with its C<dev> and C<ino>.

=cut

# Follows symbolic links one hop at a time, checking the directory that holds
# each link: whoever can write there can point the link elsewhere.
sub _follow_links {
  my ( $self, $file, $path ) = @_;
  my $hops = 0;
  while ( -l $path ) {
    croak "Langertha::Config: $file: too many symbolic links" if ++$hops > 32;
    $self->_check_owner_and_mode( $file, $path->parent, 'directory' );
    my $link = readlink "$path";
    croak "Langertha::Config: $file: cannot read the link $path: $!" unless defined $link;
    $path = path($link)->absolute( $path->parent );
  }
  return $path;
}

sub _check_owner_and_mode {
  my ( $self, $file, $what, $kind, @stat ) = @_;
  @stat = stat "$what" unless @stat;
  croak "Langertha::Config: $file: cannot stat the $kind $what: $!" unless @stat;
  # Windows: stat reports no owner and a mode made up from the read-only
  # flag, so there is nothing to check (k446, Q45d).
  return @stat if $self->_on_windows;
  my ( $mode, $uid ) = @stat[ 2, 4 ];
  croak sprintf( 'Langertha::Config: %s: refused, the %s %s is writable by its group or by others (mode %04o)',
    $file, $kind, $what, $mode & oct(7777) )
    if $mode & oct(22);
  # Another user is anyone but the effective user and root; under root only
  # root counts (a file a normal user owns could be changed by that user).
  croak "Langertha::Config: $file: refused, the $kind $what is owned by another user (uid $uid)"
    unless $uid == $self->_effective_uid || $uid == 0;
  return @stat;
}

sub _effective_uid { $> }

# The one place that asks for the platform; tests override it.
sub _on_windows { $^O eq 'MSWin32' }

# Called between the check and the open; a test hook, a no-op.
sub _before_open { return }

sub _read_checked {
  my ( $self, $file, $base ) = @_;
  my $checked = $self->check_file( $file, $base );
  $self->_before_open( $checked->{target} );
  open my $handle, '<:raw', $checked->{target}
    or croak "Langertha::Config: $file: cannot open: $!";
  my @stat = stat $handle;
  croak "Langertha::Config: $file: cannot stat the open file: $!" unless @stat;
  # Device and inode guard the checks above against a swapped file; Windows
  # has no such checks, and its stat of a handle and of a path need not agree
  # on them.
  croak "Langertha::Config: $file: the file changed between the check and the read"
    unless $self->_on_windows || ( $stat[0] == $checked->{dev} && $stat[1] == $checked->{ino} );
  $self->_check_owner_and_mode( $file, $checked->{target}, 'file', @stat );
  my $bytes = '';
  my $read = read $handle, $bytes, MAX_FILE_SIZE + 1;
  croak "Langertha::Config: $file: cannot read: $!" unless defined $read;
  croak "Langertha::Config: $file: larger than " . MAX_FILE_SIZE . ' bytes' if length $bytes > MAX_FILE_SIZE;
  close $handle;
  my $text = eval { Encode::decode( 'UTF-8', $bytes, Encode::FB_CROAK() ) };
  croak "Langertha::Config: $file: not valid UTF-8" unless defined $text;
  # A byte-order mark is not part of the document.
  $text =~ s/\A\x{FEFF}//;
  return $text;
}

sub _parse_yaml {
  my ( $self, $file, $text ) = @_;
  # One pass over the event stream first: anchors, aliases and tags are
  # refused outright (no shared or cyclic structures, no Perl objects, no
  # schema surprises), and so is a second document.
  my $documents = 0;
  my $parser = YAML::PP::Parser->new( receiver => sub {
    my ( $parser, $type, $event ) = @_;
    $documents++ if $type eq 'document_start_event';
    die "more than one YAML document\n" if $documents > 1;
    die "aliases (*name) are not allowed\n" if $type eq 'alias_event';
    die "anchors (&name) are not allowed\n" if defined $event->{anchor};
    die "tags (!name) are not allowed\n" if defined $event->{tag};
  } );
  my $data;
  my $ok = eval {
    $parser->parse_string($text);
    # The safe settings, explicit even where they are the default.
    $data = YAML::PP->new(
      schema         => ['Core'],
      boolean        => 'JSON::PP',
      cyclic_refs    => 'fatal',
      duplicate_keys => 0,
    )->load_string($text);
    1;
  };
  unless ($ok) {
    my $error = "$@";
    $error =~ s/\s+at \S+ line \d+\.?\n.*\z//s;
    $error =~ s/\s+\z//;
    $error .= q{ -- a line '- models:' is a list item; to remove entries write the key '-models:' (no space)}
      if $text =~ /^-\s+[+-]?\w+\s*:/m;
    croak "Langertha::Config: $file: not valid YAML: $error";
  }
  return $data;
}

__PACKAGE__->meta->make_immutable;

=seealso

=over

=item * L<Langertha::Config::Engine> - the schema and the merge operators

=item * L<Langertha::Role::Configured> - how an engine applies its configuration

=back

=cut

1;
