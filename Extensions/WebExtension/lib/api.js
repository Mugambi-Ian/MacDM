// The loopback API (spec/07 section 2). 127.0.0.1 is the only host that is ever contacted, and
// nothing here logs: errors carry no request data.

export const TIMEOUTS = { ping: 300, post: 1500, read: 1500, withdraw: 1000 };

// `browserName` labels this browser in the app's settings. It goes only with the token.
export function createClient({ fetch, setTimeout, clearTimeout, browserName }) {
  // A token the app refused is not sent again: repeated failures lock every browser out for a
  // minute (spec/07 section 3). Pairing again stores a different token, which is tried afresh.
  let refused = null;

  async function call({ port, token }, method, path, { body, timeout = TIMEOUTS.read } = {}) {
    if (token && token === refused) return { status: 401, json: null };
    const headers = {};
    if (token) {
      headers.Authorization = `Bearer ${token}`;
      headers["X-MacDM-Browser"] = browserName();
    }
    if (body !== undefined) headers["Content-Type"] = "application/json";
    const abort = globalThis.AbortController ? new AbortController() : null;
    let timer;
    const expired = new Promise((_, reject) => {
      timer = setTimeout(() => {
        abort?.abort();
        reject(new Error("timeout"));
      }, timeout);
    });
    const exchange = (async () => {
      const response = await fetch(`http://127.0.0.1:${port}/v1${path}`, {
        method,
        headers,
        body: body === undefined ? undefined : JSON.stringify(body),
        redirect: "error",
        credentials: "omit",
        cache: "no-store",
        signal: abort?.signal,
      });
      let json = null;
      try {
        json = await response.json();
      } catch {
        // An empty or non-JSON body; the status says enough.
      }
      if (token && response.status === 401) refused = token;
      return { status: response.status, json };
    })();
    try {
      return await Promise.race([exchange, expired]);
    } finally {
      clearTimeout(timer);
    }
  }

  return {
    // Sends no token: /ping needs none.
    async ping({ port }) {
      const { status, json } = await call({ port }, "GET", "/ping", { timeout: TIMEOUTS.ping });
      return status === 200 && json?.app === "MacDM" && json?.api === 1;
    },
    status: (options) => call(options, "GET", "/status"),
    captureSettings: (options, timeout) => call(options, "GET", "/settings/capture", { timeout }),
    activeJobs: (options) => call(options, "GET", "/jobs?state=active"),
    addJobs: (options, body) => call(options, "POST", "/jobs", { body, timeout: TIMEOUTS.post }),
    // Takes back an addJobs request that was not answered in time.
    withdraw: (options, request) =>
      call(options, "POST", `/requests/${request}/withdraw`, { body: {}, timeout: TIMEOUTS.withdraw }),
  };
}

// Null when the reply is not a usable settings object.
export function readCaptureSettings(json) {
  if (!Array.isArray(json?.captureExtensions)) return null;
  const strings = (value) => (Array.isArray(value) ? value.filter((v) => typeof v === "string") : []);
  const minimum = Number(json.captureMinimumSize);
  return {
    captureExtensions: strings(json.captureExtensions),
    captureMinimumSize: Number.isFinite(minimum) && minimum > 0 ? minimum : 0,
    captureAllowedSites: strings(json.captureAllowedSites),
    captureBlockedSites: strings(json.captureBlockedSites),
  };
}
