// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2027 Marcus Quinn

// Docker sandbox for blood-browser-helper.mjs: the pinned image, the hardening
// every run must carry, and a final-argv check that fails closed.
import { spawnSync } from "node:child_process";
import { fail } from "./blood-browser-policy.mjs";

// Multi-arch index digest for ghcr.io/context-dot-dev/blood-browser:0.1.14.
export const image = "ghcr.io/context-dot-dev/blood-browser@sha256:12343a44e5bd7d149901e3797134084972164f31de98d83e900031ed81216e79";

// Hardening every sandbox run must carry; assertHardened re-checks the final argv.
export const sandboxFlags = [
  "--rm", "--pull=never", "--read-only", "--tmpfs", "/tmp:rw,noexec,nosuid,size=64m",
  "--cap-drop=ALL", "--security-opt=no-new-privileges", "--memory=512m", "--memory-swap=512m",
  "--pids-limit=256", "--user=65534:65534", "--network=bridge",
];
const sandboxEnv = ["BLOOD_BROWSER_NO_UPDATE_NOTIFIER=1", "BLOOD_JS_JIT=0"];
// Docker client settings only: they reach the docker CLI, never the container.
const dockerClientVars = ["PATH", "HOME", "DOCKER_HOST", "DOCKER_CONTEXT", "DOCKER_CONFIG",
  "DOCKER_CERT_PATH", "DOCKER_TLS_VERIFY", "XDG_RUNTIME_DIR"];
const containerName = /^aidevops-blood-[0-9a-f]{12}$/;

export function dockerRunArgs(bloodArgs, { jit = false, name } = {}) {
  const env = sandboxEnv.filter((entry) => !(jit && entry.startsWith("BLOOD_JS_JIT=")));
  return ["run", ...sandboxFlags, "--name", name, ...env.flatMap((entry) => ["--env", entry]), image, ...bloodArgs];
}

function allowedExtra(key, value = "") {
  if (key === "--name") return containerName.test(value);
  return key === "--env" && sandboxEnv.includes(value);
}

// Fail closed if the docker argv ever loses hardening or gains host access.
export function assertHardened(argv) {
  const at = argv.indexOf(image);
  if (argv[0] !== "run" || at < 0) fail("Sandbox must run the pinned image.");
  const options = argv.slice(1, at);
  if (sandboxFlags.some((entry, index) => options[index] !== entry)) fail("Sandbox hardening flags are missing or reordered.");
  const extra = options.slice(sandboxFlags.length);
  for (let index = 0; index < extra.length; index += 2) {
    if (!allowedExtra(extra[index], extra[index + 1])) fail("Sandbox arguments may only add a generated name and allowlisted environment.");
  }
  return true;
}

export function dockerClientEnv() {
  return Object.fromEntries(dockerClientVars.filter((key) => process.env[key]).map((key) => [key, process.env[key]]));
}

export function docker(args, options = {}) {
  const result = spawnSync("docker", args, { env: dockerClientEnv(), encoding: "utf8", stdio: ["ignore", "pipe", "pipe"], timeout: 30000, ...options });
  if (result.error?.code === "ENOENT") fail("Docker is not available; --sandbox docker fails closed. Use a host with Docker.");
  return result;
}
