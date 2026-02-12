#!/usr/bin/env perl

use strict;
use warnings;
use Test::More;
use FindBin qw($Bin);
use lib "$Bin/../../lib";

# Mock dependencies
BEGIN {
    package Yote::SQLObjectStore::BaseObj;
    sub new {
        my ($class, %args) = @_;
        bless { %args, _data => {} }, $class;
    }
    sub id { shift->{id} // int(rand(10000)) }
    sub store { shift->{store} }
    for my $field (qw(apps created handle email enc_password is_admin last_login
                      token user expires last_access exposed_objs)) {
        no strict 'refs';
        *{"get_$field"} = sub { shift->{_data}{$field} };
        *{"set_$field"} = sub { shift->{_data}{$field} = $_[0] };
    }
    $INC{'Yote/SQLObjectStore/BaseObj.pm'} = 1;

    # Mock Store
    package MockStore;
    sub new {
        my $class = shift;
        bless {
            objects => {},
            paths   => {},
            next_id => 0,
        }, $class;
    }
    sub fetch_root { shift->{root} }
    sub new_obj {
        my ($self, $class, %args) = @_;
        my $id = ++$self->{next_id};
        my $obj = $class->new(%args, id => $id, store => $self);
        $self->{objects}{$id} = $obj;
        return $obj;
    }
    sub fetch { shift->{objects}{$_[0]} }
    sub fetch_path {
        my ($self, @path) = @_;
        my $key = join('/', @path);
        return $self->{paths}{$key};
    }
    sub set_path {
        my ($self, @path) = @_;
        my $val = pop @path;
        my $key = join('/', @path);
        $self->{paths}{$key} = $val;
    }
    sub del_path {
        my ($self, @path) = @_;
        my $key = join('/', @path);
        delete $self->{paths}{$key};
    }
    sub save { 1 }
    sub lock { 1 }
    sub unlock { 1 }

    # Mock Session module
    package Yote::YapiServer::Session;
    use base 'Yote::SQLObjectStore::BaseObj';
    sub new {
        my ($class, %args) = @_;
        my $self = $class->SUPER::new(%args);
        $self->{_data}{exposed_objs} //= {};
        return $self;
    }
    sub generate_token { 'test_token_' . int(rand(100000)) }
    sub calculate_expiry { '2099-12-31' }
    sub get_exposed_objs { shift->{_data}{exposed_objs} }
    sub expose_object {
        my ($self, $obj) = @_;
        return unless $obj && $obj->can('id');
        $self->{_data}{exposed_objs}{$obj->id} = time();
    }
    sub is_expired { shift->{_data}{expired} // 0 }
    sub set_expired { shift->{_data}{expired} = $_[0] }
    sub touch { shift->{_data}{last_access} = time() }
    $INC{'Yote::YapiServer/Session.pm'} = 1;

    # Mock User module
    package Yote::YapiServer::User;
    use base 'Yote::SQLObjectStore::BaseObj';
    sub verify_password {
        my ($self, $pass) = @_;
        return $pass eq ($self->{_data}{password} // '');
    }
    sub set_password { shift->{_data}{password} = $_[0] }
    sub to_client_hash {
        my ($self, $session) = @_;
        $session->expose_object($self) if $session;
        return { _objId => '_obj_' . $self->id, handle => $self->get_handle };
    }
    $INC{'Yote::YapiServer/User.pm'} = 1;

    # Mock App::Base
    package Yote::YapiServer::App::Base;
    use base 'Yote::SQLObjectStore::BaseObj';
    our %METHODS = ();
    sub init { shift }
    sub get_app_name { shift->{_data}{app_name} }
    sub set_app_name { shift->{_data}{app_name} = $_[0] }
    $INC{'Yote::YapiServer/App/Base.pm'} = 1;

    # Mock Example App
    package Yote::YapiServer::App::Example;
    use base 'Yote::YapiServer::App::Base';
    $INC{'Yote::YapiServer/App/Example.pm'} = 1;

    # Mock ExquisiteCorpse App
    package Yote::YapiServer::App::ExquisiteCorpse;
    use base 'Yote::YapiServer::App::Base';
    $INC{'Yote::YapiServer/App/ExquisiteCorpse.pm'} = 1;
}

use Yote::YapiServer;

#----------------------------------------------------------------------
# Helper functions
#----------------------------------------------------------------------

sub setup {
    my $store = MockStore->new();
    my $root = $store->new_obj('Yote::YapiServer');
    $root->{_data}{apps} = {};
    $store->{root} = $root;
    return ($store, $root);
}

sub create_context {
    my %args = @_;
    return {
        ip_address => $args{ip} // '127.0.0.1',
        session    => $args{session},
        user       => $args{user},
    };
}

#----------------------------------------------------------------------
# Initialization tests
#----------------------------------------------------------------------

subtest 'init - creates apps hash' => sub {
    my ($store, $root) = setup();

    $root->init();

    is(ref($root->get_apps), 'HASH', 'apps is a hash');
};

#----------------------------------------------------------------------
# App access tests
#----------------------------------------------------------------------

subtest 'get_app - returns app from path' => sub {
    my ($store, $root) = setup();

    my $app = Yote::YapiServer::App::Example->new(id => 100);
    $store->set_path('app', 'example', $app);

    my $result = $root->get_app('example');
    is($result, $app, 'returns correct app');
};

subtest 'get_app - returns undef for unknown app' => sub {
    my ($store, $root) = setup();

    my $result = $root->get_app('nonexistent');
    ok(!defined $result, 'returns undef for unknown app');
};

subtest 'list_apps - returns sorted list' => sub {
    my ($store, $root) = setup();

    my $apps = $root->list_apps();

    is(ref($apps), 'ARRAY', 'returns array');
    ok(grep { $_ eq 'example' } @$apps, 'example in list');
    ok(grep { $_ eq 'corpse' } @$apps, 'corpse in list');
};

#----------------------------------------------------------------------
# createUser tests
#----------------------------------------------------------------------

subtest 'createUser - requires handle' => sub {
    my ($store, $root) = setup();
    my $context = create_context();

    my $result = $root->createUser({ password => 'test1234' }, $context);

    is($result->{ok}, 0, 'ok is 0');
    like($result->{error}, qr/handle required/, 'error mentions handle required');
};

subtest 'createUser - requires password' => sub {
    my ($store, $root) = setup();
    my $context = create_context();

    my $result = $root->createUser({ handle => 'testuser' }, $context);

    is($result->{ok}, 0, 'ok is 0');
    like($result->{error}, qr/password required/, 'error mentions password required');
};

subtest 'createUser - password minimum length' => sub {
    my ($store, $root) = setup();
    my $context = create_context();

    my $result = $root->createUser({
        handle   => 'testuser',
        password => 'short',
    }, $context);

    is($result->{ok}, 0, 'ok is 0');
    like($result->{error}, qr/8 characters/, 'error mentions 8 characters');
};

subtest 'createUser - handle must be alphanumeric' => sub {
    my ($store, $root) = setup();
    my $context = create_context();

    my $result = $root->createUser({
        handle   => 'invalid handle!',
        password => 'password123',
    }, $context);

    is($result->{ok}, 0, 'ok is 0');
    like($result->{error}, qr/alphanumeric/, 'error mentions alphanumeric');
};

subtest 'createUser - validates email format' => sub {
    my ($store, $root) = setup();
    my $context = create_context();

    my $result = $root->createUser({
        handle   => 'testuser',
        password => 'password123',
        email    => 'not-an-email',
    }, $context);

    is($result->{ok}, 0, 'ok is 0');
    like($result->{error}, qr/invalid email/, 'error mentions email format');
};

subtest 'createUser - rejects duplicate handle' => sub {
    my ($store, $root) = setup();
    my $context = create_context();

    # Create existing user
    my $existing = Yote::YapiServer::User->new(id => 50);
    $existing->set_handle('existinguser');
    $store->set_path('users', 'existinguser', $existing);

    my $result = $root->createUser({
        handle   => 'ExistingUser',  # Case insensitive
        password => 'password123',
    }, $context);

    is($result->{ok}, 0, 'ok is 0');
    like($result->{error}, qr/handle already taken/, 'error mentions handle taken');
};

subtest 'createUser - rejects duplicate email' => sub {
    my ($store, $root) = setup();
    my $context = create_context();

    # Create existing user with email
    my $existing = Yote::YapiServer::User->new(id => 51);
    $existing->set_email('used@example.com');
    $store->set_path('users_by_email', 'used@example.com', $existing);

    my $result = $root->createUser({
        handle   => 'newuser',
        password => 'password123',
        email    => 'Used@Example.com',  # Case insensitive
    }, $context);

    is($result->{ok}, 0, 'ok is 0');
    like($result->{error}, qr/email already registered/, 'error mentions email registered');
};

subtest 'createUser - success creates user and logs in' => sub {
    my ($store, $root) = setup();
    my $context = create_context();

    my $result = $root->createUser({
        handle   => 'newuser',
        password => 'password123',
        email    => 'new@example.com',
    }, $context);

    is($result->{ok}, 1, 'ok is 1');
    ok($result->{token}, 'token returned');
    ok($result->{user}, 'user returned');

    # Check user was indexed
    ok($store->fetch_path('users', 'newuser'), 'user indexed by handle');
    ok($store->fetch_path('users_by_email', 'new@example.com'), 'user indexed by email');
};

subtest 'createUser - underscore allowed in handle' => sub {
    my ($store, $root) = setup();
    my $context = create_context();

    my $result = $root->createUser({
        handle   => 'valid_user_123',
        password => 'password123',
    }, $context);

    is($result->{ok}, 1, 'ok is 1');
};

#----------------------------------------------------------------------
# login tests
#----------------------------------------------------------------------

subtest 'login - requires handle or email' => sub {
    my ($store, $root) = setup();
    my $context = create_context();

    my $result = $root->login({ password => 'test123' }, $context);

    is($result->{ok}, 0, 'ok is 0');
    like($result->{error}, qr/handle\/email required/, 'error mentions handle/email required');
};

subtest 'login - requires password' => sub {
    my ($store, $root) = setup();
    my $context = create_context();

    my $result = $root->login({ handle => 'testuser' }, $context);

    is($result->{ok}, 0, 'ok is 0');
    like($result->{error}, qr/password required/, 'error mentions password required');
};

subtest 'login - fails with unknown user' => sub {
    my ($store, $root) = setup();
    my $context = create_context();

    my $result = $root->login({
        handle   => 'nonexistent',
        password => 'password123',
    }, $context);

    is($result->{ok}, 0, 'ok is 0');
    like($result->{error}, qr/invalid credentials/, 'error mentions invalid credentials');
};

subtest 'login - fails with wrong password' => sub {
    my ($store, $root) = setup();
    my $context = create_context();

    # Create user with password
    my $user = Yote::YapiServer::User->new(id => 60);
    $user->set_handle('loginuser');
    $user->set_password('correctpass');
    $store->set_path('users', 'loginuser', $user);

    my $result = $root->login({
        handle   => 'loginuser',
        password => 'wrongpass',
    }, $context);

    is($result->{ok}, 0, 'ok is 0');
    like($result->{error}, qr/invalid credentials/, 'error mentions invalid credentials');
};

subtest 'login - success with correct password' => sub {
    my ($store, $root) = setup();
    my $context = create_context();

    my $user = Yote::YapiServer::User->new(id => 61, store => $store);
    $user->set_handle('gooduser');
    $user->set_password('rightpass');
    $store->set_path('users', 'gooduser', $user);
    $store->{objects}{61} = $user;

    my $result = $root->login({
        handle   => 'gooduser',
        password => 'rightpass',
    }, $context);

    is($result->{ok}, 1, 'ok is 1');
    ok($result->{token}, 'token returned');
    ok($result->{user}, 'user returned');
    ok(length($result->{token}) > 20, 'token has reasonable length');
};

subtest 'login - works with email' => sub {
    my ($store, $root) = setup();
    my $context = create_context();

    my $user = Yote::YapiServer::User->new(id => 62, store => $store);
    $user->set_handle('emailuser');
    $user->set_email('login@test.com');
    $user->set_password('mypass');
    $store->set_path('users_by_email', 'login@test.com', $user);
    $store->{objects}{62} = $user;

    my $result = $root->login({
        email    => 'login@test.com',
        password => 'mypass',
    }, $context);

    is($result->{ok}, 1, 'ok is 1');
    ok($result->{token}, 'token returned');
};

subtest 'login - creates session in store' => sub {
    my ($store, $root) = setup();
    my $context = create_context(ip => '192.168.1.1');

    my $user = Yote::YapiServer::User->new(id => 63, store => $store);
    $user->set_handle('sessionuser');
    $user->set_password('pass');
    $store->set_path('users', 'sessionuser', $user);
    $store->{objects}{63} = $user;

    my $result = $root->login({
        handle   => 'sessionuser',
        password => 'pass',
    }, $context);

    ok($result->{ok}, 'login succeeded');

    # Check session was stored
    my $session = $store->fetch_path('sessions', $result->{token});
    ok($session, 'session stored by token');
    is($session->get_user, $user, 'session has correct user');
};

#----------------------------------------------------------------------
# logout tests
#----------------------------------------------------------------------

subtest 'logout - fails without session' => sub {
    my ($store, $root) = setup();
    my $context = create_context();

    my $result = $root->logout({}, $context);

    is($result->{ok}, 0, 'ok is 0');
    like($result->{error}, qr/not logged in/, 'error mentions not logged in');
};

subtest 'logout - success with session' => sub {
    my ($store, $root) = setup();

    my $session = Yote::YapiServer::Session->new(id => 70);
    $session->set_token('session_token');
    $store->set_path('sessions', 'session_token', $session);

    my $context = create_context(session => $session);

    my $result = $root->logout({}, $context);

    is($result->{ok}, 1, 'ok is 1');

    # Session should be removed
    ok(!$store->fetch_path('sessions', 'session_token'), 'session removed');
};

#----------------------------------------------------------------------
# validateToken tests
#----------------------------------------------------------------------

subtest 'validateToken - returns undef for missing token' => sub {
    my ($store, $root) = setup();

    my $result = $root->validateToken(undef);
    ok(!defined $result, 'returns undef for undef token');

    $result = $root->validateToken('');
    ok(!defined $result, 'returns undef for empty token');
};

subtest 'validateToken - returns undef for unknown token' => sub {
    my ($store, $root) = setup();

    my $result = $root->validateToken('unknown_token');
    ok(!defined $result, 'returns undef for unknown token');
};

subtest 'validateToken - returns undef for expired session' => sub {
    my ($store, $root) = setup();

    my $session = Yote::YapiServer::Session->new(id => 80);
    $session->set_expired(1);
    $store->set_path('sessions', 'expired_token', $session);

    my $result = $root->validateToken('expired_token');
    ok(!defined $result, 'returns undef for expired session');
};

subtest 'validateToken - returns session for valid token' => sub {
    my ($store, $root) = setup();

    my $session = Yote::YapiServer::Session->new(id => 81);
    $session->set_expired(0);
    $store->set_path('sessions', 'valid_token', $session);

    my $result = $root->validateToken('valid_token');
    is($result, $session, 'returns session object');
};

subtest 'validateToken - touches session' => sub {
    my ($store, $root) = setup();

    my $session = Yote::YapiServer::Session->new(id => 82);
    $store->set_path('sessions', 'touch_token', $session);

    ok(!$session->get_last_access, 'last_access not set initially');

    $root->validateToken('touch_token');

    ok($session->get_last_access, 'last_access set after validation');
};

#----------------------------------------------------------------------
# Rate limit configuration tests
#----------------------------------------------------------------------

subtest 'RATE_LIMITS - has expected entries' => sub {
    ok(exists $Yote::YapiServer::RATE_LIMITS{createUser}, 'createUser rate limit exists');
    ok(exists $Yote::YapiServer::RATE_LIMITS{login}, 'login rate limit exists');
    ok(exists $Yote::YapiServer::RATE_LIMITS{default}, 'default rate limit exists');
};

subtest 'RATE_LIMITS - createUser configuration' => sub {
    my $config = $Yote::YapiServer::RATE_LIMITS{createUser};

    is($config->{per_ip}, 5, 'createUser allows 5 per IP');
    is($config->{window}, 3600, 'createUser window is 1 hour');
};

subtest 'RATE_LIMITS - login configuration' => sub {
    my $config = $Yote::YapiServer::RATE_LIMITS{login};

    is($config->{per_ip}, 10, 'login allows 10 per IP');
    is($config->{window}, 300, 'login window is 5 minutes');
};

subtest 'RATE_LIMITS - default configuration' => sub {
    my $config = $Yote::YapiServer::RATE_LIMITS{default};

    is($config->{per_session}, 100, 'default allows 100 per session');
    is($config->{window}, 60, 'default window is 1 minute');
};

#----------------------------------------------------------------------
# INSTALLED_APPS tests
#----------------------------------------------------------------------

subtest 'INSTALLED_APPS - has expected apps' => sub {
    ok(exists $Yote::YapiServer::INSTALLED_APPS{example}, 'example app registered');
    ok(exists $Yote::YapiServer::INSTALLED_APPS{corpse}, 'corpse app registered');
};

subtest 'INSTALLED_APPS - correct class names' => sub {
    is($Yote::YapiServer::INSTALLED_APPS{example}, 'Yote::YapiServer::App::Example',
        'example has correct class');
    is($Yote::YapiServer::INSTALLED_APPS{corpse}, 'Yote::YapiServer::App::ExquisiteCorpse',
        'corpse has correct class');
};

done_testing();
