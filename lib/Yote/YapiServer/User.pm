package Yote::YapiServer::User;

use strict;
use warnings;
use base 'Yote::SQLObjectStore::BaseObj';

use Digest::MD5;

# Database column definitions
our %cols = (
    handle       => 'VARCHAR(125)',
    email        => 'VARCHAR(125)',
    enc_password => 'VARCHAR(256)',
    created      => 'TIMESTAMP DEFAULT CURRENT_TIMESTAMP',
    last_login   => 'TIMESTAMP',
    status       => 'INT DEFAULT 0',
    is_admin     => 'TINYINT DEFAULT 0',
    details      => '*HASH<125>_Text',   # User-specific key-value data
    refs         => '*HASH<125>_*',      # User relationships to other objects
);

# Field visibility rules for client serialization
our %FIELD_ACCESS = (
    handle       => { public => 1 },
    email        => { owner_only => 1 },
    enc_password => { never => 1 },
    created      => { public => 1 },
    last_login   => { owner_only => 1 },
    status       => { admin_only => 1 },
    is_admin     => { public => 1 },
    details      => { owner_only => 1 },
    refs         => { never => 1 },
);

# Methods callable from client
our %METHODS = (
    getProfile    => { auth => 1 },
    updateProfile => { auth => 1, owner_only => 1 },
);

sub get_field_access { return \%FIELD_ACCESS; }
sub get_methods { return \%METHODS; }

#----------------------------------------------------------------------
# Client-callable methods
#----------------------------------------------------------------------

sub getProfile {
    my ($self, $args, $session) = @_;
    # Returns self - serialization handles field filtering
    return $self;
}

sub updateProfile {
    my ($self, $args, $session) = @_;

    # Only allow updating certain fields
    my %allowed = map { $_ => 1 } qw(email);

    for my $field (keys %$args) {
        if ($allowed{$field}) {
            my $setter = "set_$field";
            $self->$setter($args->{$field});
        }
    }

    return $self;
}

#----------------------------------------------------------------------
# Server-side utility methods
#----------------------------------------------------------------------

sub verify_password {
    my ($self, $password) = @_;
    my $handle = $self->get_handle;
    my $email = $self->get_email // '';
    my $enc = crypt($password, length($password) . Digest::MD5::md5_hex("$handle.$email"));
    return $enc eq $self->get_enc_password;
}

sub set_password {
    my ($self, $password) = @_;
    my $handle = $self->get_handle;
    my $email = $self->get_email // '';
    my $enc = crypt($password, length($password) . Digest::MD5::md5_hex("$handle.$email"));
    $self->set_enc_password($enc);
}

1;

__END__

=head1 NAME

Yote::YapiServer::User - User account model

=head1 DESCRIPTION

Represents a user account with authentication and profile data.
Inherits from Yote::SQLObjectStore::Obj for persistence.

=head1 FIELD ACCESS

Fields are filtered when serializing to client based on viewer:

  - public: visible to everyone
  - owner_only: visible only to the user themselves
  - admin_only: visible only to admins
  - never: never sent to client (e.g., passwords)

=cut
