import assert from "node:assert/strict";
import { createHandler } from "./handler.ts";

const projectUrl = "https://project.example";
const projectKey = "public-project-key";
const token = "abcdefghijklmnopqrstuvwxyz0123456789ABCDEFG";
const jobId = "ba1b9fa0-924f-4a16-aeeb-defd78c63ddd";
const instagram = "https://www.instagram.com/p/Ca-se_1/";
const tiktok = "https://www.tiktok.com/@cook.1/video/123456";
const short = "https://vm.tiktok.com/abc/";
const checkRpc = projectUrl + "/rest/v1/rpc/check_shared_import_token";
const enqueueRpc = projectUrl + "/rest/v1/rpc/enqueue_shared_import";

function request(url = instagram, init: RequestInit = {}) {
  return new Request(projectUrl + "/functions/v1/enqueue-shared-import", {
    method: "POST",
    headers: {
      authorization: "Bearer " + token,
      "content-type": "application/json",
    },
    body: JSON.stringify({ url }),
    ...init,
  });
}

function handler(fetcher: typeof fetch) {
  return createHandler({ projectUrl, anonKey: projectKey, fetcher });
}

async function expectResponse(
  response: Response,
  code: number,
  body: Record<string, unknown>,
) {
  assert.equal(response.status, code);
  assert.equal(response.headers.get("cache-control"), "no-store");
  assert.match(
    response.headers.get("content-type") ?? "",
    /^application\/json\b/,
  );
  assert.deepEqual(await response.json(), body);
}

function unexpectedFetch(): never {
  assert.fail("invalid request reached fetch");
}

Deno.test("requires POST and application/json", async () => {
  const serve = handler(unexpectedFetch);
  const rejectedMethod = await serve(new Request(projectUrl));
  assert.equal(rejectedMethod.headers.get("allow"), "POST");
  await expectResponse(rejectedMethod, 405, { status: "invalid" });
  await expectResponse(
    await serve(
      request(instagram, { headers: { authorization: "Bearer " + token } }),
    ),
    415,
    { status: "invalid" },
  );
});

Deno.test("requires a 43-character base64url bearer token", async () => {
  const serve = handler(unexpectedFetch);
  for (
    const authorization of [
      "",
      "Basic " + token,
      "Bearer " + token + "=",
      "Bearer " + token.slice(1),
      "Bearer " + token.slice(1) + "+",
    ]
  ) {
    await expectResponse(
      await serve(
        request(short, {
          headers: { authorization, "content-type": "application/json" },
        }),
      ),
      401,
      { status: "unauthorized" },
    );
  }
});

Deno.test("rejects malformed JSON and bodies outside the byte limit", async () => {
  const serve = handler(unexpectedFetch);
  for (
    const body of [
      "{",
      "null",
      "[]",
      "{}",
      '{"url":42}',
      '{"url":"https://instagram.com/p/abc","extra":true}',
      JSON.stringify({ url: (instagram + "?").padEnd(4097, "a") }),
      " ".repeat(8193) + JSON.stringify({ url: instagram }),
      JSON.stringify({ url: instagram + "?" + "é".repeat(2000) }).padEnd(8193),
      new Uint8Array([0x7b, 0xff, 0x7d]),
    ]
  ) {
    await expectResponse(await serve(request(instagram, { body })), 400, {
      status: "invalid",
    });
  }

  let cancelled = false;
  const body = new ReadableStream<Uint8Array>({
    start(controller) {
      controller.enqueue(new Uint8Array(8193));
    },
    cancel() {
      cancelled = true;
    },
  });
  await expectResponse(await serve(request(instagram, { body })), 400, {
    status: "invalid",
  });
  assert(cancelled);
});

Deno.test("accepts input at the URL and request-body limits", async () => {
  const serve = handler((input) => {
    return Promise.resolve(
      String(input) === checkRpc
        ? Response.json(true)
        : Response.json({ status: "queued", job_id: jobId }),
    );
  });
  const url = (instagram + "?").padEnd(4096, "x");
  const body = JSON.stringify({ url }).padEnd(8192);
  const queued = { status: "queued", job_id: jobId };
  await expectResponse(await serve(request(url, { body })), 202, queued);

  const unicodeUrl = url.slice(0, -1) + "🥘";
  await expectResponse(await serve(request(unicodeUrl)), 202, queued);
  await expectResponse(await serve(request(unicodeUrl + "x")), 400, {
    status: "invalid",
  });
});

Deno.test("rejects malformed authorities, unsupported hosts and invalid path syntax", async () => {
  const serve = handler(unexpectedFetch);
  for (
    const url of [
      "http://instagram.com/p/abc",
      "https://instagram.com:443/p/abc",
      "https://alias@instagram.com/p/abc",
      "https://@instagram.com/p/abc",
      "https://www.instagram.com./p/abc",
      "https://www.instagram.com.example/p/abc",
      "https://other.instagram.com/p/abc",
      "https://instagr.am/p/abc",
      "https://127.0.0.1/p/abc",
      "https://instagram.com\\evil/p/abc",
      "https://instagram.com/p/abc\n",
      "https://instagram.com/p/abc?x=\u00a0",
      "https://instagram.com/p/abc#%0d",
      "https://tiktok.com/@cook/video/123?track=%0a",
      "https://instagram.com/p/abc?x=%c2%85",
      "https://instagram.com/p/ab%2fc",
      "https://instagram.com/p/ab%5cc",
      "https://instagram.com/x/../p/abc",
      "https://instagram.com/stories/abc",
      "https://instagram.com/p/" + "a".repeat(65),
      "https://tiktok.com/@cook/photo/123",
      "https://tiktok.com/@cook/video/abc",
      "https://tiktok.com/@cook/video/" + "1".repeat(31),
      "https://vm.tiktok.com/abc/video",
    ]
  ) {
    await expectResponse(await serve(request(url)), 400, { status: "invalid" });
  }
});

Deno.test("checks the token and queues fixed canonical URLs using only project apikey and custom token", async () => {
  const canonicalPairs = [
    ["HTTPS://Instagram.COM/reel/Ca-se_1?igsh=tracked#share", instagram],
    [
      "https://www.instagram.com/p/Ca-se_1/?source=https%3A%2F%2Fexample.com",
      instagram,
    ],
    ["https://m.tiktok.com/@cook.1/video/123456/?share=1", tiktok],
  ];
  for (const [url, expected] of canonicalPairs) {
    const calls: [string, string][] = [];
    const serve = handler((input, init) => {
      const target = String(input);
      calls.push([target, String(init?.body)]);
      assert.equal(init?.method, "POST");
      assert.equal(init?.redirect, "error");
      assert.deepEqual(Object.fromEntries(new Headers(init?.headers)), {
        apikey: projectKey,
        "content-type": "application/json",
        "x-import-token": token,
      });
      return Promise.resolve(
        target === checkRpc ? Response.json(true) : Response.json({
          status: "queued",
          job_id: jobId,
          ignored: "do not echo",
        }),
      );
    });
    const response = await serve(request(url));
    await expectResponse(response, 202, { status: "queued", job_id: jobId });
    assert.deepEqual(calls, [[checkRpc, "{}"], [
      enqueueRpc,
      JSON.stringify({ p_url: expected }),
    ]]);
  }
});

Deno.test("uses the current Supabase public-key map and falls back to the legacy anon key", async () => {
  const modernKey = "sb_publishable_example";
  for (
    const [publishableKeys, anonKey, expected] of [
      [JSON.stringify({ default: modernKey }), undefined, modernKey],
      [JSON.stringify({ default: modernKey }), projectKey, modernKey],
      [undefined, projectKey, projectKey],
      ["{", projectKey, projectKey],
      ["{}", projectKey, projectKey],
      [
        JSON.stringify({ default: "sb_secret_example" }),
        projectKey,
        projectKey,
      ],
      ["{", undefined, undefined],
      ["null", undefined, undefined],
    ]
  ) {
    const keys: (string | null)[] = [];
    const fetcher: typeof fetch = (input, init) => {
      keys.push(new Headers(init?.headers).get("apikey"));
      return Promise.resolve(
        String(input) === checkRpc
          ? Response.json(true)
          : Response.json({ status: "queued", job_id: jobId }),
      );
    };
    const options = { projectUrl, publishableKeys, anonKey, fetcher };
    const response = await createHandler(options)(request());
    if (expected) {
      await expectResponse(response, 202, { status: "queued", job_id: jobId });
      assert.deepEqual(keys, [expected, expected]);
    } else {
      await expectResponse(response, 503, { status: "error" });
      assert.deepEqual(keys, []);
    }
  }
});

Deno.test("token rejection prevents every social request", async () => {
  const calls: string[] = [];
  const serve = handler((input) => {
    calls.push(String(input));
    return Promise.resolve(Response.json(false));
  });
  await expectResponse(await serve(request(short)), 401, {
    status: "unauthorized",
  });
  assert.deepEqual(calls, [checkRpc]);
});

Deno.test("follows at most three manual TikTok redirects with no credentials and cancels bodies", async () => {
  const calls: string[] = [];
  const cancellations: string[] = [];
  const redirects = new Map([
    [short, "/second/?tracking=1"],
    ["https://vm.tiktok.com/second/", "//vt.tiktok.com/third/?tracking=2"],
    [
      "https://vt.tiktok.com/third/",
      "https://m.tiktok.com/@cook.1/video/123456?tracking=3",
    ],
  ]);
  const serve = handler((input, init) => {
    const url = String(input);
    calls.push(url);
    if (url === checkRpc) return Promise.resolve(Response.json(true));
    if (url === enqueueRpc) {
      assert.deepEqual(JSON.parse(String(init?.body)), { p_url: tiktok });
      return Promise.resolve(
        Response.json({ status: "queued", job_id: jobId }),
      );
    }
    assert.equal(init?.method, "GET");
    assert.equal(init?.redirect, "manual");
    assert.equal(init?.credentials, "omit");
    assert.deepEqual([...new Headers(init?.headers)], []);
    assert(init?.signal instanceof AbortSignal);
    const location = redirects.get(url);
    assert(location);
    return Promise.resolve(
      new Response(
        new ReadableStream({
          cancel: () => {
            cancellations.push(url);
          },
        }),
        { status: 302, headers: { location } },
      ),
    );
  });
  const response = await serve(request(short + "?tracking=0", {
    headers: {
      authorization: "Bearer " + token,
      apikey: "client-key",
      cookie: "session=secret",
      "x-import-token": "client-token",
      "content-type": "application/json",
    },
  }));
  await expectResponse(response, 202, { status: "queued", job_id: jobId });
  assert.deepEqual(calls, [checkRpc, ...redirects.keys(), enqueueRpc]);
  assert.deepEqual(cancellations, [...redirects.keys()]);
});

Deno.test("rejects unusable redirect destinations and cancels their responses", async () => {
  for (
    const [status, location] of [
      [200, tiktok],
      [302, null],
      [302, "http://m.tiktok.com/@cook.1/video/123456"],
      [302, "https://vm.tiktok.com:443/next/"],
      [302, "https://user@vm.tiktok.com/next/"],
      [302, "https://vm.tiktok.com.evil.example/next/"],
      [302, "https://127.0.0.1/next/"],
      [302, "///vm.tiktok.com/next/"],
      [302, "https://m.tiktok.com/redirect?dest=external"],
      [302, "https://m.tiktok.com/x/../@cook.1/video/123456"],
      [302, "/%2e%2e/next/"],
      [302, "/a/../next/"],
      [302, "/n%2fext/"],
      [302, "https://vm.tiktok.com\\next/"],
      [302, instagram],
    ] as const
  ) {
    const calls: string[] = [];
    let cancelled = false;
    const serve = handler((input) => {
      calls.push(String(input));
      if (String(input) === checkRpc) {
        return Promise.resolve(Response.json(true));
      }
      return Promise.resolve(
        new Response(
          new ReadableStream({
            cancel: () => {
              cancelled = true;
            },
          }),
          { status, headers: location ? { location } : undefined },
        ),
      );
    });
    await expectResponse(await serve(request(short)), 400, {
      status: "invalid",
    });
    assert.deepEqual(calls, [checkRpc, short]);
    assert(cancelled);
  }
});

Deno.test("stops after three short-link requests even if a fourth location is valid", async () => {
  const calls: string[] = [];
  const serve = handler((input) => {
    calls.push(String(input));
    if (String(input) === checkRpc) return Promise.resolve(Response.json(true));
    return Promise.resolve(
      new Response(null, {
        status: 307,
        headers: { location: "/hop" + calls.length + "/" },
      }),
    );
  });
  await expectResponse(await serve(request(short)), 400, { status: "invalid" });
  assert.deepEqual(calls, [
    checkRpc,
    short,
    "https://vm.tiktok.com/hop2/",
    "https://vm.tiktok.com/hop3/",
  ]);
});

Deno.test("maps each database disposition and validates response fields", async () => {
  for (
    const [result, code, body, retryAfter] of [
      [{ status: "already_seen", job_id: jobId }, 200, {
        status: "already_seen",
        job_id: jobId,
      }],
      [{ status: "already_seen" }, 200, { status: "already_seen" }],
      [{ status: "invalid" }, 400, { status: "invalid" }],
      [{ status: "unauthorized" }, 401, { status: "unauthorized" }],
      [{ status: "rate_limited", retry_after: 120 }, 429, {
        status: "rate_limited",
        retry_after: 120,
      }, "120"],
      [{ status: "rate_limited", retry_after: 1.5 }, 503, { status: "error" }],
      [{ status: "queued", job_id: token }, 503, { status: "error" }],
      [{ status: "other", secret: token }, 503, { status: "error" }],
      [null, 503, { status: "error" }],
    ] as const
  ) {
    const serve = handler((input) =>
      Promise.resolve(Response.json(String(input) === checkRpc ? true : result))
    );
    const response = await serve(request());
    assert.equal(response.headers.get("retry-after"), retryAfter ?? null);
    await expectResponse(response, code, body);
  }
});

Deno.test("hides network and RPC errors and cancels upstream error bodies", async () => {
  const brokenSocial = handler((input) => {
    if (String(input) === checkRpc) return Promise.resolve(Response.json(true));
    return Promise.reject(new Error(token));
  });
  await expectResponse(await brokenSocial(request(short)), 503, {
    status: "error",
  });

  let cancelled = false;
  const brokenRpc = handler(() =>
    Promise.resolve(
      new Response(
        new ReadableStream({
          start(controller) {
            controller.enqueue(new TextEncoder().encode(token));
          },
          cancel() {
            cancelled = true;
          },
        }),
        { status: 500 },
      ),
    )
  );
  await expectResponse(await brokenRpc(request()), 503, { status: "error" });
  assert(cancelled);

  const malformedRpc = handler(() => Promise.resolve(new Response(token)));
  await expectResponse(await malformedRpc(request()), 503, { status: "error" });
  const oversizedRpc = handler(() =>
    Promise.resolve(new Response(" ".repeat(8193) + "true"))
  );
  await expectResponse(await oversizedRpc(request()), 503, { status: "error" });

  const missingConfig = createHandler({ fetcher: unexpectedFetch });
  await expectResponse(await missingConfig(request()), 503, {
    status: "error",
  });
});

Deno.test("bounds body reads, RPC fetches and social fetches", async () => {
  let bodyCancelled = false;
  const body = new ReadableStream<Uint8Array>({
    cancel() {
      bodyCancelled = true;
    },
  });
  const neverRespond: typeof fetch = (_input, init) =>
    new Promise((_resolve, reject) => {
      const signal = init?.signal;
      assert(signal);
      signal.addEventListener("abort", () => reject(signal.reason), {
        once: true,
      });
    });
  const slowSocial = handler((input, init) =>
    String(input) === checkRpc
      ? Promise.resolve(Response.json(true))
      : neverRespond(input, init)
  );
  let rpcBodyCancelled = false;
  const slowRpcBody = handler(() =>
    Promise.resolve(
      new Response(
        new ReadableStream({
          cancel() {
            rpcBodyCancelled = true;
          },
        }),
      ),
    )
  );
  const start = performance.now();
  await Promise.all([
    handler(unexpectedFetch)(request(instagram, { body })).then((response) =>
      expectResponse(response, 400, { status: "invalid" })
    ),
    handler(neverRespond)(request()).then((response) =>
      expectResponse(response, 503, { status: "error" })
    ),
    slowSocial(request(short)).then((response) =>
      expectResponse(response, 503, { status: "error" })
    ),
    slowRpcBody(request()).then((response) =>
      expectResponse(response, 503, { status: "error" })
    ),
  ]);
  assert(bodyCancelled);
  assert(rpcBodyCancelled);
  assert(performance.now() - start < 10_000);
});
