/* @screenpunk/sdk browser bridge. Schema major 1. No Node on devices. */
"use strict";
(function (global) {
const BRIDGE_TIMEOUT_MS = 15000;
const JSON_POST_TIMEOUT_MS = 65000;
const JSON_POST_BODY_BYTES = 48 * 1024;
const JSON_POST_RESERVED_KEYS = new Set([
    "authorization", "x-api-key", "token", "password", "access_token", "api_key", "apikey", "secret",
    "path", "url", "host", "origin", "method", "headers", "scheme", "port", "__proto__", "constructor", "prototype"
]);
const BRIDGE_MESSAGE_BYTES = 64 * 1024;
const SCREEN_DATA_BYTES = 16 * 1024;
const SCREEN_DATA_DEPTH = 16;
const SCREEN_DATA_ERRORS = new Set(["permission_required", "not_found", "unavailable", "timeout", "rate_limited", "invalid_request"]);
const CLIENT_AUTH_OVERRIDE_KEYS = [
    "authorization",
    "Authorization",
    "x-api-key",
    "X-Api-Key",
    "token",
    "password"
];
const PROTOCOL_VERSION = 1;
const HANDLER_NAME = "screenpunk";
class BridgeClientError extends Error {
    constructor(code, message) {
        super(message ?? code);
        this.code = code;
        this.name = "BridgeClientError";
    }
}
function createWebKitTransport(handlerName = HANDLER_NAME) {
    const listeners = new Set();
    const root = globalThis;
    const previous = root.__screenpunkDispatch;
    root.__screenpunkDispatch = (raw) => {
        if (typeof previous === "function")
            previous(raw);
        let parsed = raw;
        if (typeof raw === "string") {
            try {
                parsed = JSON.parse(raw);
            }
            catch {
                return;
            }
        }
        if (!isBridgeMessage(parsed))
            return;
        for (const listener of listeners)
            listener(parsed);
    };
    return {
        send(message) {
            const webkit = root.webkit;
            const handler = webkit?.messageHandlers?.[handlerName];
            if (handler && typeof handler.postMessage === "function") {
                handler.postMessage(message);
            }
        },
        onMessage(handler) {
            listeners.add(handler);
            return () => {
                listeners.delete(handler);
            };
        }
    };
}
function createDashboardClient(options = {}) {
    const transport = options.transport ?? createWebKitTransport();
    const timeoutMs = options.timeoutMs ?? BRIDGE_TIMEOUT_MS;
    const clock = options.clock ?? Date.now;
    const nowId = options.nowId ?? defaultId;
    const pending = new Map();
    const subscriptions = new Map();
    const statusListeners = new Set();
    let seq = 0;
    let disposed = false;
    const rasterURLs = new Map();
    const publicRequestIDs = new Set();
    const cameraStops = new Set();
    const mediaStops = new Set();
    const gallery = new Map();
    let galleryVersion = 0, historySession, galleryActive = true;
    function configureGallery() {
        const version = ++galleryVersion;
        queueMicrotask(async () => {
            if (disposed || version !== galleryVersion || !gallery.size) return;
            const feeds = [...gallery.values()].sort((a, b) => a.defaultOrder - b.defaultOrder);
            try {
                const response = await sendRequest("gallery.configure", {
                    feeds: feeds.map(f => ({ id: f.key, label: f.label, history: f.history?.source ?? "" }))
                });
                if (version !== galleryVersion || disposed) return;
                const prefs = response.value;
                const preferred = new Map(prefs.order.map((key, i) => [key, i]));
                const ordered = feeds.slice().sort((a, b) =>
                    (preferred.get(a.key) ?? Infinity) - (preferred.get(b.key) ?? Infinity));
                ordered.forEach((feed, index) => {
                    feed.rank = preferred.size ? index : feed.defaultOrder;
                    feed.refresh = prefs.refresh;
                    feed.allowHistory = prefs.history.includes(feed.key);
                });
                if (preferred.size) orderGalleryTiles(ordered);
            } catch { /* Hosts without gallery settings keep the authored presentation. */ }
        });
    }
    // Move the whole feed card, including captions and camera-specific actions.
    // Preserve unrelated siblings and leave ambiguous nested layouts as authored.
    function orderGalleryTiles(feeds) {
        if (feeds.length < 2 || feeds.some(f => !f.element.isConnected)) return;
        let parent = feeds[0].element.parentElement;
        while (parent && !feeds.every(f => parent.contains(f.element))) parent = parent.parentElement;
        if (!parent) return;
        const tiles = feeds.map(f => {
            let tile = f.element;
            while (tile && tile.parentElement !== parent) tile = tile.parentElement;
            return tile;
        });
        if (tiles.includes(null) || new Set(tiles).size !== feeds.length) return;
        const existing = [...parent.children].filter(child => tiles.includes(child));
        if (existing.every((child, index) => child === tiles[index])) return;
        const positions = existing.map(tile => {
            const marker = document.createComment("camera");
            parent.insertBefore(marker, tile);
            return marker;
        });
        positions.forEach((marker, index) => marker.replaceWith(tiles[index]));
    }
    async function openHistory(id, token) {
        const feed = gallery.get(id);
        const session = { id, token };
        historySession = session;
        const close = async () => {
            if (historySession !== session) return;
            await sendRequest("gallery.finishHistory", { token, restore: gallery.has(id) });
            if (historySession === session) {
                historySession = undefined;
                for (const f of gallery.values()) f.update();
            }
        };
        session.close = close;
        if (!feed?.allowHistory || !feed.history) { await close(); return; }
        try {
            await feed.history.onOpen({ camera: { ...feed.source }, source: feed.history.source, close });
        } catch { await close(); }
    }
    const unsubscribeTransport = transport.onMessage((message) => {
        if (message.kind === "event") {
            if (message.method === "gallery.history") {
                void openHistory(message.id, message.value).catch(() => {});
                return;
            }
            if (message.method === "gallery.changed") { configureGallery(); return; }
            if (message.method === "runtime.onStatus") {
                if (message.value?.active === true && !galleryActive) configureGallery();
                if (typeof message.value?.active === "boolean") galleryActive = message.value.active;
                for (const listener of statusListeners)
                    listener(message.value);
                return;
            }
            const key = subscriptionKey(message.alias, message.operation, message.parameters);
            const byId = message.id ? subscriptions.get(message.id) : undefined;
            const byOp = subscriptions.get(key);
            const payload = eventPayload(message);
            if (byId) {
                for (const listener of byId)
                    listener(payload);
            }
            else if (byOp) {
                for (const listener of byOp)
                    listener(payload);
            }
            return;
        }
        const waiter = pending.get(message.id);
        if (!waiter)
            return;
        pending.delete(message.id);
        clearTimeout(waiter.timer);
        if (message.kind === "error" || message.ok === false) {
            waiter.reject(new BridgeClientError(message.code ?? "validation_failed", message.message));
            return;
        }
        waiter.resolve(message);
    });
    function sendRequest(method, fields = {}, deadlineMs = timeoutMs) {
        if (disposed)
            return Promise.reject(new BridgeClientError("validation_failed", "disposed"));
        const parameters = fields.parameters ?? {};
        assertSafeParameters(parameters);
        const id = fields.id ?? nowId();
        const message = {
            protocolVersion: PROTOCOL_VERSION,
            kind: "request",
            method,
            ...fields,
            id
        };
        const encoded = new TextEncoder().encode(JSON.stringify(message)).byteLength;
        if (encoded > BRIDGE_MESSAGE_BYTES) {
            return Promise.reject(new BridgeClientError("size_limit"));
        }
        return new Promise((resolve, reject) => {
            const timer = setTimeout(() => {
                pending.delete(id);
                if (fields.alias === "googleTV" && (fields.operation === "voice" || fields.operation === "launchChannel" || fields.operation === "togglePower")) {
                    try {
                        transport.send({ protocolVersion: PROTOCOL_VERSION, kind: "request", id: nowId(), method: "connections.cancel", parameters: { requestId: id } });
                    }
                    catch { }
                }
                reject(new BridgeClientError("render_timeout", "bridge_timeout"));
            }, fields.alias === "googleTV" && (fields.operation === "voice" || fields.operation === "launchChannel" || fields.operation === "togglePower") ? Math.max(deadlineMs, 45000) : deadlineMs);
            pending.set(id, { resolve, reject, timer });
            try {
                transport.send(message);
            }
            catch (error) {
                pending.delete(id);
                clearTimeout(timer);
                reject(error);
            }
        });
    }
    function fire(method, fields = {}) {
        if (disposed)
            return;
        const parameters = fields.parameters ?? {};
        assertSafeParameters(parameters);
        const message = {
            protocolVersion: PROTOCOL_VERSION,
            id: nowId(),
            kind: "request",
            method,
            ...fields
        };
        const encoded = new TextEncoder().encode(JSON.stringify(message)).byteLength;
        if (encoded > BRIDGE_MESSAGE_BYTES) {
            throw new BridgeClientError("size_limit");
        }
        transport.send(message);
    }
    async function screenDataRequest(method, fields) {
        try {
            return (await sendRequest(method, fields)).value;
        } catch (error) {
            if (SCREEN_DATA_ERRORS.has(error?.code)) throw error;
            throw new BridgeClientError(error?.code === "render_timeout" ? "timeout" : "unavailable");
        }
    }
    async function mediaRequest(method, fields) {
        const response = await sendRequest(`media.${method}`, fields, 30000);
        return response.value;
    }
    function mediaSource(input) {
        if (typeof input === "string" && input.length > 0 && input.length <= 48)
            return { source: input };
        if (input && typeof input.asset === "string" && input.asset.length > 0 && input.asset.length <= 512)
            return { asset: input.asset };
        throw new BridgeClientError("validation_failed");
    }
    function mediaHistory(method, source, query = {}) {
        const { from, to, cursor } = query;
        if (typeof source !== "string" || !Number.isFinite(from) || !Number.isFinite(to) || to <= from ||
            (cursor !== undefined && (!Number.isInteger(cursor) || cursor < 0)))
            throw new BridgeClientError("validation_failed");
        return mediaRequest(method, { ...mediaSource(source), from, to, ...(cursor === undefined ? {} : { cursor }) });
    }
    function mountMedia(element, source, options = {}) {
        if (!element || typeof element.getBoundingClientRect !== "function")
            throw new BridgeClientError("validation_failed");
        const selected = mediaSource(source);
        if (options.recordingId !== undefined && typeof options.recordingId !== "string")
            throw new BridgeClientError("validation_failed");
        const bytes = globalThis.crypto.getRandomValues(new Uint8Array(16));
        const hex = Array.from(bytes, value => value.toString(16).padStart(2, "0")).join("");
        const player = [hex.slice(0, 8), hex.slice(8, 12), hex.slice(12, 16), hex.slice(16, 20), hex.slice(20)].join("-");
        let closed = false, mounted = false, busy = false, wantsPlay = options.autoplay === true;
        let current, wireState, updating;
        const listeners = new Set();
        if (typeof options.onState === "function")
            listeners.add(options.onState);
        function publish(value) {
            const encoded = JSON.stringify(value);
            if (encoded === wireState)
                return;
            wireState = encoded;
            current = value;
            for (const listener of listeners)
                listener(value);
        }
        async function unmount() {
            if (!mounted)
                return;
            mounted = false;
            try { await mediaRequest("dispose", { player }); }
            catch { }
        }
        async function refresh() {
            if (closed || busy)
                return;
            busy = true;
            try {
                const rect = element.getBoundingClientRect();
                if (!element.isConnected || document.hidden || rect.x < 0 || rect.y < 0 ||
                    rect.width === 0 || rect.height === 0 || rect.right > innerWidth + 1 ||
                    rect.bottom > innerHeight + 1 || getComputedStyle(element).visibility !== "visible") {
                    await unmount();
                    if (!closed) publish({ state: "stopped" });
                    return;
                }
                const fresh = !mounted;
                mounted = true;
                const state = await mediaRequest("mount", {
                    ...selected, player, ...(options.recordingId === undefined ? {} : { recordingId: options.recordingId }),
                    rect: { x: rect.x, y: rect.y, width: rect.width, height: rect.height, viewportWidth: innerWidth }
                });
                if (closed || document.hidden) {
                    await unmount();
                    return;
                }
                const changedSession = current?.session !== state.session;
                publish((fresh || changedSession) && wantsPlay ? await mediaRequest("play", { player }) : state);
            } catch (error) {
                await unmount();
                if (!closed) publish({ state: "failed", code: error.code ?? "device_offline" });
            } finally {
                busy = false;
            }
        }
        async function command(method, fields = {}) {
            if (closed)
                throw new BridgeClientError("validation_failed");
            if (updating)
                await updating;
            if (!mounted)
                await refresh();
            if (!mounted)
                throw new BridgeClientError(current?.code ?? "device_offline");
            const state = await mediaRequest(method, { player, ...fields });
            if (!closed) publish(state);
            return state;
        }
        function schedule() {
            if (!updating) {
                updating = refresh().finally(() => { updating = undefined; });
            }
        }
        const interval = setInterval(schedule, 500);
        const onVisibility = schedule;
        document.addEventListener("visibilitychange", onVisibility);
        const disposePlayer = () => {
            if (closed) return;
            closed = true;
            clearInterval(interval);
            document.removeEventListener("visibilitychange", onVisibility);
            mediaStops.delete(disposePlayer);
            listeners.clear();
            void unmount();
        };
        mediaStops.add(disposePlayer);
        schedule();
        return {
            play() { wantsPlay = true; return command("play"); },
            pause() { wantsPlay = false; return command("pause"); },
            seek(target) {
                if (!target || (Number.isFinite(target.seconds) === Number.isFinite(target.instant)))
                    throw new BridgeClientError("validation_failed");
                return command("seek", Number.isFinite(target.seconds) ? { seconds: target.seconds } : { instant: target.instant });
            },
            goLive() { wantsPlay = true; return command("goLive"); },
            state() { return command("state"); },
            onState(listener) {
                listeners.add(listener);
                if (current) listener(current);
                return () => listeners.delete(listener);
            },
            dispose: disposePlayer
        };
    }
    return {
        navigation: {
            async open(pageId) { await sendRequest("navigation.open", { parameters: { pageId } }); },
            async get() { const response = await sendRequest("navigation.get"); return response.value; }
        },
        media: {
            async maxPlayers() { return (await sendRequest("runtime.onStatus")).value?.maxVideoPlayers ?? 0; },
            async supported() { return (await sendRequest("runtime.onStatus")).value?.media === 1; },
            describe(source) { return mediaRequest("describe", mediaSource(source)); },
            calendar(source, instant) {
                if (typeof source !== "string" || !Number.isFinite(instant))
                    throw new BridgeClientError("validation_failed");
                return mediaRequest("calendar", { ...mediaSource(source), instant });
            },
            coverage(source, query) { return mediaHistory("coverage", source, query); },
            recordings(source, query) { return mediaHistory("recordings", source, query); },
            mount: mountMedia
        },
        cameras: {
            async maxPlayers() { return (await sendRequest("runtime.onStatus")).value?.maxVideoPlayers ?? 3; },
            mount(element, source, onStatus = () => { }, presentation = {}) {
                if (source.kind !== "homeAssistant" || source.connection !== "home" ||
                    !/^camera\.[a-z0-9_]+$/.test(source.entityId))
                    throw new BridgeClientError("validation_failed");
                const cameraId = `camera-${nowId()}`;
                const encodedSource = JSON.stringify({ kind: source.kind, connection: source.connection, entityId: source.entityId });
                let stopped = false, busy = false, active = false;
                const close = () => {
                    if (!active)
                        return;
                    active = false;
                    void sendRequest("connections.request", { alias: "home", operation: "cameraClose", parameters: { id: cameraId } }).catch(() => { });
                };
                const feed = presentation.controls === "gallery" ? {
                    key: JSON.stringify([source.kind, source.connection, source.entityId]),
                    label: String(presentation.label ?? "Camera").slice(0, 80),
                    element, source: { ...source }, defaultOrder: presentation.order ?? 0,
                    rank: presentation.order ?? 0, refresh: true, allowHistory: false,
                    history: typeof presentation.history?.onOpen === "function" &&
                        typeof presentation.history.source === "string" ? presentation.history : undefined
                } : undefined;
                const update = async () => {
                    if (stopped || busy || historySession)
                        return;
                    const rect = element.getBoundingClientRect();
                    const visible = element.isConnected && !document.hidden && rect.width > 0 && rect.height > 0 &&
                        rect.x >= 0 && rect.y >= 0 && rect.right <= innerWidth + 1 && rect.bottom <= innerHeight + 1 &&
                        getComputedStyle(element).visibility !== "hidden";
                    if (!visible) {
                        close();
                        onStatus({ state: "stopped" });
                        return;
                    }
                    busy = true;
                    active = true;
                    try {
                        const response = await sendRequest("connections.request", { alias: "home", operation: "cameraPresent", parameters: {
                                id: cameraId, source: encodedSource,
                                controls: presentation.controls === "gallery" ? "gallery" : "", label: (presentation.label ?? "Camera").slice(0, 80), order: String(feed?.rank ?? presentation.order ?? 0),
                                showRefresh: String(feed?.refresh ?? true),
                                ...(feed?.allowHistory && feed.history ? { historySource: feed.history.source } : {}),
                                rect: JSON.stringify({ x: rect.x, y: rect.y, width: rect.width, height: rect.height, viewportWidth: innerWidth })
                            } });
                        if (!stopped)
                            onStatus(response.value);
                    }
                    catch (error) {
                        if (!stopped)
                            onStatus({ state: "failed", code: error instanceof BridgeClientError ? error.code : "device_offline" });
                    }
                    finally {
                        busy = false;
                    }
                };
                const timer = setInterval(() => { void update(); }, 750);
                const onVisibility = () => { if (document.hidden)
                    close();
                else
                    void update(); };
                document.addEventListener("visibilitychange", onVisibility);
                const stop = () => {
                    if (stopped)
                        return;
                    stopped = true;
                    clearInterval(timer);
                    close();
                    document.removeEventListener("visibilitychange", onVisibility);
                    cameraStops.delete(stop);
                    if (gallery.delete(cameraId)) configureGallery();
                    if (historySession?.id === cameraId) void historySession.close().catch(() => {});
                };
                if (feed) {
                    feed.update = update;
                    gallery.set(cameraId, feed);
                    configureGallery();
                }
                cameraStops.add(stop);
                void update();
                return { stop, retry() { close(); void update(); } };
            }
        },
        homeAssistant: {
            async callService(call) {
                assertServiceData(call.serviceData);
                const encoded = JSON.stringify(call);
                if (new TextEncoder().encode(encoded).length > 32 * 1024)
                    throw new BridgeClientError("size_limit");
                const response = await sendRequest("connections.request", { alias: "home", operation: "callService", parameters: { call: encoded } });
                return { value: response.value, stale: response.stale === true };
            }
        },
        connections: {
            async read(alias, operation, parameters = {}, options = {}) {
                if (options.signal?.aborted)
                    throw new DOMException("Aborted", "AbortError");
                const id = nowId();
                const abort = () => {
                    fire("connections.cancel", { parameters: { requestId: id } });
                    const waiter = pending.get(id);
                    if (waiter) {
                        clearTimeout(waiter.timer);
                        pending.delete(id);
                        waiter.reject(new DOMException("Aborted", "AbortError"));
                    }
                };
                publicRequestIDs.add(id);
                options.signal?.addEventListener("abort", abort, { once: true });
                try {
                    const response = await sendRequest("connections.request", { alias, operation, parameters, id });
                    const result = response.value;
                    if (!result || !["fresh", "stale", "unavailable", "error"].includes(result.state))
                        throw new BridgeClientError("unsupported_version");
                    if (result.resourceURL) {
                        if (!/^screenpunk:\/\/package\/__native-raster\/[a-z0-9-]+$/.test(result.resourceURL))
                            throw new BridgeClientError("validation_failed");
                        rasterURLs.set(result.resourceURL, (rasterURLs.get(result.resourceURL) ?? 0) + 1);
                    }
                    return result;
                }
                catch (error) {
                    if (error instanceof BridgeClientError && error.code === "permission_required") {
                        const status = await sendRequest("runtime.onStatus");
                        if (status.value?.publicReadHTTP !== 1) {
                            throw new BridgeClientError("unsupported_version", "Update Screenpunk to read public data.");
                        }
                    }
                    throw error;
                }
                finally {
                    options.signal?.removeEventListener("abort", abort);
                    publicRequestIDs.delete(id);
                }
            },
            release(resourceURL) {
                const count = rasterURLs.get(resourceURL) ?? 0;
                if (count > 1)
                    rasterURLs.set(resourceURL, count - 1);
                else
                    rasterURLs.delete(resourceURL);
                fire("connections.release", { parameters: { resourceURL } });
            },
            async request(alias, operation, parameters = {}) {
                const bodyDescriptor = Object.getOwnPropertyDescriptor(parameters ?? {}, "body");
                const isJSONPost = bodyDescriptor && typeof bodyDescriptor.value !== "string";
                let deadline;
                if (isJSONPost) {
                    if (Reflect.ownKeys(parameters).length !== 1 || !bodyDescriptor.enumerable || !("value" in bodyDescriptor))
                        throw new BridgeClientError("validation_failed");
                    parameters = { body: jsonPostBody(bodyDescriptor.value) };
                    deadline = options.timeoutMs ?? JSON_POST_TIMEOUT_MS;
                }
                const response = await sendRequest("connections.request", { alias, operation, parameters }, deadline);
                return { value: response.value, stale: response.stale === true };
            },
            subscribe(alias, operation, parameters, listener) {
                const key = subscriptionKey(alias, operation, parameters);
                let set = subscriptions.get(key);
                if (!set) {
                    set = new Set();
                    subscriptions.set(key, set);
                }
                set.add(listener);
                const id = `sub-${++seq}-${nowId()}`;
                const idSet = new Set([listener]);
                subscriptions.set(id, idSet);
                void sendRequest("connections.subscribe", { alias, operation, parameters, id }).catch(() => {
                });
                return () => {
                    set?.delete(listener);
                    if (set && set.size === 0)
                        subscriptions.delete(key);
                    subscriptions.delete(id);
                    void sendRequest("connections.unsubscribe", {
                        alias,
                        operation,
                        parameters: { subscriptionId: id }
                    }).catch(() => undefined);
                };
            }
        },
        state: {
            async get(key) {
                const response = await sendRequest("state.get", { key });
                return response.value ?? null;
            },
            async set(key, value) {
                await sendRequest("state.set", { key, value });
            },
            async remove(key) {
                await sendRequest("state.remove", { key });
            }
        },
        data: {
            async publish(name, value) {
                assertScreenDataName(name);
                await screenDataRequest("data.publish", { name, value: screenDataJSON(value) });
            },
            async remove(name) {
                assertScreenDataName(name);
                await screenDataRequest("data.remove", { name });
            },
            async query(alias) {
                assertScreenDataName(alias);
                const snapshot = await screenDataRequest("data.query", { alias });
                if (!snapshot || !Object.prototype.hasOwnProperty.call(snapshot, "value") ||
                    !Number.isSafeInteger(snapshot.version) || snapshot.version < 1 ||
                    !isScreenDataTimestamp(snapshot.updatedAt) || !isScreenDataTimestamp(snapshot.readAt))
                    throw new BridgeClientError("unavailable");
                try { screenDataJSON(snapshot.value); }
                catch { throw new BridgeClientError("unavailable"); }
                return { value: snapshot.value, version: snapshot.version, updatedAt: snapshot.updatedAt, readAt: snapshot.readAt };
            }
        },
        runtime: {
            ready() {
                fire("runtime.ready");
            },
            onStatus(listener) {
                const first = statusListeners.size === 0;
                statusListeners.add(listener);
                if (first)
                    fire("runtime.onStatus");
                return () => {
                    statusListeners.delete(listener);
                };
            }
        },
        dispose() {
            for (const id of publicRequestIDs)
                fire("connections.cancel", { parameters: { requestId: id } });
            for (const [resourceURL, count] of rasterURLs)
                for (let i = 0; i < count; i++)
                    fire("connections.release", { parameters: { resourceURL } });
            publicRequestIDs.clear();
            rasterURLs.clear();
            for (const stop of cameraStops)
                stop();
            for (const stop of mediaStops)
                stop();
            disposed = true;
            unsubscribeTransport();
            for (const waiter of pending.values()) {
                clearTimeout(waiter.timer);
                waiter.reject(new BridgeClientError("validation_failed", "disposed"));
            }
            pending.clear();
            subscriptions.clear();
            statusListeners.clear();
        }
    };
    function defaultId() {
        const cryptoObj = globalThis.crypto;
        if (cryptoObj && typeof cryptoObj.randomUUID === "function") {
            return cryptoObj.randomUUID();
        }
        return `sp-${clock().toString(36)}-${++seq}`;
    }
}
function installScreenpunk(options = {}) {
    const root = globalThis;
    if (root.screenpunk && options.transport === undefined && options.timeoutMs === undefined) {
        return root.screenpunk;
    }
    const client = createDashboardClient(options);
    root.screenpunk = client;
    return client;
}
function isBridgeMessage(value) {
    if (typeof value !== "object" || value === null)
        return false;
    const message = value;
    return message.protocolVersion === PROTOCOL_VERSION && typeof message.id === "string" && !!message.kind;
}
function assertScreenDataName(value) {
    if (typeof value !== "string" || /^[A-Za-z][A-Za-z0-9_-]{0,63}$/.exec(value)?.[0] !== value)
        throw new BridgeClientError("invalid_request");
}
function isScreenDataTimestamp(value) {
    return typeof value === "string" && value.length <= 64 && value.endsWith("Z") && Number.isFinite(Date.parse(value));
}
function screenDataJSON(value) {
    let minimumBytes = 0;
    const invalid = () => { throw new BridgeClientError("invalid_request"); };
    const spend = (size) => { if ((minimumBytes += size) > SCREEN_DATA_BYTES) invalid(); };
    function copy(v, depth) {
        spend(1);
        if (typeof v === "string") { spend(v.length); return v; }
        if (v === null || typeof v === "boolean" || (typeof v === "number" && Number.isFinite(v))) return v;
        if (typeof v !== "object" || depth >= SCREEN_DATA_DEPTH) invalid();
        if (Array.isArray(v)) {
            if (v.length > SCREEN_DATA_BYTES) invalid();
            const out = [];
            for (let i = 0; i < v.length; i++) {
                const d = Object.getOwnPropertyDescriptor(v, i);
                if (!d || !("value" in d)) invalid();
                out.push(copy(d.value, depth + 1));
            }
            return out;
        }
        const proto = Object.getPrototypeOf(v);
        if (proto !== null && proto !== Object.prototype) invalid();
        const out = Object.create(null);
        const keys = new Set();
        for (const key of Object.keys(v)) {
            spend(key.length);
            const canonical = key.normalize("NFC");
            if (keys.has(canonical)) invalid();
            keys.add(canonical);
            const d = Object.getOwnPropertyDescriptor(v, key);
            if (!d || !("value" in d)) invalid();
            out[key] = copy(d.value, depth + 1);
        }
        return out;
    }
    const json = copy(value, 0);
    if (new TextEncoder().encode(JSON.stringify(json)).length > SCREEN_DATA_BYTES) invalid();
    return json;
}
function jsonPostBody(value) {
    const plain = item => item !== null && typeof item === "object" &&
        (Object.getPrototypeOf(item) === Object.prototype || Object.getPrototypeOf(item) === null);
    const invalid = () => { throw new BridgeClientError("validation_failed"); };
    const encoder = new TextEncoder();
    let nodes = 0;
    let minimumBytes = 0;
    const countBytes = count => { if ((minimumBytes += count) > JSON_POST_BODY_BYTES) invalid(); };
    function copy(item, depth) {
        countBytes(1);
        if (++nodes > 2048 || depth > 12)
            invalid();
        if (item === null || typeof item === "boolean" || (typeof item === "number" && Number.isFinite(item)))
            return item;
        if (typeof item === "string") {
            countBytes(encoder.encode(item).byteLength);
            return item;
        }
        if (Array.isArray(item)) {
            if (item.length > 2048 || Reflect.ownKeys(item).length !== item.length + 1)
                invalid();
            return Array.from({ length: item.length }, (_, index) => read(item, index, depth));
        }
        if (!plain(item))
            invalid();
        const result = Object.create(null);
        for (const key of Reflect.ownKeys(item)) {
            if (typeof key !== "string" || encoder.encode(key).byteLength > 128 || JSON_POST_RESERVED_KEYS.has(key.toLowerCase()))
                invalid();
            countBytes(encoder.encode(key).byteLength);
            result[key] = read(item, key, depth);
        }
        return result;
    }
    function read(object, key, depth) {
        const descriptor = Object.getOwnPropertyDescriptor(object, key);
        if (!descriptor?.enumerable || !("value" in descriptor))
            invalid();
        return copy(descriptor.value, depth + 1);
    }
    if (!plain(value))
        invalid();
    const body = copy(value, 0);
    if (encoder.encode(JSON.stringify(body)).byteLength > JSON_POST_BODY_BYTES)
        invalid();
    return body;
}
function assertSafeParameters(parameters) {
    for (const key of Object.keys(parameters)) {
        if (CLIENT_AUTH_OVERRIDE_KEYS.includes(key)) {
            throw new BridgeClientError("permission_required");
        }
    }
}
function subscriptionKey(alias, operation, parameters) {
    return `${alias ?? ""}\u001f${operation ?? ""}\u001f${stable(parameters ?? {})}`;
}
function eventPayload(message) {
    if (message.stale === true) {
        return { value: message.value, stale: true };
    }
    return message.value;
}
function stable(value) {
    if (value === null || typeof value !== "object")
        return JSON.stringify(value);
    if (Array.isArray(value))
        return `[${value.map(stable).join(",")}]`;
    const obj = value;
    return `{${Object.keys(obj)
        .sort()
        .map((k) => `${JSON.stringify(k)}:${stable(obj[k])}`)
        .join(",")}}`;
}
function assertServiceData(data) {
    let nodes = 0;
    const visit = (value, depth) => {
        if (++nodes > 2048 || depth > 12)
            throw new BridgeClientError("size_limit");
        if (value === null || typeof value === "boolean")
            return;
        if (typeof value === "number" && Number.isFinite(value))
            return;
        if (typeof value === "string") {
            if (new TextEncoder().encode(value).length > 8192)
                throw new BridgeClientError("size_limit");
            return;
        }
        if (Array.isArray(value)) {
            for (const item of value)
                visit(item, depth + 1);
            return;
        }
        if (typeof value === "object" && value !== null &&
            (Object.getPrototypeOf(value) === Object.prototype || Object.getPrototypeOf(value) === null)) {
            for (const [key, item] of Object.entries(value)) {
                if (new TextEncoder().encode(key).length > 128)
                    throw new BridgeClientError("size_limit");
                visit(item, depth + 1);
            }
            return;
        }
        throw new BridgeClientError("validation_failed");
    };
    if (!data || typeof data !== "object" || Array.isArray(data))
        throw new BridgeClientError("validation_failed");
    visit(data, 0);
}

  var api = {
    createDashboardClient: createDashboardClient,
    createWebKitTransport: createWebKitTransport,
    installScreenpunk: installScreenpunk,
    BridgeClientError: BridgeClientError,
    BRIDGE_TIMEOUT_MS: BRIDGE_TIMEOUT_MS
  };
  var installed = installScreenpunk();
  installed.createDashboardClient = createDashboardClient;
  installed.createWebKitTransport = createWebKitTransport;
  installed.BridgeClientError = BridgeClientError;
  global.screenpunk = installed;
  global.ScreenpunkSDK = api;
})(typeof globalThis !== "undefined" ? globalThis : this);
