const port = Number(Bun.env.PORT ?? "3001");
const reusePort = Bun.env.BENCH_REUSE_PORT === "true";

const server = Bun.serve({
  hostname: "127.0.0.1",
  port,
  reusePort,
  async fetch(req) {
    const url = new URL(req.url);
    const path = url.pathname;
    const method = req.method;

    if (method === "GET" && path === "/") {
      return new Response("Hello, World!", {
        headers: { "Content-Type": "text/plain" },
      });
    }

    if (method === "GET" && path === "/json") {
      return Response.json({ message: "Hello, World!" });
    }

    if (path.startsWith("/users/")) {
      const id = path.slice(7);
      if (!id || id.includes("/")) {
        return new Response("Not Found", {
          status: 404,
          headers: { "Content-Type": "text/plain" },
        });
      }

      if (method === "GET") {
        return Response.json({ id });
      }

      if (method === "POST") {
        const expand = url.searchParams.get("expand") ?? "";
        let name = "";
        try {
          const body = (await req.json()) as { name?: unknown };
          if (typeof body?.name === "string") {
            name = body.name;
          }
        } catch {
          return new Response("Bad Request", { status: 400 });
        }
        return Response.json({ id, expand, name });
      }
    }

    return new Response("Not Found", {
      status: 404,
      headers: { "Content-Type": "text/plain" },
    });
  },
});

console.log(`[bun] listening on ${server.url}`);
