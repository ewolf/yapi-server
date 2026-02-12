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
        this.apps = {};  // Cache of connected apps
        this.objects = {};  // Cache of received objects by ID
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
            this._setToken(result.token);
            this.user = this._processObject(result.user);
        }

        return result;
    }

    async login({ handle, email, password }) {
        const result = await this._request({
            action: 'login',
            args: { handle: handle || email, password }
        });

        if (result.ok) {
            this._setToken(result.token);
            this.user = this._processObject(result.user);
        }

        return result;
    }

    async logout() {
        const result = await this._request({ action: 'logout' });

        if (result.ok) {
            this._clearToken();
            this.user = null;
            this.objects = {};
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

        // Update user if returned
        if (result.user) {
            this.user = this._processObject(result.user);
        }

        // Create app proxy
        const app = this._createAppProxy(result.app);
        this.apps[appName] = app;

        return app;
    }

    //------------------------------------------------------------------
    // Object method calls
    //------------------------------------------------------------------

    async callMethod(target, method, args = {}) {
        const result = await this._request({
            action: 'call',
            target,
            method,
            args
        });

        if (!result.ok) {
            throw new Error(result.error || 'Method call failed');
        }

        // Process updates to cached objects
        if (result.updates) {
            this._processUpdates(result.updates);
        }

        if (result.token) {
          this._setToken(result.token);
        }

        // Process and return result
        return this._processObject(result.result);
    }

    //------------------------------------------------------------------
    // Internal methods
    //------------------------------------------------------------------

    _createAppProxy(appInfo) {
        const provider = this;
        const target = appInfo.app || appInfo._objId;

        const proxy = {
            _info: appInfo,
            _provider: provider,

            // Expose public vars
            ...appInfo.publicVars
        };

        // Create method stubs
        for (const methodName of appInfo.methods) {
            proxy[methodName] = async function(args = {}) {
                return provider.callMethod(target, methodName, args);
            };
        }

        return proxy;
    }

    _processObject(obj) {
        if (!obj || typeof obj !== 'object') {
            return obj;
        }

        // Array
        if (Array.isArray(obj)) {
            return obj.map(item => this._processObject(item));
        }

        // Object with ID - cache it and create proxy
        if (obj._objId) {
            const cached = this.objects[obj._objId];

            if (cached) {
                // Update existing object
                Object.assign(cached, obj);
                return cached;
            }

            // Create new cached object
            const processed = { ...obj };

            // Process nested objects
            for (const key of Object.keys(processed)) {
                if (key !== '_objId' && key !== '_class') {
                    processed[key] = this._processObject(processed[key]);
                }
            }

            // Add method caller if it has methods
            processed._call = async (method, args = {}) => {
                return this.callMethod(obj._objId, method, args);
            };

            this.objects[obj._objId] = processed;
            return processed;
        }

        // Plain object - process nested values
        const result = {};
        for (const key of Object.keys(obj)) {
            result[key] = this._processObject(obj[key]);
        }
        return result;
    }

    _processUpdates(updates) {
        for (const objId of Object.keys(updates)) {
            const update = updates[objId];
            const cached = this.objects[objId];

            if (cached) {
                Object.assign(cached, this._processObject(update));
            }
        }
    }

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
