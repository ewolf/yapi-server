# HOWTO: Building Apps with yapi-server

Apps are defined in YAML and compiled to Perl with `yapi.pl compile`. The YAML captures the structure -- columns, methods, access rules, serialization -- and the compiler generates the boilerplate Perl modules.

## 1. Setting Up a Project

Scaffold a new project directory:

```bash
perl yapi.pl init myproject
cd myproject
```

This creates the standard layout with starter files:

- `config/yapi.yaml` — database and server configuration
- `data/` — SQLite database files
- `webroot/js/` — `spiderpup.js` and `yapi-provider.js` (copied from repos)
- `spiderpup/pages/index.yaml` — starter page
- `yapi/site.yaml` — server definition (inherits `Yote::YapiServer::Site`)
- `yapi/apps/` — put app YAML definitions here
- `yapi/modules/` — put object YAML definitions here
- `lib/` — compiled Perl modules go here

## 2. Configuration

The starter `config/yapi.yaml` configures the database and upload limits:

```yaml
db:
  type: SQLite            # SQLite or MariaDB
  data_dir: data          # SQLite: directory for database files

  # MariaDB settings (used when type is MariaDB):
  # dbname: myproject
  # username: dbuser
  # password: dbpass

# max_file_size: 5000000  # Maximum upload size in bytes (default: 5MB)
# webroot_dir: www/webroot  # Where uploaded files are stored
```

## 3. Starting the Server

```bash
perl yapi.pl
```

The server loads `config/yapi.yaml`, starts both the API server (port 5001) and the page server (port 5000) by default. Configure with command-line options:

```bash
perl yapi.pl --port 3000 --www-port 4000 --config path/to/yapi.yaml
```

On first run, the server initializes the database, creates tables for all registered app classes, and starts listening for connections.

## 4. Creating an App

Create a YAML file with `type: app`. Here's a complete todo-list app:

```yaml
# yaml/todo.yaml
type: app
package: Yote::YapiServer::App::Todo

public_vars:
  appName: Todo List
  appVersion: 1.0.0

cols:
  items: '*ARRAY_*::Item'

field_access:
  items:
    auth: 1

methods_public:
  listItems: |
    my ($self, $args, $session) = @_;
    return 1, $self->get_items // [];

methods_auth:
  addItem:
    code: |
      my ($self, $args, $session) = @_;
      my $user = $session->get_user;

      my $text = $args->{text};
      return 0, "text required" unless $text;

      my $item = $self->store->new_obj(
          'Yote::YapiServer::App::Todo::Item',
          text  => $text,
          owner => $user,
      );

      push @{$self->get_items}, $item;
      return 1, $item;

methods:
  removeItem:
    access:
      auth: 1
      owner_only: 1
    code: |
      my ($self, $args, $session) = @_;
      my $item = $args->{item};
      my $items = $self->get_items;
      @$items = grep { $_->id ne $item->id } @$items;
      return 1, { removed => 1 };

objects:
  Item:
    cols:
      text: VARCHAR(500)
      owner: '*Yote::YapiServer::User'
      done: TINYINT DEFAULT 0
      created: TIMESTAMP DEFAULT CURRENT_TIMESTAMP

    field_access:
      text: public
      owner: public
      done: public
      created: public
```

The base class auto-generates `to_client_hash` from the `field_access` rules, so Item doesn't need to define one. The Handler's `serialize_value()` takes care of flattening objects into the `objects` map, adding class metadata, and exposing objects to the session.

### YAML App Reference

| Key | Description |
|-----|-------------|
| `type` | `app`, `object`, or `server` |
| `package` | Full Perl package name for the generated class |
| `base` | Base class (default: `Yote::YapiServer::App::Base`) |
| `uses` | List of extra Perl modules to `use` |
| `public_vars` | Key-value pairs sent to the client on `connect` |
| `vars` | Package-level `our` scalar variables |
| `cols` | Database column definitions (merged with base) |
| `field_access` | Field visibility rules for serialization |
| `methods` | Client-callable methods with access level, `files`, and code |
| `methods_public` | Shorthand for methods with `access: public` |
| `methods_auth` | Shorthand for methods with `access: auth` |
| `subs` | Internal utility methods (not exposed to clients) |
| `objects` | Nested object/model definitions |

### Column Types

Columns use Yote::SQLObjectStore type syntax:

```yaml
cols:
  name: VARCHAR(125)                          # simple scalar
  count: INT DEFAULT 0                        # integer with default
  items: '*ARRAY_*::Item'                     # array of objects (relative ref)
  owner: '*Yote::YapiServer::User'             # reference to object (absolute)
  settings: '*HASH<64>_Text'                  # hash of key => text
```

The `*::` prefix is shorthand for the current app's package. So in a `Yote::YapiServer::App::Todo` app, `*::Item` expands to `*Yote::YapiServer::App::Todo::Item`.

### Access Levels

```yaml
methods:
  getStats:
    access: public          # no auth required

  postMessage:
    access: auth            # logged-in users only

  clearAll:
    access: admin_only      # admins only

  deleteItem:
    access:                 # compound access
      auth: 1
      owner_only: 1         # caller must own the target object
```

### Method Shorthand Keys

Instead of repeating `access: public` or `access: auth` on every method, you can group methods under `methods_public` or `methods_auth`. The `methods` key still works for other access levels or when you need compound access rules. All three can be used together.

```yaml
methods_public:
  hello:
    code: |
      my ($self, $args, $session) = @_;
      return 1, "Hello!";

  # Bare string shorthand (value is the code body directly)
  getStats: |
    my ($self, $args, $session) = @_;
    return 1, { version => $PUBLIC_VARS{appVersion} };

methods_auth:
  postMessage:
    code: |
      my ($self, $args, $session) = @_;
      return 0, "text required" unless $args->{text};
      return 1, $args->{text};

methods:
  clearAll:
    access: admin_only
    code: |
      my ($self, $args, $session) = @_;
      return 1, { cleared => 1 };
```

Methods under `methods_public` get `access: public`, methods under `methods_auth` get `access: auth`. You can still override `access` on individual methods within those sections if needed.

### Field Access (shorthand and hash forms)

```yaml
# Shorthand (single keyword)
field_access:
  title: public
  email: owner_only
  password: never
  status: admin_only

# Hash form (for compound rules)
field_access:
  messages:
    auth: 1
```

### Method Signature

Every method body receives the same arguments and must return a two-value list: `1, $result` for success or `0, $error_message` for failure:

```yaml
code: |
  my ($self, $args, $session) = @_;
  # $self    - the app or object instance
  # $args    - hashref of arguments from the client
  # $session - current Session (undef for public methods without a token)

  my $user = $session->get_user;  # logged-in user
  return 0, "name required" unless $args->{name};
  return 1, "Hello, $args->{name}!";
```

On success, the second value is serialized and sent as `resp`. On failure, the error string is sent as `{ ok: 0, error: "..." }`. The client-facing response format is the same either way — only the `ok` flag changes.

### Nested Objects

Define related models in the `objects` section. They are compiled as sub-packages of the app:

```yaml
objects:
  Item:
    cols:
      owner: '*Yote::YapiServer::User'
      text: VARCHAR(500)

    field_access:
      owner: public
      text: public
```

The compiler auto-generates `to_client_hash` from `field_access` rules. To override it, define a custom one in `subs:`.

### Ownership

Apps are their own owners (`get_owner` returns `$self`). Nested objects should include an `owner` column for authorization. Name the column `owner` and AUTOLOAD provides `get_owner()` automatically:

```yaml
objects:
  Item:
    cols:
      owner: '*Yote::YapiServer::User'
      text: VARCHAR(500)
```

The `owner_only` access level uses `get_owner()` to check if the calling user owns the object.

## 5. Compiling YAML to Perl

```bash
# Compile a single file
perl yapi.pl compile yaml/todo.yaml lib/

# Compile an entire directory
perl yapi.pl compile yaml/ lib/
```

This generates `.pm` files under the output directory, matching the package path. For the todo example above, it produces `lib/Yote/YapiServer/App/Todo.pm` containing the app class and nested `Todo::Item` package.

## 6. Registering Your App

### Server YAML

Create a server YAML to register your apps:

```yaml
# yaml/myserver.yaml
type: server
package: MyProject::Site
base: Yote::YapiServer::Site

uses:
  - Yote::YapiServer::App::Todo

apps:
  todo: Yote::YapiServer::App::Todo
```

Compile it and pass the generated class as `root_package` when starting the server:

```perl
# myserver.pl
my $server = Yote::YapiServer->new(
    port         => 5001,
    data_dir     => 'data',
    root_package => 'MyProject::Site',
    lib_paths    => ['lib'],
);
$server->run;
```

The server YAML inherits the base Site's `%INSTALLED_APPS`, so built-in apps like `example` remain available alongside your new ones.

### Direct Registration (no server YAML)

Alternatively, add your app directly to `%INSTALLED_APPS` in `lib/Yote/YapiServer/Site.pm`:

```perl
our %INSTALLED_APPS = (
    example => 'Yote::YapiServer::App::Example',
    todo    => 'Yote::YapiServer::App::Todo',
);
```

## 7. Client-Side Usage

Include `yapi-provider.js` in your page and use the `AppProvider` class.

### Connecting to an App

```javascript
const provider = new AppProvider('/yapi');
const app = await provider.connect('todo');

// Public vars from the YAML are available as properties
console.log(app.appName);     // "Todo List"
console.log(app.appVersion);  // "1.0.0"
```

The `connect()` call returns a proxy object with method stubs for all methods the current user is allowed to call. The available methods update based on login state -- reconnect after login to get authenticated method stubs.

### Calling Methods

Method stubs are async functions that send the RPC call and return the result:

```javascript
// Public method -- works without login
const items = await app.listItems();

// Authenticated method -- requires login first
const newItem = await app.addItem({ text: 'Buy groceries' });
```

### Working with Returned Objects

The server returns a flat response with objects deduplicated in an `objects` map. The `AppProvider` automatically resolves object references, so returned objects have `_objId`, `_class`, data fields, and a `_call()` method:

```javascript
const item = await app.addItem({ text: 'Buy groceries' });

console.log(item._objId);   // "_obj_42"
console.log(item._class);   // "Item"
console.log(item.text);     // "Buy groceries"

// Call a method on the returned object
await item._call('toggleDone');
```

When passing objects as arguments, the provider automatically encodes them as `r`-prefixed references:

```javascript
// Objects are automatically encoded — just pass the object directly
await app.removeItem({ item: item });
```

### Argument Encoding

Method arguments use v/r/f prefixes to distinguish value types. The `AppProvider` handles encoding automatically — you pass plain JavaScript values and they're prefixed before sending:

- **Scalars** → `"v"` prefix: `"Hello"` becomes `"vHello"`, `42` becomes `"v42"`
- **Object references** → `"r"` prefix: an object with `_objId: "_obj_42"` becomes `"r_obj_42"`
- **Files** → `"f"` prefix: encoded via `provider.fileArg()` (see File Uploads below)
- **Arrays and objects** → containers; values inside are recursively encoded

This mirrors the response format where `v` marks values and `r` marks object references.

### File Uploads

Methods that accept file uploads must declare `files: true` in their YAML definition:

```yaml
methods_auth:
  uploadAvatar:
    files: true
    code: |
      my ($self, $args, $session) = @_;
      my $file = $args->{avatar};
      # $file is a Yote::YapiServer::File object
      return 1, $file;  # sends url, type, size to client
```

On the client side, use `provider.fileArg()` to prepare a File for upload:

```javascript
const fileInput = document.querySelector('input[type="file"]');
const encoded = await provider.fileArg(fileInput.files[0]);
await app.uploadAvatar({ avatar: encoded });
```

Files are stored content-addressed (SHA-256 hash as filename) under `webroot/img/`. The server creates a `File` object with public fields `url`, `type`, `size` and private fields `original_name`, `file_path`.

Configure the maximum file size in `config/yapi.yaml`:

```yaml
max_file_size: 5000000    # 5MB (default)
```

Supported MIME types: `image/jpeg`, `image/png`, `image/gif`, `image/webp`, `image/svg+xml`, `application/pdf`, `text/plain`, `text/csv`, `application/json`.

## 8. Authentication

### Creating an Account

```javascript
const result = await provider.createUser({
    handle: 'alice',
    email: 'alice@example.com',
    password: 'secret123'
});

if (result.ok) {
    // Auto-logged in after registration
    console.log(provider.getUser().handle);  // "alice"
}
```

### Logging In

```javascript
const result = await provider.login({
    handle: 'alice',
    password: 'secret123'
});

if (result.ok) {
    // Token stored in localStorage automatically
    // Reconnect to get authenticated method stubs
    const app = await provider.connect('todo');
}
```

### Checking Login State

```javascript
if (provider.isLoggedIn()) {
    const user = provider.getUser();
    console.log(user.handle);
}
```

### Logging Out

```javascript
await provider.logout();
// Token cleared, object cache cleared
```

The token persists in `localStorage` across page reloads. On page load, if a token exists, include it with your connect call and the server will restore the session.

## 9. Custom Serialization

For nested objects, define `to_client_hash` to control what data fields the client receives. Return **only data fields** — no `_objId`, `_class`, or `expose_object`. The Handler handles all metadata and session tracking:

```yaml
objects:
  Story:
    cols:
      owner: '*Yote::YapiServer::User'
      sections: '*ARRAY_*::Section'
      completed: TINYINT DEFAULT 0

    subs:
      to_client_hash: |
        my ($self, $session, $viewer) = @_;

        my %result = (
            completed => $self->get_completed ? 1 : 0,
            owner     => $self->get_owner,
        );

        # Only show full content if the story is finished
        if ($self->get_completed) {
            $result{sections} = $self->get_sections;
        } else {
            my $last = $self->get_sections->[-1];
            $result{hint} = substr($last->get_text, -200);
        }

        return \%result;
```

Raw objects returned as values (like `owner` or `sections` above) are automatically serialized by the Handler into the flat `objects` map and replaced with `r_obj_ID` references. Scalar values are prefixed with `v` (e.g., `"vHello"`) to distinguish them from object references.

If no `to_client_hash` is provided, the compiler generates one automatically using the `field_access` rules.

## 10. Package Variables

Use `vars` for package-level constants that methods can reference:

```yaml
vars:
  SECTIONS_TO_COMPLETE: 5
  VISIBLE_CHARS: 200

methods:
  startStory:
    access: auth
    code: |
      my ($self, $args, $session) = @_;
      ...
      my $story = $self->store->new_obj(
          'MyApp::Story',
          sections_needed => $SECTIONS_TO_COMPLETE,
      );
```

These compile to `our $SECTIONS_TO_COMPLETE = 5;` etc. at the package level.

## 11. Walkthrough: The Example App

The built-in example app (`yaml/example.yaml`) is a simple message board. Here's the full workflow:

**Compile and start:**
```bash
perl yapi.pl compile yaml/example.yaml lib/
perl yapi.pl
```

**Use from JavaScript:**
```javascript
const provider = new AppProvider('/yapi');
const app = await provider.connect('example');

// Public methods -- no login needed
const greeting = await app.hello({ name: 'World' });
// => "Hello, World!"

const stats = await app.getStats();
// => { messageCount: 5, appVersion: "1.0.0" }

// Login, then use authenticated methods
await provider.login({ handle: 'alice', password: 'secret123' });

const msg = await app.postMessage({ text: 'Hello everyone!' });
// => { _objId: "_obj_42", _class: "Message", text: "Hello everyone!", author: { _objId: "_obj_5", ... } }

const { messages, total } = await app.getMessages({ limit: 10, offset: 0 });

// Admin-only
await app.clearMessages();
```

See `yaml/example.yaml` for the full YAML source and `yaml/corpse.yaml` for a more complex example with multiple object types, custom serialization, and package variables.
