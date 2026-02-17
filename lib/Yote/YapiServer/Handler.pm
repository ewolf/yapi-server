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

    # Create anonymous session if none exists so exposed objects can be tracked
    if (!$session) {
        my $new_token = Yote::YapiServer::Session->generate_token();
        my $expires = Yote::YapiServer::Session->calculate_expiry();
        $session = $store->new_obj('Yote::YapiServer::Session',
            token      => $new_token,
            expires    => $expires,
            ip_address => $ip_address,
        );
        $session->touch;
        $store->set_path('sessions', $new_token, $session);
        $context->{session} = $session;
    }

    # Handle actions
    my ($succ, $res, $extra);
    eval {
        if ($action eq 'connect') {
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
            ($succ, $res) = (0, "unknown action: $action");
        }

        $store->save;
    };

    if ($@) {
        chomp(my $error = $@);
        $class->log_error($context, $error);
        return $class->error_response("server error");
    }

    if (!$succ) {
        return $class->error_response($res);
    }

    # For login/createUser/logout, serialize the result through serialize_value
    # (handle_connect and handle_call already do their own serialization)
    if ($action =~ /^(login|createUser|logout)$/ && defined $res) {
        my $ctx = { objects => {}, classes => {} };
        $res = $class->serialize_value($res, $ctx, $session, $user);
        $extra //= {};
        $extra->{objects} = $ctx->{objects} if %{$ctx->{objects}};
        $extra->{classes} = $ctx->{classes} if %{$ctx->{classes}};
    }

    # Use session from extra token if login/createUser created a new one
    if ($extra && $extra->{token}) {
        my $new_session = $root->validateToken($extra->{token});
        $session = $new_session if $new_session;
    }

    return $class->success_response($res, $extra, $session);
}

#----------------------------------------------------------------------
# Action handlers
#----------------------------------------------------------------------

sub handle_connect {
    my ($class, $root, $app_name, $session, $user) = @_;

    return 0, "app name required" unless $app_name;

    my $app = $root->get_app($app_name);
    return 0, "unknown app: $app_name" unless $app;

    # Expose app to session
    $session->expose_object($app);

    my $app_id = "_app_$app_name";
    my $methods = $app->get_connect_info_methods($session, $user);
    my $public_vars = $app->get_public_vars;

    my $ctx = { objects => {}, classes => {} };

    # Build app object data from publicVars (serialize values for v/r prefixing)
    my %serialized_vars;
    for my $key (keys %$public_vars) {
        $serialized_vars{$key} = $class->serialize_value($public_vars->{$key}, $ctx, $session, $user);
    }
    $ctx->{objects}{$app_id} = {
        _class => $app->_client_class_name,
        data   => \%serialized_vars,
    };

    # Add app methods to apps section
    my %apps = ( $app_id => $methods );

    # Serialize user into objects/classes if present
    if ($user) {
        $class->serialize_value($user, $ctx, $session, $user);
    }

    return 1, "r$app_id", { objects => $ctx->{objects}, classes => $ctx->{classes}, apps => \%apps };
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
    elsif ($target =~ /^_app_(.+)$/) {
        # App reference via _app_ ID
        my $app_name = $1;
        $target_obj = $root->get_app($app_name);
        return 0, "unknown app: $app_name" unless $target_obj;
    }
    else {
        # App name (legacy)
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

    # Call the method — methods return (1, $result) or (0, $error)
    unless ($target_obj->can($method)) {
        return 0, "method not implemented: $method";
    }

    my ($ok, $result) = $target_obj->$method($validated_args, $session);
    return 0, $result unless $ok;

    # Serialize result with context accumulation
    my $ctx = { objects => {}, classes => {} };
    my $resp = $class->serialize_value($result, $ctx, $session, $user);

    my %extra;
    $extra{objects} = $ctx->{objects} if %{$ctx->{objects}};
    $extra{classes} = $ctx->{classes} if %{$ctx->{classes}};

    return 1, $resp, \%extra;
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

sub serialize_value {
    my ($class, $value, $ctx, $session, $viewer) = @_;

    return undef unless defined $value;

    # Array
    if (ref($value) eq 'ARRAY') {
        return [ map { $class->serialize_value($_, $ctx, $session, $viewer) } @$value ];
    }

    # Plain hash (unblessed)
    if (ref($value) eq 'HASH') {
        my %result;
        for my $key (keys %$value) {
            $result{$key} = $class->serialize_value($value->{$key}, $ctx, $session, $viewer);
        }
        return \%result;
    }

    # Object with to_client_hash (blessed ref)
    if (ref($value) && $value->can('to_client_hash')) {
        my $obj_id = "_obj_" . $value->id;

        # Dedup: skip objects already in ctx
        unless ($ctx->{objects}{$obj_id}) {
            # Get the class name
            my $client_class;
            if ($value->can('_client_class_name')) {
                $client_class = $value->_client_class_name;
            } else {
                $client_class = ref($value);
                $client_class =~ s/^Yote::YapiServer::App:://;
                $client_class =~ s/^Yote::YapiServer:://;
            }

            # Get data fields from to_client_hash
            my $data = $value->to_client_hash($session, $viewer);

            # Recursively serialize values within data
            my %serialized_data;
            for my $key (keys %$data) {
                $serialized_data{$key} = $class->serialize_value($data->{$key}, $ctx, $session, $viewer);
            }

            $ctx->{objects}{$obj_id} = {
                _class => $client_class,
                data   => \%serialized_data,
            };

            # Add methods to classes (once per class)
            if (!$ctx->{classes}{$client_class} && $value->can('get_methods')) {
                my $methods = $value->get_methods;
                $ctx->{classes}{$client_class} = [ sort keys %$methods ];
            }

            # Expose object to session
            $session->expose_object($value) if $session;
        }

        return "r$obj_id";
    }

    # Scalar — prefix with 'v' to distinguish from references
    return "v$value";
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
    my ($class, $resp, $extra, $session) = @_;
    $extra //= {};

    my %envelope = ( ok => 1, resp => $resp );

    # Always include token when there's a session
    if ($session && $session->can('get_token')) {
        $envelope{token} = $session->get_token;
    }

    # Token from extra (login/createUser) overrides session token
    if ($extra->{token}) {
        $envelope{token} = $extra->{token};
    }

    # Merge extra fields (objects, classes, apps)
    for my $key (qw(objects classes apps)) {
        $envelope{$key} = $extra->{$key} if $extra->{$key};
    }

    return encode_json(\%envelope);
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
        "ok": 1,
        "token": "session_token",
        "resp": "<value>",
        "classes": { "ClassName": ["method1", "method2"] },
        "objects": { "_obj_42": { "_class": "ClassName", "data": { ... } } },
        "apps":    { "_app_example": ["hello", "getStats"] }
    }

Error response:

    {
        "ok": 0,
        "error": "error message"
    }

=cut
