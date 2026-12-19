//
//  LCStudioMultiLangTemplates.swift
//  LiveContainerSwiftUI
//
//  Starter templates for multi-language Linux-runtime Builder projects:
//  Python CLI (.venv), Python FastAPI, Node/TypeScript, React + Vite,
//  Next.js App Router, and zero-dependency Static WebApps.
//

import Foundation

enum LCStudioMultiLangTemplates {
    static func targetType(for template: String) -> LCStudioTargetType? {
        switch canonicalKey(for: template) {
        case "python_app", "python_fastapi":
            return .python
        case "node_ts", "react_vite", "nextjs", "webapp_static":
            return .webApp
        default:
            return nil
        }
    }

    static func defaultPort(for template: String) -> Int? {
        switch canonicalKey(for: template) {
        case "python_fastapi":
            return 8000
        case "node_ts":
            return 3000
        case "react_vite":
            return 5173
        case "nextjs":
            return 3000
        case "webapp_static":
            return 8080
        default:
            return nil
        }
    }

    static func files(for template: String, projectName: String) -> [String: String]? {
        let displayName = projectName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? "MyProject"
            : projectName.trimmingCharacters(in: .whitespacesAndNewlines)
        let slug = npmPackageSlug(from: displayName)
        let htmlName = escapeHTML(displayName)
        let jsonName = escapeJSONString(displayName)
        let pyName = escapePythonString(displayName)

        switch canonicalKey(for: template) {
        case "python_app":
            return [
                "main.py": """
                #!/usr/bin/env python3
                \"\"\"\(pyName) — Python 3 CLI starter app.\"\"\"

                import datetime
                import platform
                import sys


                def greet(name: str) -> str:
                    now = datetime.datetime.now().strftime("%Y-%m-%d %H:%M:%S")
                    return f"Hello from {name}! ({now})"


                def main() -> None:
                    print(greet("\(pyName)"))
                    print(f"Python:   {sys.version.split()[0]}")
                    print(f"Platform: {platform.system()} {platform.machine()}")
                    print(f"Venv:     {sys.prefix}")


                if __name__ == "__main__":
                    main()
                """,
                "requirements.txt": """
                # Add PyPI packages here — Builder automatically installs them into .venv on Run.
                # Example:
                # rich>=13.7.0
                """,
                "README.md": """
                # \(displayName)

                Python 3 project running inside LiveContainer's on-device Linux OS with an automatic isolated `.venv`.

                ## Run
                - Tap **Run Python** in Builder, or run in Linux CLI:
                  ```bash
                  .venv/bin/python main.py
                  ```

                ## Dependencies
                Add packages to `requirements.txt`. Builder detects changes and installs them into `.venv` automatically without triggering PEP 668 system Python errors.
                """
            ]

        case "python_fastapi":
            return [
                "main.py": """
                from datetime import datetime, timezone
                from fastapi import FastAPI
                from fastapi.responses import HTMLResponse

                APP_NAME = "\(pyName)"

                app = FastAPI(title=APP_NAME)


                @app.get("/", response_class=HTMLResponse)
                async def home() -> str:
                    return \"\"\"<!DOCTYPE html>
                <html lang="en">
                <head>
                  <meta charset="utf-8" />
                  <meta name="viewport" content="width=device-width, initial-scale=1" />
                  <title>\(htmlName)</title>
                  <style>
                    :root { color-scheme: light dark; }
                    body {
                      font-family: -apple-system, BlinkMacSystemFont, "Segoe UI", Roboto, sans-serif;
                      margin: 0;
                      min-height: 100vh;
                      display: grid;
                      place-items: center;
                      padding: 24px;
                      background: Canvas;
                      color: CanvasText;
                    }
                    .card {
                      width: min(520px, 100%);
                      padding: 28px;
                      border-radius: 18px;
                      border: 1px solid color-mix(in srgb, CanvasText 14%, transparent);
                      box-shadow: 0 12px 30px color-mix(in srgb, CanvasText 8%, transparent);
                    }
                    h1 { margin: 0 0 8px; font-size: 1.7rem; }
                    p { margin: 0 0 18px; opacity: 0.78; line-height: 1.5; }
                    .row { display: flex; gap: 10px; flex-wrap: wrap; align-items: center; }
                    button {
                      appearance: none;
                      border: 0;
                      border-radius: 10px;
                      padding: 10px 16px;
                      font: inherit;
                      font-weight: 600;
                      background: #0a84ff;
                      color: #fff;
                      cursor: pointer;
                    }
                    pre {
                      margin: 16px 0 0;
                      padding: 12px;
                      border-radius: 10px;
                      background: color-mix(in srgb, CanvasText 6%, transparent);
                      overflow-x: auto;
                      font-size: 0.85rem;
                    }
                  </style>
                </head>
                <body>
                  <main class="card">
                    <h1>\(htmlName)</h1>
                    <p>FastAPI server running inside LiveContainer Linux OS on port 8000.</p>
                    <div class="row">
                      <button id="check">Check /api/health</button>
                      <a href="/docs">Open API Docs</a>
                    </div>
                    <pre id="out">Tap "Check /api/health" to query the live endpoint.</pre>
                  </main>
                  <script>
                    document.getElementById("check").addEventListener("click", async () => {
                      const out = document.getElementById("out");
                      out.textContent = "Loading...";
                      try {
                        const res = await fetch("/api/health");
                        out.textContent = JSON.stringify(await res.json(), null, 2);
                      } catch (err) {
                        out.textContent = String(err);
                      }
                    });
                  </script>
                </body>
                </html>\"\"\"


                @app.get("/api/health")
                async def health() -> dict[str, str]:
                    return {
                        "status": "ok",
                        "app": APP_NAME,
                        "runtime": "fastapi",
                        "timestamp": datetime.now(timezone.utc).isoformat(),
                    }


                if __name__ == "__main__":
                    import uvicorn

                    uvicorn.run("main:app", host="0.0.0.0", port=8000, reload=True)
                """,
                "requirements.txt": """
                fastapi
                uvicorn
                """,
                "README.md": """
                # \(displayName)

                FastAPI web service with automatic `.venv` provisioning and live reload on `0.0.0.0:8000`.

                ## Endpoints
                - `GET /` — Landing page
                - `GET /api/health` — JSON health check
                - `GET /docs` — Interactive OpenAPI documentation

                ## Run
                Tap **Run Python** in Builder. Builder installs `requirements.txt` into `.venv`, starts Uvicorn on port `8000`, forwards TCP `8000`, and opens the live preview.
                """
            ]

        case "node_ts":
            return [
                "package.json": """
                {
                  "name": "\(slug)",
                  "version": "1.0.0",
                  "private": true,
                  "type": "module",
                  "scripts": {
                    "dev": "tsx watch src/index.ts",
                    "start": "tsx src/index.ts",
                    "build": "tsc",
                    "typecheck": "tsc --noEmit"
                  },
                  "devDependencies": {
                    "@types/node": "^22.0.0",
                    "tsx": "^4.19.0",
                    "typescript": "^5.7.0"
                  }
                }
                """,
                "tsconfig.json": """
                {
                  "compilerOptions": {
                    "target": "ES2022",
                    "module": "NodeNext",
                    "moduleResolution": "NodeNext",
                    "rootDir": "src",
                    "outDir": "dist",
                    "strict": true,
                    "esModuleInterop": true,
                    "skipLibCheck": true,
                    "forceConsistentCasingInFileNames": true
                  },
                  "include": ["src/**/*"]
                }
                """,
                "src/index.ts": """
                import http from "node:http";

                const PORT = Number(process.env.PORT ?? 3000);
                const HOST = "0.0.0.0";
                const APP_NAME = "\(jsonName)";

                const server = http.createServer((req, res) => {
                  const url = req.url ?? "/";

                  if (url === "/api/health") {
                    res.writeHead(200, { "Content-Type": "application/json; charset=utf-8" });
                    res.end(
                      JSON.stringify({
                        status: "ok",
                        app: APP_NAME,
                        runtime: `node ${process.version}`,
                        timestamp: new Date().toISOString(),
                      })
                    );
                    return;
                  }

                  res.writeHead(200, { "Content-Type": "text/html; charset=utf-8" });
                  res.end(`<!DOCTYPE html>
                <html lang="en">
                <head>
                  <meta charset="utf-8" />
                  <meta name="viewport" content="width=device-width, initial-scale=1" />
                  <title>\(htmlName)</title>
                  <style>
                    :root { color-scheme: light dark; }
                    body { font-family: -apple-system, BlinkMacSystemFont, sans-serif; margin: 0; min-height: 100vh; display: grid; place-items: center; padding: 24px; }
                    main { max-width: 520px; width: 100%; padding: 28px; border-radius: 18px; border: 1px solid rgba(127,127,127,.25); }
                    h1 { margin: 0 0 8px; }
                    p { opacity: .78; }
                    code { padding: 2px 6px; border-radius: 6px; background: rgba(127,127,127,.14); }
                  </style>
                </head>
                <body>
                  <main>
                    <h1>\(htmlName)</h1>
                    <p>Node.js + TypeScript HTTP server listening on <code>${HOST}:${PORT}</code>.</p>
                    <p>Try <a href="/api/health">/api/health</a>.</p>
                  </main>
                </body>
                </html>`);
                });

                server.listen(PORT, HOST, () => {
                  console.log(`[${APP_NAME}] Listening on http://${HOST}:${PORT}`);
                });
                """
            ]

        case "react_vite":
            return [
                "package.json": """
                {
                  "name": "\(slug)",
                  "version": "1.0.0",
                  "private": true,
                  "type": "module",
                  "scripts": {
                    "dev": "vite --host 0.0.0.0 --port 5173",
                    "build": "vite build",
                    "preview": "vite preview --host 0.0.0.0 --port 5173"
                  },
                  "dependencies": {
                    "react": "^18.3.1",
                    "react-dom": "^18.3.1"
                  },
                  "devDependencies": {
                    "@types/react": "^18.3.12",
                    "@types/react-dom": "^18.3.1",
                    "@vitejs/plugin-react": "^4.3.4",
                    "typescript": "^5.7.0",
                    "vite": "^6.0.0"
                  }
                }
                """,
                "vite.config.ts": """
                import { defineConfig } from "vite";
                import react from "@vitejs/plugin-react";

                export default defineConfig({
                  plugins: [react()],
                  server: {
                    host: "0.0.0.0",
                    port: 5173,
                    watch: {
                      usePolling: true,
                    },
                  },
                });
                """,
                "index.html": """
                <!DOCTYPE html>
                <html lang="en">
                <head>
                  <meta charset="UTF-8" />
                  <meta name="viewport" content="width=device-width, initial-scale=1.0" />
                  <title>\(htmlName)</title>
                </head>
                <body>
                  <div id="root"></div>
                  <script type="module" src="/src/main.tsx"></script>
                </body>
                </html>
                """,
                "src/main.tsx": """
                import { StrictMode } from "react";
                import { createRoot } from "react-dom/client";
                import App from "./App";

                createRoot(document.getElementById("root")!).render(
                  <StrictMode>
                    <App />
                  </StrictMode>
                );
                """,
                "src/App.tsx": """
                import { useState } from "react";

                export default function App() {
                  const [count, setCount] = useState(0);

                  return (
                    <main
                      style={{
                        minHeight: "100vh",
                        display: "grid",
                        placeItems: "center",
                        fontFamily: "-apple-system, BlinkMacSystemFont, sans-serif",
                        padding: 24,
                      }}
                    >
                      <section
                        style={{
                          maxWidth: 460,
                          width: "100%",
                          padding: 28,
                          borderRadius: 18,
                          border: "1px solid rgba(127, 127, 127, 0.25)",
                          textAlign: "center",
                        }}
                      >
                        <h1 style={{ margin: "0 0 8px" }}>\(htmlName)</h1>
                        <p style={{ opacity: 0.75, margin: "0 0 20px" }}>
                          React + Vite with live reload on port 5173.
                        </p>
                        <button
                          onClick={() => setCount((c) => c + 1)}
                          style={{
                            border: 0,
                            borderRadius: 10,
                            padding: "10px 18px",
                            fontSize: 16,
                            fontWeight: 600,
                            background: "#0a84ff",
                            color: "#ffffff",
                            cursor: "pointer",
                          }}
                        >
                          Count: {count}
                        </button>
                      </section>
                    </main>
                  );
                }
                """
            ]

        case "nextjs":
            return [
                "package.json": """
                {
                  "name": "\(slug)",
                  "version": "1.0.0",
                  "private": true,
                  "scripts": {
                    "dev": "next dev -H 0.0.0.0 -p 3000",
                    "build": "next build",
                    "start": "next start -H 0.0.0.0 -p 3000"
                  },
                  "dependencies": {
                    "next": "^15.1.0",
                    "react": "^19.0.0",
                    "react-dom": "^19.0.0"
                  },
                  "devDependencies": {
                    "@types/node": "^22.0.0",
                    "@types/react": "^19.0.0",
                    "@types/react-dom": "^19.0.0",
                    "typescript": "^5.7.0"
                  }
                }
                """,
                "next.config.mjs": """
                /** @type {import('next').NextConfig} */
                const nextConfig = {};

                export default nextConfig;
                """,
                "app/layout.tsx": """
                import type { Metadata } from "next";
                import type { ReactNode } from "react";

                export const metadata: Metadata = {
                  title: "\(jsonName)",
                  description: "Built with LiveContainer Builder",
                };

                export default function RootLayout({ children }: { children: ReactNode }) {
                  return (
                    <html lang="en">
                      <body
                        style={{
                          margin: 0,
                          fontFamily: "-apple-system, BlinkMacSystemFont, 'Segoe UI', sans-serif",
                        }}
                      >
                        {children}
                      </body>
                    </html>
                  );
                }
                """,
                "app/page.tsx": """
                export default function HomePage() {
                  return (
                    <main
                      style={{
                        minHeight: "100vh",
                        display: "grid",
                        placeItems: "center",
                        padding: 24,
                      }}
                    >
                      <section
                        style={{
                          maxWidth: 520,
                          width: "100%",
                          padding: 28,
                          borderRadius: 18,
                          border: "1px solid rgba(127, 127, 127, 0.25)",
                        }}
                      >
                        <h1 style={{ margin: "0 0 8px" }}>\(htmlName)</h1>
                        <p style={{ margin: 0, opacity: 0.78, lineHeight: 1.5 }}>
                          Next.js App Router running inside LiveContainer Linux OS on port 3000.
                          Edit <code>app/page.tsx</code> to start building.
                        </p>
                      </section>
                    </main>
                  );
                }
                """
            ]

        case "webapp_static":
            return [
                "index.html": """
                <!DOCTYPE html>
                <html lang="en">
                <head>
                  <meta charset="UTF-8" />
                  <meta name="viewport" content="width=device-width, initial-scale=1.0" />
                  <title>\(htmlName)</title>
                  <link rel="stylesheet" href="styles.css" />
                </head>
                <body>
                  <main class="card">
                    <h1>\(htmlName)</h1>
                    <p class="subtitle">Zero-dependency static web app served instantly on port 8080.</p>
                    <div class="controls">
                      <button id="incrementBtn" type="button">Tap Counter: <span id="counter">0</span></button>
                      <button id="resetBtn" class="secondary" type="button">Reset</button>
                    </div>
                    <p id="status" class="status"></p>
                  </main>
                  <script src="app.js"></script>
                </body>
                </html>
                """,
                "styles.css": """
                :root {
                  color-scheme: light dark;
                  --accent: #0a84ff;
                  --border: color-mix(in srgb, CanvasText 14%, transparent);
                  --surface: color-mix(in srgb, CanvasText 4%, Canvas);
                }

                * {
                  box-sizing: border-box;
                }

                body {
                  margin: 0;
                  min-height: 100vh;
                  display: grid;
                  place-items: center;
                  padding: 24px;
                  font-family: -apple-system, BlinkMacSystemFont, "Segoe UI", Roboto, sans-serif;
                  background: Canvas;
                  color: CanvasText;
                }

                .card {
                  width: min(480px, 100%);
                  padding: 28px;
                  border-radius: 20px;
                  border: 1px solid var(--border);
                  background: var(--surface);
                  box-shadow: 0 12px 32px color-mix(in srgb, CanvasText 7%, transparent);
                }

                h1 {
                  margin: 0 0 8px;
                  font-size: 1.75rem;
                }

                .subtitle {
                  margin: 0 0 22px;
                  opacity: 0.78;
                  line-height: 1.5;
                }

                .controls {
                  display: flex;
                  gap: 10px;
                  flex-wrap: wrap;
                }

                button {
                  appearance: none;
                  border: 0;
                  border-radius: 12px;
                  padding: 11px 18px;
                  font: inherit;
                  font-weight: 600;
                  background: var(--accent);
                  color: #ffffff;
                  cursor: pointer;
                }

                button.secondary {
                  background: color-mix(in srgb, CanvasText 12%, transparent);
                  color: CanvasText;
                }

                .status {
                  margin: 18px 0 0;
                  font-size: 0.85rem;
                  opacity: 0.65;
                }
                """,
                "app.js": """
                (() => {
                  let count = 0;
                  const counterEl = document.getElementById("counter");
                  const statusEl = document.getElementById("status");
                  const incrementBtn = document.getElementById("incrementBtn");
                  const resetBtn = document.getElementById("resetBtn");

                  function render() {
                    if (counterEl) counterEl.textContent = String(count);
                    if (statusEl) {
                      statusEl.textContent = `Updated at ${new Date().toLocaleTimeString()}`;
                    }
                  }

                  incrementBtn?.addEventListener("click", () => {
                    count += 1;
                    render();
                  });

                  resetBtn?.addEventListener("click", () => {
                    count = 0;
                    render();
                  });

                  render();
                })();
                """
            ]

        default:
            return nil
        }
    }

    // MARK: - Helpers

    private static func canonicalKey(for template: String) -> String {
        template
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .replacingOccurrences(of: "-", with: "_")
    }

    private static func npmPackageSlug(from name: String) -> String {
        let lowered = name.lowercased()
        var slug = ""
        var prevDash = false
        for scalar in lowered.unicodeScalars {
            if CharacterSet.alphanumerics.contains(scalar) {
                slug.unicodeScalars.append(scalar)
                prevDash = false
            } else if !prevDash && !slug.isEmpty {
                slug.append("-")
                prevDash = true
            }
        }
        let trimmed = slug.trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        return trimmed.isEmpty ? "livecontainer-app" : String(trimmed.prefix(48))
    }

    private static func escapeHTML(_ text: String) -> String {
        text
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
    }

    private static func escapeJSONString(_ text: String) -> String {
        text
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "\n", with: "\\n")
            .replacingOccurrences(of: "\r", with: "\\r")
    }

    private static func escapePythonString(_ text: String) -> String {
        text
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "\n", with: "\\n")
            .replacingOccurrences(of: "\r", with: "\\r")
    }
}
