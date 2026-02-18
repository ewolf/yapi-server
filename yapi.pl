#!/usr/bin/env perl

use strict;
use warnings;

use File::Basename;
use File::Copy;
use File::Path qw(make_path);
use File::Spec;
use Getopt::Long;
use YAML;

# Add lib paths
my $script_dir = dirname(__FILE__);
use lib File::Spec->catdir(dirname(__FILE__), 'lib');
use lib File::Spec->catdir(dirname(__FILE__), '..', 'Yote-SQLObjectStore', 'lib');

# Spiderpup lib path (sibling project)
my $sp_dir = File::Spec->catdir($script_dir, '..', 'spiderpup');
use lib File::Spec->catdir(dirname(__FILE__), '..', 'spiderpup', 'lib');

# --- Options ---
my $port      = $ENV{YAPI_PORT} || 5001;
my $data_dir  = '';
my $www_port  = 5000;
my $base_path = '';
my $watch_mode     = 0;
my $watch_interval = 5;

# Grab subcommand before Getopt parses
my $subcommand = '';
if (@ARGV && $ARGV[0] !~ /^-/) {
    $subcommand = shift @ARGV;
}

if ($subcommand eq 'compile') {
    # compile <input> <output-dir>
    my ($input, $outdir) = @ARGV;
    die "Usage: $0 compile <yaml-file-or-dir> <output-dir>\n" unless $input && $outdir;

    require Yote::YapiServer::Compiler;
    Yote::YapiServer::Compiler::compile($input, $outdir);
}
elsif ($subcommand eq 'pages') {
    GetOptions(
        'base-path=s' => \$base_path,
        'watch:i'     => sub { $watch_mode = 1; $watch_interval = $_[1] || 5 },
    ) or die "Usage: $0 pages [--base-path PATH] [--watch [SECONDS]]\n";

    require Yote::Spiderpup;
    my $www_dir = File::Spec->catdir($sp_dir, 'www');
    my $sp = Yote::Spiderpup->new(
        www_dir   => $www_dir,
        base_path => $base_path,
    );

    if ($watch_mode) {
        $sp->watch_and_compile($watch_interval);
    } else {
        $sp->compile_all;
    }
}
elsif ($subcommand eq 'init') {
    my $target = $ARGV[0] // '.';
    init_project($target);
}
elsif ($subcommand eq '') {
    my $config_file = '';
    # Default: dual-server mode
    GetOptions(
        'config=s'    => \$config_file,
        'port=i'      => \$port,
        'data-dir=s'  => \$data_dir,
        'www-port=i'  => \$www_port,
        'base-path=s' => \$base_path,
    ) or die "Usage: $0 [--config FILE] [--port PORT] [--data-dir PATH] [--www-port PORT] [--base-path PATH]\n";

    # Load config file (look for config/yapi.yaml by default)
    $config_file ||= 'config/yapi.yaml' if -f 'config/yapi.yaml';
    my $config = {};
    if ($config_file && -f $config_file) {
        $config = YAML::LoadFile($config_file);
        print "Loaded config from $config_file\n";
    }

    # Build db config: CLI --data-dir overrides config, which overrides default
    my $db = $config->{db} // {};
    $db->{type} //= 'SQLite';
    if ($data_dir) {
        # CLI --data-dir overrides config
        $db->{data_dir} = $data_dir;
    }
    $db->{data_dir} //= $ENV{DATA_DIR} // File::Spec->catdir($script_dir, 'data');

    # Add project lib paths from config to @INC
    my @project_libs;
    if ($config->{lib_paths}) {
        for my $lp (@{$config->{lib_paths}}) {
            my $abs = File::Spec->rel2abs($lp);
            push @project_libs, $abs;
            unshift @INC, $abs;
        }
    }

    require Yote::Spiderpup;
    require Yote::YapiServer;

    # www_dir: config overrides default (sibling spiderpup project)
    my $www_dir = $config->{www_dir}
        ? File::Spec->rel2abs($config->{www_dir})
        : File::Spec->catdir($sp_dir, 'www');

    # webroot_dir: project's webroot for compiled output and static serving
    my $webroot_dir = $config->{webroot_dir}
        ? File::Spec->rel2abs($config->{webroot_dir})
        : undef;

    # Fork: child runs spiderpup page server, parent runs yapi server
    my $pid = fork();
    die "Fork failed: $!\n" unless defined $pid;

    if ($pid == 0) {
        # Child: page server
        my $sp = Yote::Spiderpup->new(
            www_dir     => $www_dir,
            base_path   => $base_path,
            ($webroot_dir ? (webroot_dir => $webroot_dir) : ()),
        );
        $sp->run_server($www_port);
        exit 0;
    }

    # Parent: API server
    # Reap child if it dies
    $SIG{CHLD} = sub { waitpid($pid, 0) };

    print "Page server forked (PID $pid) on port $www_port\n";

    my $server = Yote::YapiServer->new(
        port          => $port,
        db            => $db,
        root_package  => $config->{root_package},
        max_file_size => $config->{max_file_size},
        webroot_dir   => $config->{webroot_dir},
        lib_paths     => [
            File::Spec->catdir($script_dir, 'lib'),
            @project_libs,
        ],
    );
    $server->run;
}
else {
    die "Unknown subcommand '$subcommand'.\nUsage: $0 [init|compile|pages] [OPTIONS]\n";
}

sub init_project {
    my ($target) = @_;

    if (-e $target && !-d $target) {
        die "Error: '$target' exists and is not a directory\n";
    }

    my @dirs = qw(
        config
        data
        webroot
        webroot/js
        lib
        spiderpup/pages
        spiderpup/recipes
        yapi
        yapi/apps
        yapi/modules
    );

    for my $dir (@dirs) {
        my $path = File::Spec->catdir($target, $dir);
        unless (-d $path) {
            make_path($path) or die "Cannot create $path: $!\n";
            print "  created $dir/\n";
        }
    }

    # Copy spiderpup.js
    my $sp_js_src = File::Spec->catfile($sp_dir, 'www', 'webroot', 'js', 'spiderpup.js');
    my $sp_js_dst = File::Spec->catfile($target, 'webroot', 'js', 'spiderpup.js');
    if (-f $sp_js_src) {
        copy($sp_js_src, $sp_js_dst) or die "Cannot copy spiderpup.js: $!\n";
        print "  copied  webroot/js/spiderpup.js\n";
    } else {
        warn "Warning: spiderpup.js not found at $sp_js_src\n";
    }

    # Copy yapi-provider.js
    my $yp_js_src = File::Spec->catfile($script_dir, 'www', 'webroot', 'js', 'yapi-provider.js');
    my $yp_js_dst = File::Spec->catfile($target, 'webroot', 'js', 'yapi-provider.js');
    if (-f $yp_js_src) {
        copy($yp_js_src, $yp_js_dst) or die "Cannot copy yapi-provider.js: $!\n";
        print "  copied  webroot/js/yapi-provider.js\n";
    } else {
        warn "Warning: yapi-provider.js not found at $yp_js_src\n";
    }

    # Create starter site.yaml
    my $site_yaml = File::Spec->catfile($target, 'yapi', 'site.yaml');
    unless (-f $site_yaml) {
        open my $fh, '>', $site_yaml or die "Cannot create $site_yaml: $!\n";
        print $fh <<'YAML';
type: server
package: MyProject::Site
base: Yote::YapiServer::Site

uses: []

apps: {}
YAML
        close $fh;
        print "  created yapi/site.yaml\n";
    }

    # Create starter index page
    my $index_yaml = File::Spec->catfile($target, 'spiderpup', 'pages', 'index.yaml');
    unless (-f $index_yaml) {
        open my $fh, '>', $index_yaml or die "Cannot create $index_yaml: $!\n";
        print $fh <<'YAML';
title: Welcome

html: |
  <h1>It works!</h1>
  <p>Edit spiderpup/pages/index.yaml to get started.</p>
YAML
        close $fh;
        print "  created spiderpup/pages/index.yaml\n";
    }

    # Create starter config
    my $config_yaml = File::Spec->catfile($target, 'config', 'yapi.yaml');
    unless (-f $config_yaml) {
        open my $fh, '>', $config_yaml or die "Cannot create $config_yaml: $!\n";
        print $fh <<'YAML';
# Database configuration
db:
  type: SQLite            # SQLite or MariaDB
  data_dir: data          # SQLite: directory for database files

  # MariaDB settings (used when type is MariaDB):
  # dbname: myproject
  # username: dbuser
  # password: dbpass

# Maximum file upload size in bytes (default: 5MB)
# max_file_size: 5000000

# Web root directory for serving files (default: www/webroot)
# webroot_dir: www/webroot
YAML
        close $fh;
        print "  created config/yapi.yaml\n";
    }

    print "\nProject initialized in $target/\n";
}

__END__

=head1 NAME

yapi.pl - Unified entry point for Yote API server and Spiderpup page server

=head1 SYNOPSIS

    # Start both API and page servers
    perl yapi.pl
    perl yapi.pl --port 5001 --www-port 5000

    # Scaffold a new project
    perl yapi.pl init myproject

    # Compile YAML app definitions to Perl modules
    perl yapi.pl compile yaml/example.yaml lib/

    # Compile all spiderpup pages
    perl yapi.pl pages

    # Watch mode: recompile on changes
    perl yapi.pl pages --watch
    perl yapi.pl pages --watch 2

=head1 DESCRIPTION

A unified entry point that replaces yapiserver.pl and
bin/compile-yaml.pl. Provides four modes:

=over

=item init [directory]

Scaffolds a new project directory with the standard layout and
starter files.

=item Default (no subcommand)

Forks a child for the Spiderpup page server and runs the YapiServer
API server in the parent process.

=item compile

Compiles YAML app definitions to Perl modules via Yote::YapiServer::Compiler.

=item pages

Compiles all Spiderpup pages (or watches for changes with --watch).

=back

=cut
