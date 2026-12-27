// jsc has no URL class. This covers what the extension reads from one; browsers have the real one.
if (!globalThis.URL) {
  globalThis.URL = class {
    constructor(text) {
      const input = String(text).trim();
      const scheme = /^([a-z][a-z0-9+.-]*):(.*)$/is.exec(input);
      if (!scheme) throw new TypeError("Invalid URL");
      this.protocol = scheme[1].toLowerCase() + ":";
      this.hostname = "";
      let rest = scheme[2];
      if (["http:", "https:"].includes(this.protocol)) {
        const parts = /^\/\/([^/?#]*)(.*)$/s.exec(rest);
        if (!parts) throw new TypeError("Invalid URL");
        const host = parts[1].replace(/^.*@/, "");
        this.hostname = (host.startsWith("[") ? host.slice(0, host.indexOf("]") + 1) : host.split(":")[0]).toLowerCase();
        if (!this.hostname || /\s/.test(this.hostname)) throw new TypeError("Invalid URL");
        rest = parts[2] || "/";
      }
      this.pathname = rest.split(/[?#]/)[0];
      this.href = input;
    }
  };
}
