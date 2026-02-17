#!/usr/bin/env perl

use strict;
use warnings;

use File::Basename;
use File::Spec;
use Getopt::Long;

# Add lib paths
my $script_dir = dirname(__FILE__);
use lib File::Spec->catdir(dirname(__FILE__), 'lib');
use lib '/home/coyo/proj/Yote-SQLObjectStore/lib';

# Spiderpup lib path (sibling project)
my $sp_dir = File::Spec->catdir($script_dir, '..', 'spiderpup');
use lib File::Spec->catdir(dirname(__FILE__), '..', 'spiderpup', 'lib');

# --- Options ---
my $port      = $ENV{YAPI_PORT} || 5001;
my $data_dir  = $ENV{DATA_DIR}  || File::Spec->catdir($script_dir, 'data');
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
elsif ($subcommand eq '') {
    # Default: dual-server mode
    GetOptions(
        'port=i'      => \$port,
        'data-dir=s'  => \$data_dir,
        'www-port=i'  => \$www_port,
        'base-path=s' => \$base_path,
    ) or die "Usage: $0 [--port PORT] [--data-dir PATH] [--www-port PORT] [--base-path PATH]\n";

    require Yote::Spiderpup;
    require Yote::YapiServer;

    my $www_dir = File::Spec->catdir($sp_dir, 'www');

    # Fork: child runs spiderpup page server, parent runs yapi server
    my $pid = fork();
    die "Fork failed: $!\n" unless defined $pid;

    if ($pid == 0) {
        # Child: page server
        my $sp = Yote::Spiderpup->new(
            www_dir   => $www_dir,
            base_path => $base_path,
        );
        $sp->run_server($www_port);
        exit 0;
    }

    # Parent: API server
    # Reap child if it dies
    $SIG{CHLD} = sub { waitpid($pid, 0) };

    print "Page server forked (PID $pid) on port $www_port\n";

    my $server = Yote::YapiServer->new(
        port      => $port,
        data_dir  => $data_dir,
        lib_paths => [
            File::Spec->catdir($script_dir, 'lib'),
        ],
    );
    $server->run;
}
else {
    die "Unknown subcommand '$subcommand'.\nUsage: $0 [compile|pages] [OPTIONS]\n";
}

__END__

=head1 NAME

yapi.pl - Unified entry point for Yote API server and Spiderpup page server

=head1 SYNOPSIS

    # Start both API and page servers
    perl yapi.pl
    perl yapi.pl --port 5001 --www-port 5000

    # Compile YAML app definitions to Perl modules
    perl yapi.pl compile yaml/example.yaml lib/

    # Compile all spiderpup pages
    perl yapi.pl pages

    # Watch mode: recompile on changes
    perl yapi.pl pages --watch
    perl yapi.pl pages --watch 2

=head1 DESCRIPTION

A unified entry point that replaces yapiserver.pl, pupserver.pl, and
bin/compile-yaml.pl. Provides three modes:

=over

=item Default (no subcommand)

Forks a child for the Spiderpup page server and runs the YapiServer
API server in the parent process.

=item compile

Compiles YAML app definitions to Perl modules via Yote::YapiServer::Compiler.

=item pages

Compiles all Spiderpup pages (or watches for changes with --watch).

=back

=cut
