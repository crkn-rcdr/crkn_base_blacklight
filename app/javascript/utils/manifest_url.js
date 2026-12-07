/**
 * Resolves the IIIF manifest base URL for the current browser location.
 *
 * Mirrors www-/www2- prefixes on dev/.local hostnames and only borrows the
 * page's port when the page itself is served from a dev/.local proxy hostname
 * (on localhost:3000 the port belongs to Rails, not the IIIF Presentation API).
 */
export function resolveManifestBase(rawManifestBase, pageLocation) {
  let manifestBase =
    (rawManifestBase || "https://www2-iiif-pres.canadiana.ca/manifest").replace(/\/+$/, "");

  if (!pageLocation) return manifestBase;

  try {
    const origin = pageLocation.origin || "https://www2-beta.canadiana.ca";
    const hostname = pageLocation.hostname || "";
    const port = pageLocation.port || "";
    const url = new URL(manifestBase, origin);
    const pageOnDevHost = hostname.includes("-dev.canadiana.ca") || hostname.endsWith(".local");

    if (
      url.hostname.includes("-dev.canadiana.ca") ||
      url.hostname.endsWith(".local") ||
      hostname.includes("-dev.canadiana.ca")
    ) {
      if (hostname.startsWith("www-") && url.hostname.startsWith("www2-")) {
        url.hostname = url.hostname.replace("www2-", "www-");
      } else if (hostname.startsWith("www2-") && url.hostname.startsWith("www-")) {
        url.hostname = url.hostname.replace("www-", "www2-");
      }
      if (port && !url.port && pageOnDevHost) {
        url.port = port;
      }
      manifestBase = url.toString().replace(/\/+$/, "");
    }
  } catch (_e) {
    // Keep original manifestBase if URL parsing fails.
  }

  return manifestBase;
}
