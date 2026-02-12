#!/usr/bin/env perl

use strict;
use warnings;

use FindBin '$Bin';
use lib "$Bin/../lib";

use Yote::YapiServer::Compiler;

my ($input, $outdir) = @ARGV;
die "Usage: $0 <yaml-file-or-dir> <output-dir>\n" unless $input && $outdir;

Yote::YapiServer::Compiler::compile($input, $outdir);
