#!/usr/bin/env perl

use strict;
use warnings;

use IO::Socket::INET;
use File::Basename;
use File::Spec;

# Add lib paths
use lib File::Spec->catdir(dirname(__FILE__), 'lib');
use lib '/home/coyo/proj/Yote-SQLObjectStore/lib';

use Yote::SQLObjectStore;
use Yote::YapiServer;
use Yote::YapiServer::Handler;

# Configuration
my $PORT = $ENV{API_PORT} || 5001;
my $DATA_DIR = $ENV{DATA_DIR} || File::Spec->catdir(dirname(__FILE__), 'data');

# Ensure data directory exists
mkdir $DATA_DIR unless -d $DATA_DIR;

print "Initializing database in $DATA_DIR\n";

# Initialize SQLite store
my $store = Yote::SQLObjectStore->new(
    'SQLite',
    BASE_DIRECTORY => $DATA_DIR,
    root_package   => 'Yote::YapiServer',
);

# Check if tables need updating
my @lib_paths = (
    File::Spec->catdir(dirname(__FILE__), 'lib'),
);

if ($store->needs_table_updates(@lib_paths)) {
    print "Creating/updating database tables...\n";
    $store->make_all_tables;
}

# Open the store
$store->open;

# Get or create root object
my $root = $store->fetch_root;
$root->init;
$store->save;

print "Server starting on http://localhost:$PORT\n";
print "Press Ctrl+C to stop.\n\n";

# Create server socket
my $listener = IO::Socket::INET->new(
    LocalAddr => '0.0.0.0',
    LocalPort => $PORT,
    Proto     => 'tcp',
    Listen    => SOMAXCONN,
    Reuse     => 1,
) or die "Cannot create socket: $!";

# Reap zombie processes
$SIG{CHLD} = 'IGNORE';

while (my $conn = $listener->accept) {
    my $pid = fork();

    if (!defined $pid) {
        warn "Fork failed: $!";
        $conn->close;
        next;
    }

    if ($pid == 0) {
        # Child process
        $listener->close;

        # Reconnect to database in child
        my $child_store = Yote::SQLObjectStore->new(
            'SQLite',
            BASE_DIRECTORY => $DATA_DIR,
            root_package   => 'Yote::YapiServer',
        );
        $child_store->open;

        eval {
            handle_request($conn, $child_store);
        };
        warn "Error: $@" if $@;

        $conn->close;
        exit(0);
    }

    # Parent
    $conn->close;
}

sub handle_request {
    my ($conn, $store) = @_;

    # Read request
    my $request = '';
    $conn->recv($request, 65536);

    return unless $request;

    # Parse HTTP request
    my ($headers, $body) = split(/\r\n\r\n/, $request, 2);
    my @header_lines = split(/\r\n/, $headers);
    my $request_line = shift @header_lines;

    my ($method, $path, $version) = split(/\s+/, $request_line);

    # Parse headers
    my %headers;
    for my $line (@header_lines) {
        my ($key, $value) = split(/:\s*/, $line, 2);
        $headers{lc($key)} = $value;
    }

    # Get client IP
    my $ip = $conn->peerhost || '127.0.0.1';

    # CORS headers for all responses
    my @cors = (
        'Access-Control-Allow-Origin: *',
        'Access-Control-Allow-Methods: POST, OPTIONS',
        'Access-Control-Allow-Headers: Content-Type',
    );

    # Handle OPTIONS (CORS preflight)
    if ($method eq 'OPTIONS') {
        my $response = "HTTP/1.1 200 OK\r\n";
        $response .= join("\r\n", @cors) . "\r\n";
        $response .= "Content-Length: 0\r\n";
        $response .= "Connection: close\r\n";
        $response .= "\r\n";
        $conn->send($response);
        return;
    }

    # Only handle POST to /yapi
    unless ($method eq 'POST' && $path eq '/yapi') {
        my $not_found = '{"ok":0,"error":"Not found"}';
        my $response = "HTTP/1.1 404 Not Found\r\n";
        $response .= "Content-Type: application/json\r\n";
        $response .= "Content-Length: " . length($not_found) . "\r\n";
        $response .= join("\r\n", @cors) . "\r\n";
        $response .= "Connection: close\r\n";
        $response .= "\r\n";
        $response .= $not_found;
        $conn->send($response);
        return;
    }

    # Handle Content-Length for body
    my $content_length = $headers{'content-length'} || 0;
    while (length($body || '') < $content_length) {
        my $more;
        $conn->recv($more, $content_length - length($body || ''));
        last unless $more;
        $body .= $more;
    }

    print "[YAPI] $ip: $body\n";

    # Process request
    my $result = Yote::YapiServer::Handler->handle(
        store      => $store,
        body       => $body,
        ip_address => $ip,
    );

    print "[YAPI] Response: $result\n\n";

    # Send response
    my $response = "HTTP/1.1 200 OK\r\n";
    $response .= "Content-Type: application/json; charset=utf-8\r\n";
    $response .= "Content-Length: " . length($result) . "\r\n";
    $response .= join("\r\n", @cors) . "\r\n";
    $response .= "Connection: close\r\n";
    $response .= "\r\n";
    $response .= $result;

    $conn->send($response);
}

__END__

=head1 NAME

yapiserver.pl - JSON API server for Yote::YapiServer

=head1 SYNOPSIS

    # Run on default port 5001
    perl yapiserver.pl

    # Run on custom port
    API_PORT=3000 perl yapiserver.pl

    # Use custom data directory
    DATA_DIR=/path/to/data perl yapiserver.pl

=head1 DESCRIPTION

A standalone HTTP server that handles JSON API requests for Yote::YapiServer
applications. Runs separately from the main pupserver.pl which serves HTML pages.

=head1 ENDPOINTS

    POST /yapi
        All API calls go through this endpoint.
        See Yote::YapiServer::Handler for request/response format.

=cut
