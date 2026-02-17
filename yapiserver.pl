#!/usr/bin/env perl

use strict;
use warnings;

use File::Basename;
use File::Spec;

# Add lib paths
use lib File::Spec->catdir(dirname(__FILE__), 'lib');
use lib '/home/coyo/proj/Yote-SQLObjectStore/lib';

use Yote::YapiServer;

my $server = Yote::YapiServer->new(
    port      => $ENV{YAPI_PORT} || 5001,
    data_dir  => $ENV{DATA_DIR} || File::Spec->catdir(dirname(__FILE__), 'data'),
    lib_paths => [
        File::Spec->catdir(dirname(__FILE__), 'lib'),
    ],
);
$server->run;

__END__

=head1 NAME

yapiserver.pl - JSON API server for Yote::YapiServer

=head1 SYNOPSIS

    # Run on default port 5001
    perl yapiserver.pl

    # Run on custom port
    YAPI_PORT=3000 perl yapiserver.pl

    # Use custom data directory
    DATA_DIR=/path/to/data perl yapiserver.pl

=head1 DESCRIPTION

A thin wrapper that starts the Yote::YapiServer HTTP server.
See Yote::YapiServer for details.

=cut
