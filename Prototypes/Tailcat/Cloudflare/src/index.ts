import { DurableObject } from "cloudflare:workers";
import { timingSafeEqual } from "node:crypto";

// Only this authenticated control endpoint may start the single prototype instance.
// The parent address and temporary private key are Wrangler secrets, never vars.
export default {
  async fetch(request: Request, env: Env): Promise<Response> {
    if (!env.CONTROL_TOKEN || !env.PARENT_TAILCAT_ADDRESS || !env.PARENT_SSH_PUBLIC_KEY || !env.WORKER_SSH_PRIVATE_KEY) {
      return new Response("Not configured", { status: 503 });
    }
    const supplied = Buffer.from(request.headers.get("authorization") ?? "");
    const expected = Buffer.from(`Bearer ${env.CONTROL_TOKEN}`);
    if (supplied.length !== expected.length || !timingSafeEqual(supplied, expected)) {
      return new Response("Unauthorized", { status: 401 });
    }
    const url = new URL(request.url);
    const route = `${request.method} ${url.pathname}`;
    if (!["GET /status", "POST /wake", "POST /stop"].includes(route)) {
      return new Response("Not found", { status: 404 });
    }
    return env.PHONE_HOME.getByName("single-prototype").fetch(
      new Request(`https://control${url.pathname}?relay=${url.searchParams.get("relay") === "1" ? "1" : "0"}`, { method: request.method }),
    );
  },
} satisfies ExportedHandler<Env>;

export class PhoneHomeContainer extends DurableObject<Env> {
  private starting: Promise<void> | undefined;
  private monitoring: Promise<void> | undefined;

  async fetch(request: Request): Promise<Response> {
    const container = this.ctx.container;
    if (!container) return new Response("No container configured", { status: 503 });
    const route = `${request.method} ${new URL(request.url).pathname}`;
    if (route === "POST /stop") {
      if (container.running) await container.destroy("Prototype stop requested");
      return Response.json({ running: false });
    }
    if (route === "POST /wake") {
      const url = new URL(request.url);
      this.starting ??= this.startAndWait(url.searchParams.get("relay") === "1")
        .finally(() => { this.starting = undefined; });
      await this.starting;
      return Response.json({ running: true, http_ready: true }, { status: 202 });
    } else if (route !== "GET /status") {
      return new Response("Not found", { status: 404 });
    }
    if (!container.running) return Response.json({ running: false });
    await container.setInactivityTimeout(180_000);
    try {
      // Construct the request; never forward the control token to the container.
      const response = await container.getTcpPort(8080).fetch("http://container/status", {
        signal: AbortSignal.timeout(3_000),
      });
      return new Response(response.body, {
        status: response.status,
        headers: { "content-type": "application/json", "cache-control": "no-store" },
      });
    } catch {
      return Response.json({ running: container.running, ready: false }, { status: 503 });
    }
  }

  private async startAndWait(forceRelay: boolean): Promise<void> {
    const container = this.ctx.container!;
    if (!container.running) {
      container.start({
        image: container.images.base,
        instance: "lite",
        enableInternet: true,
        env: {
          PARENT_TAILCAT_ADDRESS: this.env.PARENT_TAILCAT_ADDRESS,
          PARENT_SSH_PUBLIC_KEY: this.env.PARENT_SSH_PUBLIC_KEY,
          WORKER_SSH_PRIVATE_KEY: this.env.WORKER_SSH_PRIVATE_KEY,
          TS_DEBUG_ALWAYS_USE_DERP: forceRelay ? "true" : "false",
          POC_MAX_SECONDS: "900",
        },
      });
    }
    await container.setInactivityTimeout(180_000);
    if (!this.monitoring) {
      this.monitoring = container.monitor()
        .catch(() => { console.log(JSON.stringify({ event: "container-exited" })); })
        .finally(() => { this.monitoring = undefined; });
      this.ctx.waitUntil(this.monitoring);
    }
    for (let attempt = 0; attempt < 80; attempt++) {
      try {
        const response = await container.getTcpPort(8080).fetch("http://container/health", {
          signal: AbortSignal.timeout(1_000),
        });
        await response.body?.cancel();
        if (response.ok) return;
      } catch {
        // Retry only the readiness check; never launch a second instance.
      }
      await scheduler.wait(250);
    }
    throw new Error("Prototype container did not become ready");
  }
}
