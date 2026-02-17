package Yote::YapiServer::App::Example;

use strict;
use warnings;
use base 'Yote::YapiServer::App::Base';

# Inherit base columns and add our own
our %cols = (
    %Yote::YapiServer::App::Base::cols,
    messages => '*ARRAY_*Yote::YapiServer::App::Example::Message',
);

# Method access control
our %METHODS = (
    # Public - no auth required
    getStats      => { public => 1 },
    hello         => { public => 1 },

    # Authenticated users
    getMessages   => { auth => 1 },
    postMessage   => { auth => 1 },

    # Admin only
    clearMessages => { admin_only => 1 },
);

# Field visibility
our %FIELD_ACCESS = (
    %Yote::YapiServer::App::Base::FIELD_ACCESS,
    messages => { auth => 1 },
);

# Public vars exposed on connect
our %PUBLIC_VARS = (
    appName => 'Example App',
    appVersion => '1.0.0',
);

#----------------------------------------------------------------------
# Public methods
#----------------------------------------------------------------------

sub getStats {
    my ($self, $args, $session) = @_;
    my $messages = $self->get_messages // [];
    return {
        messageCount => scalar(@$messages),
        appVersion   => $PUBLIC_VARS{appVersion},
    };
}

sub hello {
    my ($self, $args, $session) = @_;
    my $name = $args->{name} // 'World';
    return "Hello, $name!";
}

#----------------------------------------------------------------------
# Authenticated methods
#----------------------------------------------------------------------

sub getMessages {
    my ($self, $args, $session) = @_;
    my $limit = $args->{limit} // 20;
    my $offset = $args->{offset} // 0;
    
    my $messages = $self->get_messages // [];
    my $total = scalar(@$messages);
    
    # Return slice
    my $end = $offset + $limit - 1;
    $end = $total - 1 if $end >= $total;
    
    my @slice = @{$messages}[$offset..$end];
    
    return {
        messages => \@slice,
        total    => $total,
        limit    => $limit,
        offset   => $offset,
    };
}

sub postMessage {
    my ($self, $args, $session) = @_;
    my $user = $session->get_user;
    
    my $text = $args->{text};
    return { error => "text required" } unless $text;
    
    my $store = $self->store;
    my $message = $store->new_obj(
        'Yote::YapiServer::App::Example::Message',
        owner => $user,
        text   => $text,
    );
    
    my $messages = $self->get_messages;
    push @$messages, $message;
    
    return $message;  # Will be serialized with to_client_hash
}

#----------------------------------------------------------------------
# Admin methods
#----------------------------------------------------------------------

sub clearMessages {
    my ($self, $args, $session) = @_;
    @{$self->get_messages} = ();
    return { cleared => 1 };
}

1;

#======================================================================
# Message model
#======================================================================

package Yote::YapiServer::App::Example::Message;

use strict;
use warnings;
use base 'Yote::SQLObjectStore::BaseObj';

our %cols = (
    created => 'TIMESTAMP DEFAULT CURRENT_TIMESTAMP',
    owner => '*Yote::YapiServer::User',
    text => 'TEXT',
);

our %FIELD_ACCESS = (
    created => { public => 1 },
    owner => { public => 1 },
    text => { public => 1 },
);

our %METHODS = ();

sub get_field_access { return \%FIELD_ACCESS; }
sub get_methods { return \%METHODS; }

sub _client_class_name { return 'Message'; }

sub to_client_hash {
    my ($self, $session, $viewer) = @_;
    my %result;
    my $field_access = $self->get_field_access;
    my $is_owner = $viewer && $self->can('get_owner') &&
                   $self->get_owner && $self->get_owner->id eq $viewer->id;
    my $is_admin = $viewer && $viewer->get_is_admin;
    for my $field (keys %$field_access) {
        my $rule = $field_access->{$field};
        next if $rule->{never};
        next if $rule->{owner_only} && !$is_owner && !$is_admin;
        next if $rule->{admin_only} && !$is_admin;
        my $getter = "get_$field";
        $result{$field} = $self->$getter if $self->can($getter);
    }
    return \%result;
}

1;

__END__
