import Foundation

/// iOS port of Android `source-compatibility/lx.js` (plus the `__meiloxCompat`
/// turn pump in `ScriptRuntime.invokeCompatibility`).
///
/// LX-format scripts (the `lx-*` / `kulao-lx` resolver plugins) do not speak
/// the native `sourcePlugin[method](params, context)` protocol: they expect a
/// `globalThis.lx` object (`EVENT_NAMES`, `on`, `send`, `request`, `utils`)
/// and answer through an async `musicUrl` handler. This shim provides that
/// object and exposes the script as two `sourcePlugin` methods:
///
/// * `inspect` — loads the script and reports `{platforms, qualities}`,
///   mirroring Android `lxPlaybackQualities()`.
/// * `playback.resolve` — calls the script's `musicUrl` handler for
///   `{platform, quality, musicInfo}` and returns `{uri, requestedQuality}`.
///
/// The script's `request()` calls cannot complete inside one worker turn: the
/// host fetches on the native side and answers through `onResponse`, exactly
/// like the native plugin pump. That only works if the worker stays alive
/// across turns, so LX operations must run through `MusicSourceRuntime`
/// session mode (`startWorker` / `callWorker` / `stopWorker`), never through
/// the one-shot `evaluate` (which discards the worker after each turn).
///
/// Limits carried over from the iOS host (see also IMPLEMENTATION.md):
/// * One outstanding LX network request per turn. The bundled scripts issue
///   requests sequentially, so this holds; a script firing parallel requests
///   fails that resolve with TIMEOUT.
/// * `utils.crypto` only provides `randomBytes`; md5/AES/RSA throw. None of
///   the bundled LX scripts use them.
/// * Host fetch errors (including a host outside the manifest allowlist) are
///   delivered to the script callback as errors so its provider chain can
///   fall through, mirroring Android's `deferredRequest` error delivery.
enum LxCompatibility {
    /// Kulao LX is Android's default first fallback (`SourcePreferences`
    /// `fallbackOrder`). Used to order the bundled LX resolvers.
    static let preferredResolverID = "compat.lx.58e8cb1403a0eb394d6405dc560c3cd4329fa62a"

    /// The full worker script for an LX plugin: the shim plus the plugin
    /// source embedded as a JSON string literal (`globalThis.__lxSource`).
    /// Returns nil only if the script cannot be JSON-encoded (never in
    /// practice: any UTF-8 string encodes).
    static func workerScript(lxScript: String) -> String? {
        guard let encoded = try? JSONEncoder().encode(lxScript),
              let json = String(data: encoded, encoding: .utf8) else { return nil }
        return shim + "\nglobalThis.__lxSource = " + json + ";\n"
    }

    /// The shim itself. `globalThis.__lxSource` must be assigned after it
    /// (see `workerScript`); `sourcePlugin` methods load the script lazily.
    static let shim = """
        (() => {
            "use strict";
            const events = Object.freeze({ inited: "inited", request: "request", updateAlert: "updateAlert" });
            const platforms = ["wy", "tx", "kw", "kg", "mg"];
            const knownQualities = ["128k", "320k", "flac", "flac24bit"];

            let handler = null;
            let declared = null;
            let lxObject = null;
            let loaded = false;
            let nextRequestId = 0;
            const pending = new Map();
            let stepResolve = null;

            function newStep() { return new Promise(resolve => { stepResolve = resolve; }); }
            function settleStep(value) {
                const resolve = stepResolve;
                stepResolve = null;
                if (resolve) resolve(value);
            }

            function bytesToBase64(bytes) {
                let text = "";
                for (let i = 0; i < bytes.length; i++) text += String.fromCharCode(bytes[i]);
                return btoa(text);
            }
            function base64ToBytes(text) {
                const clean = String(text).replace(/\\s/g, "");
                const raw = atob(clean);
                const bytes = new Uint8Array(raw.length);
                for (let i = 0; i < raw.length; i++) bytes[i] = raw.charCodeAt(i);
                return bytes;
            }

            const buffer = Object.freeze({
                from(value, encoding) {
                    if (typeof value === "string") {
                        if (encoding === "base64") return base64ToBytes(value);
                        if (encoding === "hex") {
                            const hex = value.replace(/\\s/g, "");
                            const bytes = new Uint8Array(Math.floor(hex.length / 2));
                            for (let i = 0; i < bytes.length; i++) bytes[i] = parseInt(hex.substr(i * 2, 2), 16);
                            return bytes;
                        }
                        return new TextEncoder().encode(value);
                    }
                    if (ArrayBuffer.isView(value) || value instanceof ArrayBuffer) return new Uint8Array(value);
                    throw new TypeError("Unsupported buffer input");
                },
                bufToString(bytes, encoding) {
                    const u8 = bytes instanceof Uint8Array ? bytes : new Uint8Array(bytes);
                    if (encoding === "base64") return bytesToBase64(u8);
                    if (encoding === "hex") return Array.from(u8, b => b.toString(16).padStart(2, "0")).join("");
                    return new TextDecoder().decode(u8);
                }
            });

            const lxCrypto = Object.freeze({
                randomBytes(length) {
                    const bytes = new Uint8Array(length);
                    globalThis.crypto.getRandomValues(bytes);
                    return bytes;
                },
                md5() { throw new Error("Unsupported crypto: md5"); },
                aesEncrypt() { throw new Error("Unsupported crypto: aesEncrypt"); },
                rsaEncrypt() { throw new Error("Unsupported crypto: rsaEncrypt"); }
            });

            function capabilities(sources) {
                const properties = {};
                for (const platform of platforms) {
                    const source = sources ? sources[platform] : null;
                    if (!source || (source.type != null && source.type !== "music")) continue;
                    if (!Array.isArray(source.actions) || !source.actions.includes("musicUrl") ||
                        !Array.isArray(source.qualitys)) continue;
                    const qualities = knownQualities.filter(quality => source.qualitys.includes(quality));
                    if (qualities.length) properties[platform] = qualities;
                }
                if (!Object.keys(properties).length) throw new Error("Missing LX playback capability");
                return properties;
            }

            function tag(key) {
                const prefix = "@" + key;
                const lines = String(globalThis.__lxSource || "").split("\\n");
                for (let line of lines) {
                    let text = line.trim();
                    while (text.startsWith("*")) text = text.slice(1).trimStart();
                    if (text.startsWith(prefix + " ") || text.startsWith(prefix + "\\t")) {
                        return text.slice(prefix.length).trim().slice(0, 128);
                    }
                }
                return "";
            }

            function parseBody(text, contentType) {
                if (typeof text !== "string") return text;
                const trimmed = text.trimStart();
                const looksJson = (contentType || "").toLowerCase().indexOf("json") >= 0 ||
                    trimmed.startsWith("{") || trimmed.startsWith("[");
                if (looksJson) {
                    try { return JSON.parse(text.replace(/^\\uFEFF/, "")); } catch (_) {}
                }
                return text;
            }

            // LX request(): queues the call and suspends the handler until the
            // host answers through onResponse. Exactly one request may be
            // outstanding per turn; the bundled scripts request sequentially.
            function lxRequest(url, options, callback) {
                if (typeof options === "function") { callback = options; options = {}; }
                options = options || {};
                if (typeof callback !== "function") throw new TypeError("Expected a request callback");
                if (!stepResolve) throw new Error("Concurrent LX requests are not supported");
                const headers = Object.assign({}, options.headers || {});
                const hasHeader = name => Object.keys(headers).some(key => key.toLowerCase() === name.toLowerCase());
                if (!hasHeader("User-Agent")) headers["User-Agent"] = "Mozilla/5.0";
                let body = options.body;
                let bodyEncoding;
                if (options.formData) {
                    const boundary = "meilox-" + Array.from(globalThis.crypto.getRandomValues(new Uint8Array(16)),
                        b => b.toString(16).padStart(2, "0")).join("");
                    const parts = [];
                    for (const [key, entry] of Object.entries(options.formData)) {
                        const values = Array.isArray(entry) ? entry : [entry];
                        for (const value of values) {
                            if (key.indexOf("\\r") >= 0 || key.indexOf("\\n") >= 0 || key.indexOf('"') >= 0 ||
                                key.indexOf("\\\\") >= 0 || !["string", "number", "boolean"].includes(typeof value)) {
                                throw new Error("Unsupported multipart field");
                            }
                            parts.push("--" + boundary + "\\r\\nContent-Disposition: form-data; name=\\"" + key + "\\"\\r\\n\\r\\n" + value + "\\r\\n");
                        }
                    }
                    body = parts.join("") + "--" + boundary + "--\\r\\n";
                    if (!hasHeader("Content-Type")) headers["Content-Type"] = "multipart/form-data; boundary=" + boundary;
                } else if (options.form) {
                    const pairs = [];
                    for (const [key, entry] of Object.entries(options.form)) {
                        const values = Array.isArray(entry) ? entry : [entry];
                        for (const value of values) pairs.push(encodeURIComponent(key) + "=" + encodeURIComponent(value ?? ""));
                    }
                    body = pairs.join("&");
                    if (!hasHeader("Content-Type")) headers["Content-Type"] = "application/x-www-form-urlencoded";
                } else if (ArrayBuffer.isView(body) || body instanceof ArrayBuffer) {
                    body = bytesToBase64(new Uint8Array(body));
                    bodyEncoding = "base64";
                } else if (typeof body === "object" && body !== null) {
                    body = JSON.stringify(body);
                    if (!hasHeader("Content-Type")) headers["Content-Type"] = "application/json";
                }
                const id = ++nextRequestId;
                pending.set(id, callback);
                settleStep({ request: { url, method: String(options.method || "GET").toUpperCase(), headers, body, bodyEncoding, timeout: options.timeout }, state: { id } });
                let aborted = false;
                const abort = () => { aborted = true; pending.delete(id); };
                abort.abort = abort;
                Object.defineProperty(abort, "aborted", { get: () => aborted });
                return abort;
            }

            function ensureLoaded() {
                if (loaded) {
                    if (!handler || !declared || !lxObject) throw new Error("Invalid LX initialization");
                    return;
                }
                loaded = true;
                const scriptInfo = Object.freeze({
                    name: tag("name") || "LX", author: tag("author"), version: tag("version"),
                    description: tag("description"), homepage: tag("homepage"),
                    rawScript: globalThis.__lxSource
                });
                const lx = Object.freeze({
                    env: "mobile", version: "2.0.0", EVENT_NAMES: events, currentScriptInfo: scriptInfo,
                    on(event, callback) {
                        if (event !== events.request || typeof callback !== "function") throw new Error("Unsupported LX event");
                        handler = callback;
                    },
                    send(event, payload) {
                        if (event === events.updateAlert) return;
                        if (event !== events.inited || declared) throw new Error("Invalid LX initialization");
                        declared = capabilities(payload && payload.sources);
                    },
                    request: lxRequest,
                    utils: Object.freeze({ buffer, crypto: lxCrypto })
                });
                Object.defineProperty(globalThis, "lx", { value: lx });
                lxObject = lx;
                globalThis.window = globalThis;
                // Keep the script in its own function to avoid collisions
                // with host globals and metadata.
                new Function(globalThis.__lxSource).call(globalThis);
                if (!handler || !declared) throw new Error("Invalid LX initialization");
            }

            globalThis.sourcePlugin = {
                async inspect(params, context) {
                    ensureLoaded();
                    return { result: { platforms: Object.keys(declared), qualities: declared } };
                },
                async "playback.resolve"(params, context) {
                    ensureLoaded();
                    const qualities = declared[params.platform];
                    if (!qualities) return { error: "UNSUPPORTED" };
                    const candidates = Array.isArray(params.qualities) ? params.qualities : [params.quality];
                    const requestedQuality = candidates.find(quality => qualities.includes(quality));
                    if (!requestedQuality) return { error: "UNAVAILABLE" };
                    const step = newStep();
                    let done;
                    try {
                        done = handler.call(lxObject, { source: params.platform, action: "musicUrl",
                            info: { musicInfo: params.musicInfo, type: requestedQuality } });
                    } catch (_) {
                        return { error: "PLUGIN" };
                    }
                    Promise.resolve(done).then(
                        uri => settleStep(typeof uri === "string" && uri.length > 0 && uri.length <= 8192
                            ? { result: { uri, requestedQuality } }
                            : { error: "INVALID_RESPONSE" }),
                        () => settleStep({ error: "PLUGIN" })
                    );
                    return await step;
                },
                async onResponse(method, response, state) {
                    const step = newStep();
                    const callback = pending.get(state && state.id);
                    if (!callback) {
                        settleStep({ error: "CANCELLED" });
                        return await step;
                    }
                    pending.delete(state.id);
                    try {
                        if (response && response.error) {
                            callback(new Error(String(response.error)), null, null);
                        } else {
                            let body = response ? response.body : "";
                            if (response && response.bodyBase64) body = new TextDecoder().decode(base64ToBytes(response.bodyBase64));
                            const headers = {};
                            if (response && response.headers) {
                                for (const [key, value] of Object.entries(response.headers)) headers[String(key).toLowerCase()] = value;
                            }
                            const contentType = headers["content-type"] || "";
                            const parsed = parseBody(body, contentType);
                            callback(null, { statusCode: response ? response.status : 0, statusMessage: "", headers, body: parsed }, parsed);
                        }
                    } catch (_) {
                        settleStep({ error: "PLUGIN" });
                    }
                    return await step;
                }
            };
        })();
        """
}
