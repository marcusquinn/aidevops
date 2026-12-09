// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
//
// chat-agent-broker-http.mjs — HTTP and key plumbing for chat-agent-broker.mjs: the HMAC key
// file (created 0600 on first use), JSON/text responses and bounded JSON request bodies.

import { readFileSync, writeFileSync, existsSync, mkdirSync } from "node:fs";
import { dirname } from "node:path";
import { randomBytes } from "node:crypto";
import { BrokerError } from "./chat-agent-broker-paths.mjs";

const MAX_BODY = 256 * 1024;

export function loadKey(file) {
  if (!existsSync(file)) {
    mkdirSync(dirname(file), { recursive: true });
    writeFileSync(file, randomBytes(32).toString("hex"), { mode: 0o600 });
  }
  const key = readFileSync(file, "utf8").trim();
  if (key.length < 32) throw new Error(`broker key ${file} is too short`);
  return key;
}

export function send(res, status, body, headers = {}) {
  const text = typeof body === "string";
  res.writeHead(status, { "Content-Type": text ? "text/plain; charset=utf-8" : "application/json", ...headers });
  res.end(text ? body : JSON.stringify(body, null, 1));
}

export function readBody(req) {
  return new Promise((resolve, reject) => {
    let size = 0;
    const chunks = [];
    req.on("data", (c) => {
      size += c.length;
      if (size > MAX_BODY) {
        reject(new BrokerError(413, "request body too large"));
        req.destroy();
        return;
      }
      chunks.push(c);
    });
    req.on("end", () => {
      try {
        resolve(chunks.length ? JSON.parse(Buffer.concat(chunks).toString("utf8")) : {});
      } catch {
        reject(new BrokerError(400, "body must be JSON"));
      }
    });
    req.on("error", reject);
  });
}
