interface Env {
  ASSETS: Fetcher;
}

const APP_STORE_URL = "https://apps.apple.com/app/opencast/id6766770733";
const SUPPORT_HOST = "support.opencast.mobile";

// Workers Static Assets returns the entire MP4 even when the player requests a byte range.
async function filmResponse(request: Request, asset: Response): Promise<Response> {
  if (asset.status !== 200) return asset;

  const headers = new Headers(asset.headers);
  headers.set("Accept-Ranges", "bytes");
  const range = /^bytes=(\d*)-(\d*)$/i.exec(request.headers.get("Range") ?? "");
  const validator = request.headers.get("If-Range");
  if (
    request.method !== "GET" || !range || (!range[1] && !range[2]) ||
    (validator !== null && validator !== headers.get("ETag"))
  ) {
    return new Response(asset.body, { headers });
  }

  const bytes = await asset.arrayBuffer();
  const size = bytes.byteLength;
  const [, first, last] = range;
  const start = first ? Number(first) : Math.max(0, size - Number(last));
  const end = first && last ? Math.min(Number(last), size - 1) : size - 1;
  if (start > end) {
    return new Response(null, {
      status: 416,
      headers: { "Content-Range": `bytes */${size}` },
    });
  }

  headers.set("Content-Range", `bytes ${start}-${end}/${size}`);
  return new Response(new Uint8Array(bytes, start, end - start + 1), { status: 206, headers });
}

// Parity with the previous hand-rolled workers, which served HTML with a
// short public cache so design changes propagate within minutes.
function withHTMLCache(res: Response, status?: number): Response {
  const contentType = res.headers.get("content-type") ?? "";
  if (!contentType.includes("text/html") && status === undefined) return res;
  const headers = new Headers(res.headers);
  headers.set("cache-control", "public, max-age=300");
  return new Response(res.body, { status: status ?? res.status, headers });
}

const worker = {
  async fetch(request: Request, env: Env): Promise<Response> {
    if (request.method !== "GET" && request.method !== "HEAD") {
      return new Response("Method Not Allowed", {
        status: 405,
        headers: { Allow: "GET, HEAD" },
      });
    }
    const url = new URL(request.url);

    if (url.pathname.startsWith("/tour/") && url.pathname.endsWith(".mp4")) {
      return filmResponse(request, await env.ASSETS.fetch(request));
    }

    // Versioned help content the app fetches (public/app/help/*.json). It
    // sits before the host split so the support host's 404 fallback never
    // swallows it, and always carries a JSON content type plus a short cache.
    if (url.pathname.startsWith("/app/help/") && url.pathname.endsWith(".json")) {
      const res = await env.ASSETS.fetch(request);
      if (res.status !== 200) {
        return new Response("Not Found", {
          status: 404,
          headers: { "content-type": "text/plain; charset=utf-8" },
        });
      }
      const headers = new Headers(res.headers);
      headers.set("content-type", "application/json; charset=utf-8");
      headers.set("cache-control", "public, max-age=300");
      return new Response(res.body, { status: 200, headers });
    }

    if (url.hostname === SUPPORT_HOST) {
      if (url.pathname === "/health") {
        return new Response("ok", {
          headers: { "content-type": "text/plain; charset=utf-8" },
        });
      }
      if (url.pathname === "/") {
        url.pathname = "/support";
        return withHTMLCache(await env.ASSETS.fetch(new Request(url, request)));
      }
      if (url.pathname === "/support" || url.pathname === "/privacy") {
        return withHTMLCache(await env.ASSETS.fetch(request));
      }
      // Legacy behavior: unknown support paths serve the support page body
      // with a 404 status.
      url.pathname = "/support";
      const res = await env.ASSETS.fetch(new Request(url, request));
      return withHTMLCache(res, 404);
    }

    // opencast.mobile (plus workers.dev and local preview)
    if (url.pathname === "/app-store") {
      return Response.redirect(APP_STORE_URL, 302);
    }
    // Unknown marketing paths get the designed 404 page (not_found_handling).
    // They used to 302 home, which doubled the invocations every scanner
    // probe cost once the scanner followed the redirect.
    return withHTMLCache(await env.ASSETS.fetch(request));
  },
};

export default worker;
