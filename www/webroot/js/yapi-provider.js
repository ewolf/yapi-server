/**
 * AppProvider - Client-side proxy for Yote::YapiServer
 *
 * Usage:
 *   const provider = new AppProvider('/api');
 *   const app = await provider.connect('corpse');
 *   const result = await app.startStory({ text: 'Once upon a time...' });
 */

class AppProvider {
    constructor(endpoint) {
        this.endpoint = endpoint;
        this.token = localStorage.getItem('yapi_token') || null;
        this.user = null;
        this.apps = {};       // Cache of connected app proxies
        this.objects = {};    // Cache of resolved objects by ID
        this.classes = {};    // Class name -> method list
        this.appMethods = {}; // _app_<name> -> method list
    }

    //------------------------------------------------------------------
    // Authentication
    //------------------------------------------------------------------

    async createUser({ handle, email, password }) {
        const result = await this._request({
            action: 'createUser',
            args: { handle, email, password }
        });

        if (result.ok) {
            this._ingestResponse(result);
            this.user = this._resolveValue(result.resp);
        }

        return result;
    }

    async login({ handle, email, password }) {
        const result = await this._request({
            action: 'login',
            args: { handle: handle || email, password }
        });

        if (result.ok) {
            this._ingestResponse(result);
            this.user = this._resolveValue(result.resp);
        }

        return result;
    }

    async logout() {
        const result = await this._request({ action: 'logout' });

        if (result.ok) {
            this._clearToken();
            this.user = null;
            this.objects = {};
            this.classes = {};
            this.appMethods = {};
        }

        return result;
    }

    isLoggedIn() {
        return !!this.token;
    }

    getUser() {
        return this.user;
    }

    //------------------------------------------------------------------
    // App connection
    //------------------------------------------------------------------

    async connect(appName) {
        // Return cached if available
        if (this.apps[appName]) {
            return this.apps[appName];
        }

        const result = await this._request({
            action: 'connect',
            app: appName
        });

        if (!result.ok) {
            throw new Error(result.error || 'Failed to connect to app');
        }

        this._ingestResponse(result);

        // resp is r_app_<name> — strip the 'r' prefix to get the app ID
        const appId = result.resp.startsWith('r') ? result.resp.slice(1) : result.resp;
        const methods = this.appMethods[appId] || [];

        // Resolve v/r prefixes in app data
        const rawData = (result.objects && result.objects[appId]) ? result.objects[appId].data : {};
        const appData = {};
        for (const [key, val] of Object.entries(rawData)) {
            appData[key] = this._resolveValue(val);
        }

        // Build app proxy
        const provider = this;
        const proxy = {
            _appId: appId,
            _provider: provider,
            ...appData,
        };

        for (const methodName of methods) {
            proxy[methodName] = async function(args = {}) {
                return provider.callMethod(appId, methodName, args);
            };
        }

        this.apps[appName] = proxy;

        // Resolve user from objects if present
        for (const objId of Object.keys(this.objects)) {
            const obj = this.objects[objId];
            if (obj._class === 'User') {
                this.user = obj;
                break;
            }
        }

        return proxy;
    }

    //------------------------------------------------------------------
    // Object method calls
    //------------------------------------------------------------------

    async callMethod(target, method, args = {}) {
        const result = await this._request({
            action: 'call',
            target,
            method,
            args: this._encodeArgs(args)
        });

        if (!result.ok) {
            throw new Error(result.error || 'Method call failed');
        }

        this._ingestResponse(result);
        return this._resolveValue(result.resp);
    }

    //------------------------------------------------------------------
    // Argument encoding (v/r/f prefixes for call action)
    //------------------------------------------------------------------

    _encodeArgs(value) {
        if (value === null || value === undefined) {
            return value;
        }

        // Pre-encoded file arg (from fileArg helper)
        if (typeof value === 'object' && value._encoded) {
            return value._encoded;
        }

        // Object with _objId — reference
        if (typeof value === 'object' && value._objId) {
            return 'r' + value._objId;
        }

        // Array — recurse
        if (Array.isArray(value)) {
            return value.map(item => this._encodeArgs(item));
        }

        // Plain object — recurse values
        if (typeof value === 'object') {
            const result = {};
            for (const [key, val] of Object.entries(value)) {
                result[key] = this._encodeArgs(val);
            }
            return result;
        }

        // Scalar — v prefix
        return 'v' + String(value);
    }

    /**
     * Prepare a File for upload. Returns an object that _encodeArgs
     * will pass through as an f-prefixed string.
     *
     * Usage:
     *   const encoded = await provider.fileArg(fileInput.files[0]);
     *   await app.uploadAvatar({ avatar: encoded });
     */
    async fileArg(file) {
        return new Promise((resolve, reject) => {
            const reader = new FileReader();
            reader.onload = () => {
                resolve({ _encoded: 'f' + file.name + '|' + reader.result });
            };
            reader.onerror = () => reject(reader.error);
            reader.readAsDataURL(file);
        });
    }

    //------------------------------------------------------------------
    // Response processing
    //------------------------------------------------------------------

    _ingestResponse(result) {
        // Store token (always present when session exists)
        if (result.token) {
            this._setToken(result.token);
        }

        // Cache classes
        if (result.classes) {
            Object.assign(this.classes, result.classes);
        }

        // Cache app methods
        if (result.apps) {
            Object.assign(this.appMethods, result.apps);
        }

        // Cache objects — build rich objects with _call() and method stubs
        if (result.objects) {
            for (const [objId, entry] of Object.entries(result.objects)) {
                // Skip _app_ entries (they're app metadata, not callable objects)
                if (objId.startsWith('_app_')) continue;

                // Resolve v/r prefixes in data fields
                const resolvedData = {};
                for (const [key, val] of Object.entries(entry.data || {})) {
                    resolvedData[key] = this._resolveValue(val);
                }

                const obj = {
                    _objId: objId,
                    _class: entry._class,
                    ...resolvedData,
                };

                // Add _call method
                const provider = this;
                obj._call = async (method, args = {}) => {
                    return provider.callMethod(objId, method, args);
                };

                // Add method stubs from class
                const classMethods = this.classes[entry._class] || [];
                for (const methodName of classMethods) {
                    if (!obj[methodName]) {
                        obj[methodName] = async (args = {}) => {
                            return provider.callMethod(objId, methodName, args);
                        };
                    }
                }

                this.objects[objId] = obj;
            }
        }
    }

    _resolveValue(value) {
        if (value === null || value === undefined) {
            return value;
        }

        if (typeof value === 'string') {
            // Reference to object or app
            if (value.startsWith('r')) {
                const ref = value.slice(1);
                if (this.objects[ref]) {
                    return this.objects[ref];
                }
                return ref;  // app ID or unresolved reference
            }
            // Literal value
            if (value.startsWith('v')) {
                return value.slice(1);
            }
            // Unprefixed string (shouldn't happen, but be safe)
            return value;
        }

        // Array
        if (Array.isArray(value)) {
            return value.map(item => this._resolveValue(item));
        }

        // Plain object — resolve nested values
        if (typeof value === 'object') {
            const result = {};
            for (const [key, val] of Object.entries(value)) {
                result[key] = this._resolveValue(val);
            }
            return result;
        }

        // Number, boolean, etc.
        return value;
    }

    //------------------------------------------------------------------
    // HTTP transport
    //------------------------------------------------------------------

    async _request(payload) {
        if (this.token) {
            payload.token = this.token;
        }

        try {
            const response = await fetch(this.endpoint, {
                method: 'POST',
                headers: {
                    'Content-Type': 'application/json',
                },
                body: JSON.stringify(payload)
            });

            if (!response.ok) {
                return { ok: 0, error: `HTTP ${response.status}` };
            }

            return await response.json();
        } catch (error) {
            return { ok: 0, error: error.message };
        }
    }

    _setToken(token) {
        this.token = token;
        localStorage.setItem('yapi_token', token);
    }

    _clearToken() {
        this.token = null;
        localStorage.removeItem('yapi_token');
    }
}

// Export for module systems and global use
if (typeof module !== 'undefined' && module.exports) {
    module.exports = AppProvider;
}
if (typeof window !== 'undefined') {
    window.AppProvider = AppProvider;
}
