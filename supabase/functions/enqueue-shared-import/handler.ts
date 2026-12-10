const MAX_BODY_BYTES = 8192;
const MAX_URL_LENGTH = 4096;
const REQUEST_TIMEOUT_MS = 5000;
const MAX_REDIRECT_REQUESTS = 3;
const REDIRECT_TIMEOUT_MS = 15_000;
const REDIRECT_STATUSES = [301, 302, 303, 307, 308];
const INSTAGRAM_HOSTS = ["instagram.com", "www.instagram.com"];
const TIKTOK_HOSTS = ["tiktok.com", "www.tiktok.com", "m.tiktok.com"];
const TIKTOK_SHORT_HOSTS = ["vm.tiktok.com", "vt.tiktok.com"];

type SocialLink = {
  kind: "instagram" | "tiktok" | "short";
  url: string;
};

function parseLink(raw: string): SocialLink | null {
  // Check the raw authority and path before URL parsing can normalize them.
  if (
    Array.from(raw).length > MAX_URL_LENGTH || /[\s\p{Cc}\\]/u.test(raw) ||
    /%(?:[01][0-9a-f]|7f|c2%[89][0-9a-f])/i.test(raw)
  ) return null;

  const match = /^https:\/\/([a-z0-9.-]+)(\/[^?#]*)(?:[?#].*)?$/i.exec(raw);
  if (!match) return null;
  const host = match[1].toLowerCase();
  const path = match[2];

  if (INSTAGRAM_HOSTS.includes(host)) {
    const post = /^\/(?:p|reel)\/([A-Za-z0-9_-]{1,64})\/?$/.exec(path);
    return post
      ? {
        kind: "instagram",
        url: "https://www.instagram.com/p/" + post[1] + "/",
      }
      : null;
  }
  if (TIKTOK_HOSTS.includes(host)) {
    const video = /^\/@([A-Za-z0-9_.]{1,64})\/video\/([0-9]{1,30})\/?$/.exec(
      path,
    );
    return video
      ? {
        kind: "tiktok",
        url: "https://www.tiktok.com/@" + video[1] + "/video/" + video[2],
      }
      : null;
  }
  if (
    TIKTOK_SHORT_HOSTS.includes(host) && /^\/[A-Za-z0-9_-]{1,64}\/?$/.test(path)
  ) {
    return { kind: "short", url: "https://" + host + path };
  }
  return null;
}

function discardBody(body: ReadableStream<Uint8Array> | null) {
  void body?.cancel().catch(() => {});
}

function timeout(signal: AbortSignal, milliseconds = REQUEST_TIMEOUT_MS) {
  return AbortSignal.any([signal, AbortSignal.timeout(milliseconds)]);
}

async function readJson(
  message: Request | Response,
  signal: AbortSignal,
): Promise<unknown> {
  const { body, headers } = message;
  if (!body || Number(headers.get("content-length")) > MAX_BODY_BYTES) {
    discardBody(body);
    throw new Error("Invalid body");
  }

  const reader = body.getReader();
  const cancel = () => {
    void reader.cancel().catch(() => {});
  };
  signal.addEventListener("abort", cancel, { once: true });
  try {
    const bytes = new Uint8Array(MAX_BODY_BYTES);
    let length = 0;
    signal.throwIfAborted();
    while (true) {
      const { done, value } = await reader.read();
      signal.throwIfAborted();
      if (done) break;
      if (value.byteLength > bytes.length - length) {
        throw new Error("Body too large");
      }
      bytes.set(value, length);
      length += value.byteLength;
    }
    return JSON.parse(
      new TextDecoder("utf-8", { fatal: true }).decode(
        bytes.subarray(0, length),
      ),
    );
  } finally {
    signal.removeEventListener("abort", cancel);
    cancel();
    reader.releaseLock();
  }
}

function resolveLocation(
  location: string,
  currentUrl: string,
): SocialLink | null {
  // Join relative locations without collapsing dot segments or encoded path characters.
  if (location.startsWith("//")) return parseLink("https:" + location);
  if (location.startsWith("/")) {
    return parseLink(new URL(currentUrl).origin + location);
  }
  if (/^[a-z][a-z0-9+.-]*:/i.test(location)) return parseLink(location);
  if (/^[?#]/.test(location)) return null;
  return parseLink(
    currentUrl.slice(0, currentUrl.lastIndexOf("/") + 1) + location,
  );
}

async function resolveShortLink(
  url: string,
  fetcher: typeof fetch,
  requestSignal: AbortSignal,
): Promise<string | null> {
  const deadline = timeout(requestSignal, REDIRECT_TIMEOUT_MS);
  for (let hop = 0; hop < MAX_REDIRECT_REQUESTS; hop++) {
    const signal = timeout(deadline);
    const response = await fetcher(url, {
      method: "GET",
      redirect: "manual",
      credentials: "omit",
      signal,
    });
    discardBody(response.body);
    signal.throwIfAborted();

    const location = response.headers.get("location");
    if (!REDIRECT_STATUSES.includes(response.status) || !location) return null;
    const next = resolveLocation(location, url);
    if (!next || next.kind === "instagram") return null;
    if (next.kind === "tiktok") return next.url;
    url = next.url;
  }
  return null;
}

function json(code: number, status: string, fields = {}, headers = {}) {
  return Response.json({ status, ...fields }, {
    status: code,
    headers: { "cache-control": "no-store", ...headers },
  });
}

function unavailable() {
  return json(503, "error");
}

function unauthorized() {
  return json(401, "unauthorized", {}, { "www-authenticate": "Bearer" });
}

function enqueueResponse(result: unknown) {
  if (!result || typeof result !== "object") return unavailable();
  const { status, job_id, retry_after } = result as Record<string, unknown>;

  switch (status) {
    case "queued":
    case "already_seen":
      if (status === "already_seen" && job_id == null) return json(200, status);
      if (
        typeof job_id !== "string" ||
        !/^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i.test(
          job_id,
        )
      ) return unavailable();
      return json(status === "queued" ? 202 : 200, status, { job_id });
    case "invalid":
      return json(400, status);
    case "unauthorized":
      return unauthorized();
    case "rate_limited":
      if (
        typeof retry_after !== "number" || !Number.isInteger(retry_after) ||
        retry_after < 1 || retry_after > 86_400
      ) return unavailable();
      return json(429, status, { retry_after }, {
        "retry-after": String(retry_after),
      });
    default:
      return unavailable();
  }
}

function defaultPublishableKey(publishableKeys?: string): string | undefined {
  if (!publishableKeys) return undefined;
  try {
    const keys = JSON.parse(publishableKeys) as { default?: unknown } | null;
    const key = keys?.default;
    return typeof key === "string" &&
        /^sb_publishable_[A-Za-z0-9_-]+$/.test(key)
      ? key
      : undefined;
  } catch {
    return undefined;
  }
}

export function createHandler(
  { projectUrl, anonKey, publishableKeys, fetcher = fetch }: {
    projectUrl?: string;
    anonKey?: string;
    publishableKeys?: string;
    fetcher?: typeof fetch;
  },
) {
  const projectKey = defaultPublishableKey(publishableKeys) ?? anonKey;
  return async (request: Request): Promise<Response> => {
    if (request.method !== "POST") {
      discardBody(request.body);
      return json(405, "invalid", {}, { allow: "POST" });
    }
    const contentType = request.headers.get("content-type")?.split(";")[0]
      .trim().toLowerCase();
    if (contentType !== "application/json") {
      discardBody(request.body);
      return json(415, "invalid");
    }
    const token = /^Bearer ([A-Za-z0-9_-]{43})$/i.exec(
      request.headers.get("authorization") ?? "",
    )?.[1];
    if (!token) {
      discardBody(request.body);
      return unauthorized();
    }

    let payload: unknown;
    try {
      payload = await readJson(request, timeout(request.signal));
    } catch {
      return json(400, "invalid");
    }
    if (
      !payload || typeof payload !== "object" ||
      Object.keys(payload).length !== 1
    ) {
      return json(400, "invalid");
    }
    const url = (payload as Record<string, unknown>).url;
    const link = typeof url === "string" ? parseLink(url) : null;
    if (!link) return json(400, "invalid");
    if (!projectUrl || !projectKey) return unavailable();

    const rpc = async (
      name: "check_shared_import_token" | "enqueue_shared_import",
      args: Record<string, string>,
    ) => {
      const signal = timeout(request.signal);
      const response = await fetcher(
        new URL("/rest/v1/rpc/" + name, projectUrl),
        {
          method: "POST",
          redirect: "error",
          headers: {
            apikey: projectKey,
            "content-type": "application/json",
            "x-import-token": token,
          },
          body: JSON.stringify(args),
          signal,
        },
      );
      if (!response.ok) {
        discardBody(response.body);
        throw new Error("RPC failed");
      }
      return readJson(response, signal);
    };
    try {
      const allowed = await rpc("check_shared_import_token", {});
      if (allowed === false) return unauthorized();
      if (allowed !== true) return unavailable();

      const canonical = link.kind === "short"
        ? await resolveShortLink(link.url, fetcher, request.signal)
        : link.url;
      if (!canonical) return json(400, "invalid");
      return enqueueResponse(
        await rpc("enqueue_shared_import", { p_url: canonical }),
      );
    } catch {
      return unavailable();
    }
  };
}
