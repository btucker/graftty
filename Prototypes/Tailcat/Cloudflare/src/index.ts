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
  private lifecycle = Promise.resolve();

  async fetch(request: Request): Promise<Response> {
    const container = this.ctx.container;
    if (!container) return new Response("No container configured", { status: 503 });
    const route = `${request.method} ${new URL(request.url).pathname}`;
    if (route === "POST /stop" || route === "POST /wake") {
      const wake = route === "POST /wake";
      const operation = this.lifecycle.then(async () => {
        if (wake) {
          await this.start(new URL(request.url).searchParams.get("relay") === "1");
        } else if (container.running) {
          await container.destroy("Prototype stop requested");
        }
      });
      // A failed operation must not prevent a later authenticated stop or retry.
      this.lifecycle = operation.catch(() => {});
      await operation;
      return Response.json({ running: container.running }, { status: wake ? 202 : 200 });
    }
    if (route !== "GET /status") return new Response("Not found", { status: 404 });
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

  private async start(forceRelay: boolean): Promise<void> {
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
      this.ctx.waitUntil(container.monitor().catch(() => {
        console.log(JSON.stringify({ event: "container-exited" }));
      }));
    }
    await container.setInactivityTimeout(180_000);
  }
}
