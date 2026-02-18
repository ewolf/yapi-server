#!/usr/bin/env perl

use strict;
use warnings;
use Test::More;
use FindBin qw($Bin);
use File::Temp qw(tempdir);
use File::Spec;

use lib "$Bin/../../lib";
use lib "$Bin/../../../Yote-SQLObjectStore/lib";

use Yote::SQLObjectStore;
use Yote::YapiServer::Site;
use Yote::YapiServer::User;
use Yote::YapiServer::Session;
use Yote::YapiServer::File;
use Yote::YapiServer::App::Example;

#----------------------------------------------------------------------
# Setup: create a real SQLObjectStore with a temp directory
#----------------------------------------------------------------------

my $tmpdir = tempdir(CLEANUP => 1);

sub fresh_store {
    my $dir = tempdir(CLEANUP => 1);
    my $store = Yote::SQLObjectStore->new(
        'SQLite',
        BASE_DIRECTORY => $dir,
        root_package   => 'Yote::YapiServer::Site',
    );

    # Create tables
    my $manager = $store->get_table_manager;
    my $name2table = {};
    for my $mod (
        'Yote::YapiServer::Site',
        'Yote::YapiServer::User',
        'Yote::YapiServer::Session',
        'Yote::YapiServer::File',
        'Yote::YapiServer::App::Example',
    ) {
        $manager->generate_table_from_module($name2table, $mod);
    }
    my @sql = (
        [$manager->create_object_index_sql],
        [$manager->create_table_defs_sql],
        [$manager->create_table_versions_sql],
    );
    push @sql, $manager->tables_sql_updates($name2table);

    $store->start_transaction;
    for my $s (@sql) {
        my ($query, @qparams) = @$s;
        $store->query_do($query, @qparams);
    }
    $store->commit_transaction;

    $store->open;
    my $root = $store->fetch_root;
    $root->init;
    $store->save;

    return ($store, $root);
}

sub make_context {
    my (%args) = @_;
    return {
        ip_address => $args{ip} // '127.0.0.1',
        session    => $args{session},
        user       => $args{user},
    };
}

#----------------------------------------------------------------------
# Site cols include account fields
#----------------------------------------------------------------------

subtest 'Site has account-related cols' => sub {
    my $cols = Yote::YapiServer::Site->cols;
    ok(exists $cols->{users}, 'users col exists');
    ok(exists $cols->{users_by_email}, 'users_by_email col exists');
    ok(exists $cols->{sessions}, 'sessions col exists');
    like($cols->{users}, qr/^\*HASH/, 'users is a hash type');
    like($cols->{sessions}, qr/^\*HASH/, 'sessions is a hash type');
};

#----------------------------------------------------------------------
# createUser
#----------------------------------------------------------------------

subtest 'createUser - validation' => sub {
    my ($store, $root) = fresh_store();
    my $ctx = make_context();

    my ($ok, $err);

    ($ok, $err) = $root->createUser({ password => 'test12345' }, $ctx);
    is($ok, 0, 'fails without handle');
    like($err, qr/handle required/);

    ($ok, $err) = $root->createUser({ handle => 'bob' }, $ctx);
    is($ok, 0, 'fails without password');
    like($err, qr/password required/);

    ($ok, $err) = $root->createUser({ handle => 'bob', password => 'short' }, $ctx);
    is($ok, 0, 'fails with short password');
    like($err, qr/8 characters/);

    ($ok, $err) = $root->createUser({ handle => 'bad handle!', password => 'test12345' }, $ctx);
    is($ok, 0, 'fails with non-alphanumeric handle');
    like($err, qr/alphanumeric/);

    ($ok, $err) = $root->createUser({ handle => 'bob', password => 'test12345', email => 'nope' }, $ctx);
    is($ok, 0, 'fails with invalid email');
    like($err, qr/invalid email/);
};

subtest 'createUser - success' => sub {
    my ($store, $root) = fresh_store();
    my $ctx = make_context();

    my ($ok, $user, $extra) = $root->createUser({
        handle   => 'alice',
        password => 'password123',
        email    => 'alice@example.com',
    }, $ctx);

    is($ok, 1, 'createUser succeeds');
    ok($user, 'user object returned');
    ok($extra->{token}, 'session token returned');

    # Verify user is persisted and indexed
    my $found = $store->fetch_path('users', 'alice');
    ok($found, 'user found by handle');
    is($found->get_handle, 'alice', 'handle matches');

    my $found_by_email = $store->fetch_path('users_by_email', 'alice@example.com');
    ok($found_by_email, 'user found by email');
    is($found_by_email->id, $found->id, 'same user by email and handle');
};

subtest 'createUser - auto-login returns valid session' => sub {
    my ($store, $root) = fresh_store();
    my $ctx = make_context();

    my ($ok, $user, $extra) = $root->createUser({
        handle   => 'bob',
        password => 'password123',
    }, $ctx);

    is($ok, 1, 'createUser succeeds');
    my $token = $extra->{token};
    ok($token, 'got token');

    # Validate the token works
    my $session = $root->validateToken($token);
    ok($session, 'token is valid');
    is($session->get_user->id, $user->id, 'session points to created user');
};

subtest 'createUser - duplicate handle rejected' => sub {
    my ($store, $root) = fresh_store();
    my $ctx = make_context();

    my ($ok) = $root->createUser({
        handle   => 'charlie',
        password => 'password123',
    }, $ctx);
    is($ok, 1, 'first user created');

    my ($ok2, $err) = $root->createUser({
        handle   => 'Charlie',   # case-insensitive
        password => 'password456',
    }, $ctx);
    is($ok2, 0, 'duplicate handle rejected');
    like($err, qr/handle already taken/);
};

subtest 'createUser - duplicate email rejected' => sub {
    my ($store, $root) = fresh_store();
    my $ctx = make_context();

    my ($ok) = $root->createUser({
        handle   => 'user1',
        password => 'password123',
        email    => 'shared@test.com',
    }, $ctx);
    is($ok, 1, 'first user created');

    my ($ok2, $err) = $root->createUser({
        handle   => 'user2',
        password => 'password456',
        email    => 'Shared@Test.com',   # case-insensitive
    }, $ctx);
    is($ok2, 0, 'duplicate email rejected');
    like($err, qr/email already registered/);
};

subtest 'createUser - without email succeeds' => sub {
    my ($store, $root) = fresh_store();
    my $ctx = make_context();

    my ($ok, $user, $extra) = $root->createUser({
        handle   => 'noemail',
        password => 'password123',
    }, $ctx);

    is($ok, 1, 'createUser without email succeeds');
    ok($extra->{token}, 'token returned');
};

#----------------------------------------------------------------------
# login
#----------------------------------------------------------------------

subtest 'login - by handle' => sub {
    my ($store, $root) = fresh_store();
    my $ctx = make_context();

    # Create user first
    $root->createUser({
        handle   => 'logintest',
        password => 'mypassword1',
    }, $ctx);

    # Login with handle
    my ($ok, $user, $extra) = $root->login({
        handle   => 'logintest',
        password => 'mypassword1',
    }, $ctx);

    is($ok, 1, 'login succeeds');
    ok($extra->{token}, 'new token returned');
    is($user->get_handle, 'logintest', 'correct user returned');
};

subtest 'login - by email' => sub {
    my ($store, $root) = fresh_store();
    my $ctx = make_context();

    $root->createUser({
        handle   => 'emaillogin',
        password => 'mypassword1',
        email    => 'login@test.com',
    }, $ctx);

    my ($ok, $user, $extra) = $root->login({
        email    => 'login@test.com',
        password => 'mypassword1',
    }, $ctx);

    is($ok, 1, 'login by email succeeds');
    is($user->get_handle, 'emaillogin', 'correct user');
};

subtest 'login - wrong password' => sub {
    my ($store, $root) = fresh_store();
    my $ctx = make_context();

    $root->createUser({
        handle   => 'wrongpass',
        password => 'correctpass1',
    }, $ctx);

    my ($ok, $err) = $root->login({
        handle   => 'wrongpass',
        password => 'incorrectpass',
    }, $ctx);

    is($ok, 0, 'login fails');
    like($err, qr/invalid credentials/);
};

subtest 'login - unknown user' => sub {
    my ($store, $root) = fresh_store();
    my $ctx = make_context();

    my ($ok, $err) = $root->login({
        handle   => 'nobody',
        password => 'password123',
    }, $ctx);

    is($ok, 0, 'login fails');
    like($err, qr/invalid credentials/);
};

subtest 'login - locked account blocked' => sub {
    my ($store, $root) = fresh_store();
    my $ctx = make_context();

    $root->createUser({
        handle   => 'lockme',
        password => 'secret123',
    }, $ctx);

    # Unlocked: login succeeds
    my ($ok, $user, $meta) = $root->login({
        handle   => 'lockme',
        password => 'secret123',
    }, $ctx);
    is($ok, 1, 'login succeeds while status is 0');

    # Lock the account and try again
    $user->set_status(1);
    $store->save;

    my ($ok2, $err) = $root->login({
        handle   => 'lockme',
        password => 'secret123',
    }, $ctx);
    is($ok2, 0, 'login fails when locked');
    like($err, qr/account locked/, 'error mentions locked');

    # Unlock restores access
    $user->set_status(0);
    $store->save;
    my ($ok3) = $root->login({
        handle   => 'lockme',
        password => 'secret123',
    }, $ctx);
    is($ok3, 1, 'login succeeds again once unlocked');
};

#----------------------------------------------------------------------
# logout
#----------------------------------------------------------------------

subtest 'logout - ends session' => sub {
    my ($store, $root) = fresh_store();
    my $ctx = make_context();

    # Create and login
    my ($ok, $user, $extra) = $root->createUser({
        handle   => 'logoutuser',
        password => 'password123',
    }, $ctx);
    my $token = $extra->{token};

    # Verify session exists
    ok($root->validateToken($token), 'session valid before logout');

    # Logout
    my $session = $root->validateToken($token);
    my $logout_ctx = make_context(session => $session);
    my ($lok) = $root->logout({}, $logout_ctx);
    is($lok, 1, 'logout succeeds');

    # Session should be gone
    ok(!$root->validateToken($token), 'session invalid after logout');
};

#----------------------------------------------------------------------
# validateToken
#----------------------------------------------------------------------

subtest 'validateToken - invalid tokens' => sub {
    my ($store, $root) = fresh_store();

    ok(!$root->validateToken(undef), 'undef token returns undef');
    ok(!$root->validateToken(''), 'empty token returns undef');
    ok(!$root->validateToken('bogus_token'), 'unknown token returns undef');
};

subtest 'validateToken - touches session' => sub {
    my ($store, $root) = fresh_store();
    my $ctx = make_context();

    $root->createUser({
        handle   => 'touchuser',
        password => 'password123',
    }, $ctx);

    # Get token from the sessions hash
    my $sessions = $root->get_sessions;
    my @tokens = keys %$sessions;
    ok(@tokens > 0, 'at least one session exists');

    my $token = $tokens[0];
    my $session = $root->validateToken($token);
    ok($session, 'token validates');
    ok($session->get_last_access, 'last_access updated');
};

#----------------------------------------------------------------------
# Full lifecycle
#----------------------------------------------------------------------

subtest 'full lifecycle: create, login, logout, re-login' => sub {
    my ($store, $root) = fresh_store();
    my $ctx = make_context();

    # 1. Create account
    my ($ok1, $user1, $extra1) = $root->createUser({
        handle   => 'lifecycle',
        password => 'testpass123',
        email    => 'life@cycle.com',
    }, $ctx);
    is($ok1, 1, 'account created');
    my $token1 = $extra1->{token};

    # 2. Validate session from create
    my $session1 = $root->validateToken($token1);
    ok($session1, 'initial session valid');

    # 3. Logout
    my $logout_ctx = make_context(session => $session1);
    $root->logout({}, $logout_ctx);
    ok(!$root->validateToken($token1), 'session gone after logout');

    # 4. Re-login
    my ($ok2, $user2, $extra2) = $root->login({
        handle   => 'lifecycle',
        password => 'testpass123',
    }, $ctx);
    is($ok2, 1, 're-login succeeds');
    my $token2 = $extra2->{token};
    isnt($token2, $token1, 'new token is different');

    # 5. New session works
    my $session2 = $root->validateToken($token2);
    ok($session2, 'new session valid');
    is($session2->get_user->get_handle, 'lifecycle', 'session has correct user');

    # 6. Login by email also works
    my ($ok3, undef, $extra3) = $root->login({
        email    => 'life@cycle.com',
        password => 'testpass123',
    }, $ctx);
    is($ok3, 1, 'login by email succeeds');
};

done_testing();
