import test from "node:test";
import assert from "node:assert/strict";
import { resolveManifestBase } from "../../app/javascript/utils/manifest_url.js";

test("does not borrow Rails port when browsing localhost:3000", () => {
  const result = resolveManifestBase(
    "https://www2-iiif-pres-dev.canadiana.ca/manifest",
    { origin: "http://localhost:3000", hostname: "localhost", port: "3000" }
  );
  assert.equal(result, "https://www2-iiif-pres-dev.canadiana.ca/manifest");
});

test("borrows proxy port when browsing dev proxy hostname", () => {
  const result = resolveManifestBase(
    "https://www2-iiif-pres-dev.canadiana.ca/manifest",
    { origin: "https://www2-beta-dev.canadiana.ca:8080", hostname: "www2-beta-dev.canadiana.ca", port: "8080" }
  );
  assert.equal(result, "https://www2-iiif-pres-dev.canadiana.ca:8080/manifest");
});

test("mirrors www- and www2- prefixes on dev hostnames", () => {
  const wwwResult = resolveManifestBase(
    "https://www2-iiif-pres-dev.canadiana.ca/manifest",
    { origin: "https://www-beta-dev.canadiana.ca", hostname: "www-beta-dev.canadiana.ca", port: "" }
  );
  assert.equal(wwwResult, "https://www-iiif-pres-dev.canadiana.ca/manifest");

  const www2Result = resolveManifestBase(
    "https://www-iiif-pres-dev.canadiana.ca/manifest",
    { origin: "https://www2-beta-dev.canadiana.ca", hostname: "www2-beta-dev.canadiana.ca", port: "" }
  );
  assert.equal(www2Result, "https://www2-iiif-pres-dev.canadiana.ca/manifest");
});

test("preserves explicit port on manifest base URL", () => {
  const result = resolveManifestBase(
    "http://iiif.local:8000/manifest/",
    { origin: "http://portal.local:8080", hostname: "portal.local", port: "8080" }
  );
  assert.equal(result, "http://iiif.local:8000/manifest");
});

test("leaves production manifest URL unchanged", () => {
  const result = resolveManifestBase(
    "https://www2-iiif-pres.canadiana.ca/manifest/",
    { origin: "https://www2-beta.canadiana.ca", hostname: "www2-beta.canadiana.ca", port: "" }
  );
  assert.equal(result, "https://www2-iiif-pres.canadiana.ca/manifest");
});

test("falls back to default production URL when meta content is missing", () => {
  const result = resolveManifestBase(null, {
    origin: "https://www2-beta.canadiana.ca",
    hostname: "www2-beta.canadiana.ca",
    port: ""
  });
  assert.equal(result, "https://www2-iiif-pres.canadiana.ca/manifest");
});
