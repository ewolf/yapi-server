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
    hello        => { public => 1 },
    getStats     => { public => 1 },

    # Authenticated users
    postMessage  => { auth => 1 },
    getMessages  => { auth => 1 },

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
    appName    => 'Example App',
    appVersion => '1.0.0',
);

#----------------------------------------------------------------------
# Public methods (no auth required)
#----------------------------------------------------------------------

sub hello {
    my ($self, $args, $session) = @_;
    my $name = $args->{name} // 'World';
    return "Hello, $name!";
}

sub getStats {
    my ($self, $args, $session) = @_;
    my $messages = $self->get_messages // [];
    return {
        messageCount => scalar(@$messages),
        appVersion   => $PUBLIC_VARS{appVersion},
    };
}

#----------------------------------------------------------------------
# Authenticated methods
#----------------------------------------------------------------------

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
# Message model (nested in same file for simplicity)
#======================================================================

package Yote::YapiServer::App::Example::Message;

use strict;
use warnings;
use base 'Yote::SQLObjectStore::BaseObj';

our %cols = (
    owner   => '*Yote::YapiServer::User',
    text    => 'TEXT',
    created => 'TIMESTAMP DEFAULT CURRENT_TIMESTAMP',
);

our %FIELD_ACCESS = (
    owner   => { public => 1 },
    text    => { public => 1 },
    created => { public => 1 },
);

our %METHODS = (
    # Messages are read-only from client
);

sub get_field_access { return \%FIELD_ACCESS; }
sub get_methods { return \%METHODS; }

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

sub _client_class_name { return 'Message'; }

1;

__END__

=head1 NAME

Yote::YapiServer::App::Example - Example application demonstrating the framework

=head1 DESCRIPTION

A simple message board application that demonstrates:

  - Public methods (hello, getStats)
  - Authenticated methods (postMessage, getMessages)
  - Admin-only methods (clearMessages)
  - Object serialization with capability tracking
  - Nested object models (Message)

=head1 CLIENT USAGE

    const app = await appProvider.connect('example');

    // Public - works without login
    const greeting = await app.hello({ name: 'Alice' });
    const stats = await app.getStats();

    // After login
    const msg = await app.postMessage({ text: 'Hello!' });
    const { messages, total } = await app.getMessages({ limit: 10 });

    // Admin only
    await app.clearMessages();

=cut
