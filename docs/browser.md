# Browser

The default Docker image does not include Node.js, Playwright, or Chromium.
Enable the isolated Playwright sidecar with:

```sh
docker compose -f compose.yml -f compose.browser.yml up --build -d
```

The browser runs in a separate, non-root container with no application source,
configuration, environment secrets, or host mounts. The only shared resource is a
private UNIX socket in the `browser-socket` volume. Chromium uses its sandbox;
the worker's HTTPS proxy permits public IPv4 destinations on port 443 and rejects
private or reserved addresses. Browser content remains untrusted input.

The host must permit unprivileged user namespaces. The browser service uses a
[Moby seccomp profile](../docker/browser-seccomp.json) with the namespace calls
[Playwright requires](https://playwright.dev/docs/docker) and `chroot` inside
the sandbox. The container drops all capabilities. It opens the socket
only after a sandboxed Chromium page loads successfully.

The normal `docker compose` deployment remains browser-disabled. To return to it,
recreate the service without the override:

```sh
docker compose up --build -d --remove-orphans
```

Outside Docker, set `ENCHIRIDION_BROWSER_WORKER` to the absolute path of a
trusted executable that runs `browser/worker.mjs` with Node 24 and Playwright
Chromium. The harness clears inherited environment variables. Set the browser
install path in the launcher and use a dedicated sandboxed account.

Ask the agent to open a public HTTPS page, inspect its controls, fill a field,
or take a screenshot. The worker starts on first use. Each conversation route
gets its own browser context with up to six tabs. `close` clears the context;
idle contexts expire after ten minutes. The worker keeps at most eight contexts.
