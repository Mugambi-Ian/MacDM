// The only place where browser differences live. Features are detected, not user agents.

// Media detection waits until the app downloads streams. While it is off no option mentions it.
const MEDIA_DETECTION = false;

export function createPlatform(api = globalThis.browser ?? globalThis.chrome, nav = globalThis.navigator) {
  const hasDownloads = Boolean(api?.downloads?.onDeterminingFilename);
  return {
    api,
    // Chromium can take over downloads. Without it, link clicks and the content script do the work.
    hasDownloads,
    mediaDetection: MEDIA_DETECTION,
    interceptClicksByDefault: !hasDownloads,
    userAgent: nav?.userAgent ?? "",
    // Only labels the "last seen" row in the app; nothing behaves differently because of it.
    browserName() {
      if (!hasDownloads) return "Safari";
      if (nav?.brave) return "Brave";
      const brands = nav?.userAgentData?.brands ?? [];
      return brands.some((b) => b.brand === "Microsoft Edge") ? "Edge" : "Chrome";
    },
  };
}
