package Yote::YapiServer::Handler;

use strict;
use warnings;

use JSON::PP;
use Time::HiRes qw(time);

use Yote::YapiServer::Site;
use Yote::YapiServer::Session;

# Rate limit tracking (in-memory, resets on server restart)
our %rate_limits;  # { ip => { endpoint => { count => N, window_start => T } } }

#----------------------------------------------------------------------
# Main request handler
#----------------------------------------------------------------------

sub handle {
    my ($class, %args) = @_;

    my $store      = $args{store};
    my $json_body  = $args{body};
    my $ip_address = $args{ip_address} // '127.0.0.1';

    # Parse JSON request
    my $request;
    eval {
        $request = decode_json($json_body);
    };
    if ($@) {
        return $class->error_response("invalid JSON: $@");
    }

    # Extract request fields
    my $action = $request->{action};  # connect, call, login, createUser, logout
    my $token  = $request->{token};
    my $app    = $request->{app};
    my $target = $request->{target};  # app name or _obj_ID
    my $method = $request->{method};
    my $args_  = $request->{args} // {};

    # Build context
    my $context = {
        ip_address => $ip_address,
        request    => $request,
    };

    # Validate token if provided
    my $root = $store->fetch_root // $store->new_obj('Yote::YapiServer::Site');
    $root->init;

    my $session;
    my $user;
    if ($token) {
        $session = $root->validateToken($token);
        if ($session) {
            $user = $session->get_user;
            $context->{session} = $session;
            $context->{user} = $user;
        }
    }

    # Handle actions
    my ($succ, $res, $extra);
    eval {
        if ($action eq 'connect') {
            # connects to session from the token. returns array with connection info and
            # user if any
            ($succ, $res, $extra) = $class->handle_connect($root, $app, $session, $user);
        }
        elsif ($action eq 'login') {
            ($succ, $res, $extra) = $class->check_rate_limit('login', $ip_address, undef)
                   // $root->login($args_, $context);
        }
        elsif ($action eq 'createUser') {
            ($succ, $res, $extra) = $class->check_rate_limit('createUser', $ip_address, undef)
                   // $root->createUser($args_, $context);
        }
        elsif ($action eq 'logout') {
            ($succ, $res, $extra) = $root->logout($args_, $context);
        }
        elsif ($action eq 'call') {
            ($succ, $res, $extra) = $class->check_rate_limit('default', $ip_address, $session)
                   // $class->handle_call($root, $target, $method, $args_, $session, $user, $store);
        }
        else {
            ($succ, $res, $extra) = { ok => 0, error => "unknown action: $action" };
        }

        $store->save;
    };

    if ($@) {
        chomp(my $error = $@);
        $class->log_error($context, $error);
        return $class->error_response("server error");
    }

    return $succ ? 
        $class->success_response($res,$extra) : 
        $class->error_response($res);
}

#----------------------------------------------------------------------
# Action handlers
#----------------------------------------------------------------------

sub handle_connect {
    my ($class, $root, $app_name, $session, $user) = @_;

    return 0, "app name required" unless $app_name;

    my $app = $root->get_app($app_name);
    return 0, "unknown app: $app_name" unless $app;

    # Expose app to session if logged in
    $session->expose_object($app) if $session;

    my $info = $app->get_connect_info($session, $user);

    return 1,
        [$info, $user && $user->to_client_hash($session, $user)];
}

sub handle_call {
    my ($class, $root, $target, $method, $args, $session, $user, $store) = @_;

    return 0, "target required" unless $target;
    return 0, "method required" unless $method;

    my $target_obj;

    # Determine target object
    if ($target =~ /^_obj_(\d+)$/) {
        # Object reference
        my $obj_id = $1;

        # Security: verify object is in session's exposed set
        unless ($session && $session->can_access($obj_id)) {
            return 0, "access denied";
        }

        $target_obj = $store->fetch($obj_id);
        return 0, "object not found" unless $target_obj;
    }
    else {
        # App name
        $target_obj = $root->get_app($target);
        return 0, "unknown app: $target" unless $target_obj;
    }

    # Validate arguments (check for object references)
    my ($args_ok, $validated_args) = $class->validate_args($args, $session, $store);
    return 0, $validated_args unless $args_ok;

    # Authorize method call
    my ($auth_ok, $auth_error);
    if ($target =~ /^_obj_/) {
        # Object method - use object-level authorization
        ($auth_ok, $auth_error) = Yote::YapiServer::App::Base->authorize_object_method(
            $target_obj, $method, $session, $user
        );
    } else {
        # App method
        ($auth_ok, $auth_error) = $target_obj->authorize_method($method, $session, $user);
    }

    return 0, $auth_error unless $auth_ok;

    # Call the method
    my $result;
    if ($target_obj->can($method)) {
        $result = $target_obj->$method($validated_args, $session);
    } else {
        return 0, "method not implemented: $method";
    }

    # Serialize result
    my $serialized = $class->serialize_result($result, $session, $user);

    # Collect updates for objects client already has
    my $updates = $class->collect_updates($session, $user);

    return 1, $serialized, $updates;
}

#----------------------------------------------------------------------
# Argument validation
#----------------------------------------------------------------------

sub validate_args {
    my ($class, $args, $session, $store) = @_;

    return (1, $args) unless ref $args eq 'HASH';

    my %validated;
    for my $key (keys %$args) {
        my $value = $args->{$key};

        if (defined $value && $value =~ /^_obj_(\d+)$/) {
            my $obj_id = $1;

            # Verify access
            unless ($session && $session->can_access($obj_id)) {
                return (0, "access denied to object: $value");
            }

            # Replace with actual object
            my $obj = $store->fetch($obj_id);
            return (0, "object not found: $value") unless $obj;

            $validated{$key} = $obj;
        }
        elsif (ref $value eq 'HASH') {
            my ($ok, $result) = $class->validate_args($value, $session, $store);
            return (0, $result) unless $ok;
            $validated{$key} = $result;
        }
        elsif (ref $value eq 'ARRAY') {
            my @arr;
            for my $item (@$value) {
                if (ref $item eq 'HASH') {
                    my ($ok, $result) = $class->validate_args($item, $session, $store);
                    return (0, $result) unless $ok;
                    push @arr, $result;
                } else {
                    push @arr, $item;
                }
            }
            $validated{$key} = \@arr;
        }
        else {
            $validated{$key} = $value;
        }
    }

    return (1, \%validated);
}

#----------------------------------------------------------------------
# Serialization
#----------------------------------------------------------------------

sub serialize_result {
    my ($class, $result, $session, $user) = @_;

    return undef unless defined $result;

    # Object with to_client_hash
    if (ref($result) && $result->can('to_client_hash')) {
        return $result->to_client_hash($session, $user);
    }

    # Hash (might contain objects)
    if (ref($result) eq 'HASH') {
        my %serialized;
        for my $key (keys %$result) {
            $serialized{$key} = $class->serialize_result($result->{$key}, $session, $user);
        }
        return \%serialized;
    }

    # Array
    if (ref($result) eq 'ARRAY') {
        return [ map { $class->serialize_result($_, $session, $user) } @$result ];
    }

    # Scalar
    return $result;
}

sub collect_updates {
    my ($class, $session, $user) = @_;

    # TODO: Track dirty objects and include their updates
    # For now, return empty hash
    return {};
}

#----------------------------------------------------------------------
# Rate limiting
#----------------------------------------------------------------------

sub check_rate_limit {
    my ($class, $endpoint, $ip, $session) = @_;

    my $config = $Yote::YapiServer::Site::RATE_LIMITS{$endpoint}
              // $Yote::YapiServer::Site::RATE_LIMITS{default};

    return undef unless $config;

    my $now = time();
    my $key;
    my $limit;

    if ($config->{per_ip}) {
        $key = "ip:$ip:$endpoint";
        $limit = $config->{per_ip};
    }
    elsif ($config->{per_session} && $session) {
        $key = "session:" . $session->get_token . ":$endpoint";
        $limit = $config->{per_session};
    }
    else {
        return undef;  # No applicable limit
    }

    my $window = $config->{window} // 60;

    # Initialize or reset window
    $rate_limits{$key} //= { count => 0, window_start => $now };

    if ($now - $rate_limits{$key}{window_start} > $window) {
        $rate_limits{$key} = { count => 0, window_start => $now };
    }

    # Check limit
    if ($rate_limits{$key}{count} >= $limit) {
        return 0, "rate limit exceeded, try again later";
    }

    # Increment
    $rate_limits{$key}{count}++;

    return undef;  # OK to proceed
}

#----------------------------------------------------------------------
# Response formatting
#----------------------------------------------------------------------

sub success_response {
    my ($class, $data, $extra) = @_;
    my $resp = { ok => 1, resp => $data };
    if ($extra->{token}) {
        
    }
    return encode_json($resp);
}

sub error_response {
    my ($class, $error) = @_;
    return encode_json({ ok => 0, error => $error });
}

#----------------------------------------------------------------------
# Logging
#----------------------------------------------------------------------

sub log_error {
    my ($class, $context, $error) = @_;
    my $ip = $context->{ip_address} // 'unknown';
    my $action = $context->{request}{action} // 'unknown';
    warn "[Yote::YapiServer::Site] ERROR ip=$ip action=$action error=$error\n";
}

sub log_call {
    my ($class, $context, $target, $method, $success) = @_;
    # Implement audit logging here if needed
}

1;

__END__

=head1 NAME

Yote::YapiServer::Handler - JSON API request handler

=head1 DESCRIPTION

Handles incoming JSON requests for the Spiderpup server. Provides:

  - Request parsing and validation
  - Token-based authentication
  - Method dispatch with authorization
  - Object capability enforcement
  - Rate limiting
  - Response serialization

=head1 REQUEST FORMAT

    {
        "action": "connect" | "call" | "login" | "createUser" | "logout",
        "token": "session_token",        // optional
        "app": "appName",                // for connect
        "target": "appName" | "_obj_ID", // for call
        "method": "methodName",          // for call
        "args": { ... }                  // method arguments
    }

=head1 RESPONSE FORMAT

    {
        "ok": 1 | 0,
        "error": "error message",        // if ok=0
        "result": { ... },               // method result
        "updates": { "_obj_ID": {...} }, // object updates for client
        "token": "...",                  // for login
        "user": { ... },                 // for login/connect
        "app": { ... }                   // for connect
    }

=cut
