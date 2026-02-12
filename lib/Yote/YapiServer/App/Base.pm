package Yote::YapiServer::App::Base;

use strict;
use warnings;
use base 'Yote::SQLObjectStore::BaseObj';

# Database column definitions - subclasses can add more
our %cols = (
    app_name    => 'VARCHAR(64)',
    created     => 'TIMESTAMP DEFAULT CURRENT_TIMESTAMP',
    settings    => '*HASH<64>_Text',
);

# Method access control - subclasses should override
# Format: method_name => { public => 1, auth => 1, owner_only => 1, admin_only => 1 }
our %METHODS = ();

# Field visibility - subclasses should override
our %FIELD_ACCESS = (
    app_name => { public => 1 },
    created  => { public => 1 },
    settings => { admin_only => 1 },
);

# Public vars exposed on connect - subclasses should override
our %PUBLIC_VARS = ();

#----------------------------------------------------------------------
# Accessors for class data (allows subclass override)
#----------------------------------------------------------------------

sub get_methods {
    my ($self) = @_;
    my $class = ref($self) || $self;
    no strict 'refs';
    return \%{"${class}::METHODS"};
}

sub get_field_access {
    my ($self) = @_;
    my $class = ref($self) || $self;
    no strict 'refs';
    return \%{"${class}::FIELD_ACCESS"};
}

sub get_public_vars {
    my ($self) = @_;
    my $class = ref($self) || $self;
    no strict 'refs';
    return \%{"${class}::PUBLIC_VARS"};
}

#----------------------------------------------------------------------
# Method authorization
#----------------------------------------------------------------------

sub authorize_method {
    my ($self, $method, $session, $user) = @_;

    my $methods = $self->get_methods;
    my $method_def = $methods->{$method};

    return (0, "unknown method: $method") unless $method_def;

    # Public methods - no auth required
    return (1) if $method_def->{public};

    # All other methods require authentication
    return (0, "authentication required") unless $session && $user;

    # Admin-only methods
    if ($method_def->{admin_only}) {
        return (0, "admin access required") unless $user->get_is_admin;
    }

    return (1);
}

#----------------------------------------------------------------------
# Object-level authorization (for methods called on specific objects)
#----------------------------------------------------------------------

sub authorize_object_method {
    my ($self, $target_obj, $method, $session, $user) = @_;

    # First check if object is in session's exposed set
    return (0, "object not accessible") unless $session->can_access($target_obj);

    # Get method definition from the target object's class
    my $methods = $target_obj->get_methods;
    my $method_def = $methods->{$method};

    return (0, "unknown method: $method") unless $method_def;
    return (1) if $method_def->{public};
    return (0, "authentication required") unless $session && $user;

    # Owner-only: object must belong to calling user
    if ($method_def->{owner_only}) {
        if ($target_obj->can('get_owner')) {
            my $owner = $target_obj->get_owner;
            return (0, "owner access required")
                unless $owner && $owner->id eq $user->id;
        } elsif ($target_obj->isa('Yote::YapiServer::User')) {
            # User objects - owner is self
            return (0, "owner access required")
                unless $target_obj->id eq $user->id;
        }
    }

    # Admin-only
    if ($method_def->{admin_only}) {
        return (0, "admin access required") unless $user->get_is_admin;
    }

    return (1);
}

#----------------------------------------------------------------------
# Serialization
#----------------------------------------------------------------------

sub to_client_hash {
    my ($self, $session, $viewer) = @_;

    my %result = (
        _objId => "_obj_" . $self->id,
        _class => $self->_client_class_name,
    );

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
        if ($self->can($getter)) {
            my $value = $self->$getter;
            $result{$field} = $self->_serialize_value($value, $session, $viewer);
        }
    }

    # Expose this object to the session
    $session->expose_object($self) if $session;

    return \%result;
}

sub _client_class_name {
    my ($self) = @_;
    my $class = ref($self) || $self;
    # Convert Yote::YapiServer::App::Example to Example
    $class =~ s/^Yote::YapiServer::App:://;
    $class =~ s/^Yote::YapiServer:://;
    return $class;
}

sub _serialize_value {
    my ($self, $value, $session, $viewer) = @_;

    return undef unless defined $value;

    # Object reference
    if (ref($value) && $value->can('to_client_hash')) {
        return $value->to_client_hash($session, $viewer);
    }

    # Array of objects
    if (ref($value) eq 'ARRAY') {
        return [ map { $self->_serialize_value($_, $session, $viewer) } @$value ];
    }

    # Hash
    if (ref($value) eq 'HASH') {
        return { map { $_ => $self->_serialize_value($value->{$_}, $session, $viewer) } keys %$value };
    }

    # Scalar
    return $value;
}

#----------------------------------------------------------------------
# Connection metadata (what client receives on connect)
#----------------------------------------------------------------------

sub get_connect_info {
    my ($self, $session, $user) = @_;

    my $methods = $self->get_methods;
    my @available_methods;

    for my $method (sort keys %$methods) {
        my $def = $methods->{$method};

        # Include public methods always
        if ($def->{public}) {
            push @available_methods, $method;
            next;
        }

        # Include auth methods if user is logged in
        if ($user && ($def->{auth} || $def->{owner_only})) {
            push @available_methods, $method;
            next;
        }

        # Include admin methods if user is admin
        if ($user && $user->get_is_admin && $def->{admin_only}) {
            push @available_methods, $method;
        }
    }

    return {
        app        => $self->get_app_name,
        _objId     => "_obj_" . $self->id,
        methods    => \@available_methods,
        publicVars => $self->get_public_vars,
    };
}

1;

__END__

=head1 NAME

Yote::YapiServer::App::Base - Base class for Yapi applications

=head1 DESCRIPTION

Provides the foundation for building Spiderpup server-side applications.
Handles method authorization, object serialization, and capability tracking.

=head1 SUBCLASSING

    package Yote::YapiServer::App::MyApp;
    use base 'Yote::YapiServer::App::Base';

    our %cols = (
        %Yote::YapiServer::App::Base::cols,
        my_field => 'VARCHAR(255)',
    );

    our %METHODS = (
        hello      => { public => 1 },
        getUserData => { auth => 1 },
        adminAction => { admin_only => 1 },
    );

    our %PUBLIC_VARS = (
        appVersion => '1.0',
    );

    sub hello {
        my ($self, $args, $session) = @_;
        return "Hello, " . ($args->{name} // "World") . "!";
    }

=cut
